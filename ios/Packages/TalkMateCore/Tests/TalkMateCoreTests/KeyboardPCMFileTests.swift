import Foundation
import Testing
@testable import TalkMateCore

@Suite struct KeyboardPCMFileTests {
    private func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("talkmate-pcm-test-\(name)-\(UUID().uuidString).wav")
    }

    @Test func writesCanonicalWAVHeaderAndTracksCountAndDuration() throws {
        let url = tempURL("header")
        let file = try KeyboardPCMFile(url: url, sampleRate: 16_000)
        defer { file.remove() }

        let samples = [Float](repeating: 0.25, count: 8_000)
        try file.append(samples)
        #expect(file.sampleCount == 8_000)
        #expect(abs(file.durationSeconds - 0.5) < 1e-6)

        try file.finalize()
        let data = try Data(contentsOf: url)
        #expect(data.count == KeyboardPCMFile.wavHeaderBytes + 8_000 * 2)

        #expect(String(data: data[0..<4], encoding: .ascii) == "RIFF")
        #expect(String(data: data[8..<12], encoding: .ascii) == "WAVE")
        #expect(String(data: data[12..<16], encoding: .ascii) == "fmt ")
        #expect(String(data: data[36..<40], encoding: .ascii) == "data")

        let riffSize = data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let format = data.subdata(in: 20..<22).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
        let channels = data.subdata(in: 22..<24).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
        let sampleRate = data.subdata(in: 24..<28).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let byteRate = data.subdata(in: 28..<32).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let blockAlign = data.subdata(in: 32..<34).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
        let bitsPerSample = data.subdata(in: 34..<36).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
        let dataSize = data.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }

        #expect(dataSize == UInt32(8_000 * 2))
        #expect(riffSize == 36 + dataSize)
        #expect(format == 1)
        #expect(channels == 1)
        #expect(sampleRate == 16_000)
        #expect(byteRate == 32_000)
        #expect(blockAlign == 2)
        #expect(bitsPerSample == 16)
    }

    @Test func roundTripsFloatSamplesWithinInt16QuantizationError() throws {
        let url = tempURL("roundtrip")
        let file = try KeyboardPCMFile(url: url, sampleRate: 16_000)
        defer { file.remove() }

        let input: [Float] = (0..<5_000).map { i in
            if i == 0 { return -1.0 }
            if i == 1 { return 0.0 }
            if i == 2 { return 1.0 }
            return sin(Float(i) * 0.05) * 0.9
        }
        try file.append(Array(input[0..<1_500]))
        try file.append(Array(input[1_500..<5_000]))

        // Reading while still open works.
        let whileOpen = try file.readAllSamples()
        #expect(whileOpen.count == input.count)
        for (expected, actual) in zip(input, whileOpen) {
            #expect(abs(expected - actual) <= 1.0 / 32_768.0 + 1e-6)
        }

        // Reading after finalize works identically.
        try file.finalize()
        try file.finalize() // idempotent
        let afterFinalize = try file.readAllSamples()
        #expect(afterFinalize == whileOpen)
    }

    @Test func readsSlicesAcrossChunkBoundaries() throws {
        let url = tempURL("slices")
        let file = try KeyboardPCMFile(url: url, sampleRate: 16_000)
        defer { file.remove() }

        let total = 4_500
        let input: [Float] = (0..<total).map { Float($0) / Float(total) * 2.0 - 1.0 }
        try file.append(input)

        let slice = try file.readSamples(from: 2_000, count: 1_000)
        #expect(slice.count == 1_000)
        for (offset, actual) in slice.enumerated() {
            #expect(abs(input[2_000 + offset] - actual) <= 1.0 / 32_768.0 + 1e-6)
        }

        // Clamps cleanly at end of file.
        let tail = try file.readSamples(from: 4_400, count: 500)
        #expect(tail.count == 100)
    }

    @Test func removeDeletesTemporaryFileIdempotently() throws {
        let file = try KeyboardPCMFile()
        let url = file.url
        try file.append([0.1, -0.2, 0.3])
        #expect(FileManager.default.fileExists(atPath: url.path))

        file.remove()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        file.remove()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func purgeAbandonedFilesRemovesLeftoverWavsInDedicatedDirectory() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("talkmate-pcm-purge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let stale = dir.appendingPathComponent("abandoned.wav")
        let keep = dir.appendingPathComponent("keep.txt")
        let file = try KeyboardPCMFile(url: stale)
        try file.append([0.2, -0.2])
        try file.finalize()
        try Data("ok".utf8).write(to: keep)

        KeyboardPCMFile.purgeAbandonedFiles(in: dir)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: keep.path))
    }
}

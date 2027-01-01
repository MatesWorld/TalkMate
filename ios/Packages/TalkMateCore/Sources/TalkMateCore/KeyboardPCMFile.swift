import Darwin
import Foundation

/// Streams 16 kHz mono 16-bit PCM audio into a canonical 44-byte RIFF/WAVE file on disk using a
/// fixed 4 KiB conversion scratch buffer instead of growing an unbounded `[Float]` array in RAM.
public final class KeyboardPCMFile: @unchecked Sendable {
    public enum FileError: Swift.Error, Equatable, Sendable {
        case invalidSampleRate
        case alreadyFinalized
        case wavSizeOverflow
        case invalidRange
        case ioError(Int32)
    }

    public static let wavHeaderBytes = 44
    public static let defaultSampleRate = SpeechWindow.sampleRate
    /// Maximum even PCM16 payload that fits in a 32-bit RIFF chunk (`36 + dataBytes <= UInt32.max`).
    public static let maxDataBytes = Int64(UInt32.max - 36) & ~1
    private static let scratchSamples = 2048

    public let url: URL
    public let sampleRate: Int

    private let lock = NSLock()
    private let rateHz: UInt32
    private var fd: Int32
    private var writtenSamples = 0
    private var scratch: [Int16]

    public var sampleCount: Int {
        lock.withLock { writtenSamples }
    }

    public var durationSeconds: Double {
        Double(sampleCount) / Double(sampleRate)
    }

    public init(url: URL, sampleRate: Int = KeyboardPCMFile.defaultSampleRate) throws {
        guard sampleRate >= 8_000, sampleRate <= 192_000 else {
            throw FileError.invalidSampleRate
        }
        let rateHz = UInt32(sampleRate)
        let opened = url.path.withCString { cPath in
            Darwin.open(cPath, O_RDWR | O_CREAT | O_TRUNC, mode_t(S_IRUSR | S_IWUSR))
        }
        guard opened >= 0 else {
            throw FileError.ioError(errno)
        }
        do {
            try Self.writeWAVHeader(fd: opened, sampleRate: rateHz, dataBytes: 0, atOffset: nil)
        } catch {
            _ = Darwin.close(opened)
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        self.url = url
        self.sampleRate = sampleRate
        self.rateHz = rateHz
        self.fd = opened
        self.scratch = [Int16](repeating: 0, count: Self.scratchSamples)
    }

    /// Opens a recording written earlier, such as one kept to be transcribed later, for reading
    /// only. Its length is what reached the disk, whether or not its header was finished.
    public convenience init(reading url: URL) throws {
        try self.init(existing: url, continuing: false)
    }

    /// Only the keyboard holding the recording's exclusive lock may continue it.
    convenience init(continuing url: URL) throws {
        try self.init(existing: url, continuing: true)
    }

    private init(existing url: URL, continuing: Bool) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attributes[.size] as? NSNumber)?.int64Value,
              size >= Int64(Self.wavHeaderBytes) else { throw FileError.invalidRange }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: Self.wavHeaderBytes) ?? Data()
        guard header.count == Self.wavHeaderBytes else { throw FileError.invalidRange }
        let stored = header.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        let rate = (8_000...192_000).contains(Int(stored)) ? stored : UInt32(Self.defaultSampleRate)
        self.url = url
        self.sampleRate = Int(rate)
        self.rateHz = rate
        self.fd = -1
        self.scratch = []
        self.writtenSamples = Int((size - Int64(Self.wavHeaderBytes)) / 2)
        guard continuing else { return }
        // A dismissal during startup can leave just the header. Require our PCM format,
        // but use the actual length since the previous process may never have finalized it.
        guard stored == Self.defaultSampleRate, header.starts(with: "RIFF".utf8),
              header[8..<16].elementsEqual("WAVEfmt ".utf8), header[20..<24].elementsEqual([1, 0, 1, 0]),
              header[32..<36].elementsEqual([2, 0, 16, 0]), header[36..<40].elementsEqual("data".utf8)
        else { throw FileError.invalidRange }
        fd = Darwin.open(url.path, O_RDWR)
        guard fd >= 0 else { throw FileError.ioError(errno) }
        guard Darwin.lseek(fd, 0, SEEK_END) == Self.wavHeaderBytes + writtenSamples * 2 else {
            throw FileError.invalidRange
        }
        scratch = [Int16](repeating: 0, count: Self.scratchSamples)
    }

    public static var recordingsDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("talkmate-dictation-audio", isDirectory: true)
    }

    /// Removes abandoned temporary WAV files left behind by an earlier memory kill.
    public static func purgeAbandonedFiles(in directory: URL = recordingsDirectory) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.pathExtension.lowercased() == "wav" {
            try? fm.removeItem(at: entry)
        }
    }

    public convenience init(sampleRate: Int = KeyboardPCMFile.defaultSampleRate) throws {
        let directory = Self.recordingsDirectory
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        #endif
        let url = directory.appendingPathComponent("talkmate-pcm-\(UUID().uuidString).wav")
        try self.init(url: url, sampleRate: sampleRate)
        #if os(iOS)
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }

    deinit {
        if fd >= 0 {
            _ = Darwin.close(fd)
            fd = -1
        }
    }

    /// Quantizes `samples` (normalized to `[-1, 1]`) to little-endian Int16 PCM and appends them
    /// to the WAV file on disk.
    public func append(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        try lock.withLock {
            guard fd >= 0 else { throw FileError.alreadyFinalized }
            let writtenBytes = Int64(writtenSamples) * 2
            let remainingSamples = (Self.maxDataBytes - writtenBytes) / 2
            guard Int64(samples.count) <= remainingSamples else {
                throw FileError.wavSizeOverflow
            }
            var offset = 0
            while offset < samples.count {
                let batch = min(Self.scratchSamples, samples.count - offset)
                for index in 0..<batch {
                    let clamped = max(-1.0 as Float, min(1.0 as Float, samples[offset + index]))
                    let scaled = (clamped * 32_768.0).rounded()
                    let quantized = Int16(clamping: Int(scaled))
                    scratch[index] = quantized.littleEndian
                }
                let byteCount = batch * MemoryLayout<Int16>.size
                try scratch.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    try Self.writeBytes(fd: fd, base: base, count: byteCount)
                }
                writtenSamples += batch
                offset += batch
            }
        }
    }

    /// Patches the 44-byte RIFF/WAVE header with the exact byte length and closes the write
    /// descriptor. Idempotent across repeated calls.
    public func finalize() throws {
        try lock.withLock {
            guard fd >= 0 else { return }
            let descriptor = fd
            fd = -1
            let dataBytes = UInt32(Int64(writtenSamples) * 2)
            do {
                try Self.writeWAVHeader(fd: descriptor, sampleRate: rateHz, dataBytes: dataBytes, atOffset: 0)
            } catch {
                _ = Darwin.close(descriptor)
                throw error
            }
            guard Darwin.close(descriptor) == 0 else { throw FileError.ioError(errno) }
        }
    }

    /// Reads up to `count` Float32 samples starting at `startSample` directly from the backing WAV
    /// file. Works both while still recording and after `finalize()`.
    public func readSamples(from startSample: Int, count: Int) throws -> [Float] {
        guard startSample >= 0, count >= 0 else { throw FileError.invalidRange }
        guard count > 0 else { return [] }
        return try lock.withLock {
            guard startSample <= writtenSamples else { throw FileError.invalidRange }
            let available = min(count, writtenSamples - startSample)
            guard available > 0 else { return [] }

            let readFd: Int32
            let shouldClose: Bool
            if fd >= 0 {
                readFd = fd
                shouldClose = false
            } else {
                let opened = url.path.withCString { Darwin.open($0, O_RDONLY) }
                guard opened >= 0 else { throw FileError.ioError(errno) }
                readFd = opened
                shouldClose = true
            }
            defer { if shouldClose { _ = Darwin.close(readFd) } }

            var rawSamples = [Int16](repeating: 0, count: available)
            let byteCount = available * MemoryLayout<Int16>.size
            let fileOffset = off_t(Self.wavHeaderBytes) + off_t(startSample * MemoryLayout<Int16>.size)
            try rawSamples.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                try Self.readBytes(fd: readFd, base: base, count: byteCount, atOffset: fileOffset)
            }
            var output = [Float]()
            output.reserveCapacity(available)
            for sample in rawSamples {
                output.append(Float(Int16(littleEndian: sample)) / 32_768.0)
            }
            return output
        }
    }

    /// Reads every written sample from the backing WAV file as Float32.
    public func readAllSamples() throws -> [Float] {
        try readSamples(from: 0, count: sampleCount)
    }

    /// Closes any open descriptor and deletes the temporary WAV file from disk. Idempotent.
    public func remove() {
        lock.withLock {
            if fd >= 0 {
                _ = Darwin.close(fd)
                fd = -1
            }
        }
        try? FileManager.default.removeItem(at: url)
    }

    private static func writeWAVHeader(
        fd: Int32,
        sampleRate: UInt32,
        dataBytes: UInt32,
        atOffset: off_t?
    ) throws {
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: wavHeaderBytes) { buf in
            let p = UnsafeMutableRawPointer(buf.baseAddress!)
            p.storeBytes(of: UInt32(0x4646_4952).littleEndian, toByteOffset: 0, as: UInt32.self)  // "RIFF"
            p.storeBytes(of: (UInt32(36) &+ dataBytes).littleEndian, toByteOffset: 4, as: UInt32.self)
            p.storeBytes(of: UInt32(0x4556_4157).littleEndian, toByteOffset: 8, as: UInt32.self)  // "WAVE"
            p.storeBytes(of: UInt32(0x2074_6D66).littleEndian, toByteOffset: 12, as: UInt32.self) // "fmt "
            p.storeBytes(of: UInt32(16).littleEndian, toByteOffset: 16, as: UInt32.self)
            p.storeBytes(of: UInt16(1).littleEndian, toByteOffset: 20, as: UInt16.self)           // PCM
            p.storeBytes(of: UInt16(1).littleEndian, toByteOffset: 22, as: UInt16.self)           // mono
            p.storeBytes(of: sampleRate.littleEndian, toByteOffset: 24, as: UInt32.self)
            p.storeBytes(of: (sampleRate &* 2).littleEndian, toByteOffset: 28, as: UInt32.self)   // byteRate
            p.storeBytes(of: UInt16(2).littleEndian, toByteOffset: 32, as: UInt16.self)           // blockAlign
            p.storeBytes(of: UInt16(16).littleEndian, toByteOffset: 34, as: UInt16.self)          // bitsPerSample
            p.storeBytes(of: UInt32(0x6174_6164).littleEndian, toByteOffset: 36, as: UInt32.self) // "data"
            p.storeBytes(of: dataBytes.littleEndian, toByteOffset: 40, as: UInt32.self)
            try writeBytes(fd: fd, base: UnsafeRawPointer(p), count: wavHeaderBytes, atOffset: atOffset)
        }
    }

    private static func writeBytes(
        fd: Int32,
        base: UnsafeRawPointer,
        count: Int,
        atOffset: off_t? = nil
    ) throws {
        var done = 0
        while done < count {
            let n = if let atOffset {
                Darwin.pwrite(fd, base.advanced(by: done), count - done, atOffset + off_t(done))
            } else {
                Darwin.write(fd, base.advanced(by: done), count - done)
            }
            if n > 0 {
                done += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                throw FileError.ioError(n < 0 ? errno : EIO)
            }
        }
    }

    private static func readBytes(
        fd: Int32,
        base: UnsafeMutableRawPointer,
        count: Int,
        atOffset: off_t
    ) throws {
        var done = 0
        while done < count {
            let n = Darwin.pread(fd, base.advanced(by: done), count - done, atOffset + off_t(done))
            if n > 0 {
                done += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                throw FileError.ioError(n < 0 ? errno : EIO)
            }
        }
    }
}

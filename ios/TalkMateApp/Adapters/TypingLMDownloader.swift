// Host-app downloader, verifier, safe zip unpacker, and compiler for the whole-line typing model,
// adapted from Hex (github.com/anomalyco/hex, ios/HEXMobile/TypingLMDownload.swift and
// ios/HEXMobile/CleanupV3/CleanupV3Archive.swift), MIT License, Copyright (c) 2026 Christopher Langton.
import CoreML
import CryptoKit
import Foundation
import Observation
import TalkMateCore
import zlib

/// Safe pure-Foundation + zlib zip unpacker.
/// Rejects path traversal, entries outside `roots`, symlinks, encrypted entries, multi-disk/zip64
/// archives, declared-size mismatches, entry/byte bombs, overwrites, and CRC-32 errors.
enum TypingLMArchive {
    private static let localHeader: UInt32 = 0x0403_4b50
    private static let centralHeader: UInt32 = 0x0201_4b50
    private static let endOfCentral: UInt32 = 0x0605_4b50
    private static let localLength = 30
    private static let centralLength = 46
    private static let endLength = 22
    private static let longestComment = Int(UInt16.max)
    private static let stored: UInt16 = 0
    private static let deflated: UInt16 = 8
    private static let encryptedFlag: UInt16 = 1
    private static let unixCreator: UInt16 = 3
    private static let fileTypeMask: UInt32 = 0o170_000
    private static let regularFileMode: UInt32 = 0o100_000
    private static let directoryMode: UInt32 = 0o040_000

    struct Limits: Equatable, Sendable {
        let entries: Int
        let bytes: UInt64
    }

    enum ArchiveError: Error, Equatable, LocalizedError {
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let reason): reason
            }
        }
    }

    private struct Entry {
        let relativePath: String
        let isDirectory: Bool
        let method: UInt16
        let crc: UInt32
        let compressed: UInt64
        let size: UInt64
        let localHeaderOffset: UInt64
        let rawName: Data
    }

    static func unpack(archive: URL, destination: URL, roots: [String], limits: Limits) throws {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }

        let parsedEntries = try readEntries(from: handle, roots: roots, limits: limits)
        let fm = FileManager.default
        for entry in parsedEntries {
            let target = destination.appendingPathComponent(entry.relativePath, isDirectory: entry.isDirectory)
            if entry.isDirectory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeEntry(from: handle, entry: entry, to: target)
        }
    }

    private static func pathUnder(_ name: String, root: String) -> String? {
        if name.hasPrefix("/") || name.contains("\\") || name.contains("\0") || name.contains(":") {
            return nil
        }
        let stripped = name.hasSuffix("/") ? String(name.dropLast()) : name
        let parts = stripped.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let first = parts.first, first == root else { return nil }
        var clean = [root]
        for part in parts.dropFirst() {
            if part.isEmpty || part == "." || part == ".." { return nil }
            clean.append(part)
        }
        return clean.joined(separator: "/")
    }

    private static func readEntries(from handle: FileHandle, roots: [String], limits: Limits) throws -> [Entry] {
        let length = try handle.seekToEnd()
        let tailLength = min(length, UInt64(endLength + longestComment))
        try handle.seek(toOffset: length - tailLength)
        let tail = try readExact(from: handle, count: Int(tailLength))

        guard tail.count >= endLength else { throw ArchiveError.invalid("The archive has no directory.") }
        var eocdOffset: Int?
        for at in stride(from: tail.count - endLength, through: 0, by: -1) {
            if u32(tail, at) == endOfCentral { eocdOffset = at; break }
        }
        guard let endAt = eocdOffset else { throw ArchiveError.invalid("The archive has no directory.") }

        let diskNumber = u16(tail, endAt + 4)
        let cdDisk = u16(tail, endAt + 6)
        let diskEntries = u16(tail, endAt + 8)
        let totalEntries = u16(tail, endAt + 10)
        let directoryLength = u32(tail, endAt + 12)
        let directoryStart = u32(tail, endAt + 16)

        guard diskNumber == 0, cdDisk == 0, diskEntries == totalEntries else {
            throw ArchiveError.invalid("The archive spans several disks.")
        }
        guard totalEntries != UInt16.max, directoryLength != UInt32.max, directoryStart != UInt32.max else {
            throw ArchiveError.invalid("The archive is too large.")
        }
        let count = Int(totalEntries)
        guard count <= limits.entries else {
            throw ArchiveError.invalid("The archive holds too many entries.")
        }
        guard UInt64(directoryStart) + UInt64(directoryLength) <= length else {
            throw ArchiveError.invalid("The archive directory is truncated.")
        }

        try handle.seek(toOffset: UInt64(directoryStart))
        let directory = try readExact(from: handle, count: Int(directoryLength))

        var entries: [Entry] = []
        entries.reserveCapacity(count)
        var at = 0
        var totalBytes: UInt64 = 0

        for _ in 0..<count {
            guard at + centralLength <= directory.count, u32(directory, at) == centralHeader else {
                throw ArchiveError.invalid("The archive directory is damaged.")
            }
            let nameLength = Int(u16(directory, at + 28))
            let extraLength = Int(u16(directory, at + 30))
            let commentLength = Int(u16(directory, at + 32))
            let afterName = at + centralLength + nameLength
            let next = afterName + extraLength + commentLength
            guard next <= directory.count else { throw ArchiveError.invalid("The archive directory is damaged.") }

            let rawName = directory.subdata(in: (at + centralLength)..<afterName)
            guard let text = String(data: rawName, encoding: .utf8) else {
                throw ArchiveError.invalid("The archive contains a non-UTF-8 path.")
            }
            guard let relativePath = roots.lazy.compactMap({ pathUnder(text, root: $0) }).first else {
                throw ArchiveError.invalid("The archive contains an unexpected entry.")
            }

            let isDir = text.hasSuffix("/")
            let madeBy = u16(directory, at + 4)
            let flags = u16(directory, at + 8)
            let method = u16(directory, at + 10)
            let crc = u32(directory, at + 16)
            let compressed = UInt64(u32(directory, at + 20))
            let size = UInt64(u32(directory, at + 24))
            let mode = u32(directory, at + 38) >> 16
            let kind = mode & fileTypeMask
            let plain = (madeBy >> 8) != unixCreator || kind == 0 || kind == (isDir ? directoryMode : regularFileMode)
            guard plain else { throw ArchiveError.invalid("The archive contains unsupported file types.") }
            guard (flags & encryptedFlag) == 0 else { throw ArchiveError.invalid("The archive is encrypted.") }
            guard method == stored || method == deflated else { throw ArchiveError.invalid("Unsupported compression method.") }
            guard !isDir || size == 0 else { throw ArchiveError.invalid("The archive directory is damaged.") }

            let (nextTotal, overflow) = totalBytes.addingReportingOverflow(size)
            guard !overflow, nextTotal <= limits.bytes else {
                throw ArchiveError.invalid("The archive exceeds its size limit.")
            }
            totalBytes = nextTotal

            entries.append(Entry(
                relativePath: relativePath,
                isDirectory: isDir,
                method: method,
                crc: crc,
                compressed: compressed,
                size: size,
                localHeaderOffset: UInt64(u32(directory, at + 42)),
                rawName: rawName
            ))
            at = next
        }
        return entries
    }

    private static func writeEntry(from archive: FileHandle, entry: Entry, to destination: URL) throws {
        try archive.seek(toOffset: entry.localHeaderOffset)
        let header = try readExact(from: archive, count: localLength)
        guard u32(header, 0) == localHeader else { throw ArchiveError.invalid("The archive entry header is damaged.") }
        let localNameLength = Int(u16(header, 26))
        let localExtraLength = UInt64(u16(header, 28))
        let localName = try readExact(from: archive, count: localNameLength)
        guard localName == entry.rawName else { throw ArchiveError.invalid("Archive entry name mismatch.") }
        let dataStart = entry.localHeaderOffset + UInt64(localLength + localNameLength) + localExtraLength
        try archive.seek(toOffset: dataStart)

        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { throw ArchiveError.invalid("Could not create archive output file.") }
        let outHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? outHandle.close() }

        let (written, crc): (UInt64, UInt32)
        if entry.method == stored {
            (written, crc) = try copyStored(from: archive, compressedSize: entry.compressed, expectedSize: entry.size, into: outHandle)
        } else {
            (written, crc) = try inflateRawDeflate(from: archive, compressedSize: entry.compressed, expectedSize: entry.size, into: outHandle)
        }
        guard written == entry.size, crc == entry.crc else {
            throw ArchiveError.invalid("Archive entry checksum or size mismatch.")
        }
        try outHandle.synchronize()
    }

    private static func copyStored(
        from archive: FileHandle, compressedSize: UInt64, expectedSize: UInt64, into outHandle: FileHandle
    ) throws -> (UInt64, UInt32) {
        var remaining = compressedSize
        var written: UInt64 = 0
        var crc = UInt32(zlib.crc32(0, nil, 0))
        let chunkSize = 64 * 1024
        while remaining > 0 {
            let ask = Int(min(UInt64(chunkSize), remaining))
            guard let chunk = try archive.read(upToCount: ask), !chunk.isEmpty else {
                throw ArchiveError.invalid("Unexpected end of archive.")
            }
            remaining -= UInt64(chunk.count)
            written += UInt64(chunk.count)
            if written > expectedSize { throw ArchiveError.invalid("Archive entry exceeds declared size.") }
            crc = updateCRC32(crc, data: chunk)
            try outHandle.write(contentsOf: chunk)
        }
        return (written, crc)
    }

    private static func inflateRawDeflate(
        from archive: FileHandle, compressedSize: UInt64, expectedSize: UInt64, into outHandle: FileHandle
    ) throws -> (UInt64, UInt32) {
        guard compressedSize > 0 else { throw ArchiveError.invalid("Empty compressed stream.") }
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { throw ArchiveError.invalid("Failed to initialize zlib inflate.") }
        defer { inflateEnd(&stream) }

        var remaining = compressedSize
        var written: UInt64 = 0
        var crc = UInt32(zlib.crc32(0, nil, 0))
        let chunkSize = 64 * 1024
        var outBuffer = [UInt8](repeating: 0, count: chunkSize)
        var reachedEnd = false

        while remaining > 0 && !reachedEnd {
            let ask = Int(min(UInt64(chunkSize), remaining))
            guard let inputChunk = try archive.read(upToCount: ask), !inputChunk.isEmpty else {
                throw ArchiveError.invalid("Unexpected end of compressed entry.")
            }
            remaining -= UInt64(inputChunk.count)

            try inputChunk.withUnsafeBytes { rawIn in
                guard let baseIn = rawIn.bindMemory(to: Bytef.self).baseAddress else { return }
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: baseIn)
                stream.avail_in = uInt(rawIn.count)

                while stream.avail_in > 0 && !reachedEnd {
                    var status: Int32 = Z_OK
                    var produced = 0
                    outBuffer.withUnsafeMutableBufferPointer { outPtr in
                        stream.next_out = outPtr.baseAddress
                        stream.avail_out = uInt(chunkSize)
                        status = inflate(&stream, Z_NO_FLUSH)
                        produced = chunkSize - Int(stream.avail_out)
                    }
                    if produced > 0 {
                        written += UInt64(produced)
                        if written > expectedSize { throw ArchiveError.invalid("Archive entry exceeds declared size.") }
                        let data = Data(outBuffer[0..<produced])
                        crc = updateCRC32(crc, data: data)
                        try outHandle.write(contentsOf: data)
                    }
                    if status == Z_STREAM_END { reachedEnd = true; break }
                    if status != Z_OK { throw ArchiveError.invalid("Corrupt deflate stream.") }

                    while produced == chunkSize && !reachedEnd {
                        produced = 0
                        outBuffer.withUnsafeMutableBufferPointer { outPtr in
                            stream.next_out = outPtr.baseAddress
                            stream.avail_out = uInt(chunkSize)
                            status = inflate(&stream, Z_NO_FLUSH)
                            produced = chunkSize - Int(stream.avail_out)
                        }
                        if produced > 0 {
                            written += UInt64(produced)
                            if written > expectedSize { throw ArchiveError.invalid("Archive entry exceeds declared size.") }
                            let data = Data(outBuffer[0..<produced])
                            crc = updateCRC32(crc, data: data)
                            try outHandle.write(contentsOf: data)
                        }
                        if status == Z_STREAM_END { reachedEnd = true; break }
                        if status != Z_OK && status != Z_BUF_ERROR { throw ArchiveError.invalid("Corrupt deflate stream.") }
                    }
                }
            }
        }
        guard reachedEnd else { throw ArchiveError.invalid("Truncated deflate stream.") }
        return (written, crc)
    }

    private static func updateCRC32(_ initial: UInt32, data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress, !raw.isEmpty else { return initial }
            return UInt32(zlib.crc32(uLong(initial), ptr, uInt(raw.count)))
        }
    }

    private static func readExact(from handle: FileHandle, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw ArchiveError.invalid("Unexpected end of archive.")
        }
        return data
    }

    private static func u16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func u32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}

/// Downloads, verifies, unpacks, compiles, and removes the whole-line typing model in the host app.
enum TypingLMInstaller {
    enum InstallError: Error, Equatable, LocalizedError {
        case badStatus(Int)
        case sizeMismatch(got: Int64, expected: Int64)
        case checksumMismatch
        case invalidBundle
        case compileFailed(String)

        var errorDescription: String? {
            switch self {
            case .badStatus(let status): "Typing model download failed with HTTP \(status)."
            case .sizeMismatch(let got, let expected): "Downloaded \(got) bytes, expected \(expected)."
            case .checksumMismatch: "Typing model checksum mismatch."
            case .invalidBundle: "The typing model bundle is invalid."
            case .compileFailed(let message): "Could not compile the typing model: \(message)"
            }
        }
    }

    static let archiveLimits = TypingLMArchive.Limits(entries: 128, bytes: 256 << 20)

    static func partialURL(for release: TypingLMModelStore.Release, in root: URL) -> URL {
        root.appendingPathComponent("\(release.asset).partial", isDirectory: false)
    }

    private static func stagingURL(in root: URL) -> URL {
        root.appendingPathComponent(".\(TypingLMModelStore.folderName).unpacking-\(UUID().uuidString)", isDirectory: true)
    }

    /// Deletes what an install left when iOS ended TalkMate during it. Before an install, one stopped
    /// a moment ago may still be closing, so only folders over an hour old go.
    static func removeAbandonedStaging(in root: URL, olderThan age: TimeInterval = 3600) {
        let fm = FileManager.default
        let prefix = ".\(TypingLMModelStore.folderName).unpacking-"
        for url in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
        where url.lastPathComponent.hasPrefix(prefix) {
            guard let made = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  made.timeIntervalSinceNow <= -age else { continue }
            try? fm.removeItem(at: url)
        }
    }

    @discardableResult
    static func install(
        release: TypingLMModelStore.Release = TypingLMModelStore.release,
        root: URL = SharedModels.typingLMModelsRoot,
        fetch: (URL) async throws -> Void,
        compile: (URL) async throws -> URL = { try await MLModel.compileModel(at: $0) },
        preparing: () -> Void = {}
    ) async throws -> URL {
        let fm = FileManager.default
        try TypingLMModelStore.prepareRoot(root)
        let target = TypingLMModelStore.directory(in: root)
        if TypingLMModelStore.installed(in: target, release: release, requiresMarker: true) != nil { return target }

        let partial = partialURL(for: release, in: root)
        if let size = fileSize(of: partial), size > release.bytes {
            try? fm.removeItem(at: partial)
        }
        try await fetch(partial)
        try Task.checkCancellation()
        do {
            try verify(partial, release: release)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        preparing()

        let staging = stagingURL(in: root)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            try TypingLMArchive.unpack(
                archive: partial,
                destination: staging,
                roots: TypingLMModelStore.archiveEntries,
                limits: archiveLimits
            )
            let package = staging.appendingPathComponent(TypingLMModelStore.packageName, isDirectory: true)
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: package.path, isDirectory: &isFolder), isFolder.boolValue,
                  [TypingLMModelStore.tokenizerName, TypingLMModelStore.metadataName, TypingLMModelStore.licensesName]
                      .allSatisfy({ fm.fileExists(atPath: staging.appendingPathComponent($0).path) }) else {
                throw InstallError.invalidBundle
            }
            let json = try Data(contentsOf: staging.appendingPathComponent(TypingLMModelStore.tokenizerName))
            guard let table = try? TypingLMTokenizer.compile(tokenizerJSON: json), TypingLMTokenizer(table: table) != nil else {
                throw InstallError.invalidBundle
            }
            try table.write(to: staging.appendingPathComponent(TypingLMModelStore.tokenizerTableName), options: .atomic)
            try Task.checkCancellation()

            let compiled: URL
            do {
                compiled = try await compile(package)
            } catch {
                throw InstallError.compileFailed(error.localizedDescription)
            }
            try fm.moveItem(at: compiled, to: staging.appendingPathComponent(release.compiledName, isDirectory: true))
            try fm.removeItem(at: package)
            try Task.checkCancellation()

            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: staging, to: target)
            try Data(release.sha256.utf8).write(
                to: target.appendingPathComponent(TypingLMModelStore.completeMarker), options: .atomic
            )
            try? fm.removeItem(at: partial)
            removeAbandonedStaging(in: root, olderThan: 0)
            return target
        } catch {
            try? fm.removeItem(at: staging)
            if !(error is CancellationError) { try? fm.removeItem(at: partial) }
            throw error
        }
    }

    static func verify(_ archive: URL, release: TypingLMModelStore.Release) throws {
        let got = fileSize(of: archive) ?? 0
        guard got == release.bytes else { throw InstallError.sizeMismatch(got: got, expected: release.bytes) }
        guard try sha256(of: archive) == release.sha256 else { throw InstallError.checksumMismatch }
    }

    @discardableResult
    static func remove(
        release: TypingLMModelStore.Release = TypingLMModelStore.release,
        root: URL = SharedModels.typingLMModelsRoot
    ) -> Int64 {
        let fm = FileManager.default
        let target = TypingLMModelStore.directory(in: root)
        let partial = partialURL(for: release, in: root)
        let staging = stagingURL(in: root)
        let freed = bytesOnDisk(target) + bytesOnDisk(staging) + (fileSize(of: partial) ?? 0)
        try? fm.removeItem(at: target.appendingPathComponent(TypingLMModelStore.completeMarker))
        for url in [target, staging, partial] { try? fm.removeItem(at: url) }
        return freed
    }

    static func openPartial(_ url: URL, at offset: Int64) throws -> FileHandle {
        let file = try FileHandle(forWritingTo: url)
        do {
            guard try file.seekToEnd() >= UInt64(offset) else { throw CocoaError(.fileReadCorruptFile) }
            try file.truncate(atOffset: UInt64(offset))
            try file.seek(toOffset: UInt64(offset))
            return file
        } catch {
            try? file.close()
            throw error
        }
    }

    static func fetchArchive(
        release: TypingLMModelStore.Release = TypingLMModelStore.release,
        to partial: URL,
        session: URLSession = .shared,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        let offset = fileSize(of: partial) ?? 0
        guard offset < release.bytes else { return }
        var request = URLRequest(url: release.downloadURL)
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        let writer = TypingLMArchiveWriter(url: partial, offset: offset, expected: release.bytes, progress: progress)
        try await writer.run(request, session: session)
    }

    /// Asks the file system each time: a URL remembers the size it first read, so a download that
    /// went on from a partial file would be measured by where it began.
    static func fileSize(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    static func bytesOnDisk(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return fileSize(of: url) ?? 0 }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let item as URL in enumerator {
            guard let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }

    static func freeBytes(at root: URL = SharedModels.typingLMModelsRoot) -> Int64? {
        let probe = FileManager.default.fileExists(atPath: root.path) ? root : root.deletingLastPathComponent()
        guard let values = try? probe.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        ) else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage { return important }
        return values.volumeAvailableCapacity.map(Int64.init)
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func wholeMegabytes(_ bytes: Int64) -> String {
        let mb = max(1, Int((Double(bytes) / 1_000_000).rounded()))
        return "\(mb) MB"
    }
}

private final class TypingLMArchiveWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let offset: Int64
    private let expected: Int64
    private let progress: @Sendable (Double) -> Void
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var reported = 0.0
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?

    init(url: URL, offset: Int64, expected: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.url = url
        self.offset = offset
        self.expected = expected
        self.progress = progress
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
    }

    func run(_ request: URLRequest, session: URLSession) async throws {
        let task = session.dataTask(with: request)
        task.delegate = self
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock { self.continuation = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? (response.url?.isFileURL == true ? 200 : 0)
        let opened: Bool = lock.withLock {
            guard status == 200 || status == 206 else {
                failure = TypingLMInstaller.InstallError.badStatus(status)
                return false
            }
            let start = status == 206 ? offset : 0
            do {
                handle = try TypingLMInstaller.openPartial(url, at: start)
                written = start
                return true
            } catch {
                failure = error
                return false
            }
        }
        completionHandler(opened ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let share: Double? = lock.withLock {
            guard let handle, failure == nil else { return nil }
            guard written + Int64(data.count) <= expected else {
                failure = TypingLMInstaller.InstallError.sizeMismatch(got: written + Int64(data.count), expected: expected)
                dataTask.cancel()
                return nil
            }
            do {
                try handle.write(contentsOf: data)
            } catch {
                failure = error
                dataTask.cancel()
                return nil
            }
            written += Int64(data.count)
            let share = expected > 0 ? Double(written) / Double(expected) : 0
            guard share - reported >= 0.01 || written == expected else { return nil }
            reported = share
            return share
        }
        if let share { progress(share) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, result): (CheckedContinuation<Void, Error>?, Error?) = lock.withLock {
            do { try handle?.close() } catch { failure = failure ?? error }
            handle = nil
            let continuation = self.continuation
            self.continuation = nil
            return (continuation, failure ?? error)
        }
        if let result {
            continuation?.resume(throwing: result)
        } else {
            continuation?.resume()
        }
    }
}

/// Observable host-app download controller for Settings › Keyboard › Labs › Smart context autocorrect.
@MainActor
@Observable
final class TypingLMDownloader {
    static let shared = TypingLMDownloader()

    enum State: Equatable {
        case idle
        case downloading(Double)
        case preparing
        case failed(String)
    }

    private(set) var state: State = .idle
    private(set) var revision = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var runGeneration = 0

    var isSupported: Bool { TypingLMHardwareGate.isSupported }

    var isInstalled: Bool {
        _ = revision
        return TypingLMModelStore.installed(in: SharedModels.typingLMDirectory) != nil
    }

    var installedBytes: Int64 {
        _ = revision
        return TypingLMInstaller.bytesOnDisk(SharedModels.typingLMDirectory)
    }

    func switchTurnedOn() {
        KeyboardPreferences.store?.removeObject(forKey: KeyboardPreferences.wholeLineTypingLoadingKey)
        KeyboardPreferences.store?.removeObject(forKey: KeyboardPreferences.wholeLineTypingRemovedKey)
        if case .failed = state { state = .idle }
        if !isInstalled { start() }
    }

    func switchTurnedOff() {
        KeyboardPreferences.store?.removeObject(forKey: KeyboardPreferences.wholeLineTypingLoadingKey)
        stopTask()
        if case .failed = state { state = .idle }
    }

    func start() {
        guard task == nil, !isInstalled, isSupported else { return }
        KeyboardPreferences.store?.removeObject(forKey: KeyboardPreferences.wholeLineTypingLoadingKey)
        KeyboardPreferences.store?.removeObject(forKey: KeyboardPreferences.wholeLineTypingRemovedKey)
        TypingLMInstaller.removeAbandonedStaging(in: SharedModels.typingLMModelsRoot)
        if let free = TypingLMInstaller.freeBytes(), free < TypingLMModelStore.requiredFreeSpace {
            let needed = TypingLMInstaller.wholeMegabytes(TypingLMModelStore.requiredFreeSpace)
            state = .failed("Free up \(needed) to download the typing model.")
            return
        }
        runGeneration += 1
        let generation = runGeneration
        state = .downloading(0)
        let onProgress: @Sendable (Double) -> Void = { [weak self] share in
            Task { @MainActor [weak self] in self?.show(.downloading(share), generation: generation) }
        }
        let onPreparing: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.show(.preparing, generation: generation) }
        }
        let root = SharedModels.typingLMModelsRoot
        task = Task.detached(priority: .utility) { [weak self] in
            do {
                try await TypingLMInstaller.install(
                    root: root,
                    fetch: { partial in
                        try await TypingLMInstaller.fetchArchive(to: partial, progress: onProgress)
                    },
                    preparing: onPreparing
                )
                guard !Task.isCancelled else { return }
                await self?.finish(.idle, generation: generation)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                var isNetwork = error is URLError
                if case TypingLMInstaller.InstallError.badStatus = error { isNetwork = true }
                let message = isNetwork
                    ? "The typing model didn't download. Check your connection and try again."
                    : "The typing model couldn't be prepared. Try again."
                await self?.finish(.failed(message), generation: generation)
            }
        }
    }

    func cancel() {
        stopTask()
    }

    func retry() {
        if case .failed = state { state = .idle }
        start()
    }

    @discardableResult
    func remove() -> Int64 {
        KeyboardPreferences.store?.set(true, forKey: KeyboardPreferences.wholeLineTypingRemovedKey)
        KeyboardPreferences.store?.removeObject(forKey: KeyboardPreferences.wholeLineTypingLoadingKey)
        stopTask()
        let freed = TypingLMInstaller.remove()
        state = .idle
        revision += 1
        return freed
    }

    private func show(_ next: State, generation: Int) {
        guard task != nil, generation == runGeneration else { return }
        switch (state, next) {
        case (.downloading(let shown), .downloading(let share)) where share <= shown: return
        case (.preparing, .downloading): return
        default: state = next
        }
    }

    private func finish(_ next: State, generation: Int) {
        guard generation == runGeneration else { return }
        task = nil
        state = next
        revision += 1
    }

    private func stopTask() {
        runGeneration += 1
        guard let running = task else { return }
        task = nil
        running.cancel()
        state = .idle
    }
}

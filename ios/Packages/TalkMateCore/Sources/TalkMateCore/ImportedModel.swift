import Foundation

/// A private, local receipt. Only the content ID goes into dictation settings.
public struct ImportedModel: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let bytes: Int64
    public let prefix: String?
    public let suffix: String?

    public init(id: String, name: String, bytes: Int64, prefix: String?, suffix: String?) {
        self.id = id
        self.name = name
        self.bytes = bytes
        self.prefix = prefix
        self.suffix = suffix
    }

    static func valid(_ id: String, kind: String) -> Bool {
        let prefix = "custom-\(kind)-"
        return id.hasPrefix(prefix) && id.utf8.count == prefix.utf8.count + 64
            && id.dropFirst(prefix.count).allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    // File size alone misses large architectures compressed to very few bits.
    public static let maximumCleanupBytes: Int64 = 768 * 1_048_576

    public static func fitsCleanupArchitecture(layers: Int32, width: Int32, vocabulary: Int32) -> Bool {
        (1...32).contains(layers) && (1...2048).contains(width) && (1...160_000).contains(vocabulary)
    }

    /// Publish the verified files and receipt together. A previous copy with the
    /// same content ID may have lost files or been damaged since installation.
    public func install(from stage: URL) throws {
        guard model != nil else { throw CocoaError(.fileWriteInvalidFileName) }
        let fm = FileManager.default
        let destination = stage.deletingLastPathComponent().appendingPathComponent(id, isDirectory: true)
        try JSONEncoder().encode(self).write(to: stage.appendingPathComponent("model.json"))
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: stage, options: .usingNewMetadataOnly)
        } else {
            try fm.moveItem(at: stage, to: destination)
        }
    }

    /// Run once before installation starts. Only unfinished import folders use UUIDs.
    public static func discardInterrupted(in folder: URL) {
        let fm = FileManager.default
        let children = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
        for child in children where UUID(uuidString: child.lastPathComponent) != nil {
            guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            try? fm.removeItem(at: child)
        }
    }

    public var model: LocalModel? {
        if let speech = SpeechModel(rawValue: id), speech.isCustom { return .speech(speech) }
        if let cleanup = CleanupModel(rawValue: id), cleanup.isCustom, bytes > 0, bytes <= Self.maximumCleanupBytes, prefix != nil, suffix != nil { return .cleanup(cleanup) }
        return nil
    }

    public static func repository(_ input: String) -> String? {
        var name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = "https://huggingface.co/"
        if name.hasPrefix(host) { name.removeFirst(host.count) }
        if name.hasSuffix("/") { name.removeLast() }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ part in
            !part.isEmpty && !part.hasPrefix(".") && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        }) else { return nil }
        return name
    }
}

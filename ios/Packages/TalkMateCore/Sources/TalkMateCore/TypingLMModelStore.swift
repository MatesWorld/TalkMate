// Pinned asset metadata, 6 GB hardware gate, and ANE memory budget for the whole-line typing model,
// adapted from Hex (github.com/anomalyco/hex, ios/HEXShared/FullKeyboard/TypingLMModelStore.swift),
// MIT License, Copyright (c) 2026 Christopher Langton.
import Foundation

/// Pinned release asset specification and App Group folder layout (`Models/typing-lm-v1/`) for
/// the whole-line typing language model (`HexTypingLM-38M-v1-fp16`).
public enum TypingLMModelStore {
    public struct Release: Equatable, Sendable {
        public let tag: String
        public let asset: String
        public let bytes: Int64
        public let sha256: String

        public init(tag: String, asset: String, bytes: Int64, sha256: String) {
            self.tag = tag
            self.asset = asset
            self.bytes = bytes
            self.sha256 = sha256
        }

        public var downloadURL: URL {
            URL(string: "https://github.com/anomalyco/hex/releases/download/\(tag)/\(asset)")!
        }

        public var compiledName: String { "HexTypingLM.\(sha256.prefix(16)).mlmodelc" }
    }

    public static let release = Release(
        tag: "ios-typing-lm-v1",
        asset: "HexTypingLM-38M-v1-fp16.zip",
        bytes: 69_548_524,
        sha256: "0e305a0231f344c31b68a06c29a582238e9c19a96b97f27f9ed21a2e3d4ba9a6"
    )

    /// Minimum free storage required before downloading, unpacking, and compiling (~221 MB peak + margin).
    public static let requiredFreeSpace: Int64 = 300_000_000

    public static let folderName = "typing-lm-v1"
    public static let packageName = "HexTypingLM.mlpackage"
    public static let tokenizerName = "tokenizer.json"
    public static let tokenizerTableName = "tokenizer.hxtk"
    public static let metadataName = "metadata.json"
    public static let licensesName = "LICENSES.md"
    public static let completeMarker = ".complete"

    public static let archiveEntries = [packageName, tokenizerName, metadataName, licensesName]

    public struct Installed: Equatable, Sendable {
        public let directory: URL
        public let model: URL
        public let tokenizer: URL
        public let quantization: String?

        public init(directory: URL, model: URL, tokenizer: URL, quantization: String?) {
            self.directory = directory
            self.model = model
            self.tokenizer = tokenizer
            self.quantization = quantization
        }
    }

    public static func directory(in modelsRoot: URL) -> URL {
        modelsRoot.appendingPathComponent(folderName, isDirectory: true)
    }

    public static func prepareRoot(_ root: URL) throws {
        var folder = root
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    /// Returns the installed model in `directory` when `.complete` matches `release.sha256`, the
    /// compiled `.mlmodelc` exists, and `tokenizer.hxtk` is present.
    public static func installed(
        in directory: URL,
        release: Release = release,
        requiresMarker: Bool = true
    ) -> Installed? {
        let fm = FileManager.default
        if requiresMarker {
            guard let marker = try? String(contentsOf: directory.appendingPathComponent(completeMarker), encoding: .utf8),
                  marker.trimmingCharacters(in: .whitespacesAndNewlines) == release.sha256 else { return nil }
        }
        let pinned = directory.appendingPathComponent(release.compiledName, isDirectory: true)
        var model: URL? = isDirectory(pinned, fm) ? pinned : nil
        if model == nil, !requiresMarker {
            model = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
                .filter { $0.pathExtension == "mlmodelc" && isDirectory($0, fm) }
                .min { $0.lastPathComponent < $1.lastPathComponent }
        }
        guard let model else { return nil }
        let table = directory.appendingPathComponent(tokenizerTableName)
        let json = directory.appendingPathComponent(tokenizerName)
        let tokenizer: URL
        if fm.fileExists(atPath: table.path) {
            tokenizer = table
        } else if !requiresMarker, fm.fileExists(atPath: json.path) {
            tokenizer = json
        } else {
            return nil
        }
        return Installed(directory: directory, model: model, tokenizer: tokenizer, quantization: quantization(in: directory))
    }

    private static func quantization(in directory: URL) -> String? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(metadataName)),
              data.count <= 65_536,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["quantization"] as? String
    }

    private static func isDirectory(_ url: URL, _ fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}

/// Hardware gate restricting the whole-line typing model to devices with 6 GB of RAM or more
/// (6 GB iPhones report ~5.5 GB physical memory; 4 GB iPhones stay on `.hextm`).
public enum TypingLMHardwareGate {
    public static let minimumPhysicalMemory: UInt64 = 5_000_000_000

    public static var isSupported: Bool {
        isSupported(physicalMemory: ProcessInfo.processInfo.physicalMemory)
    }

    public static func isSupported(physicalMemory: UInt64) -> Bool {
        physicalMemory >= minimumPhysicalMemory
    }
}

/// Memory budget, ANE verification thresholds, cooldown, and crash-lockout policy for running the
/// whole-line typing model inside the keyboard extension.
public enum TypingLMBudget {
    public static let megabyte = 1_048_576
    public static let requiredLimit = 131 * megabyte
    public static let loadHeadroom = 48 * megabyte
    public static let loadedHeadroom = 24 * megabyte
    public static let firstLoadMargin = 8 * megabyte
    public static let yieldsBelowLimit = 160 * megabyte
    public static let reloadAfterWarning: TimeInterval = 300
    public static let interruptedFor: TimeInterval = 7 * 24 * 60 * 60
    public static let neuralEngineEvidence = 8 * megabyte
    public static let neuralEngineShare = 0.10

    public static func firstLoadRise(quantization: String?) -> Int {
        switch quantization {
        case "fp16": 32 * megabyte
        case "int8_pc": 132 * megabyte
        default: 160 * megabyte
        }
    }

    /// Whether a keyboard process with `footprint` and `available` bytes may load the model.
    /// `available == 0` indicates an unlimited environment (Simulator) and is allowed.
    public static func allowsLoad(footprint: Int, available: Int, firstLoad: Bool, quantization: String?) -> Bool {
        guard available > 0 else { return true }
        guard footprint + available >= requiredLimit else { return false }
        let needed = firstLoad ? firstLoadRise(quantization: quantization) + firstLoadMargin : loadHeadroom
        return available >= max(needed, loadHeadroom)
    }

    /// Whether the model may stay loaded given `available` bytes remaining.
    public static func allowsStaying(available: Int) -> Bool {
        available == 0 || available >= loadedHeadroom
    }

    /// Whether the model must unload while dictation runs on memory-constrained (<160 MiB) extensions.
    public static func yieldsForDictation(footprint: Int, available: Int) -> Bool {
        available > 0 && footprint + available < yieldsBelowLimit
    }

    /// Whether the 300-second post-memory-warning cooldown is still active.
    public static func isInCooldown(warnedAt: Date?, now: Date = Date()) -> Bool {
        guard let warnedAt else { return false }
        return now.timeIntervalSince(warnedAt) < reloadAfterWarning
    }

    /// Formats the App Group crash-guard marker written while loading `modelName`.
    public static func makeLoadMarker(modelName: String, at date: Date = Date()) -> String {
        "\(modelName)|\(date.timeIntervalSince1970)"
    }

    /// Whether a leftover crash-guard marker indicates `modelName` died during load within 7 days.
    public static func isLoadInterrupted(marker: String?, modelName: String, now: Date = Date()) -> Bool {
        guard let marker else { return false }
        let parts = marker.split(separator: "|")
        guard parts.count == 2, parts[0] == modelName, let began = Double(parts[1]) else { return false }
        let age = now.timeIntervalSince1970 - began
        return age >= 0 && age < interruptedFor
    }
}

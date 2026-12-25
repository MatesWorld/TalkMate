import Foundation
internal import TalkMateBridge

public enum SyncKind: String, CaseIterable, Codable, Sendable {
    case shortcut, vocabulary, note, dictation, clipboard

    /// Sharing the Clipboard list requires a separate choice.
    public static let defaults: Set<SyncKind> = [.shortcut, .vocabulary, .note, .dictation]

    var bridged: SyncItemKind {
        switch self {
        case .shortcut: .shortcut
        case .vocabulary: .vocabulary
        case .note: .note
        case .dictation: .dictation
        case .clipboard: .clipboard
        }
    }

    init(_ kind: SyncItemKind) {
        switch kind {
        case .shortcut: self = .shortcut
        case .vocabulary: self = .vocabulary
        case .note: self = .note
        case .dictation: self = .dictation
        case .clipboard: self = .clipboard
        }
    }
}

/// A JSON value: an item as a peer sends it.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let fields) = self { fields[key] } else { nil }
    }
    public var string: String? { if case .string(let value) = self { value } else { nil } }

    /// The value as compact JSON with sorted keys, so the same value always gives the same bytes.
    var bytes: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data()
    }

    /// The value as JSON text, for the shared rules.
    var json: String { String(decoding: bytes, as: UTF8.self) }

    /// A value from JSON text the shared rules wrote.
    init(json: String) {
        self = (try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))) ?? .null
    }
}

/// An item's id with its version: a tag that changes whenever the item does. Sync only ever asks
/// whether two versions are equal.
public struct SyncVersion: Equatable, Sendable {
    public let id: String
    public let version: String
    public init(id: String, version: String) {
        self.id = id
        self.version = version
    }
}

/// Sync's decisions that storage and the screens call. Which of two duplicates survives is the
/// desktop's rule: it lives in `core/` (Rust) and only passes through the bridge here. Change it in
/// `core/`. `version` and `applying` are this app's own.
public enum SyncMerge {
    /// The version of an item as it is sent. It is made from the item's content, so every change
    /// gives a new one wherever the change was made.
    public static func version(of payload: JSONValue) -> String {
        // FNV-1a: the same on every launch, unlike Swift's own hashing.
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in payload.bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    /// Takes incoming items into a list where a name (a vocabulary word, a shortcut phrase) can exist
    /// only once. When an incoming item has the name of another item under a different id, the
    /// smaller id survives, so every device picks the same survivor whichever copy it held first.
    /// `keep` are the incoming items to store; `losers` are ids, incoming or local, that must go
    /// from this device and from paired devices.
    public static func deduplicate<T>(incoming: [T], local: [T], id: (T) -> String,
                                      name: (T) -> String) -> (keep: [T], losers: [String]) {
        func named(_ item: T) -> SyncNamed {
            let typedName = (item as? VoiceShortcut).map { syncShortcutName(phrase: $0.typedPhrase) }
            return SyncNamed(id: id(item), name: name(item), typedName: typedName)
        }
        let merged = syncDeduplicate(incoming: incoming.map(named), local: local.map(named))
        return (merged.keep.map { incoming[Int($0)] }, merged.losers)
    }

    /// The user's edit of a saved list, applied to the list as it is saved now. The screens edit a
    /// copy that sync may have changed underneath, so only the items the edit removed, changed or
    /// added are written, and what sync stored meanwhile stays.
    public static func applying<T: Equatable>(from old: [T], to new: [T], on saved: [T], id: (T) -> String) -> [T] {
        let before = Dictionary(old.map { (id($0), $0) }, uniquingKeysWith: { first, _ in first })
        let after = Set(new.map(id))
        var result = saved.filter { before[id($0)] == nil || after.contains(id($0)) }
        for item in new where before[id(item)] != item {
            if let index = result.firstIndex(where: { id($0) == id(item) }) { result[index] = item } else { result.append(item) }
        }
        return result
    }
}

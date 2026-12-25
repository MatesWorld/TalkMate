import Foundation
internal import TalkMateBridge

/// Ids and times as the desktop writes them, so an item made on either reads the same on both.
public enum SyncStamp {
    /// A new item's id: a lowercase UUID.
    public static func newID() -> String { UUID().uuidString.lowercased() }

    /// Now as ISO-8601 UTC at millisecond width, so sorting the text sorts by time.
    public static func now() -> String {
        Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}

/// A Shortcut or Vocabulary entry: a named item that syncs in the desktop's format.
/// The format lives in `core/` (Rust); the payloads here only pass through the bridge.
public protocol SyncedEntry: Equatable, Sendable {
    var id: String { get }
    var createdAt: String { get }
    /// What can exist only once in the list, compared across devices.
    var syncName: String { get }
    /// The entry as the desktop stores it.
    var syncPayload: JSONValue { get }
    /// The entry the peer filed under `id`, or nil when this version cannot read it.
    init?(syncID: String, payload: JSONValue)
}

extension VoiceShortcut: SyncedEntry {
    public var syncName: String { syncShortcutName(phrase: phrase) }

    var bridgeShortcut: SyncedShortcut {
        SyncedShortcut(id: id, typedVersion: typedVersion, abbreviation: phrase, replacement: replacement, aliases: aliases,
                       createdAt: createdAt, updatedAt: updatedAt)
    }

    public var syncPayload: JSONValue {
        JSONValue(json: syncShortcutPayload(item: bridgeShortcut))
    }

    public init?(syncID: String, payload: JSONValue) {
        guard let item = syncReadShortcut(id: syncID, payload: payload.json) else { return nil }
        self.init(phrase: item.abbreviation, replacement: item.replacement, aliases: item.aliases, typedVersion: item.typedVersion, id: item.id,
                  createdAt: item.createdAt, updatedAt: item.updatedAt)
    }
}

extension VocabularyTerm: SyncedEntry {
    public var syncName: String { syncVocabularyName(term: term) }

    public var syncPayload: JSONValue {
        JSONValue(json: syncWordPayload(item: SyncedWord(id: id, term: term, aliases: aliases, addedFromSuggestion: addedFromSuggestion,
                                                         createdAt: createdAt, updatedAt: updatedAt)))
    }

    public init?(syncID: String, payload: JSONValue) {
        guard let item = syncReadWord(id: syncID, payload: payload.json) else { return nil }
        self.init(item.term, aliases: item.aliases, addedFromSuggestion: item.addedFromSuggestion, id: item.id,
                  createdAt: item.createdAt, updatedAt: item.updatedAt)
    }
}

extension HistoryEntry {
    /// The dictation's id on other devices: its own id in lowercase, as the desktop writes UUIDs.
    public var syncID: String { id.uuidString.lowercased() }

    /// The dictation as the desktop stores it: the text heard, the cleaned text when it differs, and
    /// whether cleanup was asked for. Text only.
    public var syncPayload: JSONValue {
        JSONValue(json: syncDictationPayload(item: SyncedDictation(
            id: syncID, timestamp: Int64(createdAt.timeIntervalSince1970.rounded(.down)), text: rawText,
            cleanedText: finalText == rawText ? nil : finalText, cleanupRequested: outcome != .raw)))
    }

    /// The dictation the peer filed under `syncID`, or nil when this version cannot read it or the
    /// id is not one this device could send back unchanged. A dictation already here keeps its own
    /// time and takes the new text.
    public init?(syncID: String, payload: JSONValue, replacing existing: HistoryEntry?) {
        guard let id = UUID(uuidString: syncID), id.uuidString.lowercased() == syncID,
              let item = syncReadDictation(id: syncID, payload: payload.json) else { return nil }
        let outcome: CleanupOutcome = item.cleanedText != nil ? .cleaned : (item.cleanupRequested ? .failed : .raw)
        self.init(id: id, createdAt: existing?.createdAt ?? Date(timeIntervalSince1970: TimeInterval(item.timestamp)),
                  rawText: item.text, finalText: item.cleanedText ?? item.text, outcome: outcome)
    }
}

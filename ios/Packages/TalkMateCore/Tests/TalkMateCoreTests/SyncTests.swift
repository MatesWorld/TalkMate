import Foundation
import Testing
@testable import TalkMateCore

// MARK: Decisions

// The rules are tested where they live, in `core/`. This only proves each call reaches them.
@Test func mergeRulesReachTheSharedCore() {
    // One device holds "a", the other holds "b"; each receives the other's.
    let first = SyncMerge.deduplicate(incoming: [VocabularyTerm("Kubernetes", id: "b")], local: [VocabularyTerm("kubernetes", id: "a")],
                                      id: \.id, name: \.syncName)
    #expect(first.keep.isEmpty && first.losers == ["b"])
    let second = SyncMerge.deduplicate(incoming: [VocabularyTerm("kubernetes", id: "a")], local: [VocabularyTerm("Kubernetes", id: "b")],
                                       id: \.id, name: \.syncName)
    #expect(second.keep.map(\.id) == ["a"] && second.losers == ["b"])
    #expect(VocabularyTerm(" Talk  Mate ").syncName == "talk mate")
    #expect(VoiceShortcut(phrase: " My Email ", replacement: "").syncName == "my email")
}

private struct Word: Equatable {
    let id: String
    let term: String
    init(_ id: String, _ term: String) {
        self.id = id
        self.term = term
    }
}

@Test func anEditOfAStaleListKeepsWhatSyncStoredMeanwhile() {
    let old = [Word("a", "one"), Word("b", "two"), Word("c", "three")]
    // The user renames "a", deletes "b" and adds "e", while sync added "d" and changed "c".
    let new = [Word("a", "ONE"), Word("c", "three"), Word("e", "five")]
    let saved = [Word("a", "one"), Word("b", "two"), Word("c", "3"), Word("d", "four")]
    #expect(SyncMerge.applying(from: old, to: new, on: saved, id: \.id)
        == [Word("a", "ONE"), Word("c", "3"), Word("d", "four"), Word("e", "five")])
}

// MARK: Items in the desktop's format

@Test func itemsReadAndWriteTheDesktopsFormat() throws {
    let shortcut = try #require(VoiceShortcut(syncID: "s1", payload: .object([
        "id": .string("ignored"), "abbreviation": .string("my email"), "replacement": .string("a@b.c"),
        "aliases": .array([.string("my e-mail")]), "createdAt": .string("2026-11-01T00:00:00.000Z"), "updatedAt": .string("2026-11-02T00:00:00.000Z")])))
    #expect(shortcut.id == "s1" && shortcut.phrase == "my email" && shortcut.aliases == ["my e-mail"])
    #expect(VoiceShortcut(syncID: "s1", payload: shortcut.syncPayload) == shortcut)

    // A learned word keeps its mark through an edit here.
    let learned = try #require(VocabularyTerm(syncID: "v1", payload: .object([
        "id": .string("v1"), "term": .string("TalkMate"), "addedFromSuggestion": .bool(true),
        "createdAt": .string("2026-11-01T00:00:00.000Z"), "updatedAt": .string("2026-11-01T00:00:00.000Z")])))
    let edited = learned.edited(term: "TalkMate", aliases: ["talk mate"])
    #expect(edited.id == "v1" && edited.createdAt == learned.createdAt && edited.syncPayload["addedFromSuggestion"] == .bool(true))
    #expect(SyncMerge.version(of: edited.syncPayload) != SyncMerge.version(of: learned.syncPayload))

    // The desktop reads a dictation's time as a whole number of seconds.
    let entry = HistoryEntry(id: UUID(), createdAt: Date(timeIntervalSince1970: 1_731_500_000.75), rawText: "um hello", finalText: "Hello", outcome: .cleaned)
    let json = String(decoding: entry.syncPayload.bytes, as: UTF8.self)
    #expect(json.contains("\"timestamp\":1731500000}"))
    #expect(entry.syncPayload["cleanedText"] == .string("Hello") && entry.syncPayload["cleanupRequested"] == .bool(true))
    // An edit from the desktop changes the text and keeps this device's time.
    let changed = try #require(HistoryEntry(syncID: entry.syncID, payload: .object([
        "id": .string(entry.syncID), "timestamp": .number(5), "text": .string("um hello"), "cleanupRequested": .bool(false)]), replacing: entry))
    #expect(changed.id == entry.id && changed.createdAt == entry.createdAt && changed.finalText == "um hello" && changed.outcome == .raw)
    // As on the desktop, an item with a field missing is not taken.
    #expect(HistoryEntry(syncID: entry.syncID, payload: .object(["timestamp": .number(5), "text": .string("um hello")]), replacing: entry) == nil)
    // An id this device could not send back unchanged is not taken.
    #expect(HistoryEntry(syncID: entry.id.uuidString, payload: entry.syncPayload, replacing: nil) == nil)
}

@Test func itemsSavedBeforeSyncLoadWithAnIdThatThenStays() throws {
    let old = Data(#"{"vocabulary":[{"term":"TalkMate","aliases":["talk mate"]}],"shortcuts":[{"phrase":"my email","replacement":"a@b.c"}]}"#.utf8)
    let loaded = try JSONDecoder().decode(DictationSettings.self, from: old)
    #expect(loaded.vocabulary[0].term == "TalkMate" && !loaded.vocabulary[0].id.isEmpty && !loaded.shortcuts[0].id.isEmpty)
    let again = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(loaded))
    #expect(again == loaded)
}

@Test func typedVersionsSyncAndCompeteWithUncustomisedPhrases() throws {
    let original = VoiceShortcut(phrase: "my email", replacement: "sam@example.com", aliases: ["my mail"], id: "a")
    let edited = original.edited(phrase: original.phrase, replacement: original.replacement, aliases: original.aliases,
                                 typedVersion: " mag ")
    #expect(edited.syncPayload["typedVersion"] == .string("mag"))
    #expect(VoiceShortcut(syncID: "a", payload: edited.syncPayload) == edited)
    #expect(try JSONDecoder().decode(VoiceShortcut.self, from: JSONEncoder().encode(edited)) == edited)
    #expect(edited.id == original.id && edited.aliases == original.aliases)
    let other = VoiceShortcut(phrase: "Mag", replacement: "other", id: "b")
    let merged = SyncMerge.deduplicate(incoming: [edited], local: [other], id: \.id, name: \.syncName)
    #expect(merged.keep == [edited] && merged.losers == ["b"])
    let reversed = SyncMerge.deduplicate(incoming: [other], local: [edited], id: \.id, name: \.syncName)
    #expect(reversed.keep.isEmpty && reversed.losers == ["b"])
}

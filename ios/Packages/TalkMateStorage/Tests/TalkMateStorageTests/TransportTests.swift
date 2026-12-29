import Foundation
import Testing
import TalkMateCore
@testable import TalkMateStorage

private extension TransportStore {
    func refuseSettingsWrites() throws {
        try connection.execute("PRAGMA query_only=ON")
    }
}

@MainActor @Test func changesDuringUndoSurviveDelayedDeletion() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("transport.sqlite")
    let app = try TransportStore(url: url), other = try TransportStore(url: url)
    let word = VocabularyTerm("TalkMate")
    let shortcut = VoiceShortcut(phrase: "sign off", replacement: "Thanks")
    try await app.updateSettings { $0.vocabulary = [word]; $0.shortcuts = [shortcut] }
    let deletes = UndoDelete(undoTime: .seconds(3600))
    deletes.delete(.init(.word, word.id), text: "Word") {
        do { try await app.updateSettings { try $0.delete(word) }; return nil }
        catch is StaleEdit { return "Word changed" }
        catch { return "Unexpected error" }
    }
    let learned = word.edited(term: word.term, aliases: ["talk mate"])
    try await other.updateSettings { $0.vocabulary = [learned] }
    await deletes.finish(.word)
    #expect(deletes.failure == "Word changed" && deletes.hidden.isEmpty)
    deletes.delete(.init(.shortcut, shortcut.id), text: "Shortcut") {
        do { try await app.updateSettings { try $0.delete(shortcut) }; return nil }
        catch is StaleEdit { return "Shortcut changed" }
        catch { return "Unexpected error" }
    }
    let synced = shortcut.edited(phrase: shortcut.phrase, replacement: "Regards", aliases: [], typedVersion: nil)
    try await other.updateSettings { $0.shortcuts = [synced] }
    await deletes.finish(.shortcut)
    #expect(deletes.failure == "Shortcut changed" && deletes.hidden.isEmpty)
    let kept = try #require(try await app.settings(now: Date()))
    #expect(kept.vocabulary == [learned] && kept.shortcuts == [synced])
    let removed = try await app.updateSettings { try $0.delete(learned); try $0.delete(synced) }
    #expect(removed.vocabulary.isEmpty && removed.shortcuts.isEmpty)
}

@Test func historyAndSettingsAreShared() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("transport.sqlite")
    let app = try TransportStore(url: url), keyboard = try TransportStore(url: url)
    let now = Date()
    let old = HistoryEntry(id: UUID(), createdAt: now.addingTimeInterval(-60), rawText: "um hi", finalText: "Hi.", outcome: .cleaned)
    let new = HistoryEntry(id: UUID(), createdAt: now, rawText: "ok", finalText: "OK.", outcome: .cleaned)
    try await app.saveHistory(old)
    try await app.saveHistory(new)
    try await app.saveHistory(HistoryEntry(id: UUID(), createdAt: now, rawText: "", finalText: " ", outcome: .raw))
    #expect(try await keyboard.history(limit: 10, now: now).map(\.id) == [new.id, old.id])
    try await keyboard.deleteHistory(new.id)
    #expect(try await app.history(limit: 10, now: now).map(\.id) == [old.id])
    #expect(try await app.history(limit: 10, now: now.addingTimeInterval(HistoryEntry.retention)).isEmpty)
    // Cleanup's result updates an entry, and never brings back one deleted meanwhile.
    try await keyboard.updateHistory(HistoryEntry(id: old.id, createdAt: old.createdAt, rawText: "um hi", finalText: "Hello.", outcome: .cleaned))
    try await keyboard.updateHistory(new)
    #expect(try await app.history(limit: 10, now: now).map(\.finalText) == ["Hello."])
    // What keeps a dictation's recording: its id while it is in History.
    #expect(try await keyboard.historyIDs() == [old.id])
    #expect(try await keyboard.historyEntry(old.id)?.finalText == "Hello.")
    #expect(try await keyboard.historyEntry(new.id) == nil)
    let shortcuts = [VoiceShortcut(phrase: "sig", replacement: "Thanks")]
    try await app.updateSettings { $0.shortcuts = shortcuts }
    let committed = try await keyboard.updateSettings { $0.style = .semiCasual }
    #expect(committed.shortcuts == shortcuts && committed.style == .semiCasual)
    try await app.refuseSettingsWrites()
    await #expect(throws: StorageError.self) {
        try await app.updateSettings {
            $0.shortcuts = []
            $0.vocabulary = [VocabularyTerm("Failed edit")]
            $0.fullStop = true
        }
    }
    #expect(try await keyboard.settings(now: now) == committed)
    let saved = try #require(try await app.settings(now: now))
    #expect((saved.style, saved.shortcuts, saved.cleanup) == (.semiCasual, shortcuts, true))
}

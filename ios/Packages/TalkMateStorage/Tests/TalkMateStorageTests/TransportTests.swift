import Foundation
import Testing
import TalkMateCore
@testable import TalkMateStorage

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
    try await keyboard.updateSettings { $0.style = .semiCasual }
    let saved = try #require(try await app.settings(now: now))
    #expect((saved.style, saved.shortcuts, saved.cleanup) == (.semiCasual, shortcuts, true))
}

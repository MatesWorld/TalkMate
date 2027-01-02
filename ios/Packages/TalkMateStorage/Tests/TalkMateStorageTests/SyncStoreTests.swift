import Foundation
import Testing
import TalkMateCore
@testable import TalkMateStorage

private func temporaryStore() throws -> TransportStore {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return try TransportStore(url: directory.appendingPathComponent("transport.sqlite"))
}

@Test func clipboardMigratesOnceAndMergesDesktopCopies() async throws {
    let store = try temporaryStore()
    let old = try JSONDecoder().decode([ClipboardEntry].self, from: Data("""
    [{"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","text":"newer"},{"id":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","text":"older"}]
    """.utf8))
    let desktop = ClipboardEntry(text: "computer", copiedAt: 1_700_000_000_123)
    let copy = SyncIncoming(id: desktop.syncID, payload: desktop.syncPayload)
    let applied = try await store.apply(.clipboard, incoming: [copy], removed: [])
    #expect(applied.stored == (try await store.versions(.clipboard)))
    try await store.migrateClipboard(old)
    try await store.migrateClipboard(old)
    #expect(try await store.clipboard().map(\.text) == ["newer", "older", "computer"])
    let payloads = try await store.payloads(.clipboard, ids: [desktop.syncID])
    #expect(payloads.first?.payload == desktop.syncPayload)
    try await store.editClipboard { ClipboardHistory.adding("older", to: $0) }
    #expect(try await store.clipboard().first?.id == old.last?.id)
    _ = try await store.apply(.clipboard, incoming: [], removed: [desktop.syncID])
    #expect(try await store.clipboard().map(\.text) == ["older", "newer"])
}

@Test func clipboardRejectsInvalidTextAndDropsOldestAcrossDevices() async throws {
    let store = try temporaryStore()
    let entries = (1...ClipboardHistory.limit).map { ClipboardEntry(text: "copy \($0)", copiedAt: Int64($0)) }
    try await store.editClipboard { _ in entries }
    let newest = ClipboardEntry(text: "newest", copiedAt: 99)
    let incoming = [newest, ClipboardEntry(text: "  ")].map { SyncIncoming(id: $0.syncID, payload: $0.syncPayload) }
    let result = try await store.apply(.clipboard, incoming: incoming, removed: [])
    #expect(result.losers == [entries[0].syncID])
    #expect(result.stored.map(\.id) == [newest.syncID])
    let kept = try await store.clipboard()
    #expect(kept.first == newest)
    #expect(kept.count == ClipboardHistory.limit)
}

@Test func upgradeKeepsLocalItemsAndPeerLedgerWithAnIncompleteCloudSync() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let entry = HistoryEntry.noTranscript(id: UUID(), createdAt: Date())
    let note = Note(html: "<p>Draft</p>", id: "n", createdAt: "2026-11-01T00:00:00.000Z")
    let term = VocabularyTerm("TalkMate", id: "v")
    let shortcut = VoiceShortcut(phrase: "my email", replacement: "me@example.com", id: "s")
    do {
        let store = try TransportStore(url: url)
        try await store.saveHistory(entry)
        try await store.saveNote(note)
        try await store.updateSettings { $0.vocabulary = [term]; $0.shortcuts = [shortcut] }
        try await store.savePeerLedger("paired", forgotten: [])
        let old = try Connection(url: url)
        try old.execute("CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        try old.execute("INSERT INTO sync_meta VALUES ('session', 'previous'), ('since', '2')")
        try old.execute("CREATE TABLE synced (kind TEXT, id TEXT, version TEXT)")
        try old.execute("INSERT INTO synced VALUES ('note', 'n', 'old')")
    }
    let reopened = try TransportStore(url: url)
    #expect(try await reopened.peerLedger() == "paired")
    #expect(try await reopened.notes() == [note])
    #expect(try await reopened.history(limit: 1, now: Date()) == [entry])
    let settings = try #require(try await reopened.settings(now: Date()))
    #expect(settings.vocabulary == [term])
    #expect(settings.shortcuts == [shortcut])
}

@Test func syncedWordsMergeIntoTheSavedVocabulary() async throws {
    let store = try temporaryStore()
    let mine = VocabularyTerm("Kubernetes", id: "b", createdAt: "2026-11-02T00:00:00.000Z")
    let other = VocabularyTerm("TalkMate", id: "c", createdAt: "2026-11-03T00:00:00.000Z")
    try await store.updateSettings { $0.vocabulary = [mine, other]; $0.style = .semiCasual }
    // What is sent matches what is stored, so nothing echoes back.
    let sent = try await store.payloads(.vocabulary, ids: ["b"])
    #expect(sent.map(\.id) == ["b"] && sent[0].payload == mine.syncPayload)

    // Another device's "kubernetes" has the smaller id, so it replaces this one; "c" is deleted there.
    let theirs = VocabularyTerm("kubernetes", aliases: ["cube"], id: "a", createdAt: "2026-11-01T00:00:00.000Z")
    let applied = try await store.apply(.vocabulary, incoming: [SyncIncoming(id: "a", payload: theirs.syncPayload)], removed: ["c"])
    #expect(applied.losers == ["b"])
    #expect(applied.stored == (try await store.versions(.vocabulary)))
    let settings = try #require(try await store.settings(now: Date()))
    #expect(settings.vocabulary == [theirs])
    #expect(settings.style == .semiCasual)
}

@Test func recordingStaysLocalUntilItHasWords() async throws {
    let store = try temporaryStore()
    let now = Date()
    let recording = HistoryEntry.noTranscript(id: UUID(), createdAt: now)
    try await store.saveHistory(recording)
    #expect(try await store.history(limit: 10, now: now) == [recording])
    #expect(try await store.versions(.dictation).isEmpty)
    #expect(try await store.payloads(.dictation, ids: [recording.syncID]).isEmpty)

    let words = HistoryEntry(id: recording.id, createdAt: now, rawText: "hello", finalText: "Hello.", outcome: .cleaned)
    try await store.updateHistory(words)
    try await store.saveHistory(recording)
    try await store.updateHistory(recording)
    #expect(try await store.history(limit: 10, now: now) == [words])
    #expect(try await store.versions(.dictation).map(\.id) == [words.syncID])
    #expect(try await store.payloads(.dictation, ids: [words.syncID]).map(\.payload) == [words.syncPayload])
}

@Test func syncedDictationsJoinHistoryAndExpiryIsNotADelete() async throws {
    let store = try temporaryStore()
    let now = Date()
    let old = HistoryEntry(id: UUID(), createdAt: now.addingTimeInterval(-HistoryEntry.retention - 60), rawText: "old", finalText: "old", outcome: .raw)
    let kept = HistoryEntry(id: UUID(), createdAt: now.addingTimeInterval(-600), rawText: "um hi", finalText: "Hi", outcome: .cleaned)
    let deleted = HistoryEntry(id: UUID(), createdAt: now.addingTimeInterval(-300), rawText: "bye", finalText: "bye", outcome: .raw)
    for entry in [old, kept, deleted] { try await store.saveHistory(entry) }
    // The desktop edits one dictation, sends a new one and one too old for History here.
    let remote = HistoryEntry(id: UUID(), createdAt: Date(timeIntervalSince1970: (now.timeIntervalSince1970 - 100).rounded(.down)), rawText: "from afar", finalText: "From afar", outcome: .cleaned)
    let ancient = HistoryEntry(id: UUID(), createdAt: now.addingTimeInterval(-HistoryEntry.retention * 2), rawText: "ancient", finalText: "ancient", outcome: .raw)
    let applied = try await store.apply(.dictation, incoming: [
        SyncIncoming(id: kept.syncID, payload: .object([
            "id": .string(kept.syncID), "timestamp": .number(1), "text": .string("um hi"), "cleanedText": .string("Hi there"),
            "cleanupRequested": .bool(true)])),
        SyncIncoming(id: remote.syncID, payload: remote.syncPayload),
        SyncIncoming(id: ancient.syncID, payload: ancient.syncPayload),
        SyncIncoming(id: "not-a-uuid", payload: remote.syncPayload)
    ], removed: [])
    #expect(Set(applied.stored.map(\.id)) == [kept.syncID, remote.syncID])
    let history = try await store.history(limit: 10, now: now)
    #expect(history.map(\.finalText) == ["From afar", "bye", "Hi there"])
    #expect(history.first { $0.id == kept.id }?.createdAt == kept.createdAt)
    #expect(history.first { $0.id == remote.id } == remote)

    try await store.savePeerLedger("before", forgotten: [])
    try await store.prune(now: now)
    try await store.deleteHistory(deleted.id)
    // Another device's delete removes the dictation here.
    _ = try await store.apply(.dictation, incoming: [], removed: [remote.syncID])
    #expect(try await store.history(limit: 10, now: now).map(\.id) == [kept.id])
    try await store.prune(now: now.addingTimeInterval(2 * 86_400))
    let expired = try await store.expiredForPeers()
    #expect(expired.contains(old.syncID))
    #expect(!expired.contains(deleted.syncID))
    try await store.savePeerLedger("after", forgotten: expired)
    #expect(try await store.expiredForPeers().isEmpty)
    try await store.forgetPeer("last", last: true)
    #expect(try await store.peerLedger().isEmpty)
}

@Test func notesSyncAsTheyAreStored() async throws {
    let store = try temporaryStore()
    let older = Note(html: "<p>Older</p>", id: "a", createdAt: "2026-11-01T00:00:00.000Z")
    let newer = Note(html: "<p>Newer</p>", id: "b", createdAt: "2026-11-02T00:00:00.000Z")
    try await store.saveNote(older)
    try await store.saveNote(newer)
    #expect(try await store.notes() == [newer, older])
    // What is sent matches what is stored, so nothing echoes back.
    let sent = try await store.payloads(.note, ids: ["a"])
    #expect(sent.map(\.id) == ["a"] && sent[0].payload == older.syncPayload)

    // Another device edited "a" and deleted "b".
    let theirs = Note(html: "<p>Edited</p>", id: "a", createdAt: older.createdAt, updatedAt: "2026-11-03T00:00:00.000Z")
    let applied = try await store.apply(.note, incoming: [SyncIncoming(id: "a", payload: theirs.syncPayload)], removed: ["b"])
    #expect(applied.stored == [SyncVersion(id: "a", version: SyncMerge.version(of: theirs.syncPayload))])
    #expect(try await store.notes() == [theirs])
    #expect(try await store.versions(.note) == applied.stored)
}

/// What sync reads from a store that has read it before, against a store opened just now.
private func expectFreshVersions(_ store: TransportStore, _ url: URL, _ step: Comment) async throws {
    let fresh = try TransportStore(url: url)
    for kind in SyncKind.allCases {
        let versions = try await store.versions(kind)
        #expect(versions == (try await fresh.versions(kind)), step)
        // What is sent carries the version that was listed.
        let sent = try await store.payloads(kind, ids: versions.map(\.id) + ["missing"])
        #expect(Set(sent.map(\.id)) == Set(versions.map(\.id)) && sent.count == versions.count, step)
        for item in sent { #expect(versions.contains(SyncVersion(id: item.id, version: item.version)), step) }
    }
}

@Test func versionsFollowEveryChangeWhoeverMadeIt() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let app = try TransportStore(url: url), keyboard = try TransportStore(url: url)
    let now = Date()
    func dictation(_ text: String, _ age: TimeInterval, id: UUID = UUID(), outcome: CleanupOutcome = .raw) -> HistoryEntry {
        HistoryEntry(id: id, createdAt: now.addingTimeInterval(-age), rawText: text, finalText: text, outcome: outcome)
    }
    let note = Note(html: "<p>One</p>", id: "a", createdAt: "2026-11-01T00:00:00.000Z")
    let words = dictation("hello", 60), old = dictation("old", HistoryEntry.retention - 60)
    let recording = HistoryEntry.noTranscript(id: UUID(), createdAt: now)
    try await app.saveNote(note)
    try await app.saveNote(Note(html: "<p>Two</p>", id: "b", createdAt: note.createdAt))
    for entry in [words, old, recording] { try await app.saveHistory(entry) }
    try await app.updateSettings { $0.vocabulary = [VocabularyTerm("TalkMate")]; $0.shortcuts = [VoiceShortcut(phrase: "sig", replacement: "Thanks")] }
    try await expectFreshVersions(app, url, "first read")
    try await expectFreshVersions(app, url, "nothing changed")

    // The same length and date, so only the bytes tell.
    let before = try await app.versions(.note)
    try await keyboard.saveNote(Note(html: "<p>Uno</p>", id: "a", createdAt: note.createdAt))
    #expect(try await app.versions(.note) != before)
    try await expectFreshVersions(app, url, "note edited")
    try await app.saveNote(note)
    #expect(Set(try await app.versions(.note).map(\.version)) == Set(before.map(\.version)))
    try await expectFreshVersions(app, url, "note put back")

    try await keyboard.updateHistory(dictation("hallo", 60, id: words.id))
    try await expectFreshVersions(app, url, "dictation edited in the keyboard")
    try await keyboard.updateHistory(dictation("hallo", 60, id: words.id, outcome: .failed))
    try await expectFreshVersions(app, url, "only the outcome changed")
    try await keyboard.saveHistory(dictation("at last", 0, id: recording.id))
    #expect(try await app.versions(.dictation).count == 3)
    try await expectFreshVersions(app, url, "recording has words")

    try await keyboard.deleteNote("b")
    try await app.deleteHistory(words.id)
    try await expectFreshVersions(app, url, "deleted")
    #expect(try await app.readVersions[.note]?.keys.sorted() == ["a"])
    try await app.prune(now: now.addingTimeInterval(120))
    #expect(try await app.versions(.dictation).map(\.id) == [recording.id.uuidString.lowercased()])
    try await expectFreshVersions(app, url, "expired")

    // A change that was rolled back is not one.
    await #expect(throws: CancellationError.self) { try await app.failingWrite(Note(html: "<p>Lost</p>", id: "a", createdAt: note.createdAt)) }
    try await expectFreshVersions(app, url, "rolled back")
    try await app.forgetPeer("last", last: true)
    #expect(await app.readVersions.isEmpty)
}

/// The same numbers for the same seed, so a failure can be run again.
private struct SeededNumbers: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

@Test(arguments: [1, 2, 3] as [UInt64])
func versionsMatchAFullReadAfterAnyMixOfChanges(seed: UInt64) async throws {
    var random = SeededNumbers(state: seed)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let app = try TransportStore(url: url), keyboard = try TransportStore(url: url), full = try TransportStore(url: url)
    let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    let noteIDs = (0..<12).map { "note-\($0)" }, dictationIDs = (0..<12).map { _ in UUID() }
    // All one length, so an edit often changes neither the size nor the date.
    let texts = ["alpha", "bravo", "delta", "Élan!", "“ok”.", "hello"]
    var steps: [String: Int] = [:]
    func stamp(_ second: Int) -> String { "2026-11-01T00:00:0\(second).000Z" }

    for step in 0..<700 {
        let store = Bool.random(using: &random) ? app : keyboard
        let text = texts.randomElement(using: &random)!, other = texts.randomElement(using: &random)!
        let id = noteIDs.randomElement(using: &random)!
        let note = Note(html: "<p>\(text)</p>", id: id, createdAt: stamp(0), updatedAt: stamp(Int.random(in: 0...2, using: &random)))
        let index = Int.random(in: 0..<dictationIDs.count, using: &random)
        let entry = HistoryEntry(id: dictationIDs[index], createdAt: now.addingTimeInterval(-Double(index) * 60), rawText: text, finalText: other,
                                 outcome: [.raw, .cleaned, .failed].randomElement(using: &random)!)
        let action: String
        switch Int.random(in: 0..<12, using: &random) {
        case 0, 1: action = "add or edit a note"; try await store.saveNote(note)
        case 2:
            action = "edit a note, same length and date"
            guard let old = try await store.notes().randomElement(using: &random) else { break }
            try await store.saveNote(Note(html: "<p>\(text)</p>", id: old.id, createdAt: old.createdAt, updatedAt: old.updatedAt))
        case 3: action = "delete a note"; try await store.deleteNote(id)
        case 4, 5: action = "add or replace a dictation"; try await store.saveHistory(entry)
        case 6: action = "edit a dictation"; try await store.updateHistory(entry)
        case 7: action = "delete a dictation"; try await store.deleteHistory(entry.id)
        case 8: action = "add a recording without words"; try await store.saveHistory(.noTranscript(id: entry.id, createdAt: entry.createdAt))
        case 9:
            action = "receive notes"
            _ = try await store.apply(.note, incoming: [SyncIncoming(id: id, payload: note.syncPayload)], removed: [noteIDs.randomElement(using: &random)!])
        case 10:
            action = "receive dictations"
            _ = try await store.apply(.dictation, incoming: [SyncIncoming(id: entry.syncID, payload: entry.syncPayload)],
                                      removed: [dictationIDs.randomElement(using: &random)!.uuidString.lowercased()])
        default:
            action = "forget what was read"
            await app.forgetVersions(except: [[], [.note], [.dictation]].randomElement(using: &random)!)
        }
        steps[action, default: 0] += 1

        let place: Comment = "seed \(seed), step \(step): \(action)"
        await full.forgetVersions()
        let notes = try await app.versions(.note), dictations = try await app.versions(.dictation)
        try #require(notes == (try await full.versions(.note)), place)
        try #require(dictations == (try await full.versions(.dictation)), place)
        // Worked out here from the items themselves, without the store's version code.
        let savedNotes = try await full.notes(), saved = try await full.history(limit: 100, now: now).filter(\.hasTranscript)
        try #require(Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0.version) })
            == Dictionary(uniqueKeysWithValues: savedNotes.map { ($0.id, SyncMerge.version(of: $0.syncPayload)) }), place)
        try #require(Dictionary(uniqueKeysWithValues: dictations.map { ($0.id, $0.version) })
            == Dictionary(uniqueKeysWithValues: saved.map { ($0.syncID, SyncMerge.version(of: $0.syncPayload)) }), place)
    }
    #expect(steps.count == 10 && steps.values.allSatisfy { $0 >= 20 })
}

@Test func forgettingKeepsOnlyTheNamedLists() async throws {
    let store = try temporaryStore()
    try await store.saveNote(Note(html: "<p>One</p>"))
    try await store.saveHistory(HistoryEntry(id: UUID(), createdAt: Date(), rawText: "hello", finalText: "hello", outcome: .raw))
    let notes = try await store.versions(.note), dictations = try await store.versions(.dictation)
    await store.forgetVersions(except: [.note, .shortcut])
    #expect(await Set(store.readVersions.keys) == [.note])
    await store.forgetVersions()
    #expect(await store.readVersions.isEmpty)
    #expect(try await store.versions(.note) == notes)
    #expect(try await store.versions(.dictation) == dictations)
}

@Test func theListsTheKeyboardSyncsKeepNoCopies() async throws {
    let store = try temporaryStore()
    try await store.saveNote(Note(html: "<p>One</p>"))
    try await store.updateSettings { $0.vocabulary = [VocabularyTerm("TalkMate")] }
    let phone = PeerHello(id: "phone", name: "iPhone", system: "iOS")
    let answer = #"{"answer":{"kinds":["shortcut","vocabulary"],"epoch":"e","changes":[],"upto":0,"more":false,"read":1000}}"#
    let result = try await PeerSyncEngine.run(ledger: PeerSyncEngine.newLedger(device: "phone"), computer: "desk", phone: phone,
                                              kinds: [.shortcut, .vocabulary], local: store) { _ in Data(answer.utf8) }
    #expect(result.done)
    #expect(await store.readVersions.isEmpty)
}

private extension TransportStore {
    func failingWrite(_ note: Note) throws {
        try transaction {
            try saveNote(note)
            _ = try versions(.note)
            throw CancellationError()
        }
    }
    func damageRows(note: String, dictation: UUID) throws {
        try connection.execute("UPDATE notes SET payload=zeroblob(0) WHERE id=?", [.text(note)])
        try connection.execute("UPDATE history SET payload=x'FF' WHERE id=?", [.text(dictation.uuidString)])
    }
}

@Test func damagedRowsStopSyncButReadableItemsStillDisplay() async throws {
    let store = try temporaryStore()
    let note = Note(html: "kept", id: "a", createdAt: "2026-11-01T00:00:00.000Z")
    let other = Note(html: "other", id: "b", createdAt: note.createdAt)
    let now = Date()
    let words = HistoryEntry(id: UUID(), createdAt: now, rawText: "hello", finalText: "hello", outcome: .raw)
    try await store.saveNote(note)
    try await store.saveNote(other)
    try await store.saveHistory(words)
    #expect(try await store.versions(.note).count == 2)
    #expect(try await store.versions(.dictation).map(\.id) == [words.syncID])
    try await store.savePeerLedger("before", forgotten: [])
    try await store.damageRows(note: other.id, dictation: words.id)
    #expect(try await store.notes() == [note])
    #expect(try await store.history(limit: 10, now: now).isEmpty)
    await #expect(throws: (any Error).self) { try await store.versions(.note) }
    await #expect(throws: (any Error).self) { try await store.payloads(.note, ids: [note.id]) }
    await #expect(throws: (any Error).self) { try await store.versions(.dictation) }
    await #expect(throws: (any Error).self) { try await store.payloads(.dictation, ids: [words.syncID]) }
    #expect(try await store.peerLedger() == "before")

    try await store.deleteNote(other.id)
    try await store.prune(now: now.addingTimeInterval(HistoryEntry.retention + 1))
    #expect(try await store.versions(.note).map(\.id) == [note.id])
    #expect(try await store.versions(.dictation).isEmpty)
    #expect(try await store.expiredForPeers() == [words.syncID])
}

@Test func settingsThatCannotBeReadStopSyncAndAreNotReplaced() async throws {
    let store = try temporaryStore()
    // A vocabulary entry with no word: the list cannot be read.
    let unreadable = ["vocabulary": [["aliases": [String]()]]]
    try await store.put(unreadable, key: "settings", expires: .distantFuture)

    // Read as empty, the list would be sent to every device as deleted.
    await #expect(throws: (any Error).self) { try await store.versions(.vocabulary) }
    await #expect(throws: (any Error).self) { try await store.updateSettings { $0.style = .semiCasual } }
    #expect(try await store.get([String: [[String: [String]]]].self, key: "settings", now: Date()) == unreadable)
}

@Test func lateKeyboardRepliesCannotReplaceAnAppSync() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let app = try TransportStore(url: file)
    let keyboard = try TransportStore(url: file)
    try await keyboard.beginPeerSync()
    try await app.beginPeerSync()
    try await app.savePeerLedger("app", forgotten: [])
    let word = VocabularyTerm("TalkMate")
    try await app.updateSettings { $0.vocabulary = [word] }
    await #expect(throws: CancellationError.self) {
        try await keyboard.savePeerLedger("old", forgotten: [])
    }
    await #expect(throws: CancellationError.self) {
        _ = try await keyboard.apply(.vocabulary, incoming: [], removed: [word.id])
    }
    #expect(try await app.peerLedger() == "app")
    #expect(try await keyboard.settings(now: Date())?.vocabulary == [word])
}

@Test func removingAPeerSupersedesPendingKeyboardWrites() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let app = try TransportStore(url: file)
    let keyboard = try TransportStore(url: file)
    try await app.beginPeerSync()
    try await keyboard.beginPeerSync()
    try await keyboard.savePeerLedger("before", forgotten: [])
    try await app.forgetPeer("desk", last: true)
    await #expect(throws: CancellationError.self) {
        try await keyboard.savePeerLedger("late", forgotten: [])
    }
    #expect(try await app.peerLedger().isEmpty)
}

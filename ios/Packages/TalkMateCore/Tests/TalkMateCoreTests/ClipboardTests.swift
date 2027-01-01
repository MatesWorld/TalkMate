import Foundation
import Testing
@testable import TalkMateCore

@Test func clipboardHistoryKeepsTextAndLinksButSkipsCredentialsAndCodes() {
    #expect(ClipboardHistory.canSaveCopy("Copied on iPad"))
    #expect(ClipboardHistory.canSaveCopy("https://example.com/article?id=10"))
    for text in ["", "  ", "123 456", "Password: abc123", "https://example.com/?token=private",
                 "sk-1234567890abcdefghijklmnop", String(repeating: "a", count: ClipboardHistory.maxLength + 1)] {
        #expect(!ClipboardHistory.canSaveCopy(text))
        #expect(ClipboardHistory.adding(text, to: []).isEmpty)
    }
}

@Test func homeRecentsSeparateCopiesFromDictationsWithTheSameID() {
    let spoken = HistoryEntry(id: UUID(), createdAt: Date(timeIntervalSince1970: 20), rawText: "one", finalText: "One.", outcome: .cleaned)
    let newer = ClipboardEntry(text: "two", id: spoken.id, copiedAt: 20_001)
    let older = ClipboardEntry(text: "zero", copiedAt: 19_999)
    let items = RecentEntry.newestFirst(dictations: [spoken], clipboard: [newer, older])
    #expect(items.map(\.text) == ["two", "One.", "zero"])
    #expect(items.compactMap(\.dictation) == [spoken])
    #expect(items[0].id != items[1].id)
    #expect(items.filter { $0.id != UndoDelete.Key(.clipboard, newer.id.uuidString) }.map(\.text) == ["One.", "zero"])
}

@Test func clipboardTimeTravelsAsIntegerMilliseconds() {
    let entry = ClipboardEntry(text: "copied", copiedAt: 1_700_000_000_123)
    #expect(entry.syncPayload.json.contains("\"copiedAt\":1700000000123,"))
}

@Test func clipboardHistoryKeepsEachTextOnceNewestFirst() {
    var items = ClipboardHistory.adding("one", to: [])
    let one = items[0].id
    items = ClipboardHistory.adding("two", to: items)
    // Copying the same text again leaves the list as it is.
    #expect(ClipboardHistory.adding("two", to: items) == items)
    // An older text copied again moves to the top, as the same entry.
    items = ClipboardHistory.adding("one", to: items)
    #expect(items.map(\.text) == ["one", "two"])
    #expect(items[0].id == one)
    #expect(ClipboardHistory.adding("  \n", to: items) == items)
    #expect(ClipboardHistory.adding(String(repeating: "a", count: ClipboardHistory.maxLength + 1), to: items) == items)
}

@Test func clipboardRecopyStaysFirstWhenAnotherClockIsAhead() {
    let future = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
    let earlier = ClipboardEntry(text: "earlier", copiedAt: future - 1)
    let entries = ClipboardHistory.adding("earlier", to: [ClipboardEntry(text: "remote", copiedAt: future), earlier])
    #expect(entries.first?.id == earlier.id)
    #expect(entries.first?.copiedAt == future + 1)
}

@Test func clipboardHistoryDropsTheOldestPastTheLimit() {
    var items: [ClipboardEntry] = []
    for index in 0...ClipboardHistory.limit { items = ClipboardHistory.adding("\(index)", to: items) }
    #expect(items.count == ClipboardHistory.limit)
    #expect(items.first?.text == "\(ClipboardHistory.limit)")
    #expect(items.last?.text == "1")
}

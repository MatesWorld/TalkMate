import Foundation
import Testing
@testable import TalkMateCore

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

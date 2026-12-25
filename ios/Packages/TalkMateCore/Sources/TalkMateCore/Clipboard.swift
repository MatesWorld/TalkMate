import Foundation

/// Text the keyboard saw on the clipboard, for its Clipboard list.
public struct ClipboardEntry: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let text: String
    /// Milliseconds since 1970. Older keyboards saved only the order.
    public let copiedAt: Int64?

    public init(text: String, id: UUID = UUID(), copiedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.id = id
        self.text = text
        self.copiedAt = copiedAt
    }

    public var syncID: String { id.uuidString.lowercased() }
    public var syncPayload: JSONValue {
        .object(["id": .string(syncID), "text": .string(text), "copiedAt": .number(Double(copiedAt ?? 0))])
    }

    public init?(_ incoming: SyncIncoming) {
        guard let id = UUID(uuidString: incoming.id), id.uuidString.lowercased() == incoming.id,
              let text = incoming.payload["text"]?.string, ClipboardHistory.keeps(text),
              case .number(let time)? = incoming.payload["copiedAt"], let copiedAt = Int64(exactly: time) else { return nil }
        self.init(text: text, id: id, copiedAt: copiedAt)
    }
}

/// The keyboard's Clipboard list: newest first, each text once, at most `limit` items. A keyboard
/// cannot watch the clipboard while it is closed, so it adds what is there each time the list opens,
/// and whatever its own Copy buttons copy.
public enum ClipboardHistory {
    public static let limit = 50
    /// Longer texts are left out, so a huge copy cannot use up the keyboard's small memory.
    public static let maxLength = 10_000

    public static func keeps(_ text: String) -> Bool {
        text.utf16.count <= maxLength && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `items` with `text` as the newest. A text already in the list moves to the top and keeps its
    /// id; blank or too long text changes nothing.
    public static func adding(_ text: String, to items: [ClipboardEntry]) -> [ClipboardEntry] {
        guard keeps(text) else { return items }
        if items.first?.text == text { return items }
        // A local copy comes after every saved copy, even if another device's clock is ahead.
        let after = items.compactMap(\.copiedAt).max().map { min($0, Int64.max - 1) + 1 } ?? 0
        let entry = ClipboardEntry(text: text, id: items.first { $0.text == text }?.id ?? UUID(),
                                   copiedAt: max(Int64(Date().timeIntervalSince1970 * 1000), after))
        let rest = items.filter { $0.text != text }
        return Array(([entry] + rest).prefix(limit))
    }
}

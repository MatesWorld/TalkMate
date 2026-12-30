import Foundation

/// The dictation Undo dictation can take back, with the field's text either side of it when it
/// went in, so it can still be found after the cursor moves: within it, before it, or after it.
public struct DictationUndo: Equatable, Sendable {
    public let text: String
    /// As much of the field before and after the dictation as the host showed when it went in.
    public let before: String
    public let after: String
    /// Document identity captured at insertion so Undo never deletes text in another field.
    public let documentID: UUID
    private var cursorMoved = false

    /// After a selection change, a matching line or suffix could belong to another paragraph.
    public mutating func noteCursorMovement() {
        cursorMoved = true
    }

    public init(text: String, before: String, after: String, documentID: UUID) {
        self.text = text
        self.before = before
        self.after = after
        self.documentID = documentID
    }

    /// Minimum host context length required before assuming a truncated-before fast path.
    private static let minimumTruncatedContextLength = 32

    /// How to take the dictation back from where the cursor is now.
    public struct Plan: Equatable, Sendable {
        /// UTF-16 units from the cursor to the dictation's end.
        public var toEnd: Int
        /// Characters to delete from there.
        public var delete: Int
        /// UTF-16 units from where the dictation was back to the cursor's place in the text.
        public var back: Int

        public init(toEnd: Int, delete: Int, back: Int) {
            self.toEnd = toEnd
            self.delete = delete
            self.back = back
        }
    }

    /// Fast path when the dictation ends right before the cursor (even when a long dictation is
    /// truncated by the host's context window), falling back to `plan(before:after:selected:documentID:)`.
    public func resolvePlan(
        before current: String,
        after following: String,
        selected: String?,
        documentID currentDocumentID: UUID?
    ) -> Plan? {
        guard selected?.isEmpty ?? true, !text.isEmpty else { return nil }
        guard currentDocumentID == documentID else { return nil }
        if !cursorMoved, following.hasPrefix(after) || after.hasPrefix(following) {
            if current.hasSuffix(text) {
                let prefixBefore = String(current.dropLast(text.count))
                if prefixBefore.hasSuffix(before) || before.hasSuffix(prefixBefore) {
                    return Plan(toEnd: 0, delete: text.count, back: 0)
                }
            } else if text.contains("\n"), !current.contains("\n") {
                // Many hosts report only the line containing the cursor after a multi-line dictation.
                let lastLine = String(text.split(separator: "\n", omittingEmptySubsequences: false).last ?? "")
                if lastLine.isEmpty ? current.isEmpty : current == lastLine {
                    return Plan(toEnd: 0, delete: text.count, back: 0)
                }
            } else if current.count >= Self.minimumTruncatedContextLength,
                      current.count < text.count,
                      text.hasSuffix(current) {
                return Plan(toEnd: 0, delete: text.count, back: 0)
            }
        }
        return plan(before: current, after: following, selected: selected, documentID: currentDocumentID)
    }

    /// Finds the dictation in what the host shows around the cursor (`before` and `after`).
    /// Nil while text is selected, when the field changed, when the host doesn't show all of it
    /// (bar the space before it), when it shows it more than once, or when the text either side
    /// no longer matches: Undo must never delete anything else.
    public func plan(
        before current: String,
        after following: String,
        selected: String?,
        documentID currentDocumentID: UUID?
    ) -> Plan? {
        guard selected?.isEmpty ?? true, !text.isEmpty else { return nil }
        guard currentDocumentID == documentID else { return nil }
        let window = Array(current) + Array(following)
        let cursor = current.count
        let dictation = Array(text)
        let n = dictation.count
        var start = 0
        var end = 0
        if let found = Self.only(dictation, in: window) {
            start = found
            end = found + n
        } else {
            // Hosts that show only the cursor's sentence leave out the space before it: the
            // sentence must start what they show.
            let core = Array(text.drop(while: \.isWhitespace))
            guard !cursorMoved, core.count < n, Self.only(core, in: window) == 0 else { return nil }
            end = core.count
        }
        let shownBefore = String(window[..<start])
        let shownAfter = String(window[end...])
        // Either side may be cut short by the host's window, now or when it went in.
        guard shownBefore.hasSuffix(before) || before.hasSuffix(shownBefore),
              shownAfter.hasPrefix(after) || after.hasPrefix(shownAfter)
        else { return nil }
        let toEnd = end >= cursor
            ? String(window[cursor..<end]).utf16.count
            : -String(window[end..<cursor]).utf16.count
        let back = if cursor < start {
            -String(window[cursor..<start]).utf16.count
        } else if cursor > end {
            String(window[end..<cursor]).utf16.count
        } else {
            0
        }
        return Plan(toEnd: toEnd, delete: n, back: back)
    }

    /// Where `part` starts in `window` when it's there exactly once.
    private static func only(_ part: [Character], in window: [Character]) -> Int? {
        guard !part.isEmpty, window.count >= part.count else { return nil }
        let starts = (0...(window.count - part.count)).filter { window[$0..<($0 + part.count)].elementsEqual(part) }
        return starts.count == 1 ? starts.first : nil
    }
}

import Foundation
internal import TalkMateBridge

/// A keyboard cannot query the marked range. Keep the composition selected
/// so even a host that commits it early must confirm the entire replacement
/// range. Never infer ownership from a matching suffix or use Backspace.
public final class DictationDraft {
    public struct Field: Equatable {
        public let document: UUID
        public let before: String
        public let selection: String
        public let after: String

        public init(document: UUID, before: String?, selection: String?, after: String?) {
            self.document = document
            self.before = before ?? ""
            self.selection = selection ?? ""
            self.after = after ?? ""
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.document == rhs.document && lhs.before.utf16.elementsEqual(rhs.before.utf16)
                && lhs.selection.utf16.elementsEqual(rhs.selection.utf16)
                && lhs.after.utf16.elementsEqual(rhs.after.utf16)
        }
    }

    /// A skipped or failed local pass must not replace a longer reading
    /// with just its cached prefix. That would reset the word timers.
    public static func reading(windows: [SpeechSeams.Span], completedWindow: Bool,
                               needsTail: Bool, tail: String?) -> String? {
        if needsTail {
            guard let tail, !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return SpeechSeams.join(windows + [.init(text: tail)])
        }
        return completedWindow ? SpeechSeams.join(windows) : nil
    }

    public let original: Field
    public var context: DocumentContext {
        .init(before: original.before, after: original.after, selection: original.selection)
    }
    private let words = StableWords()
    private var expected: Field
    private var previous: Field?
    public var pending: Bool { active && previous != nil }
    public private(set) var active = true
    private var stopped = false
    public private(set) var marked = false
    public private(set) var firstConfirmedAt: ContinuousClock.Instant?

    public init(_ field: Field) {
        original = field
        expected = field
    }

    @discardableResult
    public func verify(_ field: Field?) -> Bool {
        guard active else { return false }
        if field == expected {
            if marked, firstConfirmedAt == nil { firstConfirmedAt = .now }
            previous = nil
            return true
        }
        // The host can still report the previous selection while UIKit
        // delivers our marked text. Never write again during that transition.
        if let previous, field == previous { return false }
        active = false
        return false
    }

    /// A nil time is the transcript at Stop, before cleanup. Later partials
    /// can never move the field back to a listening draft.
    public func preview(_ text: String, milliseconds: UInt64?, in field: Field?) -> String? {
        guard verify(field) else { return nil }
        let next: String
        if let milliseconds {
            guard !stopped, let stable = words.hear(text: text, milliseconds: milliseconds) else { return nil }
            next = stable
        } else {
            stopped = true
            next = text
        }
        let formatted = InsertionFormatter.format(next, context: context)
        guard !formatted.isEmpty, !formatted.utf16.elementsEqual(expected.selection.utf16) else { return nil }
        previous = expected
        marked = true
        expected = Field(document: original.document, before: original.before, selection: formatted, after: original.after)
        return formatted
    }

    /// After a grace period, only a completely ignored first mark can
    /// fall back to normal insertion. Never retry a confirmed write.
    public func retirePendingMark(in field: Field?) {
        guard pending, !verify(field), active, let previous else { return }
        expected = previous
        self.previous = nil
        marked = expected != original
        stopped = true
    }

    public func finish(in field: Field?) -> Bool {
        defer { active = false }
        return verify(field)
    }

    public func cancel(in field: Field?) -> String? {
        defer { active = false }
        // A pending mark and its restoration are ordered on the same proxy.
        // The keyboard may disappear before another callback can arrive.
        guard active, marked, let field, field == expected || field == previous else { return nil }
        return original.selection
    }

    public func awaitingCommit(in field: Field?) -> Bool { field == expected }

    /// A host may expose just the current line or a bounded context window.
    /// A partial readback can keep Undo, but cannot authorize Send.
    public func confirms(_ text: String, in field: Field?, requireWholeText: Bool = false) -> Bool {
        guard let field, field.document == original.document, field.selection.isEmpty,
              field.after.utf16.elementsEqual(original.after.utf16), field != expected,
              !text.isEmpty else { return false }
        let shown = field.before.utf16
        let inserted = text.utf16
        if shown.count >= inserted.count {
            guard shown.suffix(inserted.count).elementsEqual(inserted) else { return false }
            let prefix = shown.dropLast(inserted.count)
            let overlap = min(prefix.count, original.before.utf16.count)
            return prefix.suffix(overlap).elementsEqual(original.before.utf16.suffix(overlap))
        }
        guard !requireWholeText, inserted.suffix(shown.count).elementsEqual(shown) else { return false }
        if shown.count >= 32 || (text.first == " " && shown.count == inserted.count - 1) { return true }
        guard let newline = text.lastIndex(where: \.isNewline) else { return false }
        return text[newline...].utf16.elementsEqual(shown) || text[text.index(after: newline)...].utf16.elementsEqual(shown)
    }
}

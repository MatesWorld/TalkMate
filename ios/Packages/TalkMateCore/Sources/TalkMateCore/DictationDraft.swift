import Foundation
internal import TalkMateBridge

/// Tracks live-preview text marked directly in the host text field with a
/// collapsed caret at the end (`selectedRange: (length, 0)`), so iOS shows
/// its marked-text highlight without selecting the text or showing selection
/// handles. Never infers ownership from a partial mismatch or uses Backspace.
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
    /// The text currently expected to be marked in the host field, or nil before any mark.
    public private(set) var shown: String?
    /// What was marked immediately before an in-flight `setMarkedText` call.
    private var previousShown: String?
    /// The host snapshot observed right before an in-flight `setMarkedText` call.
    private var previousField: Field?
    public var pending: Bool { active && previousField != nil }
    public private(set) var active = true
    private var stopped = false
    public var marked: Bool { shown != nil }
    public private(set) var firstConfirmedAt: ContinuousClock.Instant?

    public init(_ field: Field) {
        original = field
    }

    /// Whether `text` already matches the draft currently marked in the field.
    public func matchesShown(_ text: String) -> Bool {
        guard let shown else { return false }
        return shown.utf16.elementsEqual(text.utf16)
    }

    /// Whether `field` shows `text` immediately before a collapsed caret,
    /// preceded by `original.before` and followed by `original.after`, allowing
    /// for a host that exposes only a bounded prefix window or the current line.
    private func matchesBeforeCaret(_ text: String, in field: Field,
                                    requireWholeText: Bool, allowDroppedPrefix: Bool) -> Bool {
        guard field.document == original.document, field.selection.isEmpty,
              field.after.utf16.elementsEqual(original.after.utf16),
              !text.isEmpty else { return false }
        let actual = field.before.utf16
        let inserted = text.utf16
        let origBefore = original.before.utf16
        if actual.count >= inserted.count {
            guard actual.suffix(inserted.count).elementsEqual(inserted) else { return false }
            let prefix = actual.dropLast(inserted.count)
            if origBefore.isEmpty {
                return prefix.isEmpty
            }
            if prefix.count >= origBefore.count {
                return prefix.suffix(origBefore.count).elementsEqual(origBefore)
            }
            guard origBefore.suffix(prefix.count).elementsEqual(prefix) else { return false }
            return allowDroppedPrefix || actual.count >= origBefore.count
                || (prefix.isEmpty && original.before.last?.isNewline == true)
                || (!requireWholeText && text.contains(where: \.isNewline))
        }
        guard !requireWholeText, inserted.suffix(actual.count).elementsEqual(actual) else { return false }
        if actual.count >= 32 || (text.first == " " && actual.count == inserted.count - 1) { return true }
        guard let newline = text.lastIndex(where: \.isNewline) else { return false }
        return text[newline...].utf16.elementsEqual(actual)
            || text[text.index(after: newline)...].utf16.elementsEqual(actual)
    }

    private func matchesExpected(_ field: Field) -> Bool {
        guard let shown else { return field == original }
        return matchesBeforeCaret(shown, in: field, requireWholeText: false, allowDroppedPrefix: false)
    }

    @discardableResult
    public func verify(_ field: Field?) -> Bool {
        guard active else { return false }
        guard let field else {
            active = false
            return false
        }
        if let previousField {
            // The host can still report the previous snapshot while UIKit
            // delivers our marked text. Never write again during that transition.
            if field == previousField { return false }
            if matchesExpected(field) {
                if marked, firstConfirmedAt == nil { firstConfirmedAt = .now }
                self.previousField = nil
                self.previousShown = nil
                return true
            }
            active = false
            return false
        }
        if matchesExpected(field) {
            if marked, firstConfirmedAt == nil { firstConfirmedAt = .now }
            return true
        }
        active = false
        return false
    }

    /// A nil time is the transcript at Stop, before cleanup. Later partials
    /// can never move the field back to a listening draft.
    public func preview(_ text: String, milliseconds: UInt64?, in field: Field?) -> String? {
        guard verify(field), let field else { return nil }
        let next: String
        if let milliseconds {
            guard !stopped, let stable = words.hear(text: text, milliseconds: milliseconds) else { return nil }
            next = stable
        } else {
            stopped = true
            next = text
        }
        let formatted = InsertionFormatter.format(next, context: context)
        let current = shown ?? original.selection
        guard !formatted.isEmpty, !formatted.utf16.elementsEqual(current.utf16) else { return nil }
        previousShown = shown
        previousField = field
        shown = formatted
        return formatted
    }

    /// After a grace period, only a completely ignored first mark can
    /// fall back to normal insertion. Never retry a confirmed write.
    public func retirePendingMark(in field: Field?) {
        guard pending, !verify(field), active else { return }
        shown = previousShown
        previousShown = nil
        previousField = nil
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
        guard active, marked, let field else { return nil }
        if matchesExpected(field) { return original.selection }
        if let previousField, field == previousField { return original.selection }
        return nil
    }

    /// Whether the host has not yet reflected the final insertion of `text`.
    /// When the live preview already showed `text`, `unmarkText()` leaves the
    /// proxy text unchanged so nothing needs to settle.
    public func awaitingCommit(for text: String, in field: Field?) -> Bool {
        guard let field else { return false }
        if let shown {
            if shown.utf16.elementsEqual(text.utf16) { return false }
            return !matchesBeforeCaret(text, in: field, requireWholeText: false, allowDroppedPrefix: true)
                && matchesBeforeCaret(shown, in: field, requireWholeText: false, allowDroppedPrefix: false)
        }
        return field == original
    }

    /// A host may expose just the current line or a bounded context window.
    /// A partial readback can keep Undo, but cannot authorize Send.
    public func confirms(_ text: String, in field: Field?, requireWholeText: Bool = false) -> Bool {
        guard let field else { return false }
        if shown == nil, field == original { return false }
        return matchesBeforeCaret(text, in: field, requireWholeText: requireWholeText, allowDroppedPrefix: true)
    }
}

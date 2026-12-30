import Foundation
internal import TalkMateBridge

/// Tracks live-preview text marked directly in the host text field with a
/// collapsed caret (`selectedRange.length == 0`), so iOS shows its marked-text
/// highlight without selecting text or showing selection handles.
///
/// The first preview places the caret at `(0, 0)` to prove the host honours
/// marked-text placement rather than treating `setMarkedText` as plain
/// `insertText`, then advances the caret to `(length, 0)` to confirm in-place
/// replacement. Never uses Backspace to rewrite the field.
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

    public struct Write: Equatable {
        public let text: String
        public let selectedRange: NSRange

        public init(text: String, selectedRange: NSRange) {
            self.text = text
            self.selectedRange = selectedRange
        }
    }

    private enum Phase: Equatable {
        case idle
        case probing(String)
        case marked(String)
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
    private var phase: Phase = .idle
    /// State right before an in-flight `setMarkedText` call.
    private var previousPhase: Phase?
    /// Host snapshot observed immediately before an in-flight `setMarkedText` call.
    private var previousField: Field?
    /// Most recent host snapshot verified while active.
    private var lastConfirmedField: Field?
    /// Host snapshot captured right before final commit in `finish(in:)`.
    private var committedFromField: Field?
    /// Host callbacks still expected as echoes of our latest `setMarkedText` call.
    private var expectedTextEchoes = 0
    private var expectedSelectionEchoes = 0
    private var markConfirmedAt: ContinuousClock.Instant?
    /// True if the host placed a `(0, 0)` probe before the caret (plain insertion)
    /// or duplicated text when advancing the caret, proving marked-text replacement
    /// is unsupported in this field.
    public private(set) var hostRejectedMarking = false
    public var pending: Bool { active && previousField != nil }
    public private(set) var active = true
    private var stopped = false
    public var marked: Bool { phase != .idle }
    /// The text currently expected to be marked in the host field, or nil before any mark.
    public var shown: String? {
        switch phase {
        case .idle: nil
        case .probing(let text), .marked(let text): text
        }
    }
    public private(set) var firstConfirmedAt: ContinuousClock.Instant?

    public init(_ field: Field) {
        original = field
    }

    /// Whether `text` already matches the marked draft with caret at the end,
    /// so `unmarkText()` alone commits it cleanly without another write.
    public func matchesFinalMarked(_ text: String) -> Bool {
        guard case .marked(let shown) = phase else { return false }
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

    /// Whether `field` shows `text` immediately after a collapsed caret
    /// (from the initial `(0, 0)` probe), preceded by `original.before` and
    /// followed by `original.after`.
    private func matchesAfterCaret(_ text: String, in field: Field) -> Bool {
        guard field.document == original.document, field.selection.isEmpty,
              field.before.utf16.elementsEqual(original.before.utf16),
              !text.isEmpty else { return false }
        let actual = field.after.utf16
        let inserted = text.utf16
        let origAfter = original.after.utf16
        if actual.count >= inserted.count {
            guard actual.prefix(inserted.count).elementsEqual(inserted) else { return false }
            let suffix = actual.dropFirst(inserted.count)
            if origAfter.isEmpty {
                return suffix.isEmpty
            }
            if suffix.count >= origAfter.count {
                return suffix.prefix(origAfter.count).elementsEqual(origAfter)
            }
            guard origAfter.prefix(suffix.count).elementsEqual(suffix) else { return false }
            return actual.count >= origAfter.count
                || (suffix.isEmpty && original.after.first?.isNewline == true)
                || text.contains(where: \.isNewline)
        }
        guard inserted.prefix(actual.count).elementsEqual(actual) else { return false }
        if actual.count >= 32 { return true }
        guard let newline = text.firstIndex(where: \.isNewline) else { return false }
        return text[..<newline].utf16.elementsEqual(actual)
            || text[...newline].utf16.elementsEqual(actual)
    }

    private func matchesExpected(_ field: Field) -> Bool {
        switch phase {
        case .idle:
            field == original
        case .probing(let text):
            matchesAfterCaret(text, in: field)
        case .marked(let text):
            matchesBeforeCaret(text, in: field, requireWholeText: false, allowDroppedPrefix: false)
        }
    }

    private func showsDuplicatedAdvance(probed: String, text: String, in field: Field) -> Bool {
        guard field.document == original.document, field.selection.isEmpty else { return false }
        if matchesBeforeCaret(probed + text, in: field, requireWholeText: false, allowDroppedPrefix: false) {
            return true
        }
        let before = field.before.utf16
        let after = field.after.utf16
        return before.count >= text.utf16.count
            && before.suffix(text.utf16.count).elementsEqual(text.utf16)
            && after.count >= probed.utf16.count
            && after.prefix(probed.utf16.count).elementsEqual(probed.utf16)
    }

    private func armEchoes(now: ContinuousClock.Instant) {
        let recent = markConfirmedAt.map { $0.duration(to: now) <= .milliseconds(150) } ?? false
        if recent {
            expectedTextEchoes = min(expectedTextEchoes + 1, 2)
            expectedSelectionEchoes = min(expectedSelectionEchoes + 1, 2)
        } else {
            expectedTextEchoes = 1
            expectedSelectionEchoes = 1
        }
    }

    @discardableResult
    public func verify(_ field: Field?, now: ContinuousClock.Instant = .now) -> Bool {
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
                if marked, firstConfirmedAt == nil { firstConfirmedAt = now }
                self.previousField = nil
                self.previousPhase = nil
                self.lastConfirmedField = field
                self.markConfirmedAt = now
                return true
            }
            // Detect a host that ignores `selectedRange` and inserts plainly or duplicates.
            if case .probing(let text) = phase,
               matchesBeforeCaret(text, in: field, requireWholeText: false, allowDroppedPrefix: false) {
                hostRejectedMarking = true
            } else if case .probing(let probed) = previousPhase, case .marked(let text) = phase,
                      showsDuplicatedAdvance(probed: probed, text: text, in: field) {
                hostRejectedMarking = true
            }
            active = false
            self.previousField = nil
            self.previousPhase = nil
            return false
        }
        if matchesExpected(field) {
            if marked, firstConfirmedAt == nil { firstConfirmedAt = now }
            lastConfirmedField = field
            return true
        }
        active = false
        return false
    }

    /// Processes `textDidChange` (`isSelection: false`) and `selectionDidChange`
    /// (`isSelection: true`). Accepts only the paired echoes of our own
    /// `setMarkedText` writes within 150 ms of confirmation, and permanently
    /// invalidates draft ownership on any later external notification (such as
    /// tapping the end of a marked preview to commit it without moving the caret).
    @discardableResult
    public func noteHostChange(isSelection: Bool, in field: Field?,
                               now: ContinuousClock.Instant = .now) -> Bool {
        guard active else { return false }
        if pending {
            let confirmed = verify(field, now: now)
            if confirmed {
                if isSelection {
                    expectedSelectionEchoes = max(0, expectedSelectionEchoes - 1)
                } else {
                    expectedTextEchoes = max(0, expectedTextEchoes - 1)
                }
            }
            return confirmed
        }
        guard marked else {
            return verify(field, now: now)
        }
        let withinEchoWindow = markConfirmedAt.map { $0.duration(to: now) <= .milliseconds(150) } ?? false
        if withinEchoWindow {
            if isSelection, expectedSelectionEchoes > 0 {
                expectedSelectionEchoes -= 1
                return verify(field, now: now)
            }
            if !isSelection, expectedTextEchoes > 0 {
                expectedTextEchoes -= 1
                return verify(field, now: now)
            }
        }
        active = false
        return false
    }

    /// Once the initial `(0, 0)` probe is confirmed, moves the caret to the end
    /// `(length, 0)` via `setMarkedText` to both keep the caret trailing and
    /// verify in-place replacement.
    public func advanceCaret(in field: Field?, now: ContinuousClock.Instant = .now) -> Write? {
        guard active, !pending, case .probing(let text) = phase,
              verify(field, now: now), let field else { return nil }
        previousPhase = phase
        previousField = field
        phase = .marked(text)
        armEchoes(now: now)
        return Write(text: text, selectedRange: NSRange(location: text.utf16.count, length: 0))
    }

    /// A nil time is the transcript at Stop, before cleanup. Later partials
    /// can never move the field back to a listening draft.
    public func preview(_ text: String, milliseconds: UInt64?, in field: Field?,
                        now: ContinuousClock.Instant = .now) -> Write? {
        guard verify(field, now: now), let field else { return nil }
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
        previousPhase = phase
        previousField = field
        armEchoes(now: now)
        if case .idle = phase {
            phase = .probing(formatted)
            return Write(text: formatted, selectedRange: NSRange(location: 0, length: 0))
        }
        phase = .marked(formatted)
        return Write(text: formatted, selectedRange: NSRange(location: formatted.utf16.count, length: 0))
    }

    /// After a grace period, only a completely ignored mark can fall back.
    /// Never retry a confirmed write.
    public func retirePendingMark(in field: Field?, now: ContinuousClock.Instant = .now) {
        guard pending, !verify(field, now: now), active, let previousPhase else { return }
        phase = previousPhase
        self.previousPhase = nil
        previousField = nil
        expectedTextEchoes = 0
        expectedSelectionEchoes = 0
        stopped = true
    }

    public func finish(in field: Field?, now: ContinuousClock.Instant = .now) -> Bool {
        defer { active = false }
        guard verify(field, now: now) else { return false }
        committedFromField = field
        return true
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

    /// Whether `field` is still indistinguishable from the unreplaced preview.
    private func stillShowsUnreplacedPreview(shown: String, target: String, in field: Field) -> Bool {
        guard !shown.utf16.elementsEqual(target.utf16) else { return false }
        if let preCommit = committedFromField ?? lastConfirmedField, field == preCommit {
            return true
        }
        return field.document == original.document
            && field.selection.isEmpty
            && field.after.utf16.elementsEqual(original.after.utf16)
            && field.before.utf16.elementsEqual((original.before + shown).utf16)
    }

    /// Whether the host has not yet reflected the final insertion of `text`.
    /// When the live preview already showed `text` with caret at the end,
    /// `unmarkText()` leaves the proxy text unchanged so nothing needs to settle.
    public func awaitingCommit(for text: String, in field: Field?) -> Bool {
        guard let field else { return false }
        switch phase {
        case .idle:
            return field == (committedFromField ?? original)
        case .probing(let shown):
            if let preCommit = committedFromField ?? lastConfirmedField, field == preCommit { return true }
            return !matchesBeforeCaret(text, in: field, requireWholeText: false, allowDroppedPrefix: true)
                && matchesAfterCaret(shown, in: field)
        case .marked(let shown):
            if shown.utf16.elementsEqual(text.utf16) { return false }
            if stillShowsUnreplacedPreview(shown: shown, target: text, in: field) { return true }
            return !matchesBeforeCaret(text, in: field, requireWholeText: false, allowDroppedPrefix: true)
                && matchesBeforeCaret(shown, in: field, requireWholeText: false, allowDroppedPrefix: false)
        }
    }

    /// A host may expose just the current line or a bounded context window.
    /// A partial readback can keep Undo, but cannot authorize Send.
    public func confirms(_ text: String, in field: Field?, requireWholeText: Bool = false) -> Bool {
        guard let field else { return false }
        switch phase {
        case .idle:
            if field == (committedFromField ?? original) { return false }
        case .probing:
            if let preCommit = committedFromField ?? lastConfirmedField, field == preCommit { return false }
        case .marked(let shown):
            if stillShowsUnreplacedPreview(shown: shown, target: text, in: field) { return false }
        }
        return matchesBeforeCaret(text, in: field, requireWholeText: requireWholeText, allowDroppedPrefix: true)
    }
}

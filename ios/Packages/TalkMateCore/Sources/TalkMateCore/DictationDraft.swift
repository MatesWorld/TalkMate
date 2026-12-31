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

    private enum PendingSelectionState {
        case none
        case opened
        case armed
        case consumed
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
    /// Paired callbacks still expected for our latest `setMarkedText` writes:
    /// - `expectedTextEchoes`: exact count of already-confirmed writes whose
    ///   `textDidChange` callback has not arrived yet (e.g. confirmed first via
    ///   `selectionDidChange` or `reconcile()` polling).
    /// - `expectedSelectionEchoes`: armed only when `selectionWillChange` fires
    ///   while a write is still `pending`, proving the closing `selectionDidChange`
    ///   belongs to the same UIKit batch rather than a later user tap.
    /// - `hostSendsSelectionForMark`: learned during the `(0, 0)` probe; on a
    ///   text-only host (where this stays false), any `selectionDidChange`
    ///   during `.marked` invalidates ownership even while a write is pending.
    private var expectedTextEchoes = 0
    private var expectedSelectionEchoes = 0
    private var pendingSelectionState: PendingSelectionState = .none
    private var pendingTextBracketed = false
    private var unresolvedSelectionChanges = 0
    private var hostSendsSelectionForMark = false
    private var observedContextClipping = false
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
            return allowDroppedPrefix || (!prefix.isEmpty && actual.count >= origBefore.count)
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

    /// Whether `field.before` ends with `prior + text` (the previous preview
    /// remained in place and `text` was appended after it instead of replacing it),
    /// or in a bounded context window where `original.before` was clipped, the
    /// visible prefix is indistinguishable from an unreplaced `prior`.
    private func hasAppendedAfterShown(_ text: String, in field: Field,
                                       priorShown: String?, priorField: Field?,
                                       requireWholeText: Bool,
                                       skipUnchangedPrefixCheck: Bool = false) -> Bool {
        let actual = field.before.utf16
        let inserted = text.utf16
        guard actual.count >= inserted.count,
              actual.suffix(inserted.count).elementsEqual(inserted) else { return false }
        let prefix = actual.dropLast(inserted.count)
        let origBefore = original.before.utf16
        if prefix.isEmpty {
            guard requireWholeText else { return false }
            if observedContextClipping { return true }
            guard !origBefore.isEmpty else { return false }
            let currentLineOnly = original.before.last?.isNewline == true
                && priorShown.map { priorField?.before.utf16.elementsEqual($0.utf16) == true } ?? false
            return !currentLineOnly
        }
        if skipUnchangedPrefixCheck { return false }
        if let priorShown, !priorShown.isEmpty {
            let unreplaced = (original.before + priorShown).utf16
            if prefix.count >= unreplaced.count {
                if prefix.suffix(unreplaced.count).elementsEqual(unreplaced) { return true }
            } else if prefix.count != origBefore.count || observedContextClipping,
                      unreplaced.suffix(prefix.count).elementsEqual(prefix) {
                return true
            }
        }
        if let priorField, !priorField.before.isEmpty,
           !priorField.before.utf16.elementsEqual(origBefore) {
            let prev = priorField.before.utf16
            if prefix.count >= prev.count {
                if prefix.suffix(prev.count).elementsEqual(prev) { return true }
            } else if prefix.count != origBefore.count || observedContextClipping,
                      prev.suffix(prefix.count).elementsEqual(prefix) {
                return true
            }
        }
        return false
    }

    private func matchesExpected(_ field: Field) -> Bool {
        switch phase {
        case .idle:
            return field == original
        case .probing(let text):
            return matchesAfterCaret(text, in: field)
        case .marked(let text):
            switch previousPhase {
            case .probing(let prior), .marked(let prior):
                if hasAppendedAfterShown(text, in: field, priorShown: prior, priorField: previousField, requireWholeText: false) {
                    return false
                }
            case .idle, nil:
                break
            }
            return matchesBeforeCaret(text, in: field, requireWholeText: false, allowDroppedPrefix: false)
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
        pendingSelectionState = .none
        pendingTextBracketed = false
        let recentText = markConfirmedAt.map { $0.duration(to: now) <= .milliseconds(300) } ?? false
        if !recentText {
            expectedTextEchoes = 0
        }
        let recentSelection = markConfirmedAt.map { $0.duration(to: now) <= .milliseconds(25) } ?? false
        if !recentSelection {
            expectedSelectionEchoes = 0
        }
    }

    /// Records `textWillChange` (`isSelection: false`) and `selectionWillChange`
    /// (`isSelection: true`). During `.marked`, a single-use selection allowance
    /// is granted ONLY when `selectionWillChange` opens first and is immediately
    /// paired with `textWillChange` while `pending == true`; a selection change
    /// arriving after `textWillChange` is ambiguous with a user tap and receives
    /// no allowance. Any open `selectionWillChange` remains unresolved across
    /// polling until `selectionDidChange` arrives, blocking `finish()`.
    public func noteHostWillChange(isSelection: Bool) {
        guard active else { return }
        if isSelection {
            if marked { unresolvedSelectionChanges += 1 }
            guard pending else { return }
            if case .probing = phase {
                hostSendsSelectionForMark = true
            }
            if hostSendsSelectionForMark, pendingSelectionState == .none {
                if case .probing = phase {
                    pendingSelectionState = .armed
                    expectedSelectionEchoes = min(expectedSelectionEchoes + 1, 2)
                } else if !pendingTextBracketed {
                    pendingSelectionState = .opened
                } else {
                    pendingSelectionState = .consumed
                }
            }
        } else if pending, !pendingTextBracketed {
            pendingTextBracketed = true
            if case .marked = phase, hostSendsSelectionForMark, pendingSelectionState == .opened {
                pendingSelectionState = .armed
                expectedSelectionEchoes = min(expectedSelectionEchoes + 1, 2)
            }
        }
    }

    private func noteClippingIfObserved(in field: Field) {
        switch phase {
        case .idle:
            break
        case .probing(let text):
            if field.after.utf16.count < text.utf16.count + original.after.utf16.count {
                observedContextClipping = true
            }
        case .marked(let text):
            let currentLineOnly = original.before.last?.isNewline == true
                && field.before.utf16.elementsEqual(text.utf16)
            if !currentLineOnly,
               field.before.utf16.count < original.before.utf16.count + text.utf16.count {
                observedContextClipping = true
            }
        }
    }

    @discardableResult
    public func verify(_ field: Field?, now: ContinuousClock.Instant = .now) -> Bool {
        verifyInternal(field, now: now, fromHostChange: false)
    }

    private func verifyInternal(_ field: Field?, now: ContinuousClock.Instant, fromHostChange: Bool) -> Bool {
        guard active else { return false }
        if !fromHostChange, unresolvedSelectionChanges > expectedSelectionEchoes {
            return false
        }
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
                noteClippingIfObserved(in: field)
                self.previousField = nil
                self.previousPhase = nil
                self.lastConfirmedField = field
                self.markConfirmedAt = now
                if !fromHostChange {
                    self.expectedTextEchoes = min(self.expectedTextEchoes + 1, 2)
                }
                self.pendingSelectionState = .none
                self.pendingTextBracketed = false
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
            self.pendingSelectionState = .none
            self.pendingTextBracketed = false
            return false
        }
        if matchesExpected(field) {
            if marked, firstConfirmedAt == nil { firstConfirmedAt = now }
            noteClippingIfObserved(in: field)
            lastConfirmedField = field
            return true
        }
        active = false
        return false
    }

    /// Processes `textDidChange` (`isSelection: false`) and `selectionDidChange`
    /// (`isSelection: true`). Accepts delayed `textDidChange` callbacks when
    /// polling or `selectionDidChange` confirmed the write first, accepts a
    /// post-confirmation `selectionDidChange` only when its `selectionWillChange`
    /// opened while pending on a selection-reporting host, and invalidates draft
    /// ownership on any ambiguous or external notification.
    @discardableResult
    public func noteHostChange(isSelection: Bool, in field: Field?,
                               now: ContinuousClock.Instant = .now) -> Bool {
        guard active else { return false }
        if isSelection, unresolvedSelectionChanges > 0 { unresolvedSelectionChanges -= 1 }
        if pending {
            if isSelection {
                let currentWriteSelectionAllowance = pendingSelectionState == .armed ? 1 : 0
                if case .probing = previousPhase,
                   expectedSelectionEchoes > currentWriteSelectionAllowance,
                   let field, field == previousField {
                    // Closing selection echo from the `(0, 0)` probe's `selectionWillChange`.
                    expectedSelectionEchoes -= 1
                    return false
                }
                if case .marked = phase {
                    // Never confirm `.marked` (including `advanceCaret`) on a standalone
                    // `selectionDidChange`, since a user tap at the end of the preview
                    // commits the mark with the exact same caret and text. Only tolerate
                    // a single `selectionDidChange` when UIKit opened BOTH `selectionWillChange`
                    // and `textWillChange` for this write, leaving `pending == true` until `textDidChange`.
                    if hostSendsSelectionForMark, pendingSelectionState == .armed,
                       expectedSelectionEchoes > 0, let field, matchesExpected(field) {
                        expectedSelectionEchoes -= 1
                        pendingSelectionState = .consumed
                        return false
                    }
                    active = false
                    previousField = nil
                    previousPhase = nil
                    pendingSelectionState = .none
                    pendingTextBracketed = false
                    return false
                }
            }
            let wasProbing = { if case .probing = phase { return true }; return false }()
            let confirmed = verifyInternal(field, now: now, fromHostChange: true)
            if confirmed {
                if isSelection {
                    if wasProbing { hostSendsSelectionForMark = true }
                    expectedSelectionEchoes = max(0, expectedSelectionEchoes - 1)
                    expectedTextEchoes = min(expectedTextEchoes + 1, 2)
                }
            } else if active, let field, field == previousField {
                // Consume an earlier write's closing echo while a follow-up write
                // is still waiting on the host proxy.
                if isSelection {
                    expectedSelectionEchoes = max(0, expectedSelectionEchoes - 1)
                } else {
                    expectedTextEchoes = max(0, expectedTextEchoes - 1)
                }
            }
            return confirmed
        }
        guard marked else {
            return verifyInternal(field, now: now, fromHostChange: true)
        }
        if isSelection {
            let withinSelectionWindow = markConfirmedAt.map { $0.duration(to: now) <= .milliseconds(25) } ?? false
            if withinSelectionWindow, expectedSelectionEchoes > 0 {
                expectedSelectionEchoes -= 1
                return verifyInternal(field, now: now, fromHostChange: true)
            }
        } else {
            let withinTextWindow = markConfirmedAt.map { $0.duration(to: now) <= .milliseconds(300) } ?? false
            if withinTextWindow, expectedTextEchoes > 0 {
                expectedTextEchoes -= 1
                return verifyInternal(field, now: now, fromHostChange: true)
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
        pendingSelectionState = .none
        pendingTextBracketed = false
        stopped = true
    }

    public func finish(in field: Field?, now: ContinuousClock.Instant = .now) -> Bool {
        defer { active = false }
        guard unresolvedSelectionChanges == 0, verify(field, now: now) else { return false }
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
        case .probing(let shown):
            if let preCommit = committedFromField ?? lastConfirmedField, field == preCommit { return false }
            if hasAppendedAfterShown(text, in: field, priorShown: shown,
                                     priorField: committedFromField ?? lastConfirmedField,
                                     requireWholeText: requireWholeText) {
                return false
            }
        case .marked(let shown):
            if stillShowsUnreplacedPreview(shown: shown, target: text, in: field) { return false }
            let unchangedUnmark = shown.utf16.elementsEqual(text.utf16)
                && (committedFromField ?? lastConfirmedField).map { field == $0 } ?? false
            if hasAppendedAfterShown(text, in: field, priorShown: shown,
                                     priorField: committedFromField ?? lastConfirmedField,
                                     requireWholeText: requireWholeText,
                                     skipUnchangedPrefixCheck: unchangedUnmark) {
                return false
            }
        }
        return matchesBeforeCaret(text, in: field, requireWholeText: requireWholeText, allowDroppedPrefix: true)
    }
}

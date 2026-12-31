import Foundation
import Testing
@testable import TalkMateCore

@Suite("DictationDraft")
struct DictationDraftTests {
    let document = UUID()

    private func field(_ selection: String? = nil) -> DictationDraft.Field {
        .init(document: document, before: "👨‍👨‍👦 café ", selection: selection, after: " tomorrow")
    }

    private func probed(_ text: String, before: String = "👨‍👨‍👦 café ", after: String = " tomorrow") -> DictationDraft.Field {
        .init(document: document, before: before, selection: nil, after: text + after)
    }

    private func marked(_ text: String, before: String = "👨‍👨‍👦 café ", after: String = " tomorrow") -> DictationDraft.Field {
        .init(document: document, before: before + text, selection: nil, after: after)
    }

    @Test func aWindowCutWithoutAFreshTailDoesNotResetStableWords() throws {
        let draft = DictationDraft(field())
        let windows = [SpeechSeams.Span(text: "first")]
        _ = draft.preview("first second third", milliseconds: 35_000, in: field())
        for tail: String? in [nil, "", " "] {
            let stale = DictationDraft.reading(windows: windows, completedWindow: true, needsTail: true, tail: tail)
            #expect(stale == nil)
        }
        let next = try #require(DictationDraft.reading(windows: windows, completedWindow: false,
                                                       needsTail: true, tail: "second third fourth"))
        let stable = try #require(draft.preview(next, milliseconds: 38_000, in: field()))
        #expect(stable.text == "first second third")
        #expect(stable.selectedRange == NSRange(location: 0, length: 0))
        #expect(DictationDraft.reading(windows: windows, completedWindow: false, needsTail: false, tail: nil) == nil)
        #expect(DictationDraft.reading(windows: windows, completedWindow: true, needsTail: false, tail: nil) == "first")
    }

    @Test func stableWordsStopAndOneCommitWithoutSelectingText() throws {
        let draft = DictationDraft(field("old"))
        #expect(draft.preview("Try Open Whisper", milliseconds: 0, in: field("old")) == nil)
        let live = try #require(draft.preview("Try Open Whisper", milliseconds: 300, in: field("old")))
        #expect(live == DictationDraft.Write(text: "Try Open", selectedRange: NSRange(location: 0, length: 0)))
        #expect(draft.firstConfirmedAt == nil)
        // Host confirms the initial (0, 0) probe, then advances the caret to the end.
        #expect(draft.verify(probed(live.text)))
        let first = try #require(draft.firstConfirmedAt)
        let advance = try #require(draft.advanceCaret(in: probed(live.text)))
        #expect(advance == DictationDraft.Write(text: "Try Open", selectedRange: NSRange(location: 8, length: 0)))
        let raw = try #require(draft.preview("Try Open Whisper", milliseconds: nil, in: marked(live.text)))
        #expect(raw == DictationDraft.Write(text: "Try Open Whisper", selectedRange: NSRange(location: 16, length: 0)))
        #expect(draft.preview("late reply", milliseconds: 800, in: marked(raw.text)) == nil)
        #expect(draft.finish(in: marked(raw.text)))
        #expect(!draft.finish(in: marked(raw.text)))
        #expect(draft.firstConfirmedAt == first)
        let final = marked("Try OpenWhispr")
        #expect(draft.awaitingCommit(for: "Try OpenWhispr", in: marked(raw.text)))
        #expect(!draft.awaitingCommit(for: "Try OpenWhispr", in: final))
        #expect(draft.confirms("Try OpenWhispr", in: final))
        #expect(!draft.confirms("Try OpenWhispr", in: marked(raw.text)))
    }

    @Test func unchangedFinalConfirmsImmediatelyAfterUnmark() throws {
        let draft = DictationDraft(field())
        let raw = try #require(draft.preview("Hello world", milliseconds: nil, in: field()))
        #expect(!draft.matchesFinalMarked(raw.text))
        #expect(draft.verify(probed(raw.text)))
        let advanced = try #require(draft.advanceCaret(in: probed(raw.text)))
        #expect(advanced.selectedRange == NSRange(location: raw.text.utf16.count, length: 0))
        #expect(draft.matchesFinalMarked(raw.text))
        #expect(draft.finish(in: marked(raw.text)))
        #expect(!draft.awaitingCommit(for: raw.text, in: marked(raw.text)))
        #expect(draft.confirms(raw.text, in: marked(raw.text)))
        #expect(draft.confirms(raw.text, in: marked(raw.text), requireWholeText: true))
        #expect(!draft.confirms(raw.text, in: marked("Something else")))
    }

    @Test func finalTextMatchingPreviewSuffixWaitsAndNeverAutoSendsStalePreview() throws {
        let start = DictationDraft.Field(document: document, before: "Hi ", selection: nil, after: nil)
        let draft = DictationDraft(start)
        let first = try #require(draft.preview("Hi there", milliseconds: nil, in: start))
        #expect(first.text == "Hi there ")
        let afterProbe = probed(first.text, before: "Hi ", after: "")
        #expect(draft.verify(afterProbe))
        _ = try #require(draft.advanceCaret(in: afterProbe))
        let stalePreview = marked(first.text, before: "Hi ", after: "")
        #expect(draft.finish(in: stalePreview))

        // Cleanup trims the leading "Hi ", yielding "there ". The old field "Hi Hi there "
        // ends with "there " after "Hi ", yet must still wait and must not authorize Send.
        #expect(draft.awaitingCommit(for: "there ", in: stalePreview))
        #expect(!draft.confirms("there ", in: stalePreview))
        #expect(!draft.confirms("there ", in: stalePreview, requireWholeText: true))

        // Once the host actually replaces the marked text, confirmation succeeds.
        let replaced = marked("there ", before: "Hi ", after: "")
        #expect(!draft.awaitingCommit(for: "there ", in: replaced))
        #expect(draft.confirms("there ", in: replaced))
        #expect(draft.confirms("there ", in: replaced, requireWholeText: true))
    }

    @Test func noPartialBeforeStopOrFailedCleanup() throws {
        let draft = DictationDraft(field())
        let raw = try #require(draft.preview("👋🏽", milliseconds: nil, in: field()))
        #expect(draft.finish(in: probed(raw.text)))
        // Finishing directly from the (0, 0) probe waits for the (len, 0) commit.
        #expect(!draft.matchesFinalMarked(raw.text))
        #expect(draft.awaitingCommit(for: raw.text, in: probed(raw.text)))
        #expect(!draft.confirms(raw.text, in: probed(raw.text)))
        #expect(!draft.awaitingCommit(for: raw.text, in: marked(raw.text)))
        #expect(draft.confirms(raw.text, in: marked(raw.text), requireWholeText: true))
    }

    @Test func invalidationIsPermanent() throws {
        for changed: DictationDraft.Field? in [
            nil,
            field(),
            marked("edited"),
            .init(document: UUID(), before: "👨‍👨‍👦 café raw", selection: nil, after: " tomorrow"),
            .init(document: document, before: "👨‍👨‍👦 café ", selection: "raw", after: " tomorrow"),
            .init(document: document, before: "👨‍👨‍👦 café raw", selection: nil, after: " today"),
            .init(document: document, before: "raw", selection: nil, after: " tomorrow"),
        ] {
            let draft = DictationDraft(field())
            let raw = try #require(draft.preview("raw", milliseconds: nil, in: field()))
            #expect(draft.verify(probed(raw.text)))
            _ = try #require(draft.advanceCaret(in: probed(raw.text)))
            #expect(draft.verify(marked(raw.text)))
            #expect(!draft.verify(changed))
            #expect(!draft.finish(in: marked(raw.text)))
            #expect(draft.cancel(in: marked(raw.text)) == nil)
        }
    }

    @Test func plainInsertionHostIsRejectedOnFirstPreviewWithoutDuplicating() throws {
        for initialBefore in ["", "Hi "] {
            let start = DictationDraft.Field(document: document, before: initialBefore, selection: nil, after: nil)
            let draft = DictationDraft(start)
            _ = draft.preview("Try Open Whisper", milliseconds: 0, in: start)
            let first = try #require(draft.preview("Try Open Whisper", milliseconds: 300, in: start))
            #expect(first.selectedRange == NSRange(location: 0, length: 0))
            // A host that treats setMarkedText as insertText places `first` before the caret.
            let plainInserted = DictationDraft.Field(document: document, before: initialBefore + first.text, selection: nil, after: nil)
            #expect(!draft.verify(plainInserted))
            #expect(draft.hostRejectedMarking)
            #expect(!draft.active)
            // No second preview or commit is ever emitted, preventing duplication.
            #expect(draft.preview("Try Open Whisper", milliseconds: nil, in: plainInserted) == nil)
            #expect(!draft.finish(in: plainInserted))
        }
    }

    @Test func externallyCommittedMarkWithUnchangedCaretInvalidatesDraft() throws {
        let t0 = ContinuousClock.now
        let draft = DictationDraft(field())
        let first = try #require(draft.preview("Hello world", milliseconds: nil, in: field(), now: t0))
        // Nested UIKit batch (Order A): selectionWillChange + textWillChange -> textDidChange -> selectionDidChange.
        draft.noteHostWillChange(isSelection: true, now: t0 + .milliseconds(8))
        draft.noteHostWillChange(isSelection: false, now: t0 + .milliseconds(8))
        #expect(draft.noteHostChange(isSelection: false, in: probed(first.text), now: t0 + .milliseconds(10)))
        #expect(draft.noteHostChange(isSelection: true, in: probed(first.text), now: t0 + .milliseconds(12)))
        // Advance caret to end; selection-first UIKit batch (Order B):
        // selectionWillChange + textWillChange -> selectionDidChange (waits for text) -> textDidChange (confirms).
        _ = try #require(draft.advanceCaret(in: probed(first.text), now: t0 + .milliseconds(15)))
        draft.noteHostWillChange(isSelection: true, now: t0 + .milliseconds(20))
        draft.noteHostWillChange(isSelection: false, now: t0 + .milliseconds(20))
        #expect(!draft.noteHostChange(isSelection: true, in: marked(first.text), now: t0 + .milliseconds(25)))
        #expect(draft.active)
        #expect(draft.pending)
        #expect(draft.noteHostChange(isSelection: false, in: marked(first.text), now: t0 + .milliseconds(26)))
        #expect(draft.active)
        #expect(!draft.pending)

        // User taps the end of the preview: the host commits the mark with identical text & caret
        // and fires an external selectionDidChange. Draft must immediately lose ownership.
        draft.noteHostWillChange(isSelection: true)
        #expect(!draft.noteHostChange(isSelection: true, in: marked(first.text), now: t0 + .milliseconds(35)))
        #expect(!draft.active)
        #expect(draft.preview("Hello world again", milliseconds: nil, in: marked(first.text), now: t0 + .milliseconds(60)) == nil)
        #expect(!draft.finish(in: marked(first.text), now: t0 + .milliseconds(60)))

        // Caret advancement defers until the probe's closing selectionDidChange arrives, preventing
        // the probe's selection callback from colliding with advanceCaret (regardless of caret timing).
        let deferred = DictationDraft(field())
        let deferredFirst = try #require(deferred.preview("Hello", milliseconds: nil, in: field(), now: t0))
        deferred.noteHostWillChange(isSelection: true)
        deferred.noteHostWillChange(isSelection: false)
        #expect(deferred.noteHostChange(isSelection: false, in: probed(deferredFirst.text), now: t0 + .milliseconds(5)))
        // Probe's selectionDidChange has not closed yet: advanceCaret and preview must wait.
        #expect(deferred.advanceCaret(in: probed(deferredFirst.text), now: t0 + .milliseconds(5)) == nil)
        #expect(deferred.preview("Hello world", milliseconds: nil, in: probed(deferredFirst.text), now: t0 + .milliseconds(5)) == nil)
        #expect(deferred.active)
        // Probe's closing selectionDidChange arrives: now advanceCaret fires cleanly.
        #expect(deferred.noteHostChange(isSelection: true, in: probed(deferredFirst.text), now: t0 + .milliseconds(6)))
        let deferredAdvance = try #require(deferred.advanceCaret(in: probed(deferredFirst.text), now: t0 + .milliseconds(6)))
        #expect(deferredAdvance.selectedRange == NSRange(location: deferredFirst.text.utf16.count, length: 0))
        // Advance's own UIKit batch completes cleanly and finish() succeeds.
        deferred.noteHostWillChange(isSelection: true)
        deferred.noteHostWillChange(isSelection: false)
        #expect(deferred.noteHostChange(isSelection: false, in: marked(deferredFirst.text), now: t0 + .milliseconds(10)))
        // Final transcript arriving between textDidChange and closing selectionDidChange defers briefly
        // via awaitingSelectionClose(at:) instead of dropping the dictation to History.
        #expect(deferred.awaitingSelectionClose(at: t0 + .milliseconds(11)))
        #expect(!deferred.awaitingSelectionClose(at: t0 + .milliseconds(40)))
        #expect(deferred.noteHostChange(isSelection: true, in: marked(deferredFirst.text), now: t0 + .milliseconds(11)))
        #expect(!deferred.awaitingSelectionClose(at: t0 + .milliseconds(12)))
        #expect(deferred.active)
        #expect(deferred.finish(in: marked(deferredFirst.text), now: t0 + .milliseconds(15)))

        // If the closing selectionDidChange never arrives, the bounded timeout expires and finish() fails safely.
        let neverClosed = DictationDraft(field())
        let ncFirst = try #require(neverClosed.preview("Hello", milliseconds: nil, in: field(), now: t0))
        neverClosed.noteHostWillChange(isSelection: true)
        neverClosed.noteHostWillChange(isSelection: false)
        #expect(neverClosed.noteHostChange(isSelection: false, in: probed(ncFirst.text), now: t0 + .milliseconds(5)))
        #expect(neverClosed.awaitingSelectionClose(at: t0 + .milliseconds(10)))
        #expect(!neverClosed.awaitingSelectionClose(at: t0 + .milliseconds(35)))
        #expect(!neverClosed.finish(in: probed(ncFirst.text), now: t0 + .milliseconds(35)))
        #expect(!neverClosed.active)

        // An unbracketed standalone tap must never defer delivery or cancellation.
        let standaloneTap = DictationDraft(field("old"))
        let stFirst = try #require(standaloneTap.preview("Hello", milliseconds: nil, in: field("old"), now: t0))
        #expect(standaloneTap.noteHostChange(isSelection: false, in: probed(stFirst.text), now: t0 + .milliseconds(5)))
        _ = try #require(standaloneTap.advanceCaret(in: probed(stFirst.text), now: t0 + .milliseconds(5)))
        #expect(standaloneTap.noteHostChange(isSelection: false, in: marked(stFirst.text), now: t0 + .milliseconds(10)))
        standaloneTap.noteHostWillChange(isSelection: true)
        #expect(!standaloneTap.awaitingSelectionClose(at: t0 + .milliseconds(11)))
        #expect(standaloneTap.cancel(in: marked(stFirst.text)) == nil)
        #expect(!standaloneTap.finish(in: marked(stFirst.text), now: t0 + .milliseconds(11)))

        // Cancellation arriving between textDidChange and closing selectionDidChange defers via
        // awaitingSelectionClose(at:) and cleanly restores the original selection once closed.
        let deferredCancel = DictationDraft(field("old"))
        let dcFirst = try #require(deferredCancel.preview("Hello", milliseconds: nil, in: field("old"), now: t0))
        deferredCancel.noteHostWillChange(isSelection: true)
        deferredCancel.noteHostWillChange(isSelection: false)
        #expect(deferredCancel.noteHostChange(isSelection: false, in: probed(dcFirst.text), now: t0 + .milliseconds(5)))
        #expect(deferredCancel.awaitingSelectionClose(at: t0 + .milliseconds(6)))
        #expect(deferredCancel.noteHostChange(isSelection: true, in: probed(dcFirst.text), now: t0 + .milliseconds(7)))
        #expect(!deferredCancel.awaitingSelectionClose(at: t0 + .milliseconds(8)))
        #expect(deferredCancel.cancel(in: probed(dcFirst.text)) == "old")
        #expect(!deferredCancel.active)

        // If the closing selectionDidChange never arrives before the bounded window expires,
        // deferred cancellation stops waiting and refuses to restore over an unresolved change.
        let timedOutCancel = DictationDraft(field("old"))
        let tcFirst = try #require(timedOutCancel.preview("Hello", milliseconds: nil, in: field("old"), now: t0))
        timedOutCancel.noteHostWillChange(isSelection: true)
        timedOutCancel.noteHostWillChange(isSelection: false)
        #expect(timedOutCancel.noteHostChange(isSelection: false, in: probed(tcFirst.text), now: t0 + .milliseconds(5)))
        #expect(timedOutCancel.awaitingSelectionClose(at: t0 + .milliseconds(10)))
        #expect(!timedOutCancel.awaitingSelectionClose(at: t0 + .milliseconds(35)))
        #expect(timedOutCancel.cancel(in: probed(tcFirst.text)) == nil)
        #expect(!timedOutCancel.active)

        // Earlier cancellation window: selectionWillChange + textWillChange have opened on a pending
        // write and Cancel arrives BEFORE textDidChange. awaitingSelectionClose(at:) defers within
        // the 25 ms window until the closing callbacks arrive (Order A & Order B) and restores "old".
        let pendingCancelOrderA = DictationDraft(field("old"))
        let pcaFirst = try #require(pendingCancelOrderA.preview("Hello", milliseconds: nil, in: field("old"), now: t0))
        pendingCancelOrderA.noteHostWillChange(isSelection: true, now: t0 + .milliseconds(4))
        pendingCancelOrderA.noteHostWillChange(isSelection: false, now: t0 + .milliseconds(4))
        #expect(pendingCancelOrderA.pending)
        #expect(pendingCancelOrderA.awaitingSelectionClose(at: t0 + .milliseconds(5)))
        #expect(!pendingCancelOrderA.awaitingSelectionClose(at: t0 + .milliseconds(35)))
        // Order A closes: textDidChange then selectionDidChange -> now cancel restores "old".
        #expect(pendingCancelOrderA.noteHostChange(isSelection: false, in: probed(pcaFirst.text), now: t0 + .milliseconds(6)))
        #expect(pendingCancelOrderA.awaitingSelectionClose(at: t0 + .milliseconds(7)))
        #expect(pendingCancelOrderA.noteHostChange(isSelection: true, in: probed(pcaFirst.text), now: t0 + .milliseconds(8)))
        #expect(!pendingCancelOrderA.awaitingSelectionClose(at: t0 + .milliseconds(9)))
        #expect(pendingCancelOrderA.cancel(in: probed(pcaFirst.text)) == "old")

        // Order B closes: selectionDidChange arrives first (still pending) -> cancel restores "old".
        let pendingCancelOrderB = DictationDraft(field("old"))
        let pcbFirst = try #require(pendingCancelOrderB.preview("Hello", milliseconds: nil, in: field("old"), now: t0))
        pendingCancelOrderB.noteHostWillChange(isSelection: true, now: t0 + .milliseconds(4))
        pendingCancelOrderB.noteHostWillChange(isSelection: false, now: t0 + .milliseconds(4))
        #expect(pendingCancelOrderB.awaitingSelectionClose(at: t0 + .milliseconds(5)))
        #expect(!pendingCancelOrderB.noteHostChange(isSelection: true, in: probed(pcbFirst.text), now: t0 + .milliseconds(6)))
        #expect(!pendingCancelOrderB.awaitingSelectionClose(at: t0 + .milliseconds(7)))
        #expect(pendingCancelOrderB.cancel(in: probed(pcbFirst.text)) == "old")

        // Unbracketed selectionWillChange (no textWillChange) while pending must NOT defer cancel.
        let pendingTapCancel = DictationDraft(field("old"))
        let ptcFirst = try #require(pendingTapCancel.preview("Hello", milliseconds: nil, in: field("old"), now: t0))
        pendingTapCancel.noteHostWillChange(isSelection: true, now: t0 + .milliseconds(4))
        #expect(!pendingTapCancel.awaitingSelectionClose(at: t0 + .milliseconds(5)))
        #expect(pendingTapCancel.cancel(in: probed(ptcFirst.text)) == nil)

        // Late closing selectionDidChange past the original 25 ms armed deadline (e.g., at 27 ms,
        // before the 30 ms fallback timer fires) must invalidate in BOTH Order A and Order B
        // instead of authorizing cancel() restoration.
        let lateOrderA = DictationDraft(field("old"))
        let laFirst = try #require(lateOrderA.preview("Hello", milliseconds: nil, in: field("old"), now: t0))
        lateOrderA.noteHostWillChange(isSelection: true, now: t0)
        lateOrderA.noteHostWillChange(isSelection: false, now: t0)
        #expect(lateOrderA.awaitingSelectionClose(at: t0 + .milliseconds(1)))
        #expect(lateOrderA.noteHostChange(isSelection: false, in: probed(laFirst.text), now: t0 + .milliseconds(15)))
        #expect(lateOrderA.awaitingSelectionClose(at: t0 + .milliseconds(16)))
        #expect(!lateOrderA.noteHostChange(isSelection: true, in: probed(laFirst.text), now: t0 + .milliseconds(27)))
        #expect(!lateOrderA.active)
        #expect(!lateOrderA.awaitingSelectionClose(at: t0 + .milliseconds(27)))
        #expect(lateOrderA.cancel(in: probed(laFirst.text)) == nil)

        let lateOrderB = DictationDraft(field("old"))
        let lbFirst = try #require(lateOrderB.preview("Hello", milliseconds: nil, in: field("old"), now: t0))
        lateOrderB.noteHostWillChange(isSelection: true, now: t0)
        lateOrderB.noteHostWillChange(isSelection: false, now: t0)
        #expect(lateOrderB.awaitingSelectionClose(at: t0 + .milliseconds(1)))
        #expect(!lateOrderB.noteHostChange(isSelection: true, in: probed(lbFirst.text), now: t0 + .milliseconds(27)))
        #expect(!lateOrderB.active)
        #expect(!lateOrderB.awaitingSelectionClose(at: t0 + .milliseconds(27)))
        #expect(lateOrderB.cancel(in: probed(lbFirst.text)) == nil)
    }

    @Test func pendingWriteTapBeforeTextCallbackAndBoundedContextNeverDuplicateOrAutoSend() throws {
        let t0 = ContinuousClock.now
        // Bounded 12-character host starting with "Opening. Hi ".
        let start = DictationDraft.Field(document: document, before: "Opening. Hi ", selection: nil, after: nil)
        let draft = DictationDraft(start)
        _ = draft.preview("Hi again", milliseconds: 0, in: start, now: t0)
        let first = try #require(draft.preview("Hi again", milliseconds: 300, in: start, now: t0 + .milliseconds(300)))
        #expect(first.text == "Hi ")
        let probedHi = DictationDraft.Field(document: document, before: "Opening. Hi ", selection: nil, after: "Hi ")
        // Host confirms probe with textDidChange only (text-only host).
        #expect(draft.noteHostChange(isSelection: false, in: probedHi, now: t0 + .milliseconds(305)))
        _ = try #require(draft.advanceCaret(in: probedHi, now: t0 + .milliseconds(305)))
        let markedBounded = DictationDraft.Field(document: document, before: "ning. Hi Hi ", selection: nil, after: nil)

        // User taps the end of the preview BEFORE advanceCaret's textDidChange arrives.
        draft.noteHostWillChange(isSelection: true)
        #expect(!draft.noteHostChange(isSelection: true, in: markedBounded, now: t0 + .milliseconds(308)))
        #expect(!draft.active)
        // Delayed textDidChange cannot resurrect ownership.
        #expect(!draft.noteHostChange(isSelection: false, in: markedBounded, now: t0 + .milliseconds(310)))
        #expect(!draft.finish(in: markedBounded, now: t0 + .milliseconds(315)))

        // Defense in depth: in a 12-char bounded window, "Opening. Hi " + preview "Hi " +
        // appended final "Hi there " clips to "Hi Hi there ", which is ambiguous with
        // an unreplaced preview and must never confirm or authorize Send.
        let bounded = DictationDraft(start)
        _ = bounded.preview("Hi again", milliseconds: 0, in: start)
        _ = try #require(bounded.preview("Hi again", milliseconds: 300, in: start))
        #expect(bounded.verify(probedHi))
        _ = try #require(bounded.advanceCaret(in: probedHi))
        #expect(bounded.verify(markedBounded))
        #expect(bounded.finish(in: markedBounded))

        let ambiguousBounded = DictationDraft.Field(document: document, before: "Hi Hi there ", selection: nil, after: nil)
        #expect(!bounded.confirms("Hi there ", in: ambiguousBounded, requireWholeText: false))
        #expect(!bounded.confirms("Hi there ", in: ambiguousBounded, requireWholeText: true))

        // Unambiguous replacement in the same 12-char window ("Opening. Hi there " -> "ng. Hi there ") still confirms.
        let cleanBounded = DictationDraft.Field(document: document, before: "ng. Hi there ", selection: nil, after: nil)
        #expect(bounded.confirms("there ", in: cleanBounded, requireWholeText: true))

        // When final text fills the entire 12-char visible window ("Hello world "), the empty prefix hides
        // whether "Hi " was replaced or duplicated, so Send (requireWholeText: true) must be blocked.
        let filledWindow = DictationDraft.Field(document: document, before: "Hello world ", selection: nil, after: nil)
        #expect(!bounded.confirms("Hello world ", in: filledWindow, requireWholeText: true))

        // Even when a live preview itself fills the entire 12-char window (matching final text),
        // losing all of original.before must invalidate verification, finish(), and Auto-Send.
        let filledPreview = DictationDraft(start)
        _ = filledPreview.preview("Hi again", milliseconds: 0, in: start)
        _ = try #require(filledPreview.preview("Hi again", milliseconds: 300, in: start))
        #expect(filledPreview.verify(probedHi))
        _ = try #require(filledPreview.advanceCaret(in: probedHi))
        #expect(filledPreview.verify(markedBounded))
        _ = try #require(filledPreview.preview("Hello world", milliseconds: nil, in: markedBounded))
        #expect(!filledPreview.verify(filledWindow))
        #expect(!filledPreview.active)
        #expect(!filledPreview.finish(in: filledWindow))
        #expect(!filledPreview.confirms("Hello world ", in: filledWindow, requireWholeText: true))

        // Longer preview ending with original.before ("Hi " + preview "Oh Hi " + appended "there ")
        // clipped to a 12-char window ("Oh Hi there ") has prefix longer than original.before that is
        // a suffix of original.before + shown; verify, finish, and confirms must all reject it.
        let shortStart = DictationDraft.Field(document: document, before: "Hi ", selection: nil, after: nil)
        let extraPrefix = DictationDraft(shortStart)
        let probedOhHi = DictationDraft.Field(document: document, before: "Hi ", selection: nil, after: "Oh Hi ")
        let markedOhHi = DictationDraft.Field(document: document, before: "Hi Oh Hi ", selection: nil, after: nil)
        _ = try #require(extraPrefix.preview("Oh Hi", milliseconds: nil, in: shortStart))
        #expect(extraPrefix.verify(probedOhHi))
        _ = try #require(extraPrefix.advanceCaret(in: probedOhHi))
        #expect(extraPrefix.verify(markedOhHi))
        #expect(extraPrefix.finish(in: markedOhHi))
        let clippedAppended = DictationDraft.Field(document: document, before: "Oh Hi there ", selection: nil, after: nil)
        #expect(!extraPrefix.confirms("there ", in: clippedAppended, requireWholeText: false))
        #expect(!extraPrefix.confirms("there ", in: clippedAppended, requireWholeText: true))
        let cleanShort = DictationDraft.Field(document: document, before: "Hi there ", selection: nil, after: nil)
        #expect(extraPrefix.confirms("there ", in: cleanShort, requireWholeText: true))

        let liveExtraPrefix = DictationDraft(shortStart)
        _ = liveExtraPrefix.preview("Oh Hi friend", milliseconds: 0, in: shortStart)
        _ = try #require(liveExtraPrefix.preview("Oh Hi friend", milliseconds: 300, in: shortStart))
        #expect(liveExtraPrefix.verify(probedOhHi))
        _ = try #require(liveExtraPrefix.advanceCaret(in: probedOhHi))
        #expect(liveExtraPrefix.verify(markedOhHi))
        _ = try #require(liveExtraPrefix.preview("there", milliseconds: nil, in: markedOhHi))
        #expect(!liveExtraPrefix.verify(clippedAppended))
        #expect(!liveExtraPrefix.active)
        #expect(!liveExtraPrefix.finish(in: clippedAppended))

        // Initially empty field on a 32-char bounded host: once preview clipping is observed,
        // a 32-char final text with an empty prefix cannot prove the preview was replaced,
        // so Auto-Send (requireWholeText: true) must be blocked.
        let emptyStart = DictationDraft.Field(document: document, before: nil, selection: nil, after: nil)
        let clippedEmpty = DictationDraft(emptyStart)
        let longPreview = try #require(clippedEmpty.preview("Can we schedule a call tomorrow morning", milliseconds: nil, in: emptyStart))
        let clippedProbed = DictationDraft.Field(
            document: document,
            before: nil,
            selection: nil,
            after: String(longPreview.text.prefix(32))
        )
        #expect(clippedEmpty.verify(clippedProbed))
        _ = try #require(clippedEmpty.advanceCaret(in: clippedProbed))
        let clippedMarked = DictationDraft.Field(
            document: document,
            before: String(longPreview.text.suffix(32)),
            selection: nil,
            after: nil
        )
        #expect(clippedEmpty.verify(clippedMarked))
        #expect(clippedEmpty.finish(in: clippedMarked))
        let final32 = "Can we talk tomorrow at eleven? "
        #expect(final32.utf16.count == 32)
        let visible32 = DictationDraft.Field(document: document, before: final32, selection: nil, after: nil)
        #expect(!clippedEmpty.confirms(final32, in: visible32, requireWholeText: true))

        // By contrast, an unbounded empty field that never clipped still allows Auto-Send.
        let unboundedEmpty = DictationDraft(emptyStart)
        let fullPreview = try #require(unboundedEmpty.preview("Can we schedule a call tomorrow morning", milliseconds: nil, in: emptyStart))
        let fullProbed = DictationDraft.Field(document: document, before: nil, selection: nil, after: fullPreview.text)
        #expect(unboundedEmpty.verify(fullProbed))
        _ = try #require(unboundedEmpty.advanceCaret(in: fullProbed))
        let fullMarked = DictationDraft.Field(document: document, before: fullPreview.text, selection: nil, after: nil)
        #expect(unboundedEmpty.verify(fullMarked))
        #expect(unboundedEmpty.finish(in: fullMarked))
        #expect(unboundedEmpty.confirms(final32, in: visible32, requireWholeText: true))

        // After clipping is observed, even an equal-length prefix matching original.before
        // ("Hi " + preview "Can we schedule a call tomorrow morning Hi " + appended "Can we talk tomorrow at ten? "
        // clipped to 32 chars "Hi Can we talk tomorrow at ten? ") is ambiguous and must block Auto-Send.
        let clippedEqualPrefix = DictationDraft(shortStart)
        let clippedLong = try #require(
            clippedEqualPrefix.preview("Can we schedule a call tomorrow morning Hi", milliseconds: nil, in: shortStart)
        )
        let clippedLongProbed = DictationDraft.Field(
            document: document,
            before: "Hi ",
            selection: nil,
            after: String(clippedLong.text.prefix(32))
        )
        #expect(clippedEqualPrefix.verify(clippedLongProbed))
        _ = try #require(clippedEqualPrefix.advanceCaret(in: clippedLongProbed))
        let clippedLongMarked = DictationDraft.Field(
            document: document,
            before: String(("Hi " + clippedLong.text).suffix(32)),
            selection: nil,
            after: nil
        )
        #expect(clippedEqualPrefix.verify(clippedLongMarked))
        #expect(clippedEqualPrefix.finish(in: clippedLongMarked))
        let final29 = "Can we talk tomorrow at ten? "
        let visibleEqualPrefix = DictationDraft.Field(
            document: document,
            before: "Hi " + final29,
            selection: nil,
            after: nil
        )
        #expect(visibleEqualPrefix.before.utf16.count == 32)
        #expect(!clippedEqualPrefix.confirms(final29, in: visibleEqualPrefix, requireWholeText: false))
        #expect(!clippedEqualPrefix.confirms(final29, in: visibleEqualPrefix, requireWholeText: true))

        // Selection-reporting host where a user tap commits the preview while advanceCaret is pending
        // ("Hi " + preview "Oh Hi " + tap during advanceCaret -> final would clip at 32 chars):
        // standalone selectionDidChange during pending advanceCaret must immediately invalidate ownership.
        let tapDuringAdvance = DictationDraft(shortStart)
        let ohHi = try #require(tapDuringAdvance.preview("Oh Hi", milliseconds: nil, in: shortStart, now: t0))
        #expect(ohHi.text == "Oh Hi ")
        tapDuringAdvance.noteHostWillChange(isSelection: true)
        tapDuringAdvance.noteHostWillChange(isSelection: false)
        #expect(tapDuringAdvance.noteHostChange(isSelection: false, in: probedOhHi, now: t0 + .milliseconds(5)))
        #expect(tapDuringAdvance.noteHostChange(isSelection: true, in: probedOhHi, now: t0 + .milliseconds(6)))
        _ = try #require(tapDuringAdvance.advanceCaret(in: probedOhHi, now: t0 + .milliseconds(10)))
        // User taps end of "Oh Hi " (selectionWillChange + selectionDidChange without textWillChange).
        tapDuringAdvance.noteHostWillChange(isSelection: true)
        #expect(!tapDuringAdvance.noteHostChange(isSelection: true, in: markedOhHi, now: t0 + .milliseconds(12)))
        #expect(!tapDuringAdvance.active)
        #expect(!tapDuringAdvance.finish(in: markedOhHi, now: t0 + .milliseconds(15)))

        // Even if polling runs between a standalone tap's selectionWillChange and selectionDidChange
        // (without textWillChange), polling must NOT confirm or preserve a selection allowance, and
        // calling finish() before selectionDidChange must fail.
        let polledTapDuringAdvance = DictationDraft(shortStart)
        _ = try #require(polledTapDuringAdvance.preview("Oh Hi", milliseconds: nil, in: shortStart, now: t0))
        polledTapDuringAdvance.noteHostWillChange(isSelection: true)
        polledTapDuringAdvance.noteHostWillChange(isSelection: false)
        #expect(polledTapDuringAdvance.noteHostChange(isSelection: false, in: probedOhHi, now: t0 + .milliseconds(5)))
        #expect(polledTapDuringAdvance.noteHostChange(isSelection: true, in: probedOhHi, now: t0 + .milliseconds(6)))
        _ = try #require(polledTapDuringAdvance.advanceCaret(in: probedOhHi, now: t0 + .milliseconds(10)))
        polledTapDuringAdvance.noteHostWillChange(isSelection: true)
        #expect(!polledTapDuringAdvance.verify(markedOhHi, now: t0 + .milliseconds(11)))
        #expect(!polledTapDuringAdvance.noteHostChange(isSelection: true, in: markedOhHi, now: t0 + .milliseconds(12)))
        #expect(!polledTapDuringAdvance.active)
        #expect(!polledTapDuringAdvance.finish(in: markedOhHi, now: t0 + .milliseconds(15)))

        // Final delivery arriving after selectionWillChange + polling, BEFORE selectionDidChange:
        // finish() must reject because the selection change is still unresolved.
        let finishBeforeSelectionDidChange = DictationDraft(shortStart)
        _ = try #require(finishBeforeSelectionDidChange.preview("Oh Hi", milliseconds: nil, in: shortStart, now: t0))
        finishBeforeSelectionDidChange.noteHostWillChange(isSelection: true)
        finishBeforeSelectionDidChange.noteHostWillChange(isSelection: false)
        #expect(finishBeforeSelectionDidChange.noteHostChange(isSelection: false, in: probedOhHi, now: t0 + .milliseconds(5)))
        #expect(finishBeforeSelectionDidChange.noteHostChange(isSelection: true, in: probedOhHi, now: t0 + .milliseconds(6)))
        _ = try #require(finishBeforeSelectionDidChange.advanceCaret(in: probedOhHi, now: t0 + .milliseconds(10)))
        finishBeforeSelectionDidChange.noteHostWillChange(isSelection: true)
        #expect(!finishBeforeSelectionDidChange.verify(markedOhHi, now: t0 + .milliseconds(11)))
        #expect(!finishBeforeSelectionDidChange.finish(in: markedOhHi, now: t0 + .milliseconds(12)))
        #expect(!finishBeforeSelectionDidChange.active)

        // Overlapping selection changes: probe opens selectionWillChange, probe textDidChange
        // defers advanceCaret while selection is open, a second standalone selectionWillChange opens,
        // probe's first selectionDidChange closes -> the second change stays unresolved, blocking
        // advanceCaret, polling, and finish(), and the second selectionDidChange invalidates.
        let overlapping = DictationDraft(shortStart)
        _ = try #require(overlapping.preview("Oh Hi", milliseconds: nil, in: shortStart, now: t0))
        overlapping.noteHostWillChange(isSelection: true)
        overlapping.noteHostWillChange(isSelection: false)
        #expect(overlapping.noteHostChange(isSelection: false, in: probedOhHi, now: t0 + .milliseconds(5)))
        #expect(overlapping.advanceCaret(in: probedOhHi, now: t0 + .milliseconds(5)) == nil)
        // Second (standalone tap) selectionWillChange begins while probe's selection change is still open.
        overlapping.noteHostWillChange(isSelection: true)
        // First (probe's) selectionDidChange closes.
        #expect(overlapping.noteHostChange(isSelection: true, in: probedOhHi, now: t0 + .milliseconds(6)))
        // Second selection change is still unresolved: advanceCaret, polling, and finish() must all fail.
        #expect(overlapping.advanceCaret(in: probedOhHi, now: t0 + .milliseconds(6)) == nil)
        #expect(!overlapping.verify(probedOhHi, now: t0 + .milliseconds(7)))
        #expect(!overlapping.noteHostChange(isSelection: true, in: probedOhHi, now: t0 + .milliseconds(7)))
        #expect(!overlapping.active)
        #expect(!overlapping.finish(in: probedOhHi, now: t0 + .milliseconds(8)))

        // Single-use selection allowance per pending write: after advanceCaret consumes its paired
        // selectionDidChange (Order B) and BEFORE textDidChange arrives, a second selection pair
        // from a user tap must NOT reuse pendingTextBracketed to grant a fresh allowance.
        let secondTapBeforeText = DictationDraft(shortStart)
        _ = try #require(secondTapBeforeText.preview("Oh Hi", milliseconds: nil, in: shortStart, now: t0))
        secondTapBeforeText.noteHostWillChange(isSelection: true)
        secondTapBeforeText.noteHostWillChange(isSelection: false)
        #expect(secondTapBeforeText.noteHostChange(isSelection: false, in: probedOhHi, now: t0 + .milliseconds(5)))
        #expect(secondTapBeforeText.noteHostChange(isSelection: true, in: probedOhHi, now: t0 + .milliseconds(6)))
        _ = try #require(secondTapBeforeText.advanceCaret(in: probedOhHi, now: t0 + .milliseconds(10)))
        secondTapBeforeText.noteHostWillChange(isSelection: true)
        secondTapBeforeText.noteHostWillChange(isSelection: false)
        // Expected selectionDidChange arrives and consumes the single allowance for this write.
        #expect(!secondTapBeforeText.noteHostChange(isSelection: true, in: markedOhHi, now: t0 + .milliseconds(12)))
        #expect(secondTapBeforeText.active)
        #expect(secondTapBeforeText.pending)
        // Before textDidChange arrives, user taps the preview's end (second selectionWillChange + selectionDidChange).
        secondTapBeforeText.noteHostWillChange(isSelection: true)
        #expect(!secondTapBeforeText.verify(markedOhHi, now: t0 + .milliseconds(13)))
        #expect(!secondTapBeforeText.noteHostChange(isSelection: true, in: markedOhHi, now: t0 + .milliseconds(14)))
        #expect(!secondTapBeforeText.active)
        #expect(!secondTapBeforeText.verify(markedOhHi, now: t0 + .milliseconds(15)))
        #expect(!secondTapBeforeText.finish(in: markedOhHi, now: t0 + .milliseconds(16)))

        // Ambiguous first-tap order: advanceCaret opens textWillChange only, then user taps the
        // preview's end (selectionWillChange + selectionDidChange) before textDidChange arrives.
        // The tap must NOT receive a selection allowance, and delayed textDidChange cannot confirm.
        let tapAfterTextWillChange = DictationDraft(shortStart)
        _ = try #require(tapAfterTextWillChange.preview("Oh Hi", milliseconds: nil, in: shortStart, now: t0))
        tapAfterTextWillChange.noteHostWillChange(isSelection: true)
        tapAfterTextWillChange.noteHostWillChange(isSelection: false)
        #expect(tapAfterTextWillChange.noteHostChange(isSelection: false, in: probedOhHi, now: t0 + .milliseconds(5)))
        #expect(tapAfterTextWillChange.noteHostChange(isSelection: true, in: probedOhHi, now: t0 + .milliseconds(6)))
        _ = try #require(tapAfterTextWillChange.advanceCaret(in: probedOhHi, now: t0 + .milliseconds(10)))
        tapAfterTextWillChange.noteHostWillChange(isSelection: false)
        // User tap arrives before textDidChange.
        tapAfterTextWillChange.noteHostWillChange(isSelection: true)
        #expect(!tapAfterTextWillChange.verify(markedOhHi, now: t0 + .milliseconds(11)))
        #expect(!tapAfterTextWillChange.noteHostChange(isSelection: true, in: markedOhHi, now: t0 + .milliseconds(12)))
        #expect(!tapAfterTextWillChange.active)
        // Delayed textDidChange cannot resurrect ownership.
        #expect(!tapAfterTextWillChange.noteHostChange(isSelection: false, in: markedOhHi, now: t0 + .milliseconds(13)))
        #expect(!tapAfterTextWillChange.finish(in: markedOhHi, now: t0 + .milliseconds(15)))

        // Same callback-order protection during the initial `(0, 0)` probe: if textWillChange
        // opens first and a user taps the beginning of the preview (selectionWillChange +
        // selectionDidChange) before textDidChange arrives, the probe must invalidate immediately
        // and refuse advanceCaret / subsequent writes.
        let probeTapAfterTextWillChange = DictationDraft(shortStart)
        _ = try #require(probeTapAfterTextWillChange.preview("Oh Hi", milliseconds: nil, in: shortStart, now: t0))
        probeTapAfterTextWillChange.noteHostWillChange(isSelection: false)
        probeTapAfterTextWillChange.noteHostWillChange(isSelection: true)
        #expect(!probeTapAfterTextWillChange.verify(probedOhHi, now: t0 + .milliseconds(4)))
        #expect(!probeTapAfterTextWillChange.noteHostChange(isSelection: true, in: probedOhHi, now: t0 + .milliseconds(5)))
        #expect(!probeTapAfterTextWillChange.active)
        #expect(!probeTapAfterTextWillChange.noteHostChange(isSelection: false, in: probedOhHi, now: t0 + .milliseconds(6)))
        #expect(probeTapAfterTextWillChange.advanceCaret(in: probedOhHi, now: t0 + .milliseconds(7)) == nil)

        // Cancel must also reject restoration while an untrusted selectionWillChange is unresolved,
        // preventing the original selection from being written beside a committed preview.
        let cancelDuringTap = DictationDraft(field("old"))
        let cFirst = try #require(cancelDuringTap.preview("Hello", milliseconds: nil, in: field("old"), now: t0))
        #expect(cancelDuringTap.noteHostChange(isSelection: false, in: probed(cFirst.text), now: t0 + .milliseconds(5)))
        _ = try #require(cancelDuringTap.advanceCaret(in: probed(cFirst.text), now: t0 + .milliseconds(5)))
        #expect(cancelDuringTap.noteHostChange(isSelection: false, in: marked(cFirst.text), now: t0 + .milliseconds(10)))
        cancelDuringTap.noteHostWillChange(isSelection: true)
        #expect(!cancelDuringTap.verify(marked(cFirst.text), now: t0 + .milliseconds(12)))
        #expect(cancelDuringTap.cancel(in: marked(cFirst.text)) == nil)
        #expect(!cancelDuringTap.active)
    }

    @Test func pollingConfirmingSelectionHostDoesNotDoubleCountAndRejectsQuickTap() throws {
        let t0 = ContinuousClock.now
        let draft = DictationDraft(field())
        let first = try #require(draft.preview("Hello", milliseconds: nil, in: field(), now: t0))
        // Host reports selection changes during the initial probe.
        draft.noteHostWillChange(isSelection: true)
        draft.noteHostWillChange(isSelection: false)
        #expect(draft.noteHostChange(isSelection: false, in: probed(first.text), now: t0 + .milliseconds(5)))
        #expect(draft.noteHostChange(isSelection: true, in: probed(first.text), now: t0 + .milliseconds(6)))

        // Advance caret; legitimate UIKit batch opens both selectionWillChange and textWillChange,
        // then polling confirms before selectionDidChange and textDidChange arrive.
        _ = try #require(draft.advanceCaret(in: probed(first.text), now: t0 + .milliseconds(10)))
        draft.noteHostWillChange(isSelection: true)
        draft.noteHostWillChange(isSelection: false)
        #expect(draft.verify(marked(first.text), now: t0 + .milliseconds(12)))
        #expect(draft.active)
        // Host's real selectionDidChange and textDidChange arrive and consume the single allowance.
        #expect(draft.noteHostChange(isSelection: true, in: marked(first.text), now: t0 + .milliseconds(15)))
        #expect(draft.noteHostChange(isSelection: false, in: marked(first.text), now: t0 + .milliseconds(16)))
        #expect(draft.active)
        // A user tap 5 ms later (still within 25 ms) must immediately invalidate and block finish().
        #expect(!draft.noteHostChange(isSelection: true, in: marked(first.text), now: t0 + .milliseconds(20)))
        #expect(!draft.active)
        #expect(!draft.finish(in: marked(first.text), now: t0 + .milliseconds(25)))

        // If the host reports selection during probe but skips it during caret advancement,
        // polling must NOT create a speculative selection allowance that accepts a user tap 5 ms later.
        let skipped = DictationDraft(field())
        let sFirst = try #require(skipped.preview("Hello", milliseconds: nil, in: field(), now: t0))
        skipped.noteHostWillChange(isSelection: true)
        skipped.noteHostWillChange(isSelection: false)
        #expect(skipped.noteHostChange(isSelection: false, in: probed(sFirst.text), now: t0 + .milliseconds(5)))
        #expect(skipped.noteHostChange(isSelection: true, in: probed(sFirst.text), now: t0 + .milliseconds(6)))
        _ = try #require(skipped.advanceCaret(in: probed(sFirst.text), now: t0 + .milliseconds(10)))
        #expect(skipped.verify(marked(sFirst.text), now: t0 + .milliseconds(12)))
        #expect(!skipped.noteHostChange(isSelection: true, in: marked(sFirst.text), now: t0 + .milliseconds(17)))
        #expect(!skipped.active)
        #expect(!skipped.finish(in: marked(sFirst.text), now: t0 + .milliseconds(20)))
    }

    @Test func pollingConfirmingBeforeDelayedTextCallbackKeepsDraftActive() throws {
        let t0 = ContinuousClock.now
        let draft = DictationDraft(field())
        let first = try #require(draft.preview("Hello", milliseconds: nil, in: field(), now: t0))
        // Probe confirmed via textDidChange only.
        #expect(draft.noteHostChange(isSelection: false, in: probed(first.text), now: t0 + .milliseconds(5)))
        _ = try #require(draft.advanceCaret(in: probed(first.text), now: t0 + .milliseconds(5)))
        // Polling (reconcile -> checkDraft -> verify) sees the updated proxy before textDidChange arrives.
        #expect(draft.verify(marked(first.text), now: t0 + .milliseconds(10)))
        #expect(draft.active)
        #expect(!draft.pending)
        // Delayed textDidChange from advanceCaret arrives 60 ms later: must be accepted as echo.
        #expect(draft.noteHostChange(isSelection: false, in: marked(first.text), now: t0 + .milliseconds(70)))
        #expect(draft.active)
        // A second unexpected textDidChange or any selectionDidChange still invalidates immediately.
        #expect(draft.finish(in: marked(first.text), now: t0 + .milliseconds(100)))
        #expect(draft.confirms(first.text, in: marked(first.text), requireWholeText: true))

        // Polling confirming the probe itself -> synchronous advanceCaret -> both delayed textDidChange callbacks arrive.
        let polledProbe = DictationDraft(field())
        let pFirst = try #require(polledProbe.preview("Hello", milliseconds: nil, in: field(), now: t0))
        #expect(polledProbe.verify(probed(pFirst.text), now: t0 + .milliseconds(5)))
        _ = try #require(polledProbe.advanceCaret(in: probed(pFirst.text), now: t0 + .milliseconds(5)))
        // Delayed probe textDidChange arrives after proxy already moved to marked; then advance's textDidChange arrives.
        #expect(polledProbe.noteHostChange(isSelection: false, in: marked(pFirst.text), now: t0 + .milliseconds(12)))
        #expect(polledProbe.noteHostChange(isSelection: false, in: marked(pFirst.text), now: t0 + .milliseconds(25)))
        #expect(polledProbe.active)
        #expect(!polledProbe.noteHostChange(isSelection: true, in: marked(pFirst.text), now: t0 + .milliseconds(30)))
        #expect(!polledProbe.active)
    }

    @Test func textOnlyHostEarlyTapAndAppendedFinalNeverDuplicateOrAutoSend() throws {
        let t0 = ContinuousClock.now
        let start = DictationDraft.Field(document: document, before: "Hi ", selection: nil, after: nil)
        for tapDelay in [10, 90] {
            let draft = DictationDraft(start)
            _ = draft.preview("Hi again", milliseconds: 0, in: start, now: t0)
            let first = try #require(draft.preview("Hi again", milliseconds: 300, in: start, now: t0 + .milliseconds(300)))
            #expect(first.text == "Hi ")
            let probedHi = DictationDraft.Field(document: document, before: "Hi ", selection: nil, after: "Hi ")
            // Host sends ONLY textDidChange (no selectionWillChange / selectionDidChange).
            #expect(draft.noteHostChange(isSelection: false, in: probedHi, now: t0 + .milliseconds(305)))
            _ = try #require(draft.advanceCaret(in: probedHi, now: t0 + .milliseconds(305)))
            let markedHi = DictationDraft.Field(document: document, before: "Hi Hi ", selection: nil, after: nil)
            #expect(draft.noteHostChange(isSelection: false, in: markedHi, now: t0 + .milliseconds(310)))
            #expect(draft.active)

            // User taps the end of the preview shortly after confirmation; draft must lose ownership immediately.
            #expect(!draft.noteHostChange(isSelection: true, in: markedHi, now: t0 + .milliseconds(310 + tapDelay)))
            #expect(!draft.active)
            #expect(!draft.finish(in: markedHi, now: t0 + .milliseconds(320 + tapDelay)))
        }

        // Defense in depth: even if final text is appended after an unreplaced preview matching original.before,
        // readback must reject the duplicated field and never authorize Send.
        let appendCheck = DictationDraft(start)
        _ = appendCheck.preview("Hi again", milliseconds: 0, in: start)
        let first = try #require(appendCheck.preview("Hi again", milliseconds: 300, in: start))
        #expect(first.text == "Hi ")
        let probedHi = DictationDraft.Field(document: document, before: "Hi ", selection: nil, after: "Hi ")
        #expect(appendCheck.verify(probedHi))
        _ = try #require(appendCheck.advanceCaret(in: probedHi))
        let markedHi = DictationDraft.Field(document: document, before: "Hi Hi ", selection: nil, after: nil)
        #expect(appendCheck.verify(markedHi))
        #expect(appendCheck.finish(in: markedHi))

        let duplicated = DictationDraft.Field(document: document, before: "Hi Hi Hi there ", selection: nil, after: nil)
        #expect(!appendCheck.confirms("Hi there ", in: duplicated, requireWholeText: false))
        #expect(!appendCheck.confirms("Hi there ", in: duplicated, requireWholeText: true))

        let replaced = DictationDraft.Field(document: document, before: "Hi Hi there ", selection: nil, after: nil)
        #expect(appendCheck.confirms("Hi there ", in: replaced, requireWholeText: true))

        // Live preview verification also rejects an appended preview when shown matches original.before.
        let liveAppend = DictationDraft(start)
        _ = liveAppend.preview("Hi again", milliseconds: 0, in: start)
        _ = try #require(liveAppend.preview("Hi again", milliseconds: 300, in: start))
        #expect(liveAppend.verify(probedHi))
        _ = try #require(liveAppend.advanceCaret(in: probedHi))
        #expect(liveAppend.verify(markedHi))
        _ = try #require(liveAppend.preview("Hi there", milliseconds: nil, in: markedHi))
        #expect(!liveAppend.verify(duplicated))
        #expect(!liveAppend.active)
    }

    @Test func cursorTapDuringCaretAdvanceDoesNotPoisonDocumentAsNonMarking() throws {
        let draft = DictationDraft(field())
        let first = try #require(draft.preview("Hello", milliseconds: nil, in: field()))
        #expect(draft.verify(probed(first.text)))
        _ = try #require(draft.advanceCaret(in: probed(first.text)))
        // User taps into another document while advanceCaret is in flight.
        let other = DictationDraft.Field(document: UUID(), before: "elsewhere", selection: nil, after: nil)
        #expect(!draft.verify(other))
        #expect(!draft.active)
        #expect(!draft.hostRejectedMarking)

        // By contrast, a host that duplicates text when advancing is marked as non-marking.
        let dup = DictationDraft(field())
        let dupFirst = try #require(dup.preview("Hello", milliseconds: nil, in: field()))
        #expect(dup.verify(probed(dupFirst.text)))
        _ = try #require(dup.advanceCaret(in: probed(dupFirst.text)))
        let duplicated = DictationDraft.Field(document: document, before: "Hello " + dupFirst.text, selection: nil, after: dupFirst.text + " tomorrow")
        #expect(!dup.verify(duplicated))
        #expect(!dup.active)
        #expect(dup.hostRejectedMarking)
    }

    @Test func fixedContextWindowTracksGrowingPreviewAndRejectsDuplication() throws {
        let prefix = "012345678901234567890123456789"
        let start = DictationDraft.Field(document: document, before: prefix, selection: nil, after: nil)
        let draft = DictationDraft(start)
        _ = draft.preview("first second third", milliseconds: 0, in: start)
        let first = try #require(draft.preview("first second third", milliseconds: 300, in: start))
        let probedFirst = DictationDraft.Field(document: document, before: prefix, selection: nil, after: first.text)
        #expect(draft.verify(probedFirst))
        _ = try #require(draft.advanceCaret(in: probedFirst))
        let clippedFirst = DictationDraft.Field(
            document: document,
            before: String((prefix + first.text).suffix(prefix.count)),
            selection: nil,
            after: nil
        )
        #expect(draft.verify(clippedFirst))
        let second = try #require(draft.preview("first second third", milliseconds: nil, in: clippedFirst))
        let clippedSecond = DictationDraft.Field(
            document: document,
            before: String((prefix + second.text).suffix(prefix.count)),
            selection: nil,
            after: nil
        )
        #expect(draft.verify(clippedSecond))
        let duplicated = DictationDraft.Field(
            document: document,
            before: String((prefix + first.text + second.text).suffix(prefix.count)),
            selection: nil,
            after: nil
        )
        #expect(!draft.verify(duplicated))
    }

    @Test func cancelRestoresOnlyTheOriginalSelection() throws {
        let draft = DictationDraft(field("🤝"))
        let raw = try #require(draft.preview("Hello", milliseconds: nil, in: field("🤝")))
        #expect(draft.verify(probed(raw.text)))
        _ = try #require(draft.advanceCaret(in: probed(raw.text)))
        #expect(draft.cancel(in: marked(raw.text)) == "🤝")
        #expect(!draft.finish(in: marked(raw.text)))

        let emptyStart = DictationDraft(field())
        let emptyRaw = try #require(emptyStart.preview("Hello", milliseconds: nil, in: field()))
        #expect(emptyStart.cancel(in: probed(emptyRaw.text)) == "")
    }

    @Test func staleProxySnapshotDoesNotInvalidateAnIncomingMark() throws {
        let draft = DictationDraft(field())
        let raw = try #require(draft.preview("raw", milliseconds: nil, in: field()))
        #expect(!draft.verify(field()))
        #expect(draft.pending)
        #expect(draft.preview("more", milliseconds: nil, in: field()) == nil)
        #expect(draft.verify(probed(raw.text)))
        _ = try #require(draft.advanceCaret(in: probed(raw.text)))
        #expect(draft.finish(in: marked(raw.text)))
        #expect(draft.awaitingCommit(for: "clean", in: marked(raw.text)))
        #expect(!draft.awaitingCommit(for: raw.text, in: marked(raw.text)))
    }

    @Test func ignoredFirstMarkOnlyFallsBackAtTheUnchangedOriginal() throws {
        for current in [field("old"), field("typed")] {
            let draft = DictationDraft(field("old"))
            _ = try #require(draft.preview("raw", milliseconds: nil, in: field("old")))
            draft.retirePendingMark(in: current)
            let inserted = draft.finish(in: current)
            #expect(draft.firstConfirmedAt == nil)
            #expect(inserted == (current == field("old")))
            if inserted { #expect(!draft.marked) }
        }
    }

    @Test func boundedContextConfirmsInsertionButNeverSendsAnUnverifiedPrefix() {
        let draft = DictationDraft(field())
        let lastLine = DictationDraft.Field(document: document, before: "second", selection: nil, after: " tomorrow")
        #expect(draft.confirms("first\nsecond", in: lastLine))
        #expect(!draft.confirms("first\nsecond", in: lastLine, requireWholeText: true))
        #expect(draft.confirms("second", in: lastLine, requireWholeText: true))
        #expect(!draft.confirms("unrelated", in: lastLine))
    }

    @Test func disappearanceRestoresInFlightMarksOnlyAtKnownStates() throws {
        let first = DictationDraft(field("original"))
        _ = try #require(first.preview("raw", milliseconds: nil, in: field("original")))
        #expect(first.cancel(in: field("original")) == "original")
        #expect(first.cancel(in: field("original")) == nil)

        for changed in [false, true] {
            let draft = DictationDraft(field("original"))
            let old = try #require(draft.preview("early", milliseconds: nil, in: field("original")))
            #expect(draft.verify(probed(old.text)))
            _ = try #require(draft.advanceCaret(in: probed(old.text)))
            _ = try #require(draft.preview("later", milliseconds: nil, in: marked(old.text)))
            let restored = draft.cancel(in: marked(changed ? "user edit" : old.text))
            #expect(restored == (changed ? nil : "original"))
        }
    }

    @Test func confirmsWholeOrClippedHostWindowsWithoutSendingPartialText() throws {
        let start = DictationDraft.Field(document: document, before: "Hi Sam.", selection: nil, after: nil)
        let draft = DictationDraft(start)
        _ = try #require(draft.preview("preview", milliseconds: nil, in: start))
        for (text, before) in [(" See you.", "See you."), ("Hello\nworld", "\nworld"), ("Hello\n", "\n"), ("Hello\n", "")] {
            let current = DictationDraft.Field(document: document, before: before, selection: nil, after: nil)
            #expect(draft.confirms(text, in: current))
            #expect(!draft.confirms(text, in: current, requireWholeText: true))
        }
        let expanded = DictationDraft.Field(document: document, before: "Earlier. Hi Sam. See you.", selection: nil, after: nil)
        #expect(draft.confirms(" See you.", in: expanded, requireWholeText: true))
        let edited = DictationDraft.Field(document: document, before: "Earlier. Hi Ann. See you.", selection: nil, after: nil)
        #expect(!draft.confirms(" See you.", in: edited))
    }

    @Test func currentLineReadbackAfterNewlineKeepsDraftActive() throws {
        let start = DictationDraft.Field(document: document, before: "First paragraph\n", selection: nil, after: nil)
        let draft = DictationDraft(start)
        let first = try #require(draft.preview("Hi", milliseconds: nil, in: start))
        let probedLine = DictationDraft.Field(document: document, before: "First paragraph\n", selection: nil, after: first.text)
        #expect(draft.verify(probedLine))
        _ = try #require(draft.advanceCaret(in: probedLine))
        // Host returns only the current line after the newline, shorter than original.before.
        let currentLine = DictationDraft.Field(document: document, before: first.text, selection: nil, after: nil)
        #expect(draft.verify(currentLine))
        #expect(draft.active)
        #expect(draft.finish(in: currentLine))
    }

    @Test func cloudDeltasCannotBecomeFinalByAccident() throws {
        var live = LiveTranscript()
        _ = try live.update(["type": "conversation.item.input_audio_transcription.delta", "delta": "Try Open"], provider: .openai, ended: false)
        #expect(live.preview == "Try Open")
        #expect(live.text.isEmpty)
        _ = try live.update(["type": "conversation.item.input_audio_transcription.completed", "transcript": "Try OpenWhispr"], provider: .openai, ended: true)
        #expect(live.preview == live.text)
    }
}

import Foundation
import Testing
@testable import TalkMateCore

@Suite("DictationUndo")
struct DictationUndoTests {
    private let document = UUID()

    /// Applies `plan` to a UTF-16 cursor buffer the same way `UITextDocumentProxy` does:
    /// `adjustTextPosition` moves by UTF-16 code units, `deleteBackward` deletes whole `Character`s.
    private func apply(_ plan: DictationUndo.Plan, before: String, after: String) -> (before: String, after: String) {
        let full = before + after
        let utf16 = full.utf16
        let startOffset = before.utf16.count
        let endOffset = startOffset + plan.toEnd
        let endIndex = utf16.index(utf16.startIndex, offsetBy: endOffset)
        var head = String(full[..<endIndex])
        let tail = String(full[endIndex...])
        head.removeLast(plan.delete)
        let afterDelete = head + tail
        let afterUTF16 = afterDelete.utf16
        let finalOffset = head.utf16.count + plan.back
        let finalIndex = afterUTF16.index(afterUTF16.startIndex, offsetBy: finalOffset)
        return (String(afterDelete[..<finalIndex]), String(afterDelete[finalIndex...]))
    }

    @Test func undoesDictationAtCursorAndWhenTruncatedByHost() {
        let undo = DictationUndo(text: " Meet at noon.", before: "Hi.", after: "", documentID: document)
        let direct = undo.plan(before: "Hi. Meet at noon.", after: "", selected: nil, documentID: document)
        #expect(direct == DictationUndo.Plan(toEnd: 0, delete: 14, back: 0))
        if let direct {
            let result = apply(direct, before: "Hi. Meet at noon.", after: "")
            #expect(result.before == "Hi.")
            #expect(result.after == "")
        }

        // Fast path handles a long dictation whose head was cut off by the host's context window.
        let docID = UUID()
        let longText = " This is a very long dictation that exceeds the host context window cleanly."
        let longUndo = DictationUndo(text: longText, before: "Note:", after: " End", documentID: docID)
        let truncated = longUndo.resolvePlan(
            before: "dictation that exceeds the host context window cleanly.",
            after: " End",
            selected: nil,
            documentID: docID
        )
        #expect(truncated == DictationUndo.Plan(toEnd: 0, delete: longText.count, back: 0))

        // Short suffixes or a different field must never trigger full-length deletion.
        #expect(longUndo.resolvePlan(before: "cleanly.", after: " End", selected: nil, documentID: docID) == nil)
        #expect(longUndo.resolvePlan(
            before: "dictation that exceeds the host context window cleanly.",
            after: " End",
            selected: nil,
            documentID: UUID()
        ) == nil)

        // Multi-line Spoken Formatting dictations work when the host reports only the current line.
        let multiLine = DictationUndo(text: "Hello\n\nSecond line", before: "", after: "", documentID: docID)
        #expect(
            multiLine.resolvePlan(before: "Second line", after: "", selected: nil, documentID: docID)
                == DictationUndo.Plan(toEnd: 0, delete: multiLine.text.count, back: 0)
        )
        let trailingBreak = DictationUndo(text: "Hello\n", before: "", after: "", documentID: docID)
        #expect(
            trailingBreak.resolvePlan(before: "", after: "", selected: nil, documentID: docID)
                == DictationUndo.Plan(toEnd: 0, delete: trailingBreak.text.count, back: 0)
        )
    }

    @Test func truncatedUndoRequiresAnUnmovedCursorAndTheOriginalField() {
        let tail = String(repeating: "a", count: 32)
        for (text, suffix) in [("First\nLast", "Last"), ("First\n", ""), ("Prefix " + tail, tail)] {
            var undo = DictationUndo(text: text, before: "", after: "", documentID: document)
            #expect(undo.resolvePlan(before: suffix, after: "", selected: nil, documentID: nil) == nil)
            #expect(undo.resolvePlan(before: suffix, after: "", selected: nil, documentID: document)?.delete == text.count)
            undo.noteCursorMovement()
            #expect(undo.resolvePlan(before: suffix, after: "", selected: nil, documentID: document) == nil)
            #expect(undo.resolvePlan(before: text, after: "", selected: nil, documentID: document)?.delete == text.count)
            #expect(undo.resolvePlan(before: text, after: "", selected: nil, documentID: nil) == nil)
        }
    }

    @Test func undoesDictationAfterCursorMovesInsideBeforeOrAfter() {
        let undo = DictationUndo(text: " Meet at noon.", before: "Hi.", after: " Thanks.", documentID: document)

        // Cursor moved inside the dictation.
        let inside = undo.plan(before: "Hi. Meet ", after: "at noon. Thanks.", selected: nil, documentID: document)
        #expect(inside == DictationUndo.Plan(toEnd: 8, delete: 14, back: 0))
        if let inside {
            let result = apply(inside, before: "Hi. Meet ", after: "at noon. Thanks.")
            #expect(result.before == "Hi.")
            #expect(result.after == " Thanks.")
        }

        // Cursor moved before the dictation.
        let beforePlan = undo.plan(before: "H", after: "i. Meet at noon. Thanks.", selected: nil, documentID: document)
        #expect(beforePlan == DictationUndo.Plan(toEnd: 16, delete: 14, back: -2))
        if let beforePlan {
            let result = apply(beforePlan, before: "H", after: "i. Meet at noon. Thanks.")
            #expect(result.before == "H")
            #expect(result.after == "i. Thanks.")
        }

        // Cursor moved after the dictation.
        let afterPlan = undo.plan(before: "Hi. Meet at noon. Than", after: "ks.", selected: nil, documentID: document)
        #expect(afterPlan == DictationUndo.Plan(toEnd: -5, delete: 14, back: 5))
        if let afterPlan {
            let result = apply(afterPlan, before: "Hi. Meet at noon. Than", after: "ks.")
            #expect(result.before == "Hi. Than")
            #expect(result.after == "ks.")
        }
    }

    @Test func measuresMovesInUTF16AndDeletesInCharactersForEmoji() {
        let undo = DictationUndo(text: " Ok 👍🏽", before: "Hi", after: "", documentID: document)
        // "👍🏽" is 1 Character (5 total in " Ok 👍🏽") but 4 UTF-16 code units (8 total in " Ok 👍🏽").
        let beforePlan = undo.plan(before: "H", after: "i Ok 👍🏽", selected: nil, documentID: document)
        #expect(beforePlan == DictationUndo.Plan(toEnd: 9, delete: 5, back: -1))
        if let beforePlan {
            let result = apply(beforePlan, before: "H", after: "i Ok 👍🏽")
            #expect(result.before == "H")
            #expect(result.after == "i")
        }

        let afterPlan = undo.plan(before: "Hi Ok 👍🏽 and", after: "", selected: nil, documentID: document)
        #expect(afterPlan == DictationUndo.Plan(toEnd: -4, delete: 5, back: 4))
        if let afterPlan {
            let result = apply(afterPlan, before: "Hi Ok 👍🏽 and", after: "")
            #expect(result.before == "Hi and")
            #expect(result.after == "")
        }
    }

    @Test func handlesHostOmittingLeadingSpaceOfSentence() {
        let sentence = DictationUndo(text: " See you at ten.", before: "Hi Sam.", after: "", documentID: document)
        // Host shows only the current sentence without its leading space: Undo still removes all 16 chars.
        #expect(
            sentence.plan(before: "See you ", after: "at ten.", selected: nil, documentID: document)
                == DictationUndo.Plan(toEnd: 7, delete: 16, back: 0)
        )
        // Refuses when the sentence itself is cut short or preceded by different text.
        #expect(sentence.plan(before: "you ", after: "at ten.", selected: nil, documentID: document) == nil)
        #expect(sentence.plan(before: "Ok. See you ", after: "at ten.", selected: nil, documentID: document) == nil)
    }

    @Test func refusesSelectionAmbiguousMatchAndChangedAnchors() {
        let undo = DictationUndo(text: " Ok 👍🏽", before: "Hi", after: "!", documentID: document)
        #expect(undo.plan(before: "H", after: "i Ok 👍🏽!", selected: "i", documentID: document) == nil)
        #expect(undo.resolvePlan(before: "Hi Ok 👍🏽", after: "!", selected: "!", documentID: document) == nil)

        // Changed anchor before or after dictation.
        #expect(undo.plan(before: "Bye Ok", after: " 👍🏽!", selected: nil, documentID: document) == nil)
        #expect(undo.plan(before: "Hi Ok 👍🏽", after: "?", selected: nil, documentID: document) == nil)

        // Ambiguous match (dictation appears twice in the window).
        let repeated = DictationUndo(text: "ok", before: "ok ", after: "", documentID: document)
        #expect(repeated.plan(before: "ok ", after: "ok", selected: nil, documentID: document) == nil)

        // Empty dictation cannot be undone.
        let empty = DictationUndo(text: "", before: "Hi", after: "", documentID: document)
        #expect(empty.plan(before: "Hi", after: "", selected: nil, documentID: document) == nil)
        #expect(empty.resolvePlan(before: "Hi", after: "", selected: nil, documentID: document) == nil)
    }

    @Test func dictationEditWatchCancelDropsTrackedDictationWithoutSettling() {
        var watch = DictationEditWatch()
        let first = watch.willInsert("Meet at noon.", document: document, before: "Hi. ", after: "", now: 100)
        #expect(first == nil)

        // User partially edits, then Undo dictation cancels the watch.
        _ = watch.observe(document: document, eligible: true, now: 101, before: "Hi. Meet at two.", after: "")
        watch.cancel()

        // Subsequent observation and finish must not settle an edit from the undone dictation.
        #expect(watch.observe(document: document, eligible: true, now: 200, before: "Hi. ", after: "") == nil)
        #expect(watch.finish() == nil)
    }
}

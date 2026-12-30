import CoreGraphics
import Foundation
import Testing
@testable import TalkMateCore

private func qwertyLayout() -> LetterLayout {
    let pitch = CGSize(width: 39, height: 54)
    let stagger: [CGFloat] = [0.5, 1.0, 2.0]
    var keys: [LetterKey] = []
    for (row, letters) in ["qwertyuiop", "asdfghjkl", "zxcvbnm"].enumerated() {
        for (column, letter) in letters.enumerated() {
            let centre = CGPoint(x: (CGFloat(column) + stagger[row]) * pitch.width, y: (CGFloat(row) + 0.5) * pitch.height)
            let hit = CGRect(x: centre.x - pitch.width / 2, y: centre.y - pitch.height / 2, width: pitch.width, height: pitch.height)
            keys.append(LetterKey(letter: letter, cap: hit.insetBy(dx: 3, dy: 5.5), hitArea: hit, row: row))
        }
    }
    let space = CGRect(x: 2.5 * pitch.width, y: 3 * pitch.height + 5.5, width: 5 * pitch.width, height: pitch.height - 11)
    return LetterLayout(keys: keys, space: space, context: "phone")
}

private func tapPoints(_ letters: String, on layout: LetterLayout, nudges: [Int: (CGFloat, CGFloat)] = [:]) -> [CGPoint] {
    let pitch = layout.pitch
    return letters.enumerated().map { index, letter in
        let cap = layout.keys.first { $0.letter == letter }!.cap
        let nudge = nudges[index] ?? (0, 0)
        return CGPoint(x: cap.midX + nudge.0 * pitch.width, y: cap.midY + nudge.1 * pitch.height)
    }
}

private func apply(_ edit: RetroactiveWordRepair.EditStep, to text: String) -> String {
    var out = text
    out.removeLast(edit.deleteCount)
    out.append(edit.insertText)
    return out
}

@Suite("RetroactiveWordRepair")
struct RetroactiveWordRepairTests {
    @Test func contextAndContractionRepairs() throws {
        let model = try #require(TypingModel.english)
        let doc = UUID()
        let state = RetroactiveWordRepair.State()
        let policy = RetroactiveWordRepair.ProtectionPolicy()

        // "were going " -> "we're going "
        let finishedWere = try #require(RetroactiveWordRepair.makeFinishedWord(
            typed: "were", taps: nil, rawBefore: "were ", after: nil,
            document: doc, selectionEpoch: 0, now: 100.0,
            autocorrectEnabled: true, fieldAllowed: true, model: model, keys: nil
        ))
        let werePlan = try #require(RetroactiveWordRepair.evaluate(
            finished: finishedWere, plainToken: "going", nextWord: "going", ending: " ",
            proxy: .init(document: doc, rawBefore: "were going", after: nil, selectedText: nil, now: 100.8),
            state: state, policy: policy, model: model, keys: nil
        ))
        #expect(werePlan.from == "were")
        #expect(werePlan.to == "we're")
        #expect(apply(werePlan.edit, to: "were going") == "we're going ")

        // Sentence-initial "Were you " stays a question ("Were you"), not "We're you".
        let finishedQuestion = try #require(RetroactiveWordRepair.makeFinishedWord(
            typed: "Were", taps: nil, rawBefore: "Were ", after: nil,
            document: doc, selectionEpoch: 0, now: 100.0,
            autocorrectEnabled: true, fieldAllowed: true, model: model, keys: nil
        ))
        #expect(RetroactiveWordRepair.evaluate(
            finished: finishedQuestion, plainToken: "you", nextWord: "you", ending: " ",
            proxy: .init(document: doc, rawBefore: "Were you", after: nil, selectedText: nil, now: 100.5),
            state: state, policy: policy, model: model, keys: nil
        ) == nil)

        // "id like " -> "I'd like "
        let finishedId = try #require(RetroactiveWordRepair.makeFinishedWord(
            typed: "id", taps: nil, rawBefore: "id ", after: nil,
            document: doc, selectionEpoch: 0, now: 100.0,
            autocorrectEnabled: true, fieldAllowed: true, model: model, keys: nil
        ))
        let idPlan = try #require(RetroactiveWordRepair.evaluate(
            finished: finishedId, plainToken: "like", nextWord: "like", ending: " ",
            proxy: .init(document: doc, rawBefore: "id like", after: nil, selectedText: nil, now: 100.6),
            state: state, policy: policy, model: model, keys: nil
        ))
        #expect(idPlan.to == "I'd")
        #expect(apply(idPlan.edit, to: "id like") == "I'd like ")
    }

    @Test func shiftedPronounRepairNeedsOffCentreTapAndPredicate() throws {
        let model = try #require(TypingModel.english)
        let layout = qwertyLayout()
        let keys = TypingDecoder.Keys(layout: layout)
        let doc = UUID()
        let state = RetroactiveWordRepair.State()
        let policy = RetroactiveWordRepair.ProtectionPolicy()

        // Tap on J nudged up toward I + lowercase predicate "am" -> "I am ".
        let nudgedJ = tapPoints("j", on: layout, nudges: [0: (0.25, -0.45)])
        let finishedJ = try #require(RetroactiveWordRepair.makeFinishedWord(
            typed: "J", taps: nudgedJ, rawBefore: "J ", after: nil,
            document: doc, selectionEpoch: 0, now: 200.0,
            autocorrectEnabled: true, fieldAllowed: true, model: model, keys: keys
        ))
        let plan = try #require(RetroactiveWordRepair.evaluate(
            finished: finishedJ, plainToken: "am", nextWord: "am", ending: " ",
            proxy: .init(document: doc, rawBefore: "J am", after: nil, selectedText: nil, now: 200.4),
            state: state, policy: policy, model: model, keys: keys
        ))
        #expect(plan.to == "I")
        #expect(apply(plan.edit, to: "J am") == "I am ")

        // Dead-center J tap is NOT repaired.
        let centerJ = tapPoints("j", on: layout)
        let centeredFinished = try #require(RetroactiveWordRepair.makeFinishedWord(
            typed: "J", taps: centerJ, rawBefore: "J ", after: nil,
            document: doc, selectionEpoch: 0, now: 200.0,
            autocorrectEnabled: true, fieldAllowed: true, model: model, keys: keys
        ))
        #expect(RetroactiveWordRepair.evaluate(
            finished: centeredFinished, plainToken: "am", nextWord: "am", ending: " ",
            proxy: .init(document: doc, rawBefore: "J am", after: nil, selectedText: nil, now: 200.4),
            state: state, policy: policy, model: model, keys: keys
        ) == nil)
    }

    @Test func spatialRetroactiveRepairFixesTranspositionUsingNextWordContext() throws {
        let model = try #require(TypingModel.english)
        let layout = qwertyLayout()
        let keys = TypingDecoder.Keys(layout: layout)
        let doc = UUID()
        let state = RetroactiveWordRepair.State()
        let policy = RetroactiveWordRepair.ProtectionPolicy()

        // "away form home" -> transposition candidate "from" strongly preferred before "home" after "away".
        let taps = tapPoints("form", on: layout)
        let finished = try #require(RetroactiveWordRepair.makeFinishedWord(
            typed: "form", taps: taps, rawBefore: "away form ", after: nil,
            document: doc, selectionEpoch: 0, now: 300.0,
            autocorrectEnabled: true, fieldAllowed: true, model: model, keys: keys
        ))
        #expect(finished.candidates.contains { $0.word == "from" && $0.kind == .transposition })
        let plan = try #require(RetroactiveWordRepair.evaluate(
            finished: finished, plainToken: "home", nextWord: "home", ending: " ",
            proxy: .init(document: doc, rawBefore: "away form home", after: nil, selectedText: nil, now: 300.7),
            state: state, policy: policy, model: model, keys: keys
        ))
        #expect(plan.from == "form")
        #expect(plan.to == "from")
        // Minimal shared ASCII prefix keeps leading "f" untouched.
        #expect(plan.edit.deleteCount == "orm home".count)
        #expect(plan.edit.insertText == "rom home ")
        #expect(apply(plan.edit, to: "away form home") == "away from home ")
    }

    @Test func safetyGateRejectsUnsafeProxyStates() throws {
        let model = try #require(TypingModel.english)
        let doc = UUID()
        let state = RetroactiveWordRepair.State()
        let policy = RetroactiveWordRepair.ProtectionPolicy()
        let finished = try #require(RetroactiveWordRepair.makeFinishedWord(
            typed: "were", taps: nil, rawBefore: "were ", after: " end",
            document: doc, selectionEpoch: 0, now: 100.0,
            autocorrectEnabled: true, fieldAllowed: true, model: model, keys: nil
        ))

        // 1. Changed document ID.
        #expect(RetroactiveWordRepair.canRewriteFinishedWord(
            finished, plainToken: "going", ending: " ",
            proxy: .init(document: UUID(), rawBefore: "were going", after: " end", selectedText: nil, now: 100.5),
            state: state, policy: policy
        ) == nil)

        // 2. Non-empty selection.
        #expect(RetroactiveWordRepair.canRewriteFinishedWord(
            finished, plainToken: "going", ending: " ",
            proxy: .init(document: doc, rawBefore: "were going", after: " end", selectedText: "x", now: 100.5),
            state: state, policy: policy
        ) == nil)

        // 3. Changed after-context.
        #expect(RetroactiveWordRepair.canRewriteFinishedWord(
            finished, plainToken: "going", ending: " ",
            proxy: .init(document: doc, rawBefore: "were going", after: " changed", selectedText: nil, now: 100.5),
            state: state, policy: policy
        ) == nil)

        // 4. Stale (> 5s).
        #expect(RetroactiveWordRepair.canRewriteFinishedWord(
            finished, plainToken: "going", ending: " ",
            proxy: .init(document: doc, rawBefore: "were going", after: " end", selectedText: nil, now: 105.1),
            state: state, policy: policy
        ) == nil)

        // 5. URL / email / secure field.
        #expect(RetroactiveWordRepair.canRewriteFinishedWord(
            finished, plainToken: "going", ending: " ",
            proxy: .init(document: doc, rawBefore: "were going", after: " end", selectedText: nil, now: 100.5,
                         traits: .init(fieldKind: .url)),
            state: state, policy: policy
        ) == nil)
        #expect(RetroactiveWordRepair.canRewriteFinishedWord(
            finished, plainToken: "going", ending: " ",
            proxy: .init(document: doc, rawBefore: "were going", after: " end", selectedText: nil, now: 100.5,
                         traits: .init(isSecure: true)),
            state: state, policy: policy
        ) == nil)

        // 6. TLD before `.`.
        #expect(RetroactiveWordRepair.canRewriteFinishedWord(
            finished, plainToken: "com", ending: ".",
            proxy: .init(document: doc, rawBefore: "were com", after: " end", selectedText: nil, now: 100.5),
            state: state, policy: policy
        ) == nil)

        // 7. Unsafe left boundary (`@`).
        let mentionFinished = try #require(RetroactiveWordRepair.makeFinishedWord(
            typed: "were", taps: nil, rawBefore: "@were ", after: nil,
            document: doc, selectionEpoch: 0, now: 100.0,
            autocorrectEnabled: true, fieldAllowed: true, model: model, keys: nil
        ))
        #expect(RetroactiveWordRepair.canRewriteFinishedWord(
            mentionFinished, plainToken: "going", ending: " ",
            proxy: .init(document: doc, rawBefore: "@were going", after: nil, selectedText: nil, now: 100.5),
            state: state, policy: policy
        ) == nil)

        // 8. Emoji / combining mark in span or odd backticks before span.
        #expect(RetroactiveWordRepair.canRewriteFinishedWord(
            finished, plainToken: "e\u{0301}", ending: " ",
            proxy: .init(document: doc, rawBefore: "were e\u{0301}", after: " end", selectedText: nil, now: 100.5),
            state: state, policy: policy
        ) == nil)
        for prefix in ["Use `code here ", "Use `code` here "] {
            let before = prefix + "were "
            let codeFinished = try #require(RetroactiveWordRepair.makeFinishedWord(
                typed: "were", taps: nil, rawBefore: before, after: nil,
                document: doc, selectionEpoch: 0, now: 100.0,
                autocorrectEnabled: true, fieldAllowed: true, model: model, keys: nil
            ))
            let span = RetroactiveWordRepair.canRewriteFinishedWord(
                codeFinished, plainToken: "going", ending: " ",
                proxy: .init(document: doc, rawBefore: before + "going", after: nil, selectedText: nil, now: 100.5),
                state: state, policy: policy
            )
            #expect((span != nil) == (prefix == "Use `code` here "))
        }

        // 9. Span > 24 UTF-16 code units.
        let longToken = "supercalifragilisticexpialidocious"
        #expect(RetroactiveWordRepair.canRewriteFinishedWord(
            finished, plainToken: longToken, ending: " ",
            proxy: .init(document: doc, rawBefore: "were " + longToken, after: " end", selectedText: nil, now: 100.5),
            state: state, policy: policy
        ) == nil)
    }

    @Test func minimalSharedPrefixUndoReapplyAndSessionSuppression() throws {
        let model = try #require(TypingModel.english)
        let doc = UUID()
        var state = RetroactiveWordRepair.State()
        let policy = RetroactiveWordRepair.ProtectionPolicy()

        let finished = try #require(RetroactiveWordRepair.makeFinishedWord(
            typed: "were", taps: nil, rawBefore: "were ", after: nil,
            document: doc, selectionEpoch: 0, now: 10.0,
            autocorrectEnabled: true, fieldAllowed: true, model: model, keys: nil
        ))
        // Rejecting "where" still allows the contraction in "were going".
        state.suppress(wrong: "were", right: "where")
        let plan = try #require(RetroactiveWordRepair.evaluate(
            finished: finished, plainToken: "going", nextWord: "going", ending: " ",
            proxy: .init(document: doc, rawBefore: "were going", after: nil, selectedText: nil, now: 10.4),
            state: state, policy: policy, model: model, keys: nil
        ))
        // Shared prefix "we" (2 chars) stays untouched!
        #expect(plan.edit.deleteCount == "re going".count)
        #expect(plan.edit.insertText == "'re going ")

        let afterRepair = apply(plan.edit, to: "were going")
        #expect(afterRepair == "we're going ")

        // Undo preserves `w_t` ("going ") and restores "were".
        let afterUndo = apply(plan.undo.undoEdit(), to: afterRepair)
        #expect(afterUndo == "were going ")
        state.suppress(wrong: plan.undo.wrong, right: plan.undo.right)
        #expect(state.isSuppressed(wrong: "were", right: "we're"))

        // Suppressed pair is not re-applied in the same session.
        #expect(RetroactiveWordRepair.evaluate(
            finished: finished, plainToken: "going", nextWord: "going", ending: " ",
            proxy: .init(document: doc, rawBefore: "were going", after: nil, selectedText: nil, now: 10.8),
            state: state, policy: policy, model: model, keys: nil
        ) == nil)

        // Reapply restores "we're going ".
        let afterReapply = apply(plan.undo.reapplyEdit(), to: afterUndo)
        #expect(afterReapply == "we're going ")
    }
}

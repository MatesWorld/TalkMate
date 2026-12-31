import Foundation
import Testing
@testable import TalkMateCore

struct WritingToolsTests {
    @Test func fixedWritingActionsStayOutOfDictation() {
        #expect(WritingPreset.all.map(\.name) == ["Formal", "Friendly", "Email", "List"])
        let normal = CleanupPrompt.instructions(for: .init())
        let actions: [WritingAction] = [.polish, .translate("Punjabi")] + WritingPreset.all.map(WritingAction.rewrite)
        for action in actions {
            #expect(action.instructions.contains("only the finished text"))
            #expect(!normal.contains(action.instructions))
        }
        #expect(WritingAction.polish.instructions.contains("punctuation"))
        #expect(WritingAction.translate("Punjabi").instructions.contains("Punjabi"))
    }

    @Test func selectedTextIsTheOnlyInputAndKeepsBoundaryWhitespace() throws {
        let id = UUID()
        let target = try WritingTarget(document: id, before: "Before", selection: " 你好 👋🏽\n", after: "After")
        #expect(target.text == " 你好 👋🏽\n")
        #expect(target.deleteCount == 0)
        let result = try #require(target.replacement("\nHello 👋🏽  "))
        #expect(result == " Hello 👋🏽\n")
        let undo = DictationUndo(text: result, before: target.before, after: target.after, documentID: id)
        let plan = undo.resolvePlan(before: "Before" + result, after: "After", selected: nil, documentID: id)
        #expect(plan?.delete == result.count)
        #expect(undo.resolvePlan(before: "Before" + result, after: "After", selected: nil, documentID: UUID()) == nil)
    }

    @Test func privateLabelOutsideSelectionStillBlocksSending() {
        #expect(throws: WritingTarget.Failure.sensitive) {
            try WritingTarget(document: UUID(), before: "Password: ", selection: "ExampleValue", after: "")
        }
    }

    @Test func unsafeOrEmptyEditsLeaveDraftIntact() throws {
        func draft(_ text: String, after: String = "") throws -> WritingTarget {
            try .init(document: UUID(), before: text, selection: "", after: after)
        }
        #expect(throws: WritingTarget.Failure.empty) { try draft("   ") }
        #expect(throws: WritingTarget.Failure.select) { try draft("first", after: " half") }
        #expect(throws: WritingTarget.Failure.sensitive) { try draft("Password:\nExampleValue") }
        #expect(throws: WritingTarget.Failure.tooLong) { try draft(String(repeating: "a", count: 6001)) }
        let original = "Meet at 3 on Friday 👋🏽"
        let target = try draft(original)
        #expect(target.deleteCount == original.count)
        #expect(target.replacement("  \n") == nil)
        #expect(target.replacement(String(repeating: "b", count: 12001)) == nil)
    }
}

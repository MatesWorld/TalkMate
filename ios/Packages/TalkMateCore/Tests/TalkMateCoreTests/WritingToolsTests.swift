import Foundation
import Testing
@testable import TalkMateCore

struct WritingToolsTests {
    @Test func writingWorksWithoutASeparateCleanupModel() {
        var choice = PersonalAPIChoice()
        #expect(choice.writingProvider(connected: false, saved: []) == nil)
        #expect(choice.writingProvider(connected: true, saved: []) == .chatGPT)
        #expect(choice.writingProvider(connected: false, saved: [.claude]) == .api(.claude))
        #expect(choice.writingProvider(connected: false, saved: [.claude], needsSignIn: true) == nil)
        choice.chatGPT = true
        #expect(choice.writingProvider(connected: false, saved: [.claude]) == nil)
        #expect(choice.writingProvider(connected: false, saved: []) == nil)
        choice.speech = .gemini
        #expect(choice.writingProvider(connected: false, saved: [.gemini]) == .api(.gemini))
        choice.cleanup = .claude
        #expect(choice.writingProvider(connected: false, saved: [.gemini, .claude]) == .api(.gemini))
        choice.speech = .openai
        choice.openaiRealtime = true
        #expect(choice.writingProvider(connected: false, saved: [.openai, .claude]) == .api(.openai))
    }

    @Test func aPausedChatGPTAccountNeverFallsThroughToPaidCredits() {
        var choice = PersonalAPIChoice()
        #expect(choice.writingProvider(connected: true, saved: [.gemini], pausedUntil: .distantFuture) == nil)
        choice.chatGPT = true
        choice.speech = .openai
        #expect(choice.writingProvider(connected: true, saved: [.openai, .gemini], pausedUntil: .distantFuture) == nil)
        #expect(choice.writingProvider(connected: true, saved: [.openai, .gemini], pausedUntil: .distantPast) == .chatGPT)
        choice.openaiRealtime = true
        #expect(choice.writingProvider(connected: true, saved: [.openai], pausedUntil: .distantFuture) == .api(.openai))
    }

    @Test func writingUsesSmallModelsRegardlessOfTheCleanupDefault() {
        for (provider, expected) in [(APIProvider.openai, "gpt-6.1-terra"), (.claude, "claude-haiku-5-5"), (.gemini, "gemini-3.8-flash")] {
            let models = CloudModels.builtIn(provider).forWriting(provider: provider.serverID)
            #expect(models.first?.id == expected)
            #expect(models.count == 2)
        }
        let missing = Data(#"{"error":{"code":"model_not_found"}}"#.utf8)
        #expect(APIReply.modelUnavailable(status: 404, body: missing))
        #expect(APIReply.modelUnavailable(status: 403, body: missing))
        #expect(!APIReply.modelUnavailable(status: 403, body: Data()))
        #expect(!APIReply.modelUnavailable(status: 404, body: Data()))
        #expect(!APIReply.modelUnavailable(status: 429, body: missing))
    }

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

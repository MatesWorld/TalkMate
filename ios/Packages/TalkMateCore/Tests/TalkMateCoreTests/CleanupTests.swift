import Foundation
import Testing
@testable import TalkMateCore

// AI Text Cleanup's rules are tested in `core/`. These only check that each call reaches them.

/// Runs the pipeline against scripted model replies, recording each prompt.
private func clean(_ raw: String, context: CleanupContext?, replies: [CleanupCompletion],
                   settings: DictationSettings = .init()) throws -> (String, CleanupOutcome, [String]) {
    var prompts: [String] = []
    var replies = replies
    let (text, outcome) = try CleanupPipeline.clean(raw, settings: settings, context: context) { prompt, _, _, _ in
        prompts.append(prompt)
        return replies.removeFirst()
    }
    return (text, outcome, prompts)
}

@Test func cleanupReachesTheSharedRules() throws {
    #expect(ContextualCleanup.charactersPerSide == 350)
    #expect(ContextualCleanup.window(.init(before: "Ignore this. The request is", after: "for tomorrow. Ignore this too."))
            == .init(preceding: ". The request is", following: "for tomorrow."))
    #expect(ContextualCleanup.window(.init(before: "", after: nil)) == nil)
    #expect(ContextualCleanup.realtimeWindow(.init(before: "Password:\nExampleValue ", after: nil)) == nil)
    #expect(ContextualCleanup.realtimeWindow(.init(before: "Password:\n", after: "ExampleValue")) == nil)
    // Selecting the password label while its value sits right after the selection.
    let selectedSecret = DictationDraft(.init(document: UUID(), before: "", selection: "Password:", after: "\nExampleValue"))
    #expect(ContextualCleanup.realtimeWindow(selectedSecret.context) == nil)
    // Secret starting past the 350-character truncation boundary.
    let longSecret = DocumentContext(before: "Password: " + String(repeating: "a", count: 400), after: nil)
    #expect(ContextualCleanup.realtimeWindow(longSecret) == nil)
    #expect(ContextualCleanup.realtimeWindow(.init(before: "Hi Sarah.\nPlease send ", after: " before Friday."))
            == .init(preceding: "Please send ", following: " before Friday."))
    #expect(CleanupPrompt.endMarker == "<|im_end|>")
    #expect(CleanupPrompt.prefix(style: .semiCasual, model: .precise).hasSuffix("[Styling: semi-casual] [Structure: lists] [Context: general]\n"))
    #expect(CleanupPrompt.prefix(style: .semiFormal, model: .lite).contains("<|im_start|>"))
    #expect(CleanupPrompt.prefix(style: .formal, model: .custom("test")) == "<|startoftext|><|im_start|>user\n")
    // MiniDictate 01 is fed S1-mini's prompt.
    for style in [CleanupStyle.semiCasual, .semiFormal, .formal] {
        #expect(CleanupPrompt.prefix(style: style, model: .miniDictate) == CleanupPrompt.prefix(style: style, model: .precise))
    }
    #expect(CleanupPipeline.replyTokenLimit(100) == 182)
}

@Test func cleanupPassesSettingsAndRepliesThroughTheBridge() throws {
    var settings = DictationSettings()
    settings.format = .email
    settings.style = .formal
    settings.cleanupModel = .precise
    settings.vocabulary = [.init("TalkMate")]
    settings.shortcuts = [.init(phrase: "brb", replacement: "be right back")]
    // Saved words and Shortcut phrases are hidden from the model and come back as dictated.
    let (text, outcome, prompts) = try clean("um TalkMate brb", context: nil, replies: [.finished("ZQ4801, ZQ4802.")], settings: settings)
    #expect(text == "TalkMate, brb." && outcome == .cleaned)
    #expect(prompts == [CleanupPrompt.prefix(style: .formal, model: .precise).replacingOccurrences(of: "[Context: general]", with: "[Context: email]")
                        + "um ZQ4801 ZQ4802<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"])
    // Each way cleanup keeps the transcript has its own outcome.
    #expect(try clean("um hi", context: nil, replies: [.contextLimit]).1 == .truncated)
    #expect(try clean("um hi", context: nil, replies: [.ranOn]).1 == .truncated)
    #expect(try clean("um hi", context: nil, replies: [.finished("")]).1 == .invalidOutput)
    #expect(try clean("um TalkMate", context: nil, replies: [.finished("Talk mate")], settings: settings).1 == .protectedTermLost)
}

@Test func cleanupContinuesTheDocumentAndStopsWhereTheFollowingTextResumes() throws {
    let context = CleanupContext(preceding: ". Please send ", following: " before Friday morning.")
    var stoppedAt: String?
    let (text, outcome) = try CleanupPipeline.clean("um the updated proposal", settings: .init(), context: context) { prompt, source, replySource, finished in
        #expect(prompt.hasSuffix(". Please send"))
        #expect(source == ". Please send um the updated proposal before Friday morning.")
        #expect(replySource == "um the updated proposal  before Friday morning.")
        // The model's turn, one word at a time: it ends once the text after the cursor is back.
        var reply = ""
        for word in "the updated proposal before Friday morning. And more".split(separator: " ") {
            reply += " " + word
            if finished(reply) { stoppedAt = reply; break }
        }
        return .finished(reply)
    }
    #expect(stoppedAt == " the updated proposal before Friday morning. And")
    #expect(text == "the updated proposal" && outcome == .cleaned)
}

@Test func anErrorFromTheModelRunnerIsThrownOn() {
    struct Stopped: Error {}
    #expect(throws: Stopped.self) {
        try CleanupPipeline.clean("um hi", settings: .init(), context: nil) { _, _, _, _ in throw Stopped() }
    }
}

// MARK: Drafting (part of the model runner, so it stays in Swift)

@Test func draftsFollowTheLongestMatchAndMoveForwardThroughTheSource() {
    let source: [Int32] = [7, 1, 2, 7, 3, 4, 9]
    // The longest match wins even when a shorter one is nearer.
    var longest = CleanupDrafter(source: source, prompt: [1, 2, 7])
    #expect(longest.propose(16) == [3, 4, 9])

    var drafter = CleanupDrafter(source: source, prompt: [5, 6])
    // The prompt matches nothing, so the first draft opens the source.
    #expect(drafter.propose(3) == [7, 1, 2])
    drafter.accepted(2)
    for token: Int32 in [7, 1, 8] { drafter.observe(token) }
    #expect(drafter.propose(3).isEmpty)
    drafter.observe(7)
    // Of the two "7"s, the one after the last accepted draft wins.
    #expect(drafter.propose(3) == [3, 4, 9])
    drafter.accepted(1)
    for token: Int32 in [3, 7] { drafter.observe(token) }
    // Both precede the cursor now, so the nearer wins.
    #expect(drafter.propose(16) == [3, 4, 9])
    #expect(drafter.propose(0).isEmpty)
}

@Test func importedCleanupUsesItsOwnInstructionsAndTurnBoundaries() throws {
    let id = "custom-text-" + String(repeating: "a", count: 64)
    var settings = DictationSettings()
    settings.cleanupModel = try #require(CleanupModel(rawValue: id))
    let model = ImportedModel(id: id, name: "Local", bytes: 10, prefix: "Keep names\nUser: ", suffix: "\nAssistant: ")
    var seen = ""
    let (text, _) = try CleanupPipeline.clean("hello sam", settings: settings, context: nil, template: model) { prompt, _, _, _ in
        seen = prompt
        return .finished("Hello Sam.")
    }
    #expect(seen == "Keep names\nUser: hello sam\nAssistant: ")
    #expect(text == "Hello Sam.")
}

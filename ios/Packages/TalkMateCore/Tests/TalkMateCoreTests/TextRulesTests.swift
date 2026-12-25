import Testing
@testable import TalkMateCore

// The rules are tested where they live, in `core/`. This only proves each call reaches them.
@Test func textRulesReachTheSharedCore() {
    let anshy = VocabularyTerm("Anshy")
    let brb = VoiceShortcut(phrase: "brb", replacement: "be right back")
    #expect(VocabularyMatcher.recognitionTerms(vocabulary: [anshy], shortcuts: [brb]).map(\.term) == ["Anshy", "brb"])
    #expect(VocabularyMatcher.apply("hi anshi", vocabulary: [anshy], shortcuts: [brb]) == "hi Anshy")
    #expect(SpokenFormatting.apply("hello comma world") == "hello, world")
    #expect(SpokenFormatting.apply("hashtag swift") == "#swift")
    #expect(SpokenFormatting.apply("first new line second") == "first\nsecond")
    #expect(SpokenFormatting.apply("twenty five") == "25")
    var settings = DictationSettings()
    settings.vocabulary = [anshy]
    #expect(TranscriptRules.apply(" hi anshi comma ", settings: settings) == "hi Anshy comma")
    settings.spokenFormatting = true
    #expect(TranscriptRules.apply(" hi anshi comma there ", settings: settings) == "hi Anshy, there")
    #expect(InitialCasing.apply("Then came home", cleaned: true, context: .init(before: "I went out and ", after: nil),
                                protectedTerms: []) == "then came home")
    #expect(ShortcutExpander.expand("brb, Anshy", shortcuts: [brb]) == "be right back, Anshy")
    #expect(FullStop.apply("See you. Bye.", keep: true) == "See you. Bye.")
    #expect(FullStop.apply("See you. Bye.", keep: false) == "See you. Bye")
    #expect(SpeechSeams.join([.init(text: "Move it to Friday.", lookahead: "Move it to Friday because the client"),
                              .init(text: "Because the client is away.")]) == "Move it to Friday because the client is away.")
    #expect(InsertionFormatter.format("hello", context: .init(before: "First", after: nil)) == " hello ")
}

@Test func typingMatchesTheLongestWholePhraseWithoutSpeechAliases() throws {
    let email = VoiceShortcut(phrase: "my email", replacement: "sam@example.com", aliases: ["my mail"], typedVersion: "mag")
    let rules = TypedShortcuts([email, VoiceShortcut(phrase: "late", replacement: "one"),
                                VoiceShortcut(phrase: "running late", replacement: "two")])
    let match = try #require(rules.match(before: "Write to Mag", after: ".", selection: nil))
    #expect(match.typed == "Mag")
    #expect(match.replacement == "sam@example.com")
    #expect(rules.match(before: "I'm RUNNING late", after: "", selection: nil)?.replacement == "two")
    for word in ["my email", "my mail", "image", "magnet", "imag"] {
        #expect(rules.match(before: word, after: "", selection: nil) == nil)
    }
    #expect(rules.match(before: "mag", after: "net", selection: nil) == nil)
    #expect(rules.match(before: "mag", after: "", selection: "other") == nil)
    #expect(ShortcutExpander.expand("my email mag", shortcuts: [email]) == "sam@example.com mag")
}

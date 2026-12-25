import Foundation
import Testing
@testable import TalkMateCore

@Test func correctionsOnlyTargetCompleteEnglishWords() {
    #expect(TypingWord(before: "Hello teh", after: "", selection: nil)?.word == "teh")
    #expect(TypingWord(before: "teh ", after: "world", selection: nil) == nil)
    #expect(TypingWord(before: "teh ", after: "", selection: nil)?.replacedText == "teh ")
    for text in ["https://teh", "me@teh", "path/teh", "123teh", "teh  ", ".teh", "(.teh"] {
        #expect(TypingWord(before: text, after: "", selection: nil) == nil)
    }
    #expect(TypingWord(before: "teh", after: "word", selection: nil) == nil)
    #expect(TypingWord(before: "teh", after: "", selection: "selected") == nil)
    #expect(TypingWord(before: nil, after: "", selection: nil) == nil)
    #expect(TypingWord(before: "teh", after: nil, selection: nil)?.word == "teh")
    #expect(TypingWord(before: "...teh", after: "", selection: nil)?.word == "teh")
    #expect(TypingWord(before: "ha e", after: "", selection: nil) == nil)
    #expect(TypingWord(before: "ha e", after: "", selection: nil, singleLetter: true)?.word == "e")
}

@Test func emojiCatalogIncludesSearchableSequencesAndVariants() {
    let entries = KeyboardResources.emoji
    #expect(entries.count == 3944)
    #expect(Set(entries.map(\.symbol)).count == entries.count)
    #expect(KeyboardResources.searchEmoji("thumbs up").contains { $0.symbol == "👍🏽" })
    #expect(KeyboardResources.searchEmoji("family").contains { $0.symbol == "👨‍👩‍👧‍👦" })
    #expect(KeyboardResources.searchEmoji("australia").contains { $0.symbol == "🇦🇺" })
    #expect(KeyboardResources.searchEmoji("happy").contains { $0.symbol == "😀" })
    #expect(KeyboardResources.searchEmoji("no-such-emoji-query").isEmpty)
}

@Test func autocorrectionOnlyAppliesCloseSpellings() {
    #expect(Autocorrection.permits("teh", "the"))
    #expect(Autocorrection.permits("dont", "don't"))
    #expect(Autocorrection.permits("Recieve", "Receive"))
    #expect(!Autocorrection.permits("NASA", "Nasal"))
    #expect(!Autocorrection.permits("iPhne", "iPhone"))
    #expect(!Autocorrection.permits("cat", "chart"))
    #expect(!Autocorrection.permits("a", "I"))
}

@Test func emojiSectionsFollowAppleOrderWithoutSkinTones() {
    let sections = EmojiGroup.sections(from: KeyboardResources.emoji)
    #expect(sections.map(\.group) == Array(EmojiGroup.allCases.dropFirst()))
    let smileys = sections[0].emoji
    #expect(smileys.first == "😀" && smileys.contains("👍") && !smileys.contains("👍🏽"))
    #expect(EmojiGroup.recording("😀", in: ["👍", "😀", "❤️"]) == ["😀", "👍", "❤️"])
    #expect(EmojiGroup.recording("x", in: EmojiGroup.defaultRecents).count == 30)
}

@Test func emojiSearchRanksNameMatchesFirst() {
    let results = KeyboardResources.searchEmoji("heart")
    #expect(results.first?.name.hasSuffix("heart") == true)
    #expect(results.firstIndex { $0.symbol == "❤️" }! < results.firstIndex { $0.symbol == "😉" }!)
    let thumbs = KeyboardResources.searchEmoji("thumbs up")
    #expect(thumbs.first?.symbol == "👍")
}

@Test func smartPunctuationCurlsQuotesAndJoinsHyphens() {
    #expect(SmartPunctuation.replacement(for: "\"", before: "") == (0, "“"))
    #expect(SmartPunctuation.replacement(for: "\"", before: "said “hi") == (0, "”"))
    #expect(SmartPunctuation.replacement(for: "'", before: "don") == (0, "’"))
    #expect(SmartPunctuation.replacement(for: "'", before: "a (") == (0, "‘"))
    #expect(SmartPunctuation.replacement(for: "-", before: "wait-") == (1, "—"))
    #expect(SmartPunctuation.replacement(for: "-", before: "well") == (0, "-"))
}


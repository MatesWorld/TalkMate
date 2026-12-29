import Foundation
import Testing
@testable import TalkMateCore

@Suite("EmojiSuggester")
struct EmojiSuggesterTests {
    private func loadBundled() throws -> EmojiLibrary {
        try #require(EmojiLibrary.load(language: "en"))
    }

    @Test func loadsBundledMemoryMappedIndexAndSupportsEviction() throws {
        let library = try loadBundled()
        #expect(library.language == "en")
        #expect(library.entries.count > 1_000)
        #expect(!library.stopwords.isEmpty)
        #expect(library.entryByEmoji["🍕"] != nil)

        let shared = try #require(EmojiLibrary.shared)
        #expect(shared.entries.count == library.entries.count)
        #expect(EmojiLibrary.shared === shared)
        EmojiLibrary.evictShared()
        let reloaded = try #require(EmojiLibrary.shared)
        #expect(reloaded !== shared)
        #expect(reloaded.entries.count == library.entries.count)
    }

    @Test func suggestsEmojiForTypedWordsAndChatAliases() throws {
        let library = try loadBundled()

        let pizza = EmojiSuggester.forWord("pizza", library: library).map { library.entries[$0].emoji }
        #expect(pizza.contains("🍕"))

        // Case-insensitive folding.
        let upperPizza = EmojiSuggester.forWord("PIZZA", library: library).map { library.entries[$0].emoji }
        #expect(upperPizza == pizza)

        let cry = EmojiSuggester.forWord("cry", library: library).map { library.entries[$0].emoji }
        #expect(!cry.isEmpty)
        #expect(cry.contains("😢") || cry.contains("😭"))

        let lol = EmojiSuggester.forWord("lol", library: library).map { library.entries[$0].emoji }
        #expect(!lol.isEmpty)
        #expect(lol.contains("😂") || lol.contains("🤣"))

        let congrats = EmojiSuggester.forWord("congrats", library: library).map { library.entries[$0].emoji }
        #expect(!congrats.isEmpty)
        #expect(congrats.contains("🎉") || congrats.contains("🥳"))

        // Held-down emphasis letters collapse cleanly.
        let stretched = EmojiSuggester.forWord("loooool", library: library).map { library.entries[$0].emoji }
        #expect(stretched == lol)
    }

    @Test func handlesPluralsAndInflectionsAndSkipsStopwords() throws {
        let library = try loadBundled()

        let pizzas = EmojiSuggester.forWord("pizzas", library: library).map { library.entries[$0].emoji }
        #expect(pizzas.contains("🍕"))

        let crying = EmojiSuggester.forWord("crying", library: library).map { library.entries[$0].emoji }
        #expect(!crying.isEmpty)

        for stopword in ["the", "and", "is", "to", "for", "with"] {
            #expect(EmojiSuggester.forWord(stopword, library: library).isEmpty)
        }
        #expect(EmojiSuggester.forWord("", library: library).isEmpty)
    }

    @Test func deduplicatesSameFamilyVariants() throws {
        // Synthetic index with two entries in family 7 and one entry in family -1 (no family).
        let fixture = """
        S\tthe and
        E\t🏃\t3\t1.0\t\t7\tperson running\tperson running|run
        E\t🏃‍♀️\t3\t1.0\t\t7\twoman running\twoman running|run
        E\t👟\t5\t1.0\t\t-1\trunning shoe\trunning shoe|run
        W\trun\t0:1.000,1:0.950,2:0.900
        """
        let library = try #require(EmojiLibrary.load(data: Data(fixture.utf8), language: "en", isDrawable: { _ in true }))
        let picked = EmojiSuggester.forWord("run", library: library, limit: 3).map { library.entries[$0].emoji }
        #expect(picked == ["🏃", "👟"])

        // Bundled index results also never repeat a non-negative family.
        let bundled = try loadBundled()
        for word in ["run", "dance", "cry", "happy"] {
            let entries = EmojiSuggester.forWord(word, library: bundled, limit: 3)
            let families = entries.map { bundled.family(of: $0) }.filter { $0 >= 0 }
            #expect(Set(families).count == families.count)
        }
    }

    @Test func suggestsEmojiForFinishedWordsOnlyAfterSingleSpaceAndLetters() throws {
        let library = try loadBundled()

        let afterPizza = EmojiSuggester.forFinishedWord("Let's get pizza ", library: library).map { library.entries[$0].emoji }
        #expect(afterPizza.contains("🍕"))
        #expect(afterPizza.count <= 3)

        // Rejects double space, no trailing space, punctuation, digits, and stopwords.
        #expect(EmojiSuggester.forFinishedWord("pizza", library: library).isEmpty)
        #expect(EmojiSuggester.forFinishedWord("pizza  ", library: library).isEmpty)
        #expect(EmojiSuggester.forFinishedWord("pizza. ", library: library).isEmpty)
        #expect(EmojiSuggester.forFinishedWord("123 ", library: library).isEmpty)
        #expect(EmojiSuggester.forFinishedWord("the ", library: library).isEmpty)
        #expect(EmojiSuggester.forFinishedWord(nil, library: library).isEmpty)
    }

    @Test func catalogSectionsFollowAppleOrderAndApplySavedSkinTones() throws {
        let library = try loadBundled()

        let defaultSections = library.sections()
        #expect(defaultSections.map(\.group) == Array(EmojiGroup.allCases.dropFirst()))
        #expect(defaultSections.first?.emoji.first == "😀")
        #expect(defaultSections.first?.emoji.contains("👍") == true)
        #expect(defaultSections.first?.emoji.contains("👍🏽") == false)

        let tonedSections = library.sections(preferredTones: ["👍": "👍🏽", "😀": "👍🏽"])
        #expect(tonedSections.first?.emoji.contains("👍🏽") == true)
        #expect(tonedSections.first?.emoji.contains("👍") == false)
        #expect(tonedSections.first?.emoji.first == "😀")
    }

    @Test func skinTonesAndNamesResolveForBaseAndTonedEmoji() throws {
        let library = try loadBundled()

        let fromBase = library.skinTones(for: "👍")
        #expect(fromBase.count == 6)
        #expect(fromBase.first == "👍")
        #expect(fromBase.contains("👍🏽"))
        #expect(library.skinTones(for: "👍🏽") == fromBase)
        #expect(library.baseEmoji(for: "👍🏽") == "👍")
        let name = try #require(library.name(for: "👍"))
        #expect(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(library.name(for: "👍🏽") == name)
        #expect(library.skinTones(for: "😀").isEmpty)
        #expect(library.preferred("👍", tones: ["👍": "👍🏿"]) == "👍🏿")
        #expect(library.preferred("👍", tones: ["👍": "😀"]) == "👍")
    }

    @Test func librarySearchRanksNamesPrefixesKeywordsAndAppliesSkinTones() throws {
        let library = try loadBundled()

        #expect(library.search("   ").isEmpty)
        #expect(library.search("no-such-emoji-query").isEmpty)

        let hearts = library.search("heart")
        #expect(hearts.first?.name.lowercased().hasSuffix("heart") == true)
        #expect(hearts.first?.symbol == "❤️")

        let thumbs = library.search("thumbs up", preferredTones: ["👍": "👍🏽"])
        #expect(thumbs.first?.symbol == "👍🏽")

        let lol = library.search("lol")
        #expect(lol.contains { $0.symbol == "😂" })

        let prefix = library.search("piz")
        #expect(prefix.contains { $0.symbol == "🍕" })
    }
}

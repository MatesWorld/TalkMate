import Foundation
import Testing
@testable import TalkMateCore

@Suite("EmojiSuggester")
struct EmojiSuggesterTests {
    private func loadBundled() throws -> EmojiLibrary {
        try #require(EmojiLibrary.load(language: "en"))
    }

    @Test func inlineSearchKeepsTheExactTextToReplace() throws {
        let search = try #require(InlineEmojiSearch(before: "Nice!\n:Thumbs_Up", after: "!", selection: nil))
        #expect(search.typed == ":Thumbs_Up")
        #expect(search.query == "Thumbs Up")
        #expect(InlineEmojiSearch(before: ":s", after: nil, selection: "")?.query == "s")
        #expect(InlineEmojiSearch(before: "Try :red-heart", after: " here", selection: nil)?.query == "red heart")
        #expect(InlineEmojiSearch(before: ":100", after: nil, selection: nil)?.query == "100")
        for (before, after) in [("(:heart", ")"), ("“:heart", "”"), ("\"original\" ':heart", "'"), ("\":heart", "\"")] {
            #expect(InlineEmojiSearch(before: before, after: after, selection: nil)?.typed == ":heart")
        }
    }

    @Test func inlineSearchLeavesOrdinaryColonsAndPartialSelectionsAlone() {
        for before in [nil, "", ":", ":)", ":-D", "10:30", "https://", "path:smil", "::heart", ":heart!", ":s ", ":a/b"] {
            #expect(InlineEmojiSearch(before: before, after: nil, selection: nil) == nil)
        }
        #expect(InlineEmojiSearch(before: ":he", after: "art", selection: nil) == nil)
        #expect(InlineEmojiSearch(before: ":he", after: " ", selection: "art") == nil)
        let longName = String(repeating: "a", count: 80)
        #expect(InlineEmojiSearch(before: " :\(longName)", after: nil, selection: nil)?.query == longName)
        #expect(InlineEmojiSearch(before: "x:\(longName)", after: nil, selection: nil) == nil)
        #expect(InlineEmojiSearch(before: ":\(longName)b", after: nil, selection: nil) == nil)
    }

    @Test func inlineSearchOffersPrefixesAndChatWordsWithSavedTones() throws {
        let library = try loadBundled()
        #expect(library.search("smil", inline: true).prefix(8).contains { $0.symbol == "😇" })
        #expect(library.search("hea", inline: true).first?.symbol == "❤️")
        #expect(library.search("heart", inline: true).first?.symbol == "❤️")
        #expect(library.search("sMiLe", inline: true).first?.symbol == "😊")
        #expect(library.search("lol", inline: true).first?.symbol == "😂")
        #expect(library.search("joy", inline: true).first?.symbol == "😂")
        #expect(library.search("congrats", inline: true).first?.symbol == "🎉")
        #expect(library.search("thumbs up", preferredTones: ["👍": "👍🏽"], inline: true).first?.symbol == "👍🏽")
        #expect(library.search("zzzzqq", inline: true).isEmpty)
    }

    @Test func searchesFourLanguagesWithoutChangingLayouts() throws {
        let library = try loadBundled()
        let examples = [
            "hea": "❤️", "corazón": "❤️", "corazon rojo": "❤️", "herz": "❤️", "hjer": "❤️", "RØDT HJERTE": "❤️",
            "fire": "🔥", "fue": "🔥", "Feu": "🔥", "ild": "🔥", "katze": "🐈", "avión": "✈️",
            "sommerfugl": "🦋", "bolge": "🌊", "bølge": "🌊", "daumen hoch": "👍", "tommel opp": "👍",
            "ok": "👌", "eyes": "👀", "art": "🎨", "lol": "😂", "flag jap": "🇯🇵", "heart red": "❤️",
            "red h": "❤️", "daumen h": "👍", "corazón a": "💙", "new year": "🎆", "smiling": "😊",
            "pulgar": "👍", "daumen": "👍", "tommel": "👍"
        ]
        for (query, expected) in examples {
            let results = library.search(query).map(\.symbol)
            #expect(results.first == expected, "\(query) returned \(results.prefix(4))")
            #expect(Set(results).count == results.count)
            #expect(library.search(query, inline: true).map(\.symbol) == Array(results.prefix(60)))
        }
        #expect(!library.search("art").contains { $0.symbol == "❤️" })
        #expect(library.search("👍🏾").first?.symbol == "👍")
        #expect(library.search("pulgar arriba", preferredTones: ["👍": "👍🏽"]).first?.symbol == "👍🏽")
    }

    @Test func oneLetterSearchIncludesFavouritesAcrossLanguages() throws {
        let library = try loadBundled()
        for (letter, favourite) in [("h", "❤️"), ("c", "❤️"), ("l", "😂"), ("p", "🍕"), ("f", "🔥")] {
            var usage = EmojiUsage()
            for _ in 0..<10 { usage.record(favourite) }
            #expect(library.search(letter, inline: true).prefix(8).contains { $0.symbol == favourite })
            #expect(library.search(letter, usage: usage, inline: true).first?.symbol == favourite)
        }
    }

    @Test func malformedSearchLineCannotBorrowAnotherWordsEmoji() throws {
        let catalog = "E\t🍕\t3\t1.0\t\t-1\tpizza\tpizza|food\n"
        let data = Data("broken\npizza\t0:4\n".utf8)
        let library = try #require(EmojiLibrary.load(data: Data(catalog.utf8), searchData: data))
        #expect(library.search("broken").isEmpty)
        #expect(library.search("pizza").first?.symbol == "🍕")
    }

    @Test func favouritesPromoteRelatedMatchesAndFadeOverTime() throws {
        let library = try loadBundled()
        let now = Date()
        var usage = EmojiUsage()
        for _ in 0..<8 { usage.record("💙", at: now) }
        usage.record("❤️", at: now)
        #expect(library.search("heart", usage: usage).first?.symbol == "💙")
        #expect(library.search("corazón", usage: usage, inline: true).first?.symbol == "💙")
        #expect(library.search("red heart", usage: usage).first?.symbol == "❤️")
        #expect(!library.search("pizza", usage: usage).contains { $0.symbol == "💙" })
        #expect(usage.scores(at: now.addingTimeInterval(100 * 86_400)).isEmpty)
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

    @Test func historyRecognisesAllTonesWithoutLoadingTheCatalog() throws {
        let library = try #require(EmojiLibrary.load(isDrawable: { _ in true }))
        for entry in library.entries {
            #expect(EmojiText.withoutSkinTone(entry.emoji) == entry.emoji)
            for tone in entry.tones {
                #expect(EmojiText.withoutSkinTone(tone) == entry.emoji)
            }
        }
    }

    @Test func everyEmojiInTheLibraryCountsAsEmoji() throws {
        #expect(try loadBundled().entryByEmoji.keys.filter { !EmojiText.isOnlyEmoji($0) } == [])
    }

    @Test func onlyTextDrawnAsEmojiCountsAsEmoji() {
        for text in ["🍕", "❤️", "❤", "👍🏽", "🇮🇳", "1️⃣", "1\u{20E3}", "🍕\u{200B}", "\u{FEFF}🍕", "\u{200E}🍕\u{2060}", "\u{1FADD}🥒", "\u{1FAFF}", "🍕\u{FE0E}", "🌡\u{FE0E}", "✨\u{FE0E}", "👨‍👩‍👧", "❤️ 🎂"] { #expect(EmojiText.isOnlyEmoji(text)) }
        for text in ["", " ", "\u{200B}", "On my way!", "I love you ❤️", "#1 *", "TalkMate™ ©", "¯\\_(ツ)_/¯", "→", "日本", "☑\u{FE0E}", "❤\u{FE0E}", "⚡\u{FE0E}", "⭐\u{FE0E}"] { #expect(!EmojiText.isOnlyEmoji(text)) }
    }

    @Test func storedToneVariantsShareOneUsageCount() throws {
        let saved = Data(#"{"counts":{"✌🏽":2,"✌️":1,"✌🏿":1},"updatedAt":0}"#.utf8)
        let usage = try JSONDecoder().decode(EmojiUsage.self, from: saved)
        #expect(usage.scores(at: Date(timeIntervalSinceReferenceDate: 0)) == ["✌️": 4.0 / 6.0])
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

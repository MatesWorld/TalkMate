// Adapted from Hex (github.com/anomalyco/hex, ios/HEXShared/FullKeyboard/Autocorrect/
// AutocorrectEngine.swift and its +TokenPolicy, +SureFixes, +Dictionaries and +Spellings files),
// MIT License, Copyright (c) 2026 Christopher Langton. English only here.
import CoreGraphics
import Foundation

/// The parts of autocorrect that taps alone cannot decide: names, sure fixes and spellings.
public struct AutocorrectRules {
    /// The rarest word (-ln P in the typing model) that counts as common.
    static let commonWordCost = 10.0
    /// The rarest word a spelling fix may put in, and the shortest word it touches.
    static let spellingFixCost = 14.0
    static let spellingFixLength = 8

    let model: TypingModel
    /// The user's own words, as spelled.
    let ownWords: [String]
    /// Whether the dictionary accepts a word exactly as written.
    let isWord: (String) -> Bool
    /// The dictionary's guesses for a word, best first.
    let guesses: (String) -> [String]

    public init(model: TypingModel, ownWords: [String], isWord: @escaping (String) -> Bool, guesses: @escaping (String) -> [String]) {
        self.model = model
        self.ownWords = ownWords
        self.isWord = isWord
        self.guesses = guesses
    }

    private func isOwn(_ word: String) -> Bool { ownWords.contains { $0.caseInsensitiveCompare(word) == .orderedSame } }

    /// Whether `text` ends inside code: an opening backtick with no closing one.
    public static func endsInCode(_ text: String) -> Bool { !text.filter { $0 == "`" }.count.isMultiple(of: 2) }

    /// Whether `word` is a name written as one ("Mary"). Names that are also words ("John") count when
    /// books nearly always give them a capital; ordinary nouns ("Data") do not.
    func isName(_ word: String) -> Bool {
        guard word.count >= 2, word.first?.isUppercase == true, word.dropFirst().allSatisfy(\.isLowercase) else { return false }
        let lower = word.lowercased()
        if let share = TypingWordList.names?.percent(of: lower), share >= TypingDecoder.strongProperNounShare { return true }
        return !isWord(lower) && (isWord(word) || ownWords.contains(word))
    }

    /// "andMary" → "and Mary": Shift in the middle of a word is a missed space only when a common
    /// word comes before it and a name, or "I", after it. Other mixed case ("getUserId") stays.
    public func nameSplit(_ word: String) -> String? {
        guard word.first?.isLowercase == true, let boundary = word.firstIndex(where: \.isUppercase) else { return nil }
        let first = String(word[..<boundary]), second = String(word[boundary...])
        guard first.count >= 2, first.allSatisfy(\.isLowercase), second == "I" || isName(second),
              let cost = model.unigramCost(of: first), cost <= Self.commonWordCost,
              !model.contains(word), !isOwn(word) else { return nil }
        return first + " " + second
    }

    /// "Marys" → "Mary's". A real word or name that ends in s ("Toms", "James") stays.
    public func namePossessive(_ word: String) -> String? {
        let lower = word.lowercased()
        guard word.count >= 4, word.last == "s", !word.hasSuffix("ss"), !word.hasSuffix("ians"),
              word.first?.isUppercase == true, word.dropFirst().allSatisfy(\.isLowercase),
              !isWord(lower), !isOwn(word), !model.contains(word), TypingWordList.names?.contains(lower) != true else { return nil }
        let stem = String(word.dropLast())
        // The dictionary accepts made-up plurals of names, but only guesses real ones ("Lukas").
        guard isName(stem), !guesses(lower).contains(word) else { return nil }
        return stem + "'s"
    }

    /// A long misspelling typed as it was meant ("irrelivant"), which no nearby key explains: the
    /// dictionary's first guess, when it is a common word one letter or one swap away.
    public func spellingFix(_ word: String, startsSentence: Bool) -> String? {
        let lower = word.lowercased()
        guard word.count >= Self.spellingFixLength, !word.contains("'"), word.first?.isUppercase != true || startsSentence,
              !model.contains(lower), !isWord(word), let guess = guesses(word).first.map({ SmartPunctuation.plain($0).lowercased() }),
              guess.count == lower.count, guess.first == lower.first, guess.allSatisfy(\.isLetter),
              Autocorrection.distance(Array(lower), Array(guess)) == 1,
              let cost = model.unigramCost(of: guess), cost <= Self.spellingFixCost else { return nil }
        return guess
    }

    /// Whether a two-letter word is real beyond the dictionary, which accepts any two letters with a
    /// capital ("Js").
    public func knowsTwoLetters(_ word: String) -> Bool {
        let lower = word.lowercased()
        return model.contains(lower) || Self.spelling(of: lower) != nil || TypingWordList.names?.contains(lower) == true || isOwn(word)
    }

    /// The spelling of a lowercase word that has its own ("github" → "GitHub").
    public static func spelling(of word: String) -> String? {
        word == word.lowercased() ? TypingWordList.spellings?.text(of: word) : nil
    }

    /// Words a period makes an abbreviation: a period never corrects them.
    public static let abbreviations: Set<String> = [
        "approx", "appt", "apt", "assn", "asst", "ave", "blvd", "cf", "co", "corp", "dept", "dr",
        "eg", "est", "etc", "fig", "govt", "ie", "inc", "jr", "lb", "lbs", "ltd", "misc", "mr",
        "mrs", "ms", "mt", "no", "nr", "oz", "pp", "prof", "pt", "rd", "sr", "st", "vol", "vs", "wk", "yr",
    ]

    /// Missing apostrophes and common slips with only one possible meaning.
    public static let sureFixes: [String: String] = [
        // Pronoun & missing-apostrophe contractions
        "i": "I",
        "im": "I'm",
        "ive": "I've",
        "dont": "don't",
        "cant": "can't",
        "wont": "won't",
        "didnt": "didn't",
        "doesnt": "doesn't",
        "isnt": "isn't",
        "arent": "aren't",
        "wasnt": "wasn't",
        "werent": "weren't",
        "hasnt": "hasn't",
        "havent": "haven't",
        "hadnt": "hadn't",
        "wouldnt": "wouldn't",
        "couldnt": "couldn't",
        "shouldnt": "shouldn't",
        "mustnt": "mustn't",
        "neednt": "needn't",
        "youre": "you're",
        "youve": "you've",
        "youd": "you'd",
        "youll": "you'll",
        "theyre": "they're",
        "theyve": "they've",
        "theyd": "they'd",
        "theyll": "they'll",
        "weve": "we've",
        "shes": "she's",
        "hes": "he's",
        "itll": "it'll",
        "thats": "that's",
        "theres": "there's",
        "heres": "here's",
        "wheres": "where's",
        "whos": "who's",
        "whats": "what's",
        "hows": "how's",
        "whens": "when's",
        "whys": "why's",
        "aint": "ain't",
        "yall": "y'all",
        "oclock": "o'clock",
        "maam": "ma'am",
        "cmon": "c'mon",
        "wouldve": "would've",
        "couldve": "could've",
        "shouldve": "should've",
        "mightve": "might've",
        "mustve": "must've",
        // High-frequency QWERTY transpositions & fat-finger typos
        "teh": "the",
        "hte": "the",
        "taht": "that",
        "thta": "that",
        "adn": "and",
        "nad": "and",
        "wiht": "with",
        "iwth": "with",
        "waht": "what",
        "hwat": "what",
        "wich": "which",
        "whcih": "which",
        "thier": "their",
        "theri": "their",
        "recieve": "receive",
        "definately": "definitely",
        "seperate": "separate",
        "occured": "occurred",
        "untill": "until",
        "abotu": "about",
        "baout": "about",
        "becuase": "because",
        "beacuse": "because",
        "jsut": "just",
        "jstu": "just",
        "knwo": "know",
        "konw": "know",
        "tiem": "time",
        "tmie": "time",
        "shoudl": "should",
        "hsould": "should",
        "woudl": "would",
        "owuld": "would",
        "coudl": "could",
        "oculd": "could",
        "ahve": "have",
        "hvae": "have",
        "maek": "make",
        "mkae": "make",
        "thign": "thing",
        "hting": "thing",
        "peopel": "people",
        "poeple": "people",
        "workign": "working",
        "goign": "going",
        "doign": "doing",
        "runnign": "running",
        "comign": "coming",
        "thnaks": "thanks",
        "htanks": "thanks",
        "plase": "please",
        "pleaes": "please",
        "yuor": "your",
        "yoru": "your",
        "yuo": "you",
        "oyu": "you",
        "fomr": "from",
        "verry": "very",
        "evrey": "every",
        "realyl": "really",
        "realy": "really",
        "actualyl": "actually",
        "probalby": "probably",
        "tomorow": "tomorrow",
        "tommorow": "tomorrow",
        "tonihgt": "tonight",
        "tongiht": "tonight",
        "mesasge": "message",
        "messgae": "message",
        "keybaord": "keyboard",
        "keboard": "keyboard",
        "iphnoe": "iPhone",
        "ipohne": "iPhone",
    ]
}

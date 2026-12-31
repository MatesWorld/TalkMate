import UIKit
import CoreText
import TalkMateCore

/// Suggestions for the word at the cursor, best first.
struct TypingSuggestions {
    let candidates: [String]
    /// The candidate Apple-style autocorrection may apply on space or punctuation.
    let autocorrection: String?
    /// Whether a pick teaches Learn how I type: a text replacement's doesn't.
    let learns: Bool
    /// The emoji a text replacement gives for the word. Only a tap puts it in.
    var emoji: String? = nil
    static let none = TypingSuggestions(candidates: [], autocorrection: nil, learns: false)
}

/// The taps that typed the word at the cursor, and the keys they landed on.
struct TapReading {
    let taps: [KeyTap]
    let layout: LetterLayout
}

/// Spelling, completions, and local learning. Lookups are synchronous so a correction is
/// always ready when space is pressed, however fast the typing; UITextChecker requires the main actor.
@MainActor
final class TypingDictionary {
    /// Shared, so the dictionary it loads stays loaded for every keyboard in the process.
    private static let checker = UITextChecker()
    private lazy var checker = Self.checker
    /// Learn how I type's journal, and what the keys learned from it.
    private let journalURL: (@Sendable () throws -> URL)?
    private var readFailed = false
    private lazy var journal = load()
    private lazy var learned = journal.learning
    private var unsavedTaps = 0
    /// Words kept over an autocorrection: never corrected again until the keyboard closes (`endSession`).
    private var sessionKept = Set<String>()
    /// Settings › Keyboard › Learn how I type, read when the keyboard appears. Off, nothing is
    /// learned and nothing learned applies.
    var learnEnabled = true {
        didSet {
            if learnEnabled && readFailed {
                journal = load()
                learned = journal.learning
            }
            pendingWord = nil
            userWordsStale = true
            decisionCache = nil
        }
    }
    private var learning: TypingLearning { learnEnabled ? learned : TypingLearning() }
    /// Spatial autocorrect's decoder over the memory-mapped English model, initialized lazily on
    /// first spatial lookup rather than synchronously before `viewDidLoad`.
    private var decoder: TypingDecoder?
    private var decoderLoaded = false
    private var userWordsStale = true
    private var decisionCache: (word: String, taps: [KeyTap], previous: String?, layout: LetterLayout, neuralKey: String?, decision: TypingDecoder.Decision?)?
    /// Settings › Keyboard › Spatial autocorrect, read when the keyboard appears.
    var spatialEnabled = true { didSet { pendingWord = nil; decisionCache = nil } }
    var lingoboardPrediction: Lingoboard.Prediction?
    /// Whole-line neural typing model (Settings › Keyboard › Labs), when enabled and eligible.
    var neuralLM: (any TypingLMScoring)? { didSet { decisionCache = nil } }
    /// Whether the current field allows reading context for the neural typing model.
    var neuralLMReadsField = false { didSet { if oldValue != neuralLMReadsField { decisionCache = nil } } }
    /// Settings › Keyboard › Auto-capitalization: a name typed in lowercase takes its capital.
    var addsCapitals = true
    /// Adaptive touch, while it is on.
    var touch: TouchLearning? { didSet { decisionCache = nil } }
    /// The user's Text Replacements and contact names, from the system supplementary lexicon.
    private var replacements: [String: String] = [:]
    /// Text replacements that give an emoji. The bar offers them, but typing never puts one in place
    /// of a word: iOS doesn't say which entries the user made.
    private var emojiReplacements: [String: String] = [:]
    private var knownWords = Set<String>()
    /// The lexicon's own words as spelled ("Ziri"), for Spatial autocorrect.
    private var lexiconTerms: [String] = []
    private var lexiconReady = false
    private var vocabulary: Set<String>?
    /// Vocabulary terms as spelled ("GitHub"), and each word of a phrase.
    private var vocabularySpellings: [String: String] = [:]
    /// Cache only Apple's context-free answers. Space, the bar and a late neural result
    /// can all ask for the same word. Re-evaluate learning, taps and context every time.
    private var lastGuesses: (word: String, values: [String])?
    private var lastCompletions: (word: String, values: [String])?
    private var spellingCache: [String: Bool] = [:]
    private var pendingWord: TypedWordCandidate?
    /// Keep the position of a forward correction only until the next word ends.
    private struct CorrectionSite {
        static let contextLength = 8
        let document: UUID
        let prefix: String
        let suffix: String
        let correction: String
        let separator: String

        /// The host can trim distant text on each keystroke. Compare only the immediate neighbors.
        func matchesPrefix(_ before: Substring) -> Bool {
            before.suffix(Self.contextLength) == prefix
        }

        func matches(_ proxy: RetroactiveWordRepair.ProxySnapshot) -> Bool {
            guard proxy.document == document, let before = proxy.rawBefore else { return false }
            let after = proxy.after ?? ""
            let following = after.prefix(Self.contextLength)
            guard following == suffix || following == (separator + suffix).prefix(Self.contextLength) else { return false }
            if let selected = proxy.selectedText, !selected.isEmpty {
                return matchesPrefix(before[...]) && selected == correction
            }
            // The cursor may be in the replacement, or in the next word while backing up to it.
            let preceding = before.dropLast(TypingWord.currentToken(in: before)?.count ?? 0)
            if matchesPrefix(preceding) { return true }
            // Backspacing through a split correction ("fast path") crosses an internal space.
            for space in correction.indices where correction[space] == " " {
                let part = correction[...space]
                if preceding.hasSuffix(part), matchesPrefix(preceding.dropLast(part.count)) { return true }
            }
            let inserted = correction + separator
            return preceding.hasSuffix(inserted) && matchesPrefix(preceding.dropLast(inserted.count))
        }
    }
    private var correctionSite: CorrectionSite?
    /// The English spelling of the user's region (en_AU, en_GB, …), resolved lazily on first use.
    private lazy var language: String = {
        let regional = "en_" + (Locale.current.region?.identifier ?? "US")
        return UITextChecker.availableLanguages.contains(regional) ? regional : "en_US"
    }()

    init(journalURL: (@Sendable () throws -> URL)? = { try TypingDictionary.learningURL() }, checker: UITextChecker? = nil) {
        self.journalURL = journalURL
        if let checker { self.checker = checker }
    }

    private func loadDecoder() -> TypingDecoder? {
        if !decoderLoaded {
            decoderLoaded = true
            decoder = TypingModel.english.map { TypingDecoder(model: $0) }
            userWordsStale = true
        }
        return decoder
    }

    /// Drops cached spatial decisions and decoder scratch on a memory warning.
    func evictCaches() {
        decisionCache = nil
        decoder = nil
        decoderLoaded = false
        userWordsStale = true
        spellingCache = [:]
        lastGuesses = nil
        lastCompletions = nil
    }

    private(set) static var warmed = false
    private static var guessesWarmed = false

    /// Loads the spelling dictionary, which takes a few hundred milliseconds the first time, and
    /// adds up the letters words start with, so the first tap near a key's border doesn't.
    func warmUp() {
        _ = Self.wordStarts
        if !Self.warmed { _ = checkerRejects("teh") }
        if !Self.guessesWarmed { _ = guesses(for: "teh") }
    }

    func setLexicon(_ entries: [(input: String, text: String)]) {
        decisionCache = nil
        lexiconReady = true
        replacements = [:]
        emojiReplacements = [:]
        knownWords = []
        lexiconTerms = []
        for entry in entries {
            if entry.input == entry.text {
                knownWords.insert(entry.text.lowercased())
                lexiconTerms.append(entry.text)
            } else if EmojiText.containsEmoji(entry.text) {
                // The word itself stays as typed.
                knownWords.insert(entry.input.lowercased())
                emojiReplacements[entry.input.lowercased()] = entry.text
            } else { replacements[entry.input.lowercased()] = entry.text }
        }
        userWordsStale = true
    }

    /// `completing` means the cursor is still inside the word, so completions and autocorrection apply.
    /// `before` is the text before the cursor, for the word before. `reading` holds the taps that
    /// typed the word, when known: Spatial autocorrect then reads them. `beforePeriod` is whether a
    /// period ends the word, which may also be inside an address ("andMary.smith@example.com").
    func suggestions(for word: String, completing: Bool, before: String? = nil, reading: TapReading? = nil,
                     beforePeriod: Bool = false, includeCandidates: Bool = true) -> TypingSuggestions {
        let lower = word.lowercased()
        if let replacement = replacements[lower] {
            // Undoing it keeps the word as typed until the keyboard closes.
            let applies = completing && !sessionKept.contains(lower)
            return .init(candidates: includeCandidates ? [replacement] : [], autocorrection: applies ? replacement : nil, learns: false)
        }
        let previous = before.flatMap { TypingDecoder.previousWord($0, word: word) }
        let vocabularyTerm = vocabularySpellings[SmartPunctuation.plain(lower)]
        // Never corrected: the user's words, chat shorthand ("brb"), code, and a word that may not be
        // offered typed in full.
        let kept = sessionKept.contains(lower) || learning.rejected.contains(lower)
            || (lower.contains("’") && learning.rejected.contains(SmartPunctuation.plain(lower)))
            || (learnEnabled && journal.isRestoring(word))
        let inCode = before.map(AutocorrectRules.endsInCode) == true
        let known = kept || knownWords.contains(lower) || vocabularyTerm != nil
            || TypingDecoder.shorthand.contains(lower) || TypingDecoder.isBlocked(lower, after: previous)
            || inCode
        let learned = learning.typos[lower].map { [TypingWord.matchingCase($0, to: word)] } ?? []
        let misspelled = !known && isMisspelled(word)
        var seen = Set<String>()
        func unique(_ words: [String]) -> [String] {
            // Spatial autocorrect may read two words where the space was missed.
            words.filter { $0 != word && $0.split(separator: " ").allSatisfy { TypingWord.isEnglishWord(String($0)) }
                && mayOffer($0, after: previous) && seen.insert($0.lowercased()).inserted }
        }
        let snapshot = completing ? neuralSnapshot(before: before, token: word) : nil
        let decision = known || !completing ? nil : reading.flatMap {
            decide(word, $0, previous: previous, misspelled: misspelled, neural: snapshot)
        }
        var autocorrection: String?
        if completing, !known {
            autocorrection = correction(for: word, before: before ?? word, previous: previous, reading: reading, decision: decision,
                                        misspelled: misspelled, learned: learned.first, beforePeriod: beforePeriod)
        } else if completing, !kept, !inCode, let vocabularyTerm, isMisspelled(lower) {
            // A term spelled the user's way ("github" → "GitHub"), unless it is an ordinary word too.
            autocorrection = TypingWord.matchingCase(vocabularyTerm, to: word)
        }
        if let fix = autocorrection, fix == word || !mayOffer(fix, after: previous) { autocorrection = nil }
        // A separator needs the decision now, never bar alternatives or completions.
        guard includeCandidates else { return .init(candidates: [], autocorrection: autocorrection, learns: true) }
        let readings = decision?.readings.map { cased($0.text, typed: word) } ?? []
        var preferred = autocorrection.map { [$0] } ?? []
        if completing, !known, preferred.isEmpty, word != word.uppercased(),
           let contraction = RetroactiveWordRepair.suggestedContraction(for: word) {
            preferred.append(withoutAddedCapitals(contraction, typed: word))
        }
        var corrections = unique(preferred + learned + readings)
        if misspelled, corrections.count < (completing ? 2 : 3) {
            corrections += unique(guesses(for: word).map { TypingWord.matchingCase($0, to: word) })
        }
        guard completing else { return .init(candidates: Array(corrections.prefix(3)), autocorrection: nil, learns: true) }
        // Completions fill what corrections leave, as Apple's bar.
        let neuralCompletions: [String] = {
            guard corrections.count < 2, let snapshot, let model = TypingModel.english else { return [] }
            return unique(
                model.completions(of: lower, after: previous, allowing: { self.mayOffer($0, after: previous) }, neural: snapshot)
                    .map { TypingWord.matchingCase($0, to: word) }
            )
        }()
        let checkerCompletions = (corrections.count + neuralCompletions.count) >= 2 ? [] : unique(
            completions(for: word).map { TypingWord.matchingCase($0, to: word) }
        )
        let completions = neuralCompletions + checkerCompletions
        let candidates = Array((corrections + completions).prefix(2))
        return .init(candidates: candidates, autocorrection: autocorrection, learns: true, emoji: emojiReplacements[lower])
    }

    /// Boundary snapshot for `token` ending `before`, when the neural model may read this field.
    func neuralSnapshot(before: String?, token: String) -> TypingLMSnapshot? {
        guard neuralLMReadsField, let neuralLM, let before, before.hasSuffix(token) else { return nil }
        return neuralLM.snapshot(leftContext: String(before.dropLast(token.count)))
    }

    /// Whole-line neural next-word predictions after a word boundary (`before`).
    func nextWordSuggestions(before: String, capitalize: Bool, limit: Int = 3) -> [String] {
        guard neuralLMReadsField, limit > 0,
              let snapshot = neuralLM?.snapshot(leftContext: before),
              let model = TypingModel.english else { return [] }
        let previous = TypingDecoder.previousWord(before, word: "")
        let raw = model.neuralNextWords(
            from: snapshot,
            after: previous,
            allowing: { self.mayOffer($0, after: previous) },
            limit: limit
        )
        return raw.map { word in
            if capitalize, let first = word.first {
                return first.uppercased() + word.dropFirst()
            }
            return cased(word, typed: word.lowercased())
        }
    }

    /// What space puts in place of a word that may be corrected. The first rule that knows the word
    /// decides: a fix learned from the user, names, sure fixes, then the taps.
    private func correction(for word: String, before: String, previous: String?, reading: TapReading?,
                            decision: TypingDecoder.Decision?, misspelled: Bool, learned: String?, beforePeriod: Bool) -> String? {
        guard let model = TypingModel.english else { return misspelled ? closeSpelling(of: word) : nil }
        let plain = SmartPunctuation.plain(word), lower = plain.lowercased()
        let startsSentence = RetroactiveWordRepair.startsSentence(before: before, token: word)
        let rules = AutocorrectRules(model: model, ownWords: ownTerms, isWord: { !self.isMisspelled($0) }, guesses: { self.guesses(for: $0) })
        if misspelled, let learned, Autocorrection.permits(word, learned) { return learned }
        let allCaps = plain.count >= 2 && plain == plain.uppercased()
        if plain.dropFirst().contains(where: \.isUppercase), !allCaps { return beforePeriod ? nil : rules.nameSplit(plain) }
        if ["i'm", "i'll", "i've", "i'd"].contains(plain) { return withoutAddedCapitals("I" + plain.dropFirst(), typed: plain) }
        // In capitals only a missing apostrophe is sure ("DONT"): "NAD" may be an acronym.
        if let fix = AutocorrectRules.sureFixes[lower], !allCaps || (plain.count >= 3 && fix.contains("'")) {
            return withoutAddedCapitals(TypingWord.matchingCase(fix, to: plain), typed: plain)
        }
        guard !allCaps else { return nil }
        if !beforePeriod, learning.apostrophePreference[lower, default: 0] >= 0,
           let form = RetroactiveWordRepair.pronounContraction(plain, after: previous, model: model) {
            return withoutAddedCapitals(form, typed: plain)
        }
        if let possessive = rules.namePossessive(plain) { return beforePeriod ? nil : possessive }

        // Lingoboard sees letters, not fingers or missing spaces. Keep a split and defer to
        // a spatial correction when a tap landed towards another key.
        if misspelled, let prediction = lingoboardPrediction, prediction.request.word == lower,
           prediction.request == Lingoboard.Request(before: before),
           decision?.replacement?.contains(" ") != true,
           plain.first?.isLowercase == true || startsSentence,
           decision?.replacement == nil || reading.map({
               TypingDecoder.arePrecise($0.taps.map(\.point), on: lower, keys: TypingDecoder.Keys(layout: $0.layout), maxPitch: 0.25)
           }) == true {
            if let candidate = prediction.candidate, mayOffer(candidate, after: previous),
               !readsAsName(lower), !beforePeriod || plain.first?.isLowercase == true {
                return withoutAddedCapitals(cased(candidate, typed: plain), typed: plain)
            }
            if prediction.keep { return capitalised(plain) }
        }

        guard let decision, let reading else {
            // Without taps, the dictionary's close spelling still applies.
            guard misspelled else { return nil }
            return capitalised(plain) ?? closeSpelling(of: word)
        }
        let centred = TypingDecoder.areCentered(reading.taps.map(\.point), on: lower, keys: TypingDecoder.Keys(layout: reading.layout))
        // An unknown name typed dead centre on every key is meant.
        if misspelled, centred, plain.first?.isUppercase == true { return nil }
        if let fix = decision.replacement {
            // A precise first letter may be an identifier's prefix, not a slip.
            if misspelled, centred, fix == String(plain.dropFirst()) { return nil }
            let cased = cased(fix, typed: plain)
            return withoutAddedCapitals(cased.contains(" ") ? cased : capitalised(cased) ?? cased, typed: plain)
        }
        if decision.readings.isEmpty, let fix = rules.spellingFix(plain, startsSentence: startsSentence) {
            return withoutAddedCapitals(cased(fix, typed: plain), typed: plain)
        }
        return capitalised(plain)
    }

    /// The checker's first guess, when it is a swap, a missing apostrophe or otherwise close.
    private func closeSpelling(of word: String) -> String? {
        guard let guess = guesses(for: word).first else { return nil }
        let candidate = TypingWord.matchingCase(guess, to: word)
        return Autocorrection.permits(word, candidate) ? candidate : nil
    }

    /// A lowercase word with the capitals it is always written with ("mary" → "Mary", "github" →
    /// "GitHub"), or nil. Never with Auto-capitalization off.
    private func capitalised(_ word: String) -> String? {
        addsCapitals ? AutocorrectRules.spelling(of: word) ?? properNoun(word) : nil
    }

    /// `fix` in lowercase when Auto-capitalization is off and nothing typed had a capital, unless it
    /// is the user's own spelling.
    private func withoutAddedCapitals(_ fix: String, typed: String) -> String {
        guard !addsCapitals, !typed.contains(where: \.isUppercase), !ownTerms.contains(fix), !replacements.values.contains(fix) else { return fix }
        return fix.lowercased()
    }

    /// One word where a space was tapped for a letter on the row above ("deli ate" → "delicate"), or
    /// nil to keep both. `second` is the word being finished and `reading` its taps.
    func merge(_ first: RetroactiveWordRepair.FinishedWord, with second: String, reading: TapReading) -> String? {
        guard spatialEnabled, var decoder = loadDecoder(), let firstTaps = first.taps, let space = first.space,
              !KeyTap.taps(reading.taps, typing: second).isEmpty,
              !sessionKept.contains((first.text + " " + second).lowercased()),
              !AutocorrectRules.endsInCode(first.before) else { return nil }
        for word in [first.typed, first.text, second] {
            let lower = word.lowercased()
            if sessionKept.contains(lower) || learning.rejected.contains(lower) || knownWords.contains(lower)
                || TypingDecoder.shorthand.contains(lower) || word.dropFirst().contains(where: \.isUppercase)
                || ownTerms.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) { return nil }
        }
        syncUserWords(&decoder)
        // Personal centres never join words: the keys as drawn, with what Learn how I type knows, decide.
        guard let merged = decoder.merge(
            first: first.typed, firstTaps: firstTaps, space: space, second: second, secondTaps: reading.taps.map(\.point),
            previous: first.previous, firstIsValid: !isMisspelled(first.typed), secondIsValid: !isMisspelled(second),
            keys: stockKeys(reading.layout)
        ), mayOffer(merged, after: first.previous) else { return nil }
        return TypingWord.matchingCase(merged, to: first.typed.count > 1 ? first.typed : first.typed + "a")
    }

    /// The user's contacts and Vocabulary, as spelled.
    private var ownTerms: [String] { lexiconTerms + vocabularySpellings.values }

    private func guesses(for word: String) -> [String] {
        if let lastGuesses, lastGuesses.word == word { return lastGuesses.values }
        let range = NSRange(location: 0, length: word.utf16.count)
        Self.guessesWarmed = true
        let values = checker.guesses(forWordRange: range, in: word, language: language) ?? []
        lastGuesses = (word, values)
        return values
    }

    private func completions(for word: String) -> [String] {
        if let lastCompletions, lastCompletions.word == word { return lastCompletions.values }
        let range = NSRange(location: 0, length: word.utf16.count)
        let values = checker.completions(forPartialWordRange: range, in: word, language: language) ?? []
        lastCompletions = (word, values)
        return values
    }

    /// Whether neither the typing model's lists nor the dictionary has `word` as written.
    private func isMisspelled(_ word: String) -> Bool {
        if let known = spellingCache[word] { return known }
        if spellingCache.count >= 1024 { spellingCache = [:] }
        let result = readsAsMisspelled(word)
        spellingCache[word] = result
        return result
    }

    private func readsAsMisspelled(_ word: String) -> Bool {
        let lower = SmartPunctuation.plain(word).lowercased()
        guard TypingModel.english?.contains(lower) == true || TypingWordList.valid?.contains(lower) == true else { return checkerRejects(word) }
        // A listed word typed in lowercase that the dictionary has only with a capital is a name.
        guard word.count >= 2, word == word.lowercased(), checkerRejects(word) else { return false }
        return !checkerRejects(word.prefix(1).uppercased() + word.dropFirst())
    }

    private func checkerRejects(_ word: String) -> Bool {
        Self.warmed = true
        let range = NSRange(location: 0, length: word.utf16.count)
        return checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: language).location != NSNotFound
    }

    /// Gives the decoder the user's words and the words never to offer, when either changed.
    private func syncUserWords(_ decoder: inout TypingDecoder) {
        guard userWordsStale else { return }
        let shortcuts = replacements.values.filter { !$0.contains(" ") }
        // The user's own terms always count; kept and learned words only when they may be offered.
        let learned = (Array(learning.rejected) + Array(learning.typos.values)).filter { !TypingDecoder.isBlocked($0) }
        decoder.userWords = TypingDecoder.UserWords(ownTerms + shortcuts + learned, model: decoder.model)
        decoder.neverSuggest = TypingDecoder.NeverSuggest(TypingDecoder.blocked, model: decoder.model)
        self.decoder = decoder
        userWordsStale = false
    }

    /// The keys as drawn, moved by Learn how I type's offsets.
    private func stockKeys(_ layout: LetterLayout) -> TypingDecoder.Keys {
        TypingDecoder.Keys(layout: layout, offsets: learnEnabled ? journal.offsets(on: layout) : [:])
    }

    /// What Spatial autocorrect makes of the word's taps, or nil when it doesn't apply: off, no
    /// model, ALL-CAPS or mixed case, or taps that don't spell the word.
    private func decide(
        _ word: String,
        _ reading: TapReading,
        previous: String?,
        misspelled: Bool,
        neural: TypingLMSnapshot? = nil
    ) -> TypingDecoder.Decision? {
        guard spatialEnabled, var decoder = loadDecoder(), word.dropFirst() == word.dropFirst().lowercased(),
              !KeyTap.taps(reading.taps, typing: word).isEmpty else { return nil }
        let neuralKey = neural?.contextKey
        if let cache = decisionCache, cache.word == word, cache.taps == reading.taps, cache.previous == previous,
           cache.layout == reading.layout, cache.neuralKey == neuralKey { return cache.decision }
        syncUserWords(&decoder)
        decoder.neural = neural
        // Learn how I type's offsets move the centres; while Adaptive touch has a profile, its centres
        // read the taps and these stay the baseline no correction may go past.
        let stock = stockKeys(reading.layout)
        let personal = touch?.offsets(for: reading.layout) ?? [:]
        let keys = personal.isEmpty ? stock : TypingDecoder.Keys(layout: reading.layout, offsets: personal)
        let baseline = personal.isEmpty ? nil : stock
        let points = reading.taps.map(\.point)
        var literalIsValid = !misspelled || properNoun(word) != nil
        if !literalIsValid, word.count == 2,
           TypingDecoder.arePrecise(points, on: word, keys: TypingDecoder.Keys(layout: reading.layout), maxPitch: 0.25) {
            // Two letters tapped precisely ("qa") are an abbreviation, not a slip.
            literalIsValid = true
            decoder.parameters.validMargin = max(decoder.parameters.validMargin, 8)
        }
        if word.first?.isLowercase == true { decoder.properNouns = TypingWordList.names }
        let decision = SpatialAutocorrect.decide(decoder, taps: points, typed: word.lowercased(),
                                                 previous: previous,
                                                 literalIsValid: literalIsValid, keys: keys, baseline: baseline)
        decisionCache = (word, reading.taps, previous, reading.layout, neuralKey, decision)
        return decision
    }

    /// The typing model, baseline key centres, parameters, and blocked-word filter for retroactive repair.
    func retroactiveContext(for layout: LetterLayout?) -> (
        model: TypingModel,
        keys: TypingDecoder.Keys?,
        parameters: TypingDecoder.Parameters,
        neverSuggest: TypingDecoder.NeverSuggest
    )? {
        guard var decoder = loadDecoder() else { return nil }
        syncUserWords(&decoder)
        return (decoder.model, layout.map(stockKeys), decoder.parameters, decoder.neverSuggest)
    }

    /// Protection policy for retroactive `t-1` repair reflecting current session and learning state.
    func retroactiveProtection() -> RetroactiveWordRepair.ProtectionPolicy {
        RetroactiveWordRepair.ProtectionPolicy(
            suppressedInSession: sessionKept,
            rejected: learning.rejected,
            lexiconTerms: ownTerms + emojiReplacements.keys,
            shorthand: TypingDecoder.shorthand,
            addsCapitals: addsCapitals,
            apostrophePreference: learning.apostrophePreference
        )
    }

    /// Records an undone retroactive repair in learning without suppressing all other fixes for `wrong`.
    func recordRetroactiveUndone(wrong: String, right: String) {
        record(.undone, typed: right, final: wrong)
    }

    /// The user's own words for swipe typing: lexicon terms, one-word text replacements, and kept
    /// words that may be offered.
    var ownWords: [String] {
        lexiconTerms + replacements.values.filter { !$0.contains(" ") } + learning.rejected.filter { !TypingDecoder.isBlocked($0) }
    }

    /// Swipe's readings, best first once a rare name or abbreviation costs more: the model's
    /// lowercase list holds names ("gs", "kent") a loose swipe of a common word could read as, and
    /// they would go in capitalised mid-sentence. Common ones ("john", "york") cost nothing more.
    func ranked(_ candidates: [SwipeDecoder.Candidate], snapshot: TypingLMSnapshot? = nil) -> [String] {
        guard let model = TypingModel.english else { return [] }
        func rareName(_ text: String) -> Bool {
            guard readsAsName(text), !lexiconTerms.contains(where: { $0.caseInsensitiveCompare(text) == .orderedSame }) else { return false }
            return (model.unigramCost(of: text) ?? .infinity) > 10
        }
        return SwipeNeuralBlend.rank(
            candidates,
            model: model,
            snapshot: snapshot,
            rareNameCost: 4.0,
            isRareName: rareName,
            spelling: { self.properNoun($0) }
        ).map(\.text)
    }

    /// A swiped reading as it goes in: all capitals with caps lock, a capital first letter with
    /// `capital`, else a name the dictionary knows only capitalised ("monday" → "Monday"). A user's
    /// word with a capital that is also a common word ("Bell") is written as the sentence needs it.
    /// `names` false: a field without capitals, such as an address, so a name gets none either.
    func swipeCased(_ word: String, capital: Bool, capsLock: Bool, names: Bool) -> String {
        if capsLock { return word.uppercased() }
        guard let first = word.first else { return word }
        if capital { return first.uppercased() + word.dropFirst() }
        // With Auto-capitalization off, or in a field without capitals, no capital that wasn't asked
        // for ("i'm", "monday"), but the user's own spellings keep theirs.
        if !addsCapitals || !names { return lexiconTerms.contains(word) || replacements.values.contains(word) ? word : word.lowercased() }
        if readsAsName(word) { return first.uppercased() + word.dropFirst() }
        return cased(word, typed: word.lowercased())
    }

    /// The text replacement whose shortcut is `word`, if any.
    func textReplacement(for word: String) -> String? {
        let lower = word.lowercased()
        return replacements[lower] ?? emojiReplacements[lower]
    }

    /// Whether `word`, as the model spells it (lowercase), is one the dictionary knows only with a capital.
    private func readsAsName(_ word: String) -> Bool { word == word.lowercased() && word.count >= 2 && properNoun(word) != nil }

    /// Whether `candidate` may be offered after `previous`: never a slur or swear word, unless it
    /// is one of the user's own lexicon words.
    private func mayOffer(_ candidate: String, after previous: String?) -> Bool {
        !TypingDecoder.isBlocked(candidate, after: previous)
            || ownTerms.contains { $0.caseInsensitiveCompare(candidate) == .orderedSame }
            || replacements.values.contains { $0.caseInsensitiveCompare(candidate) == .orderedSame }
    }

    /// `word` capitalised when it is all lowercase and the dictionary knows it only that way (a
    /// name, day or place: "mary" → "Mary"), else nil.
    private func properNoun(_ word: String) -> String? {
        guard word == word.lowercased(), let first = word.first else { return nil }
        let capitalised = first.uppercased() + word.dropFirst()
        guard !isMisspelled(capitalised), isMisspelled(word) else { return nil }
        // The dictionary accepts any two letters with a capital ("Js").
        if word.count == 2, let model = TypingModel.english,
           !AutocorrectRules(model: model, ownWords: ownTerms, isWord: { _ in false }, guesses: { _ in [] }).knowsTwoLetters(word) { return nil }
        return capitalised
    }

    /// A reading cased as typed, less a capital it only has from the user's word list ("Bell" as
    /// a contact) when the dictionary knows it in lowercase.
    private func cased(_ reading: String, typed: String) -> String {
        var matched = TypingWord.matchingCase(reading, to: typed)
        // A missed space after "i" ("iwant") gives "I want", as "i" alone does.
        if matched.contains(" ") { matched = matched.split(separator: " ").map { $0 == "i" ? "I" : String($0) }.joined(separator: " ") }
        guard typed.first?.isUppercase != true, let first = matched.first, first.isUppercase, !matched.contains(" "),
              !matched.dropFirst().contains(where: \.isUppercase) else { return matched }
        let lower = first.lowercased() + matched.dropFirst()
        return isMisspelled(lower) ? matched : lower
    }

    // MARK: Dynamic hit targets

    /// The next-letter frequencies last read, kept while a tap's context is asked for again. Word
    /// starts add up every word, so they are kept for the process.
    private var nextLetterCache: (prefix: String, mass: [Character: Double]?)?
    private static let wordStarts = TypingModel.english?.nextLetters(after: "")

    /// The letter a tap going down at `point`, on `under`'s key, types (`LetterHitTargets`).
    /// Adaptive touch's centres read the tap while it has a profile in use. `readsWord`: the
    /// likelier next letter may take it, after `before`, the text before the cursor, which is
    /// read only for a tap near a border.
    func letter(at point: CGPoint, under: Character, layout: LetterLayout, readsWord: Bool,
                before: @autoclosure () -> String?) -> Character {
        LetterHitTargets.letter(at: point, under: under, layout: layout, personal: touch?.offsets(for: layout) ?? [:]) {
            readsWord ? nextLetters(after: before()) : nil
        }
    }

    /// How often each letter follows the word `before` ends with, or starts a word, in English.
    /// Nil where that says nothing: inside something that isn't a word, or one the model lacks.
    private func nextLetters(after before: String?) -> [Character: Double]? {
        guard let token = TypingWord.currentToken(in: before)?.lowercased() else {
            return before?.last?.isNumber == true ? nil : Self.wordStarts
        }
        if let cache = nextLetterCache, cache.prefix == token { return cache.mass }
        let mass = TypingModel.english?.nextLetters(after: token)
        nextLetterCache = (token, mass)
        return mass
    }

    // MARK: Learn how I type

    /// Autocorrect keeps Vocabulary terms. Neither they nor shortcuts are copied into the keyboard's journal.
    func setVocabulary(_ settings: DictationSettings?) {
        let terms = settings?.vocabulary.flatMap { [$0.term] + $0.aliases } ?? []
        let shortcuts = settings?.shortcuts.flatMap { [$0.phrase, $0.replacement] + $0.aliases } ?? []
        vocabulary = Set((terms + shortcuts).map { SmartPunctuation.plain($0).lowercased() })
        let spellings = settings?.vocabulary.flatMap { term in
            [term.term] + (term.term.contains(" ") ? term.term.split(separator: " ").map(String.init) : [])
        } ?? []
        vocabularySpellings = Dictionary(spellings.map { (SmartPunctuation.plain($0).lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        userWordsStale = true
        decisionCache = nil
    }

    func discardPendingWord() { pendingWord = nil }

    func interruptTyping() {
        discardPendingWord()
        correctionSite = nil
        if learnEnabled { journal.didFinish(nil) }
    }

    func checkPendingEdits(in snapshot: @autoclosure () -> RetroactiveWordRepair.ProxySnapshot) {
        guard pendingWord != nil || correctionSite != nil else { return }
        let proxy = snapshot()
        if let pendingWord, !pendingWord.stillPresent(in: proxy) { discardPendingWord() }
        if let correctionSite, !correctionSite.matches(proxy) { interruptTyping() }
    }

    /// Called only once the next word commits, after any retroactive repair has had its turn.
    func confirmPreviousWord(in proxy: RetroactiveWordRepair.ProxySnapshot, insertingNextWord: Bool = false) {
        guard let candidate = pendingWord else { return }
        pendingWord = nil
        guard learnEnabled, spatialEnabled, candidate.confirmed(in: proxy, insertingNextWord: insertingNextWord),
              lexiconReady, let vocabulary, let model = TypingModel.english else { return }
        func known(_ word: String) -> Bool {
            let lower = word.lowercased()
            return model.contains(lower) || TypingDecoder.shorthand.contains(lower)
                || knownWords.contains(lower) || sessionKept.contains(lower)
                || learning.rejected.contains(lower) || learning.typos[lower] != nil
                || vocabulary.contains(lower) || vocabularySpellings[lower] != nil || replacements[lower] != nil
                || !isMisspelled(lower) || !isMisspelled(lower.prefix(1).uppercased() + lower.dropFirst())
                || (word != lower && !isMisspelled(word))
                || replacements.values.contains { $0.lowercased() == lower }
                || learning.typos.values.contains { $0.lowercased() == lower }
        }
        guard candidate.isUnfamiliar(known: known, guesses: { lower in
            guesses(for: lower)
        }), journal.recordUnfamiliarWord(candidate.word) else { return }
        changed()
    }

    /// Only a word entered with the letter keys and left unchanged on space or return can count.
    func considerWord(_ word: String, separator: String, reading: TapReading, in proxy: RetroactiveWordRepair.ProxySnapshot) {
        guard learnEnabled, spatialEnabled, let model = TypingModel.english,
              let candidate = TypedWordCandidate(word: word, separator: separator, proxy: proxy),
              !model.contains(candidate.word.lowercased()),
              !TypingDecoder.isBlocked(candidate.word, after: TypingDecoder.previousWord(proxy.rawBefore ?? "", word: word)) else { return }
        let personal = touch?.offsets(for: reading.layout) ?? [:]
        let offsets = personal.isEmpty ? journal.offsets(on: reading.layout) : personal
        let keys = TypingDecoder.Keys(layout: reading.layout, offsets: offsets)
        if candidate.tapsFit(reading.taps, keys: keys, model: model) { pendingWord = candidate }
    }

    /// A suggestion picked in place of `typed`, counted once: as the fix for a word just erased
    /// ("wrod", erased, then "word" picked), else as a pick. Completions are recorded too; the
    /// learning leaves them out.
    func recordPicked(typed: String, final: String) {
        guard learnEnabled, !didFinish(final), typed.lowercased() != final.lowercased() else { return }
        record(.picked, typed: typed, final: final)
    }
    /// The keyboard closed: saves what it learned, and forgets this session's kept words.
    func endSession() {
        // A word half erased when the keyboard closed is not retyped by what comes next.
        interruptTyping()
        vocabulary = nil
        vocabularySpellings = [:]
        journal.endWordSession()
        save()
        sessionKept = []
        lastGuesses = nil
        lastCompletions = nil
        userWordsStale = true
        decisionCache = nil
    }
    /// `word` kept as typed: by undoing an autocorrection (`undone`, its correction), or by picking
    /// it over the autocorrection space would apply (`overCorrection`). Never corrected again this
    /// session, and after twice, never again.
    func recordKept(_ word: String, undone: String? = nil, overCorrection: String? = nil) {
        sessionKept.insert(word.lowercased())
        userWordsStale = true
        decisionCache = nil
        if let undone { record(.undone, typed: undone, final: word) }
        else if let overCorrection { record(.keptTyped, typed: overCorrection, final: word) }
    }
    func recordAutocorrected(typed: String, final: String, separator: String, in proxy: RetroactiveWordRepair.ProxySnapshot) {
        guard learnEnabled else { return }
        record(.autocorrected, typed: typed, final: final)
        guard let document = proxy.document, let before = proxy.rawBefore, before.hasSuffix(typed) else {
            journal.didFinish(nil)
            return
        }
        let limit = CorrectionSite.contextLength
        correctionSite = CorrectionSite(document: document, prefix: String(before.dropLast(typed.count).suffix(limit)),
                                        suffix: String((proxy.after ?? "").prefix(limit)), correction: final, separator: separator)
    }

    func recordRetroactiveCorrection(typed: String, final: String) {
        guard learnEnabled else { return }
        record(.autocorrected, typed: typed, final: final)
        // A previous-word repair has a separate undo action.
        journal.didFinish(nil)
    }

    func willReplaceSelection(in proxy: RetroactiveWordRepair.ProxySnapshot) {
        guard learnEnabled, let selection = proxy.selectedText else { return }
        checkPendingEdits(in: proxy)
        journal.willReplaceSelection(selection)
    }
    /// Delete is about to remove part of `word`, the word being typed.
    func willErase(in proxy: RetroactiveWordRepair.ProxySnapshot) {
        guard learnEnabled else { return }
        checkPendingEdits(in: proxy)
        if let site = correctionSite, let before = proxy.rawBefore, before.hasSuffix(site.correction),
           site.matchesPrefix(before.dropLast(site.correction.count)) {
            journal.willErase(site.correction)
            return
        }
        let word = TypingWord.currentToken(in: proxy.rawBefore)
        if let correctionSite, let word, word == correctionSite.correction, let before = proxy.rawBefore,
           !correctionSite.matchesPrefix(before.dropLast(word.count)) { return }
        journal.willErase(word)
    }
    /// Protect a restored word before the separator can autocorrect it again.
    @discardableResult func didFinish(_ word: String?) -> Bool {
        correctionSite = nil
        guard learnEnabled else { return false }
        let restored = word.map(journal.isRestoring) == true
        guard journal.didFinish(word, maySave: mayLearn) else { return false }
        if let word, restored { recordKept(word) }
        changed()
        return true
    }
    /// A letter tap, for where the user lands on each key.
    func recordTap(_ tap: KeyTap, layout: LetterLayout?) {
        guard learnEnabled, tap.showsAim, let cap = layout?.keys.first(where: { $0.letter == tap.letter })?.cap,
              cap.width > 0, cap.height > 0 else { return }
        journal.recordTap(tap.letter, dx: (tap.down.x - cap.midX) / cap.width, dy: (tap.down.y - cap.midY) / cap.height)
        unsavedTaps += 1
        if unsavedTaps >= 40 { save() }
    }
    private func record(_ kind: TypingJournal.Correction.Kind, typed: String, final: String) {
        guard learnEnabled else { return }
        correctionSite = nil
        journal.record(kind, typed: typed, final: final, maySave: mayLearn)
        changed()
    }
    /// Vocabulary terms and shortcuts, unless they are ordinary words too, stay out of the journal,
    /// also inside a fix ("and Zorvia", "Zorvia's").
    private func mayLearn(_ text: String) -> Bool {
        let plain = SmartPunctuation.plain(text).lowercased()
        let words = plain.split(separator: " ").map { $0.hasSuffix("'s") ? String($0.dropLast(2)) : String($0) }
        return ([plain] + words).allSatisfy {
            vocabularySpellings[$0] == nil && vocabulary?.contains($0) != true || !isMisspelled($0)
        }
    }
    private func changed() {
        let next = journal.learning
        if next != learned {
            learned = next
            userWordsStale = true
            decisionCache = nil
        }
        save()
    }

    private static let writer = DispatchQueue(label: "TalkMate.typing-journal", qos: .utility)
    /// Saves the journal off the main thread.
    func save() {
        guard let journalURL, learnEnabled else { return }
        let snapshot = journal
        guard !readFailed else { return }
        unsavedTaps = 0
        Self.writer.async {
            guard let url = try? journalURL(), let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }
    /// Before the typing journal, this file held suggestion counts and optional kept words.
    private struct LegacySuggestions: Decodable {
        struct Entry: Decodable {
            let typed: String
            let replacement: String
            let uses: Int
        }
        let entries: [Entry]
        let kept: [String]?
    }

    /// A missing file or the old suggestions format starts fresh. Locked or damaged files stay intact.
    private func load() -> TypingJournal {
        guard let journalURL else { return TypingJournal() }
        readFailed = false
        do {
            let url = try journalURL()
            let data = try Self.writer.sync { try Data(contentsOf: url) }
            let decoder = JSONDecoder()
            do {
                return try decoder.decode(TypingJournal.self, from: data)
            } catch DecodingError.keyNotFound(let key, _) where key.stringValue == "keys" {
                _ = try decoder.decode(LegacySuggestions.self, from: data)
                return TypingJournal()
            }
        } catch CocoaError.fileReadNoSuchFile {
            return TypingJournal()
        } catch {
            readFailed = true
            return TypingJournal()
        }
    }
    /// The keyboard's own learning folder: protected, excluded from backup, never in the App Group.
    nonisolated static func learningURL(_ name: String = "corrections.json") throws -> URL {
        var root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("KeyboardLearning", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.complete])
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        return root.appendingPathComponent(name)
    }
}

/// Adaptive touch (Settings › Keyboard › Labs) reads its switch from the shared App Group.
/// With Full Access, the keyboard saves averages in its own container in batches off the main
/// thread. Without it, learning lasts only for this keyboard process.
@MainActor
final class TouchLearning {
    nonisolated private static let fileName = "adaptive-touch.bin"
    /// Labels between saves; the keyboard also saves when it hides.
    private static let saveEvery = 400
    private static var shared: TouchLearning?
    private static let writer = DispatchQueue(label: "TalkMate.adaptive-touch", qos: .utility)

    let learner: AdaptiveTouch
    let persistent: Bool

    private init(persistent: Bool, saved: AdaptiveTouchModel?) {
        self.persistent = persistent
        learner = AdaptiveTouch(model: saved, generation: AdaptiveTouchSettings.resetAt)
        // A file learned before the latest reset, or damaged, goes.
        if persistent, saved != learner.model {
            Self.writer.async { try? FileManager.default.removeItem(at: TypingDictionary.learningURL(Self.fileName)) }
        }
    }

    /// Returns the already-loaded process instance for `persistent` without disk I/O, if any.
    static func cached(persistent: Bool) -> TouchLearning? {
        guard let shared, shared.persistent == persistent else { return nil }
        shared.applyReset()
        return shared
    }

    /// Saves and clears the shared instance when Adaptive touch is switched off.
    static func disable() {
        shared?.save()
        shared = nil
    }

    /// Loads the process's instance off `@MainActor` so `viewWillAppear` never blocks on disk I/O.
    static func loadCurrent(persistent: Bool) async -> TouchLearning {
        if let existing = cached(persistent: persistent) {
            return existing
        }
        shared?.save()
        let saved: AdaptiveTouchModel? = if persistent {
            await Task.detached(priority: .userInitiated) {
                guard let url = try? TypingDictionary.learningURL(Self.fileName),
                      let data = try? Data(contentsOf: url) else { return nil }
                return AdaptiveTouchModel(data: data)
            }.value
        } else {
            nil
        }
        if let existing = cached(persistent: persistent) {
            return existing
        }
        let created = TouchLearning(persistent: persistent, saved: saved)
        shared = created
        return created
    }

    /// Drops what was learned before the latest Reset touch learning.
    func applyReset() {
        guard learner.reset(to: AdaptiveTouchSettings.resetAt), persistent else { return }
        Self.writer.async { try? FileManager.default.removeItem(at: TypingDictionary.learningURL(Self.fileName)) }
    }

    func offsets(for layout: LetterLayout) -> [Character: CGVector] { learner.offsets(for: layout) }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func typed(_ tap: KeyTap, layout: LetterLayout?) {
        guard let layout else { return learner.forget() }
        learner.sync(layout)
        // A tap dynamic hit targets claimed says no more about the key's aim than a slide.
        learner.typed(tap.letter, down: tap.down, slid: !tap.showsAim, now: now)
    }
    func finish(token: String?, corrected: String? = nil, before: String?) {
        learner.finish(token: token, corrected: corrected, before: before, now: now)
        saveIfDue()
    }
    func picked(token: String, replacement: String, overCorrection: Bool, before: String?) {
        learner.picked(token: token, replacement: replacement, overCorrection: overCorrection, before: before, now: now)
        saveIfDue()
    }

    private func saveIfDue() { if learner.unsaved >= Self.saveEvery { save() } }

    /// Writes the averages (Full Access) off the main thread, never over a newer reset.
    func save() {
        applyReset()
        guard persistent, learner.unsaved > 0 else { return }
        learner.unsaved = 0
        let data = learner.model.serialized()
        let generation = learner.model.generation
        AdaptiveTouchSettings.summary = learner.summary
        Self.writer.async {
            guard let url = try? TypingDictionary.learningURL(Self.fileName) else { return }
            guard AdaptiveTouchSettings.resetAt <= generation else { try? FileManager.default.removeItem(at: url); return }
            try? data.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }
}

/// Swipe decoding and emoji search, which are too slow for the main actor.
actor TypingAssistant {
    private var decoder: SwipeDecoder?
    private var ownWords: [String] = []
    private var emoji: [EmojiEntry]?

    func prepareSwipe() {
        if decoder == nil, !Task.isCancelled { decoder = TypingModel.english.map { SwipeDecoder(model: $0, ownWords: ownWords) } }
    }
    /// Releases the swipe decoder and cached emoji catalog on a memory warning.
    func evictCaches() {
        decoder = nil
        emoji = nil
    }
    /// The user's words swipe reads beside the model's; the decoder is rebuilt when they change.
    func setOwnWords(_ words: [String]) {
        guard words != ownWords else { return }
        ownWords = words
        decoder = nil
    }
    /// The likeliest words for a swipe along `points` on `keys`, after `previous`, best first.
    func swipe(_ points: [CGPoint], keys: TypingDecoder.Keys, previous: String?, limit: Int) -> [SwipeDecoder.Candidate] {
        guard !Task.isCancelled else { return [] }
        prepareSwipe()
        guard !Task.isCancelled else { return [] }
        return decoder?.decode(points, keys: keys, previous: previous, limit: limit) ?? []
    }
    func searchEmoji(_ query: String, preferredTones: [String: String], usage: EmojiUsage, inline: Bool = false) -> [EmojiLibrary.SearchResult] {
        guard !Task.isCancelled else { return [] }
        if let library = EmojiLibrary.shared {
            return library.search(query, preferredTones: preferredTones, usage: usage, inline: inline)
        }
        return KeyboardResources.searchEmoji(query, in: supportedEmoji()).map {
            EmojiLibrary.SearchResult(symbol: $0.symbol, name: $0.name)
        }
    }
    /// Browsing sections after Frequently Used, limited to emoji this device can draw.
    func emojiSections(preferredTones: [String: String] = [:]) -> [(group: EmojiGroup, emoji: [String])] {
        if let library = EmojiLibrary.shared {
            return library.sections(preferredTones: preferredTones)
        }
        return EmojiGroup.sections(from: supportedEmoji())
    }
    private func supportedEmoji() -> [EmojiEntry] {
        if emoji == nil {
            // A catalog can be newer than the OS font. Hide unsupported sequences instead of displaying boxes.
            let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 32, nil)
            emoji = KeyboardResources.emoji.filter { entry in
                let text = NSAttributedString(string: entry.symbol, attributes: [.font: font])
                let line = CTLineCreateWithAttributedString(text)
                // Some mixed-tone sequences are layered glyphs with one emoji's advance.
                let width = CTLineGetTypographicBounds(line, nil, nil, nil)
                guard CTLineGetGlyphCount(line) > 0, width > 0, width <= 32 * 1.25 else { return false }
                let runs = CTLineGetGlyphRuns(line) as! [CTRun]
                return runs.allSatisfy { run in
                    var glyphs = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
                    CTRunGetGlyphs(run, CFRange(location: 0, length: glyphs.count), &glyphs)
                    let attributes = CTRunGetAttributes(run) as NSDictionary
                    guard let runFont = attributes[kCTFontAttributeName] else { return false }
                    return glyphs.allSatisfy { $0 != 0 } && CTFontCopyPostScriptName(runFont as! CTFont) as String == "AppleColorEmoji"
                }
            }
        }
        return emoji ?? []
    }
}

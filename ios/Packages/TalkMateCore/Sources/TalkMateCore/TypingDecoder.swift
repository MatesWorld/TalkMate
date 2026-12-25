// Spatial autocorrect's decoder, ported from Hex (github.com/anomalyco/hex, ios/HEXShared/FullKeyboard/
// TypingDecoder.swift), MIT License, Copyright (c) 2026 Christopher Langton. English only here.
import CoreGraphics
import Darwin
import Foundation

/// The English word list and word-pair language model (`Resources/en.hextm`, Hex's model built
/// from Google Books Ngram data), memory-mapped read-only. Mapped pages are clean and file-backed,
/// so iOS can drop them under pressure instead of counting them against the keyboard's memory.
public final class TypingModel: @unchecked Sendable {
    let wordCount: Int
    let bigramCount: Int
    let byteCount: Int
    /// Letter codes (1…) by character, and each code's character.
    let codes: [Character: UInt8]
    let characters: [Character]
    let apostropheCode: UInt8?
    private let base: UnsafeRawPointer
    private let offsetsAt: Int
    private let unigramAt: Int
    private let pairRowsAt: Int
    private let pairWordsAt: Int
    private let pairCostsAt: Int
    private let blobAt: Int

    /// The bundled English model, mapped once per process.
    public static let english: TypingModel? = Bundle.module.url(forResource: "en", withExtension: "hextm")
        .flatMap(TypingModel.init(url:))

    /// Nil for anything but a whole "HXTM" version 3 file.
    public init?(url: URL) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size >= 28 else { return nil }
        let size = Int(info.st_size)
        guard let mapped = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0), mapped != MAP_FAILED else { return nil }
        let base = UnsafeRawPointer(mapped)
        func u32(_ at: Int) -> Int { Int(base.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
        guard base.loadUnaligned(as: UInt32.self) == 0x4D54_5848, u32(4) == 3 else { munmap(mapped, size); return nil }
        let words = u32(8), bigrams = u32(12), blob = u32(16), letters = u32(20)
        guard letters < 255, 28 + 8 * letters <= size else { munmap(mapped, size); return nil }
        var codes: [Character: UInt8] = [:]
        var characters = [Character](repeating: " ", count: letters + 1)
        for i in 0..<letters {
            let at = 28 + 8 * i
            guard let scalar = Unicode.Scalar(u32(at)) else { munmap(mapped, size); return nil }
            let code = Int(base.load(fromByteOffset: at + 4, as: UInt8.self))
            guard code >= 1, code <= letters else { munmap(mapped, size); return nil }
            codes[Character(scalar)] = UInt8(code)
            characters[code] = Character(scalar)
        }
        let offsetsAt = 28 + 8 * letters
        let unigramAt = offsetsAt + 4 * (words + 1)
        var rowsAt = unigramAt + words
        rowsAt += (4 - rowsAt % 4) % 4
        let pairWordsAt = rowsAt + 4 * (words + 1)
        let pairCostsAt = pairWordsAt + 4 * bigrams
        let blobAt = pairCostsAt + bigrams
        guard blobAt + blob == size else { munmap(mapped, size); return nil }
        self.base = base
        byteCount = size
        self.codes = codes
        self.characters = characters
        apostropheCode = codes["'"]
        wordCount = words
        bigramCount = bigrams
        self.offsetsAt = offsetsAt
        self.unigramAt = unigramAt
        pairRowsAt = rowsAt
        self.pairWordsAt = pairWordsAt
        self.pairCostsAt = pairCostsAt
        self.blobAt = blobAt
    }

    deinit { munmap(UnsafeMutableRawPointer(mutating: base), byteCount) }

    @inline(__always) private func start(_ i: Int) -> Int {
        Int(base.loadUnaligned(fromByteOffset: offsetsAt + 4 * i, as: UInt32.self))
    }

    @inline(__always) func length(_ i: Int) -> Int { start(i + 1) - start(i) }

    /// The word's letter code at `depth`, or -1 past its end.
    @inline(__always) func byte(_ i: Int, _ depth: Int) -> Int {
        let s = start(i)
        guard depth < start(i + 1) - s else { return -1 }
        return Int(base.load(fromByteOffset: blobAt + s + depth, as: UInt8.self))
    }

    func word(_ i: Int) -> String {
        let s = start(i)
        return String((s..<start(i + 1)).map { characters[Int(base.load(fromByteOffset: blobAt + $0, as: UInt8.self))] })
    }

    /// The word's letter codes, read in place from the mapped file (swipe typing reads thousands a swipe).
    @inline(__always) func withCodes<R>(_ i: Int, _ body: (UnsafeRawBufferPointer) -> R) -> R {
        let s = start(i)
        return body(UnsafeRawBufferPointer(start: base.advanced(by: blobAt + s), count: start(i + 1) - s))
    }

    /// The word's letter codes, or nil when it has a letter the model lacks.
    func encode(_ word: String) -> [UInt8]? {
        var out: [UInt8] = []
        for c in word {
            guard let code = codes[c == "’" ? "'" : c] else { return nil }
            out.append(code)
        }
        return out
    }

    /// -ln P(word), in nats.
    @inline(__always) func unigramCost(_ i: Int) -> Double {
        Double(base.load(fromByteOffset: unigramAt + i, as: UInt8.self)) / 8
    }

    @inline(__always) func unigramByte(_ i: Int) -> Int {
        Int(base.load(fromByteOffset: unigramAt + i, as: UInt8.self))
    }

    func pairRowRange(for a: Int) -> Range<Int>? {
        guard a >= 0, a < wordCount else { return nil }
        let start = Int(base.loadUnaligned(fromByteOffset: pairRowsAt + 4 * a, as: UInt32.self))
        let end = Int(base.loadUnaligned(fromByteOffset: pairRowsAt + 4 * (a + 1), as: UInt32.self))
        guard start <= end, end <= bigramCount else { return nil }
        return start..<end
    }

    @inline(__always) func pairWord(_ link: Int) -> Int {
        Int(base.loadUnaligned(fromByteOffset: pairWordsAt + 4 * link, as: UInt32.self))
    }

    @inline(__always) func pairCostByte(_ link: Int) -> Int {
        Int(base.load(fromByteOffset: pairCostsAt + link, as: UInt8.self))
    }

    /// -ln P(b | a), in nats, when the pair is in the model.
    func bigramCost(_ a: Int, _ b: Int) -> Double? {
        guard a >= 0, a < wordCount else { return nil }
        var lo = Int(base.loadUnaligned(fromByteOffset: pairRowsAt + 4 * a, as: UInt32.self))
        let end = Int(base.loadUnaligned(fromByteOffset: pairRowsAt + 4 * (a + 1), as: UInt32.self))
        guard lo <= end, end <= bigramCount else { return nil }
        var hi = end
        let target = UInt32(b)
        while lo < hi {
            let mid = (lo + hi) / 2
            if base.loadUnaligned(fromByteOffset: pairWordsAt + 4 * mid, as: UInt32.self) < target { lo = mid + 1 } else { hi = mid }
        }
        guard lo < end, base.loadUnaligned(fromByteOffset: pairWordsAt + 4 * lo, as: UInt32.self) == target else { return nil }
        return Double(base.load(fromByteOffset: pairCostsAt + lo, as: UInt8.self)) / 8
    }

    func index(of word: String) -> Int? {
        encode(word.lowercased()).flatMap { index(ofCodes: $0) }
    }

    /// -ln P(word), in nats, when the model knows it: about 10 for its 2,500th word.
    public func unigramCost(of word: String) -> Double? { index(of: word).map(unigramCost) }

    /// Whether the model knows `word` in any case.
    public func contains(_ word: String) -> Bool { index(of: word) != nil }

    /// Whether the model has `word` following `previous` as a bigram pair.
    public func hasPair(_ word: String, after previous: String) -> Bool {
        guard let a = index(of: previous), let b = index(of: word) else { return false }
        return bigramCost(a, b) != nil
    }

    /// Stupid-backoff (+0.92 nats) bigram log-cost with a rare-tail unigram cap on 4+ letter words.
    public func calibratedPairCost(of word: String, after previous: String?, unknownCost: Double = 15.0) -> Double {
        guard let wordIndex = index(of: word) else { return unknownCost }
        let unigram = word.count >= 4 ? min(unknownCost, unigramCost(wordIndex)) : unigramCost(wordIndex)
        let backoff = 0.92 + unigram
        guard let previous, let prevIndex = index(of: previous), let pair = bigramCost(prevIndex, wordIndex) else {
            return backoff
        }
        return min(pair, backoff)
    }

    func index(ofCodes bytes: some Collection<UInt8>, extra: UInt8? = nil) -> Int? {
        var lo = 0, hi = wordCount
        for (depth, b) in bytes.enumerated() {
            (lo, hi) = narrow(lo, hi, depth: depth, byte: Int(b))
            if lo >= hi { return nil }
        }
        if let extra {
            (lo, hi) = narrow(lo, hi, depth: bytes.count, byte: Int(extra))
            if lo >= hi { return nil }
            return length(lo) == bytes.count + 1 ? lo : nil
        }
        return length(lo) == bytes.count ? lo : nil
    }
}

/// A word list sorted by letter codes, searchable letter by letter: the model's, or the user's.
protocol TypingWords {
    var wordCount: Int { get }
    func length(_ i: Int) -> Int
    /// The word's letter code at `depth`, or -1 past its end.
    func byte(_ i: Int, _ depth: Int) -> Int
}

extension TypingWords {
    /// The words in `lo..<hi` (which share their first `depth` codes) whose next code is `byte`.
    func narrow(_ lo: Int, _ hi: Int, depth: Int, byte target: Int) -> (Int, Int) {
        var a = lo, b = hi
        while a < b {
            let mid = (a + b) / 2
            if byte(mid, depth) < target { a = mid + 1 } else { b = mid }
        }
        var c = a, d = hi
        while c < d {
            let mid = (c + d) / 2
            if byte(mid, depth) <= target { c = mid + 1 } else { d = mid }
        }
        return (a, c)
    }
}

extension TypingModel: TypingWords {}

/// Spatial autocorrect: a noisy-channel word decoder. Each tap is scored against every letter with
/// a 2D Gaussian around the key's centre, words are searched in the model's sorted word list (and
/// the user's own words) with a beam, and the word-pair model weighs them by the word before. A
/// missed space is tried by splitting the taps in two. What was typed is replaced only when the
/// best reading beats it by a margin, a larger one when what was typed is itself a word.
public struct TypingDecoder: Sendable {
    public struct Parameters: Equatable, Sendable {
        // Hex's values, tuned on its English benchmark.
        /// Touch spread as a share of the key pitch.
        var sigmaX = 0.29
        var sigmaY = 0.26
        public var lmWeight = 1.5
        var deletionCost = 7.0
        var insertionCost = 7.0
        var transpositionCost = 5.0
        var spaceOmissionCost = 6.0
        /// A tap on the bottom row's upper half read as a space the finger missed ("ofbthe"):
        /// this, plus `spaceTapWeight` times how much nearer its letter row than the space bar it
        /// landed. Below the row's centre such a tap costs `spaceOmissionCost`.
        var spaceTapCost = 5.0
        var spaceTapWeight = 0.25
        /// A space tap is read as a letter meant on the row above ("deli ate" for "delicate") only
        /// when the row is at most this many nats less likely than the space bar for it: within
        /// about the bar's top fifth.
        var mergeReach = 3.0
        var maxEdits = 1
        var beam = 48
        /// How many of the model's words, the nearest to the taps first, are weighed for a word.
        var candidates = 5
        /// Nats the best reading must beat what was typed by to replace it on space.
        var autoMargin = 2.0
        /// The same when what was typed is itself a word.
        public var validMargin = 7.0
        /// Only a known word pair plus an ambiguous substitution tap can use this (`contextualMargin`).
        var contextualValidMargin = 5.5
        /// Language-model cost of a word the model lacks that the dictionary accepts, and of one
        /// nothing accepts.
        var unknownValidCost = 15.0
        var unknownCost = 22.0
        var maxTapCost = 9.0
        /// A one-letter word stands alone in a split only when commoner than this (-ln p).
        var oneLetterWordCost = 7.0
        /// Language-model cost of one of the user's own words the model lacks (about the 10,000th word).
        var userWordCost = 11.0
        /// Extra nats to turn a lowercase word into one nearly always written with a capital
        /// (`properNouns`), unless it is one of the user's own words.
        var properNounPenalty = 3.5

        public init() {}
    }

    /// The letter keys taps are read against.
    public struct Keys: Equatable, Sendable {
        /// Each letter key's centre, moved to where this user aims when Adaptive touch has learned it.
        public var centres: [Character: CGPoint]
        public var pitch: CGSize
        /// The bottom letter row's centre, below which a tap may have been meant for space.
        public var bottomRowY: CGFloat
        public var space: CGRect?

        public init(centres: [Character: CGPoint], pitch: CGSize, bottomRowY: CGFloat, space: CGRect? = nil) {
            self.centres = centres
            self.pitch = pitch
            self.bottomRowY = bottomRowY
            self.space = space
        }

        /// `layout`'s letter keys, each centre moved by `offsets` (points, by letter).
        public init(layout: LetterLayout, offsets: [Character: CGVector] = [:]) {
            var centres: [Character: CGPoint] = [:]
            var bottom: CGFloat = 0
            for key in layout.keys {
                let shift = offsets[key.letter] ?? .zero
                centres[key.letter] = CGPoint(x: key.cap.midX + shift.dx, y: key.cap.midY + shift.dy)
                bottom = max(bottom, key.cap.midY)
            }
            self.init(centres: centres, pitch: layout.pitch, bottomRowY: bottom, space: layout.space)
        }
    }

    public struct Reading: Equatable, Sendable {
        public var text: String
        public var cost: Double
    }

    public struct Decision: Equatable, Sendable {
        /// What space should put in place of what was typed, or nil to keep it.
        public var replacement: String?
        /// Readings better than what was typed, best first, for the suggestion bar.
        public var readings: [Reading]
        public var literalCost: Double
    }

    /// The user's own words (contact names and other lexicon terms, text replacements' one-word
    /// outputs, kept words, learned fixes), as spelled, each scored as a moderately common word.
    public struct UserWords: TypingWords, Sendable {
        private(set) var codes: [[UInt8]] = []
        private(set) var texts: [String] = []
        private var lookup: [[UInt8]: Int] = [:]

        public init() {}

        public init(_ words: [String], model: TypingModel) {
            var byCodes: [[UInt8]: String] = [:]
            for word in words {
                guard word.count >= 2, word.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "’" }),
                      let encoded = model.encode(word.lowercased()) else { continue }
                if byCodes[encoded] == nil { byCodes[encoded] = word }
            }
            codes = byCodes.keys.sorted { $0.lexicographicallyPrecedes($1) }
            texts = codes.map { byCodes[$0]! }
            for (i, c) in codes.enumerated() { lookup[c] = i }
        }

        var wordCount: Int { codes.count }
        var isEmpty: Bool { codes.isEmpty }
        func length(_ i: Int) -> Int { codes[i].count }
        func byte(_ i: Int, _ depth: Int) -> Int { depth < codes[i].count ? Int(codes[i][depth]) : -1 }
        func index(of encoded: [UInt8]) -> Int? { lookup[encoded] }
    }

    /// Model words and two-word readings never offered (slurs and swear words): still scored as
    /// words, so what was typed is read right, but never a reading or a replacement.
    public struct NeverSuggest: Equatable, Sendable {
        struct Pair: Hashable, Sendable {
            var first: Int
            var second: Int
        }
        var words: Set<Int> = []
        var pairs: Set<Pair> = []

        public init() {}

        /// `blocked`'s words and two-word expressions that are in `model`.
        public init(_ blocked: [String], model: TypingModel) {
            for entry in blocked {
                let parts = entry.split(separator: " ").map(String.init)
                if parts.count == 1, let i = model.index(of: entry) { words.insert(i) }
                if parts.count == 2, let a = model.index(of: parts[0]), let b = model.index(of: parts[1]) {
                    pairs.insert(Pair(first: a, second: b))
                }
            }
        }

        /// Whether `word` after `previous` makes a blocked two-word expression.
        func follows(_ word: Int, after previous: Int?) -> Bool {
            guard let previous, !pairs.isEmpty else { return false }
            return pairs.contains(Pair(first: previous, second: word))
        }
    }

    public let model: TypingModel
    public var parameters = Parameters()
    public var userWords = UserWords()
    public var neverSuggest = NeverSuggest()
    public var neural: TypingLMSnapshot?
    /// How often each name is written with a capital, set for a word typed in lowercase, so that
    /// turning it into a name needs extra evidence.
    public var properNouns: TypingWordList?
    /// The share (percent) of capitals from which a word counts as a name.
    public static let strongProperNounShare = 90

    public init(model: TypingModel, parameters: Parameters = Parameters(), neural: TypingLMSnapshot? = nil) {
        self.model = model
        self.parameters = parameters
        self.neural = neural
    }

    private func properNounCost(for word: String) -> Double {
        guard parameters.properNounPenalty > 0, let properNouns else { return 0 }
        let lower = word.lowercased()
        if let codes = model.encode(lower), userWords.index(of: codes) != nil { return 0 }
        guard let share = properNouns.percent(of: lower), share >= Self.strongProperNounShare else { return 0 }
        return parameters.properNounPenalty
    }

    /// `typed` is the lowercase letters the keys resolved, one per tap. Nil when the model
    /// can't read it (a letter it lacks, or taps that don't match).
    public func decide(taps: [CGPoint], typed: String, previous: String?, literalIsValid: Bool, keys: Keys) -> Decision? {
        guard taps.count == typed.count, !typed.isEmpty, let letters = model.encode(typed),
              !letters.contains(where: { $0 == model.apostropheCode }),
              let costs = Self.tapCostMatrix(taps: taps, model: model, keys: keys, parameters: parameters) else { return nil }
        let prev = previous.flatMap { model.index(of: $0) }

        var literalCost = 0.0
        for (i, code) in letters.enumerated() {
            let c = costs[i][Int(code)]
            guard c.isFinite else { return nil }
            literalCost += c
        }
        let literalIndex = model.index(ofCodes: letters)
        let literalIsYours = userWords.index(of: letters) != nil
        let literalLM = calibratedLiteralLM(
            index: literalIndex, letters: letters, valid: literalIsValid, isYours: literalIsYours, prev: prev
        )
        literalCost += parameters.lmWeight * literalLM
        let isKnownWord = literalIndex != nil || literalIsValid || literalIsYours

        // The model's readings with the typing model's own costs first: the neural model's
        // frame may measure from the best of them (`neuralFrame`).
        var own: [(text: String, spatial: Double, lm: Double)] = []
        for (word, spatial) in search(model, costs, range: 0..<costs.count, limit: parameters.candidates, maxEdits: parameters.maxEdits, skipping: neverSuggest.words)
        where word != literalIndex && !neverSuggest.follows(word, after: prev) {
            own.append((model.word(word), spatial, lmCost(word, after: prev)))
        }
        let frame = neuralFrame(
            typed: typed, literalLM: literalLM, isKnownWord: isKnownWord, isYours: literalIsYours,
            readings: neural == nil ? [] : own.map { ($0.text, $0.spatial + parameters.lmWeight * $0.lm, $0.lm) }
        )
        var readings: [Reading] = []
        /// What the neural model added to each reading's cost.
        var neuralShare: [String: Double] = [:]
        for reading in own {
            let lm = neuralLM(reading.lm, word: reading.text, frame: frame)
            if lm != reading.lm { neuralShare[reading.text] = parameters.lmWeight * (lm - reading.lm) }
            readings.append(Reading(
                text: reading.text,
                cost: reading.spatial + parameters.lmWeight * lm + properNounCost(for: reading.text)
            ))
        }
        if !userWords.isEmpty {
            for (word, spatial) in search(userWords, costs, range: 0..<costs.count, limit: 3, maxEdits: parameters.maxEdits)
            where userWords.codes[word] != letters {
                readings.append(Reading(text: userWords.texts[word], cost: spatial + parameters.lmWeight * parameters.userWordCost))
            }
        }
        if letters.count >= 3 {
            readings += splitReadings(costs, taps: taps, letters: letters, keys: keys, prev: prev)
        }
        func ranked(_ list: [Reading]) -> [Reading] {
            var seen = Set<String>()
            return list.sorted { $0.cost < $1.cost }.filter {
                $0.text.lowercased() != typed && $0.cost < literalCost && seen.insert($0.text.lowercased()).inserted
            }
        }
        /// The best of `list`, when it clears what was typed by its margin.
        func choice(_ list: [Reading]) -> String? {
            guard let best = list.first else { return nil }
            let accentOnly = Self.withoutAccents(best.text.lowercased()) == Self.withoutAccents(typed)
            var margin = isKnownWord ? parameters.validMargin : parameters.autoMargin
            if isKnownWord, !literalIsYours {
                margin = contextualMargin(margin, typed: typed, reading: best.text, previous: previous,
                                          literalLM: literalLM, costs: costs, taps: taps, keys: keys)
            }
            if !accentOnly, isKnownWord, list.count >= 2, list[1].cost - best.cost < 0.75 {
                // Two nearly tied rewrites of an already-valid word need slightly clearer evidence.
                margin += 0.75
            }
            return literalCost - best.cost >= margin && neuralAllows(best.text, accentOnly: accentOnly, frame: frame) ? best.text : nil
        }
        let every = readings
        readings = ranked(every)
        var replacement = choice(readings)
        if replacement == nil, !neuralShare.isEmpty {
            // Mixing the two models never takes a correction away: one the typing model alone
            // would make stands, unless the neural model itself objects (`neuralAllows`).
            let alone = ranked(every.map { Reading(text: $0.text, cost: $0.cost - (neuralShare[$0.text] ?? 0)) })
            if let text = choice(alone), let reading = alone.first {
                replacement = text
                readings.removeAll { $0.text.lowercased() == text.lowercased() }
                readings.insert(reading, at: 0)
            }
        }
        // Nothing above could read a word that is no word and no dictionary's: a missed
        // space may still explain it, with a slip in the second word or three or more
        // words run together. Never second-guess a dictionary word, one of yours, or a
        // likelier reading that only missed the margin.
        if replacement == nil, literalIndex == nil, !literalIsValid, !literalIsYours,
           letters.count >= 5,
           let fallback = missedSpaceReading(costs: costs, letters: letters, prev: prev, literalCost: literalCost) {
            let best = readings.first
            if best == nil || fallback.cost <= best!.cost
                || best!.text.lowercased() == fallback.text.lowercased() {
                replacement = fallback.text
                readings.removeAll { $0.text.lowercased() == fallback.text.lowercased() }
                readings.insert(fallback, at: 0)
            }
        }
        return Decision(replacement: replacement, readings: Array(readings.prefix(3)), literalCost: literalCost)
    }

    /// Language-model cost of what was literally typed. A valid dictionary word of four or more
    /// letters that happens to sit in the model's rare tail (-ln P up to 31.875) is never
    /// charged more than `unknownValidCost`, and regular English inflections inherit a floor
    /// from their stem when commoner.
    private func calibratedLiteralLM(index: Int?, letters: [UInt8], valid: Bool, isYours: Bool, prev: Int?) -> Double {
        var lm = index.map { lmCost($0, after: prev) }
            ?? (valid ? parameters.unknownValidCost : parameters.unknownCost)
        if valid, letters.count >= 4 {
            lm = min(lm, parameters.unknownValidCost)
            if letters.count >= 5, let stemLM = inflectedStemLM(letters) {
                lm = min(lm, stemLM)
            }
        }
        if isYours { lm = min(lm, parameters.userWordCost) }
        return lm
    }

    private func inflectedStemLM(_ letters: [UInt8]) -> Double? {
        func code(_ ch: Character) -> UInt8? { model.codes[ch] }
        guard let s = code("s"), let e = code("e"), let d = code("d"),
              let i = code("i"), let n = code("n"), let g = code("g"),
              let l = code("l"), let y = code("y"), let r = code("r") else { return nil }
        var best: Double?
        func tryStem(_ stem: ArraySlice<UInt8>, extra: UInt8? = nil, penalty: Double) {
            guard stem.count + (extra == nil ? 0 : 1) >= 3,
                  let idx = model.index(ofCodes: stem, extra: extra) else { return }
            let c = 0.92 + model.unigramCost(idx) + penalty
            if c < best ?? .infinity { best = c }
        }
        if letters.last == s {
            tryStem(letters.dropLast(1), penalty: 1.4)
            if letters.count >= 6, letters[letters.count - 2] == e {
                tryStem(letters.dropLast(2), penalty: 1.6)
            }
        } else if letters.count >= 6, letters.suffix(2).elementsEqual([e, d]) {
            tryStem(letters.dropLast(2), penalty: 1.6)
            tryStem(letters.dropLast(1), penalty: 1.6)
        } else if letters.count >= 6, letters.suffix(2).elementsEqual([l, y]) || letters.suffix(2).elementsEqual([e, r]) {
            tryStem(letters.dropLast(2), penalty: 1.8)
        } else if letters.count >= 7, letters.suffix(3).elementsEqual([i, n, g]) {
            let root = letters.dropLast(3)
            tryStem(root, penalty: 1.8)
            tryStem(root, extra: e, penalty: 1.8)
        }
        return best
    }

    /// Whether `decide` with `keys` would put `reading` (one word) in place of what was typed: it
    /// beats the literal by the margin. Nil for a two-word reading, which only `decide` can tell.
    /// Adaptive touch asks with the stock centres, so a correction it applies is one the keyboard
    /// would apply without it.
    public func replaces(with reading: String, taps: [CGPoint], typed: String, previous: String?, literalIsValid: Bool, keys: Keys) -> Bool? {
        guard !reading.contains(" ") else { return nil }
        guard taps.count == typed.count, !typed.isEmpty, let letters = model.encode(typed),
              !letters.contains(where: { $0 == model.apostropheCode }),
              let codes = model.encode(reading.lowercased()),
              let costs = Self.tapCostMatrix(taps: taps, model: model, keys: keys, parameters: parameters) else { return false }
        let prev = previous.flatMap { model.index(of: $0) }
        var literalCost = 0.0
        for (i, code) in letters.enumerated() {
            let c = costs[i][Int(code)]
            guard c.isFinite else { return false }
            literalCost += c
        }
        let literalIndex = model.index(ofCodes: letters)
        let literalIsYours = userWords.index(of: letters) != nil
        let literalLM = calibratedLiteralLM(
            index: literalIndex, letters: letters, valid: literalIsValid, isYours: literalIsYours, prev: prev
        )
        literalCost += parameters.lmWeight * literalLM
        let isKnownWord = literalIndex != nil || literalIsValid || literalIsYours

        var readingLM = Double.infinity
        var frame: NeuralFrame?
        if let index = model.index(ofCodes: codes), !neverSuggest.words.contains(index) {
            // As `decide` reads it: mixed with the neural model's odds where that favours the
            // reading, never above the typing model's own cost.
            let own = lmCost(index, after: prev)
            frame = neuralFrame(
                typed: typed, literalLM: literalLM, isKnownWord: isKnownWord, isYours: literalIsYours,
                readings: [(reading.lowercased(), own, own)]
            )
            readingLM = min(own, neuralLM(own, word: reading.lowercased(), frame: frame))
        }
        if userWords.index(of: codes) != nil { readingLM = min(readingLM, parameters.userWordCost) }
        guard readingLM.isFinite else { return false }
        var margin = (literalIndex != nil || literalIsValid || literalIsYours) ? parameters.validMargin : parameters.autoMargin
        if (literalIndex != nil || literalIsValid), !literalIsYours {
            margin = contextualMargin(margin, typed: typed, reading: reading, previous: previous,
                                      literalLM: literalLM, costs: costs, taps: taps, keys: keys)
        }
        let accentOnly = Self.withoutAccents(reading.lowercased()) == Self.withoutAccents(typed)
        guard neuralAllows(reading.lowercased(), accentOnly: accentOnly, frame: frame) else { return false }
        let namePenalty = properNounCost(for: reading)
        // Usually one alignment the search would also try already clears it: no search then.
        if let bound = alignedCost(codes, costs), literalCost - (bound + parameters.lmWeight * readingLM + namePenalty) >= margin {
            return true
        }
        guard let spatial = search(OneWord(codes: codes), costs, range: 0..<costs.count, limit: 1, maxEdits: parameters.maxEdits).first?.1
        else { return false }
        return literalCost - (spatial + parameters.lmWeight * readingLM + namePenalty) >= margin
    }

    static func withoutAccents(_ text: String) -> String {
        let marks: ClosedRange<UInt32> = 0x300...0x308
        let scalars = text.decomposedStringWithCanonicalMapping.unicodeScalars
            .filter { !(marks.contains($0.value) && $0.value != 0x303) }
        return String(String.UnicodeScalarView(scalars)).precomposedStringWithCanonicalMapping
    }

    /// -ln P(word | previous) with backoff to the unigram.
    func lmCost(_ word: Int, after prev: Int?) -> Double {
        let backoff = 0.92 + model.unigramCost(word)
        guard let prev, let bigram = model.bigramCost(prev, word) else { return backoff }
        return min(bigram, backoff)
    }

    /// Isotropic 2D Gaussian per-code tap costs (in nats above each tap's likeliest letter)
    /// shared by `TypingDecoder` and `RetroactiveWordRepair`.
    public static func tapCostMatrix(
        taps: [CGPoint],
        model: TypingModel,
        keys: Keys,
        parameters: Parameters = Parameters()
    ) -> [[Double]]? {
        let sx = Double(keys.pitch.width) * parameters.sigmaX
        let sy = Double(keys.pitch.height) * parameters.sigmaY
        guard sx > 0, sy > 0 else { return nil }
        var centres = [CGPoint?](repeating: nil, count: model.characters.count)
        for (c, p) in keys.centres {
            if let code = model.codes[c] { centres[Int(code)] = p }
        }
        return taps.map { Self.singleTapCosts($0, centres: centres, sx: sx, sy: sy) }
    }

    private static func singleTapCosts(_ p: CGPoint, centres: [CGPoint?], sx: Double, sy: Double) -> [Double] {
        var out = centres.map { centre -> Double in
            guard let c = centre, sx > 0, sy > 0 else { return .infinity }
            let dx = (Double(p.x) - Double(c.x)) / sx
            let dy = (Double(p.y) - Double(c.y)) / sy
            return 0.5 * (dx * dx + dy * dy)
        }
        let best = out.filter(\.isFinite).min() ?? 0
        for i in out.indices { out[i] -= best }
        return out
    }

    private struct State {
        var lo: Int32
        var hi: Int32
        var tap: Int16
        var edits: Int8
        var cost: Float
    }

    /// The best words of `words` for `costs[range]`, as (word index, spatial cost with edits),
    /// leaving out `skipping` (searched through, never found).
    private func search<Words: TypingWords>(_ words: Words, _ costs: [[Double]], range: Range<Int>, limit: Int,
                                           maxEdits: Int, skipping: Set<Int> = []) -> [(Int, Double)] {
        let n = range.count
        let maxDepth = n + maxEdits + 2
        var layers = [[State]](repeating: [], count: maxDepth + 2)
        layers[0] = [State(lo: 0, hi: Int32(words.wordCount), tap: 0, edits: 0, cost: 0)]
        var found: [Int: Double] = [:]
        // Zero-edit (same-length substitution) readings tracked separately so one-edit
        // insertions/deletions cannot crowd them out of the `limit` candidate slots.
        var sameLength: [Int: Double] = [:]
        let letterChoices: [[(Int, Double)]] = range.map { i in
            costs[i].enumerated().filter { $0.offset > 0 && $0.element <= parameters.maxTapCost }
                .sorted { $0.element < $1.element }.map { ($0.offset, $0.element) }
        }
        // Dropping a clearly aimed, distinct tap needs more evidence than dropping an accidental
        // repeat or a tap between keys.
        let extraTapCosts: [Double] = maxEdits == 0 ? [] : letterChoices.indices.map { tap in
            guard let key = letterChoices[tap].first?.0 else { return parameters.insertionCost }
            for neighbour in [tap - 1, tap + 1] where letterChoices.indices.contains(neighbour) {
                if letterChoices[neighbour].first?.0 == key { return parameters.insertionCost }
            }
            let gap = letterChoices[tap].first { $0.0 != key }?.1 ?? parameters.maxTapCost
            return parameters.insertionCost + min(4, gap)
        }
        let apostrophe = model.apostropheCode.map(Int.init)
        let allCodes = (1..<model.characters.count).filter { $0 != apostrophe }
        for depth in 0...maxDepth {
            var layer = layers[depth]
            if layer.count > parameters.beam {
                layer.sort { $0.cost < $1.cost }
                layer.removeLast(layer.count - parameters.beam)
            }
            var k = 0
            while k < layer.count {
                let s = layer[k]
                k += 1
                let lo = Int(s.lo), hi = Int(s.hi), tap = Int(s.tap)
                if tap == n, words.length(lo) == depth, !skipping.contains(lo) {
                    let c = Double(s.cost)
                    if c < found[lo] ?? .infinity { found[lo] = c }
                    if maxEdits > 0, s.edits == 0, c < sameLength[lo] ?? .infinity { sameLength[lo] = c }
                }
                guard depth < maxDepth else { continue }
                func push(_ code: Int, tap nextTap: Int, edits: Int8, cost: Double) {
                    let (a, b) = words.narrow(lo, hi, depth: depth, byte: code)
                    guard a < b else { return }
                    layers[depth + 1].append(State(lo: Int32(a), hi: Int32(b), tap: Int16(nextTap), edits: edits, cost: Float(cost)))
                }
                let base = Double(s.cost)
                if tap < n {
                    for (code, c) in letterChoices[tap] { push(code, tap: tap + 1, edits: s.edits, cost: base + c) }
                }
                // Apostrophes are never typed: "dont" reads as "don't" for free.
                if depth > 0, let apostrophe { push(apostrophe, tap: tap, edits: s.edits, cost: base) }
                guard Int(s.edits) < maxEdits else { continue }
                let e = s.edits + 1
                // A letter that wasn't typed.
                for code in allCodes { push(code, tap: tap, edits: e, cost: base + parameters.deletionCost) }
                // A tap that isn't in the word.
                if tap < n {
                    layer.append(State(lo: s.lo, hi: s.hi, tap: s.tap + 1, edits: e, cost: Float(base + extraTapCosts[tap])))
                }
                // Two letters typed in the wrong order.
                if tap + 1 < n, depth + 2 <= maxDepth {
                    for (a, ca) in letterChoices[tap + 1].prefix(3) {
                        let (lo2, hi2) = words.narrow(lo, hi, depth: depth, byte: a)
                        guard lo2 < hi2 else { continue }
                        for (b, cb) in letterChoices[tap].prefix(3) where b != a {
                            let (lo3, hi3) = words.narrow(lo2, hi2, depth: depth + 1, byte: b)
                            guard lo3 < hi3 else { continue }
                            layers[depth + 2].append(State(lo: Int32(lo3), hi: Int32(hi3), tap: Int16(tap + 2), edits: e,
                                                           cost: Float(base + ca + cb + parameters.transpositionCost)))
                        }
                    }
                }
            }
        }
        // Nearest first. Between equally near words a dictionary's own order used to decide
        // which made the cut, and that order changes from launch to launch: now a set one
        // that favours no spelling (`tieOrder`).
        func rank(_ entries: [Int: Double]) -> [(Int, Double)] {
            entries.sorted { $0.value == $1.value ? Self.tieOrder($0.key) < Self.tieOrder($1.key) : $0.value < $1.value }
                .prefix(limit).map { ($0.key, $0.value) }
        }
        var top = rank(found)
        if maxEdits > 0, !sameLength.isEmpty {
            var seen = Set(top.map(\.0))
            for (word, cost) in rank(sameLength) where seen.insert(word).inserted {
                top.append((word, found[word] ?? cost))
            }
        }
        return top
    }

    /// A set order for the words the taps fit equally well, the same at every launch and
    /// scattered over the list: the list's own order would always keep the word nearer the
    /// start of the alphabet ("toma" over "tomo").
    private static func tieOrder(_ index: Int) -> UInt32 {
        UInt32(truncatingIfNeeded: index) &* 2_654_435_761
    }

    /// Two words where the taps had no space, or one meant for space ("thecar", "thebcar"). Each
    /// half is read with substitutions only, which keeps this cheap; around a tap on the bottom
    /// row's upper half read as a space, only as the letters typed.
    private func splitReadings(_ costs: [[Double]], taps: [CGPoint], letters: [UInt8], keys: Keys, prev: Int?) -> [Reading] {
        let n = costs.count
        var out: [Reading] = []
        func pair(left: Range<Int>, right: Range<Int>, extra: Double, exact: Bool = false) {
            guard !left.isEmpty, !right.isEmpty else { return }
            let never = neverSuggest
            func halves(_ range: Range<Int>) -> [(Int, Double)] {
                guard exact else { return search(model, costs, range: range, limit: 3, maxEdits: 0, skipping: never.words) }
                guard let word = model.index(ofCodes: Array(letters[range])), !never.words.contains(word) else { return [] }
                return [(word, range.reduce(0) { $0 + costs[$1][Int(letters[$1])] })]
            }
            let lefts = halves(left).filter { canStandAlone($0.0) }
            guard !lefts.isEmpty else { return }
            let rights = halves(right).filter { canStandAlone($0.0) }
            for (l, ls) in lefts {
                let lcost = ls + parameters.lmWeight * lmCost(l, after: prev)
                for (r, rs) in rights where !never.follows(r, after: l) {
                    let cost = lcost + rs + parameters.lmWeight * lmCost(r, after: l) + extra
                    out.append(Reading(text: model.word(l) + " " + model.word(r), cost: cost))
                }
            }
        }
        for k in 1..<n {
            pair(left: 0..<k, right: k..<n, extra: parameters.spaceOmissionCost)
            guard k < n - 1 else { continue }
            if taps[k].y > keys.bottomRowY {
                pair(left: 0..<k, right: (k + 1)..<n, extra: parameters.spaceOmissionCost)
            } else if let extra = spaceCost(of: taps[k], keys: keys) {
                pair(left: 0..<k, right: (k + 1)..<n, extra: extra, exact: true)
            }
        }
        return out
    }

    /// The cost of reading a tap on the bottom row's upper half as a space the finger missed, or
    /// nil when it can't be one: above the space bar, priced by how much nearer the row's centre
    /// than the bar's it landed.
    private func spaceCost(of tap: CGPoint, keys: Keys) -> Double? {
        guard let bar = keys.space, bar.width > 0 else { return nil }
        let slack = keys.pitch.width / 2
        guard tap.x >= bar.minX - slack, tap.x <= bar.maxX + slack,
              tap.y > keys.bottomRowY - keys.pitch.height / 2 else { return nil }
        let sy = Double(keys.pitch.height) * parameters.sigmaY
        let toBar = (Double(tap.y) - Double(bar.midY)) / sy
        let toRow = (Double(tap.y) - Double(keys.bottomRowY)) / sy
        return parameters.spaceTapCost + parameters.spaceTapWeight * max(0, 0.5 * (toBar * toBar - toRow * toRow))
    }

    /// How much likelier the space bar than the bottom letter row a space tap was, in nats
    /// (0 when the row is likelier), or nil when it isn't above a bottom-row letter.
    private func rowCost(of tap: CGPoint, keys: Keys) -> Double? {
        guard let bar = keys.space, bar.width > 0 else { return nil }
        let slack = keys.pitch.width / 2
        guard tap.x >= bar.minX - slack, tap.x <= bar.maxX + slack else { return nil }
        let sy = Double(keys.pitch.height) * parameters.sigmaY
        let toBar = (Double(tap.y) - Double(bar.midY)) / sy
        let toRow = (Double(tap.y) - Double(keys.bottomRowY)) / sy
        return max(0, 0.5 * (toRow * toRow - toBar * toBar))
    }

    /// One word where a space was tapped for a letter on the row above ("deli ate" for
    /// "delicate", "a out" for "about"): the likeliest reading of the first word's taps, the
    /// space tap as a letter and the second word's taps, when it beats the two words as they
    /// read by the margin and the tap was near enough the row (`mergeReach`). Nil to keep them.
    public func merge(
        first: String, firstTaps: [CGPoint], space: CGPoint, second: String, secondTaps: [CGPoint],
        previous: String?, firstIsValid: Bool, secondIsValid: Bool, keys: Keys
    ) -> String? {
        guard firstTaps.count == first.count, secondTaps.count == second.count, !second.isEmpty,
              let firstCodes = model.encode(first.lowercased()), let secondCodes = model.encode(second.lowercased()),
              let reach = rowCost(of: space, keys: keys), reach <= parameters.mergeReach else { return nil }
        let taps = firstTaps + [space] + secondTaps
        guard let costs = Self.tapCostMatrix(taps: taps, model: model, keys: keys, parameters: parameters) else { return nil }
        let prev = previous.flatMap { model.index(of: $0) }
        // The two words as space would leave them: each as typed or its likeliest reading
        // ("i dkdnt" is "I didn't", never "obedient").
        func reading(_ codes: [UInt8], at range: Range<Int>, after before: Int?, valid: Bool) -> (cost: Double, word: Int?) {
            let typed = model.index(ofCodes: codes)
            var spatial = 0.0
            for (i, code) in codes.enumerated() { spatial += costs[range.lowerBound + i][Int(code)] }
            var best = (cost: spatial + parameters.lmWeight * (typed.map { lmCost($0, after: before) }
                ?? (valid ? parameters.unknownValidCost : parameters.unknownCost)), word: typed)
            for (word, s) in search(model, costs, range: range, limit: 3, maxEdits: parameters.maxEdits, skipping: neverSuggest.words) {
                let cost = s + parameters.lmWeight * lmCost(word, after: before)
                if cost < best.cost { best = (cost, word) }
            }
            return best
        }
        let firstRange = 0..<firstCodes.count
        let firstReading = reading(firstCodes, at: firstRange, after: prev, valid: firstIsValid)
        let secondReading = reading(secondCodes, at: (firstCodes.count + 1)..<taps.count, after: firstReading.word, valid: secondIsValid)
        let split = firstReading.cost + secondReading.cost
        guard split.isFinite else { return nil }
        var best: (word: Int, cost: Double)?
        for (word, spatial) in search(model, costs, range: 0..<costs.count, limit: 3, maxEdits: parameters.maxEdits, skipping: neverSuggest.words)
        where model.length(word) > max(first.count, second.count) && !neverSuggest.follows(word, after: prev) {
            let cost = spatial + parameters.lmWeight * lmCost(word, after: prev) + reach
            if cost < best?.cost ?? .infinity { best = (word, cost) }
        }
        guard let best else { return nil }
        let margin = firstIsValid && secondIsValid ? parameters.validMargin : parameters.autoMargin
        return split - best.cost >= margin ? model.word(best.word) : nil
    }

    /// A word that may stand alone in a split: two or more letters, or "a" and "i".
    private func canStandAlone(_ i: Int) -> Bool {
        model.length(i) >= 2 || model.unigramCost(i) < parameters.oneLetterWordCost
    }

    /// What a missed space can still make of taps nothing above could read. `decide` asks
    /// only when the word is not a word, not a dictionary word and not one of yours, so this
    /// may take a reading the ordinary margin would not: the taps are no word at all, and a
    /// word or three are likelier than a spelling nobody knows. The missed spaces are the
    /// hypothesis, not evidence: a reading is taken only when its words, without them, cost
    /// no more than the run nothing knows does.
    private func missedSpaceReading(costs: [[Double]], letters: [UInt8], prev: Int?, literalCost: Double) -> Reading? {
        let slipped = slippedSecondWord(costs, letters: letters, prev: prev)
        let segmented = exactSegmentation(costs, letters: letters, prev: prev)
        func affordable(_ reading: Reading?) -> Reading? {
            guard let reading else { return nil }
            let words = reading.text.split(separator: " ").count
            let wordsCost = reading.cost - parameters.spaceOmissionCost * Double(words - 1)
            return wordsCost <= literalCost ? reading : nil
        }
        switch (affordable(slipped), affordable(segmented)) {
        case let (slipped?, segmented?): return segmented.cost < slipped.cost ? segmented : slipped
        case let (slipped?, nil): return slipped
        case let (nil, segmented?): return segmented
        case (nil, nil): return nil
        }
    }

    /// The first letters as a word and the rest read as one word after it, when the rest is
    /// one slip from a word and clears the margin it would get typed after that first word
    /// ("specialchsracter" -> "special character"). A rest that is already a word is left to
    /// `splitReadings`: there is nothing there to fix. The first word is at least two letters:
    /// a lone "i" with a slip after it would read almost any run as two words.
    private func slippedSecondWord(_ costs: [[Double]], letters: [UInt8], prev: Int?) -> Reading? {
        let n = letters.count
        guard n >= 5 else { return nil }
        var best: Reading?
        for k in 2...(n - 3) {
            guard let left = model.index(ofCodes: Array(letters[0..<k])),
                  canStandAlone(left), !neverSuggest.words.contains(left),
                  !neverSuggest.follows(left, after: prev),
                  model.index(ofCodes: Array(letters[k...])) == nil else { continue }
            var leftSpatial = 0.0, rightLiteral = 0.0
            for i in 0..<k { leftSpatial += costs[i][Int(letters[i])] }
            for i in k..<n { rightLiteral += costs[i][Int(letters[i])] }
            rightLiteral += parameters.lmWeight * parameters.unknownCost
            let leftCost = leftSpatial + parameters.lmWeight * lmCost(left, after: prev)
            for (right, spatial) in search(model, costs, range: k..<n, limit: 5, maxEdits: parameters.maxEdits, skipping: neverSuggest.words)
            where !neverSuggest.follows(right, after: left) {
                let rightCost = spatial + parameters.lmWeight * lmCost(right, after: left)
                guard rightLiteral - rightCost >= parameters.autoMargin else { continue }
                let cost = leftCost + rightCost + parameters.spaceOmissionCost
                if best == nil || cost < best!.cost {
                    best = Reading(text: model.word(left) + " " + model.word(right), cost: cost)
                }
            }
        }
        return best
    }

    private struct SegmentPath {
        var words: [Int]
        var cost: Double
    }

    private struct SegmentKey: Hashable {
        var last: Int
        var count: Int
    }

    /// Three to six words typed with no spaces, every one spelled as typed
    /// ("seeyoutomorrow" -> "see you tomorrow"). Dynamic programming keeps the cheapest
    /// path per end position, last word and word count: two paths there can only continue
    /// through that last word, and only their count decides whether one can still grow.
    private func exactSegmentation(_ costs: [[Double]], letters: [UInt8], prev: Int?) -> Reading? {
        let n = letters.count
        guard n >= 5, n <= 32 else { return nil }
        var spatial = [Double](repeating: 0, count: n + 1)
        for i in 0..<n { spatial[i + 1] = spatial[i] + costs[i][Int(letters[i])] }
        var states = [[SegmentKey: SegmentPath]](repeating: [:], count: n + 1)
        states[0][SegmentKey(last: -1, count: 0)] = SegmentPath(words: [], cost: 0)
        var best: SegmentPath?
        for start in 0..<n {
            guard !states[start].isEmpty else { continue }
            // Every word that starts here, found by narrowing the model's list one letter at
            // a time: the prefix walk stops as soon as no word carries those letters.
            var ends: [(end: Int, word: Int)] = []
            var lo = 0, hi = model.wordCount
            for end in (start + 1)...n {
                (lo, hi) = model.narrow(lo, hi, depth: end - start - 1, byte: Int(letters[end - 1]))
                guard lo < hi else { break }
                if model.length(lo) == end - start, canStandAlone(lo), !neverSuggest.words.contains(lo) {
                    ends.append((end, lo))
                }
            }
            guard !ends.isEmpty else { continue }
            // In a set order, so equally likely paths settle the same way at every launch.
            for (key, path) in states[start].sorted(by: { ($0.key.last, $0.key.count) < ($1.key.last, $1.key.count) }) {
                for (end, word) in ends {
                    if neverSuggest.follows(word, after: key.last >= 0 ? key.last : prev) { continue }
                    var words = path.words
                    words.append(word)
                    let cost = path.cost + (spatial[end] - spatial[start])
                        + parameters.lmWeight * lmCost(word, after: key.last >= 0 ? key.last : prev)
                        + (key.count == 0 ? 0 : parameters.spaceOmissionCost)
                    if end == n {
                        if words.count >= 3, words.count <= 6, best == nil || cost < best!.cost {
                            best = SegmentPath(words: words, cost: cost)
                        }
                        continue
                    }
                    guard words.count < 6 else { continue }
                    let next = SegmentKey(last: word, count: words.count)
                    if let known = states[end][next], known.cost <= cost { continue }
                    states[end][next] = SegmentPath(words: words, cost: cost)
                }
            }
        }
        return best.map { Reading(text: $0.words.map { model.word($0) }.joined(separator: " "), cost: $0.cost) }
    }

    /// The cost of `codes` read letter for letter from the taps, or with one letter that wasn't
    /// typed at its cheapest place: never below what the search finds, so a bound to clear.
    private func alignedCost(_ codes: [UInt8], _ costs: [[Double]]) -> Double? {
        let n = costs.count
        var letters: [Int] = []
        for (depth, code) in codes.enumerated() {
            if code == model.apostropheCode {
                guard depth > 0 else { return nil }
                continue
            }
            letters.append(Int(code))
        }
        func tap(_ i: Int, _ code: Int) -> Double? {
            let c = costs[i][code]
            return c <= parameters.maxTapCost ? c : nil
        }
        if letters.count == n {
            var total = 0.0
            for i in 0..<n {
                guard let c = tap(i, letters[i]) else { return nil }
                total += c
            }
            return total
        }
        guard letters.count == n + 1, parameters.maxEdits >= 1 else { return nil }
        var prefix = [Double](repeating: .infinity, count: n + 1)
        prefix[0] = 0
        for i in 0..<n {
            guard let c = tap(i, letters[i]) else { break }
            prefix[i + 1] = prefix[i] + c
        }
        var best = Double.infinity, suffix = 0.0
        for j in stride(from: n, through: 0, by: -1) {
            if j < n {
                guard let c = tap(j, letters[j + 1]) else { break }
                suffix += c
            }
            best = min(best, prefix[j] + suffix)
        }
        return best.isFinite ? best + parameters.deletionCost : nil
    }

    /// One word, searched as a word list.
    private struct OneWord: TypingWords {
        let codes: [UInt8]
        var wordCount: Int { 1 }
        func length(_ i: Int) -> Int { codes.count }
        func byte(_ i: Int, _ depth: Int) -> Int { depth < codes.count ? Int(codes[depth]) : -1 }
    }

    /// Chat and technical shorthand that autocorrect never rewrites (Hex's list, less Hex's own product names).
    public static let shorthand: Set<String> = [
        "ok", "okay", "ty", "thx", "pls", "plz", "tmrw", "tbh", "idk", "imo", "imho",
        "lol", "lmao", "omg", "brb", "btw", "afaik", "fyi", "nvm", "rn", "irl", "jk",
        "np", "yw", "smh", "ikr", "ngl", "fr", "gg", "dm", "pr", "prs", "ci", "ui",
        "ux", "ios", "macos", "api", "apis", "url", "urls", "json", "sql", "ssh", "cli",
        "gpu", "cpu", "ram", "sdk", "gonna",
        "wanna", "gotta", "kinda", "sorta", "yeah", "yep", "nope", "nah", "hey", "yo",
    ]

    /// Slurs and swear words (LDNOOBW as curated for Hex, `Resources/never-suggest.tsv`): never
    /// offered or corrected to. Single words and exact two-word expressions, lowercase.
    public static let blocked: [String] = {
        guard let url = Bundle.module.url(forResource: "never-suggest", withExtension: "tsv"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard !line.hasPrefix("#") else { return nil }
            let fields = line.split(separator: "\t")
            return fields.count == 3 && (fields[0] == "*" || fields[0] == "en") ? String(fields[2]) : nil
        }
    }()

    /// Whether `text` (a word, or two) is or holds a blocked word or expression, after `previous`.
    public static func isBlocked(_ text: String, after previous: String? = nil) -> Bool {
        let parts = text.lowercased().replacingOccurrences(of: "’", with: "'").split(separator: " ").map(String.init)
        guard let first = parts.first else { return false }
        let pairs = zip(parts, parts.dropFirst()).map { $0 + " " + $1 } + (previous.map { [$0.lowercased() + " " + first] } ?? [])
        return !blockedSet.isDisjoint(with: parts + pairs)
    }
    private static let blockedSet = Set(blocked)

    /// The word before the word that ends `before`, lowercased, when only spaces separate them
    /// (nil at the start of a sentence or after punctuation).
    public static func previousWord(_ before: String, word: String) -> String? {
        var rest = Substring(before)
        // After the word and a space, the word before is the one before it.
        if !rest.hasSuffix(word) { while rest.last == " " { rest = rest.dropLast() } }
        rest = rest.hasSuffix(word) ? rest.dropLast(word.count) : rest
        guard rest.last == " " else { return nil }
        while rest.last == " " { rest = rest.dropLast() }
        var found = ""
        while let c = rest.last, c.isLetter || c == "'" || c == "’" {
            found.insert(c, at: found.startIndex)
            rest = rest.dropLast()
        }
        return found.isEmpty ? nil : found.lowercased()
    }
}

extension TypingDecoder {
    /// Geometric centres, not Gaussian means: a learned offset must not turn a precise
    /// literal into evidence for another word. Missing or stale tap sequences do not count.
    public static func areCentered(_ taps: [CGPoint], on word: String, keys: Keys) -> Bool {
        guard !taps.isEmpty, taps.count == word.count else { return false }
        return zip(taps, word.lowercased()).allSatisfy { tap, letter in
            guard let center = keys.centres[letter] else { return false }
            return hypot(tap.x - center.x, tap.y - center.y) <= 0.01
        }
    }

    /// Whether every tap of `word` lands nearer its own geometric key centre than any other
    /// key's and within `maxPitch` normalised key pitches of that centre.
    public static func arePrecise(_ taps: [CGPoint], on word: String, keys: Keys, maxPitch: Double) -> Bool {
        guard !taps.isEmpty, taps.count == word.count, keys.pitch.width > 0, keys.pitch.height > 0 else { return false }
        let limitSq = maxPitch * maxPitch
        let pw = Double(keys.pitch.width), ph = Double(keys.pitch.height)
        for (tap, letter) in zip(taps, word.lowercased()) {
            guard let center = keys.centres[letter] else { return false }
            let dx = Double(tap.x - center.x) / pw
            let dy = Double(tap.y - center.y) / ph
            let distSq = dx * dx + dy * dy
            guard distSq <= limitSq else { return false }
            for (other, otherCenter) in keys.centres where other != letter {
                let odx = Double(tap.x - otherCenter.x) / pw
                let ody = Double(tap.y - otherCenter.y) / ph
                if odx * odx + ody * ody <= distSq { return false }
            }
        }
        return true
    }

    /// Keep the seven-nat wall except for a single spatially ambiguous substitution with
    /// strong explicit left context. Edits, short words, unknown pairs and exact taps keep it.
    func contextualMargin(
        _ margin: Double, typed: String, reading: String, previous: String?, literalLM: Double,
        costs: [[Double]], taps: [CGPoint], keys: Keys
    ) -> Double {
        guard typed.count >= 3, reading.count == typed.count,
              let previous, model.hasPair(reading, after: previous),
              let candidateIndex = model.index(of: reading),
              literalLM - lmCost(candidateIndex, after: model.index(of: previous)) >= 3,
              let literal = model.encode(typed), let candidate = model.encode(reading),
              !Self.areCentered(taps, on: typed, keys: keys) else { return margin }
        let differences = literal.indices.filter { literal[$0] != candidate[$0] }
        guard differences.count == 1, let changed = differences.first,
              costs[changed][Int(candidate[changed])] - costs[changed][Int(literal[changed])] <= 1.5 else { return margin }
        return min(margin, parameters.contextualValidMargin)
    }
}

/// Spatial autocorrect's choice for one word, with Adaptive touch's guard: personal key centres
/// rank readings, but never make an automatic correction the stock centres would not.
public enum SpatialAutocorrect {
    /// `keys` are the centres in use (personal ones when Adaptive touch is active); `baseline` the
    /// stock centres while they differ.
    public static func decide(_ decoder: TypingDecoder, taps: [CGPoint], typed: String, previous: String?,
                              literalIsValid: Bool, keys: TypingDecoder.Keys,
                              baseline: TypingDecoder.Keys?) -> TypingDecoder.Decision? {
        var decision = decoder.decide(taps: taps, typed: typed, previous: previous, literalIsValid: literalIsValid, keys: keys)
        guard let baseline, let replacement = decision?.replacement else { return decision }
        func clears(_ reading: String) -> Bool? {
            decoder.replaces(with: reading, taps: taps, typed: typed, previous: previous, literalIsValid: literalIsValid, keys: baseline)
        }
        switch clears(replacement) {
        case true?:
            break
        case false?:
            // The next reading the stock centres would also put in, if any; the rest stay in the bar.
            let readings = decision?.readings ?? []
            decision?.replacement = readings.lazy.map(\.text).first { $0 != replacement && clears($0) == true }
        case nil:
            decision?.replacement = decoder.decide(taps: taps, typed: typed, previous: previous,
                                                   literalIsValid: literalIsValid, keys: baseline)?.replacement
        }
        return decision
    }
}

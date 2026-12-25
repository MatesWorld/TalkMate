// Boundary context, snapshot, and blend policy for the whole-line typing model, adapted from Hex
// (github.com/anomalyco/hex, ios/HEXShared/FullKeyboard/NeuralLM/TypingLMScoring.swift and
// KeyboardNeuralLM.swift), MIT License, Copyright (c) 2026 Christopher Langton.
import Foundation

/// Immutable next-word probability snapshot computed at a word boundary so keystrokes and swipes
/// only perform fast lookups with zero main-thread inference.
public struct TypingLMSnapshot: Sendable {
    /// A whole word represented as a single token after the context, paired with its log-probability.
    public struct Word: Equatable, Sendable {
        public let text: String
        public let logProb: Double

        public init(text: String, logProb: Double) {
            self.text = text
            self.logProb = logProb
        }
    }

    public static let defaultTopWordLimit = 24

    public let contextKey: String
    public let prefetchMS: Double?
    public let logProbs: [Float16]?
    private let ranked: [Word]
    private let lookup: @Sendable (_ word: String, _ rarity: Double?) -> Double?

    public init(
        contextKey: String,
        prefetchMS: Double? = nil,
        topWords: [Word] = [],
        logProbs: [Float16]? = nil,
        lookup: @escaping @Sendable (_ word: String, _ rarity: Double?) -> Double?
    ) {
        self.contextKey = contextKey
        self.prefetchMS = prefetchMS
        self.logProbs = logProbs
        self.ranked = topWords
        self.lookup = lookup
    }

    /// Builds a snapshot directly from a vocabulary-wide `[Float16]` log-probability row and tokenizer.
    public init(
        contextKey: String,
        prefetchMS: Double? = nil,
        logProbs: [Float16],
        tokenizer: TypingLMTokenizer,
        topWordLimit: Int = TypingLMSnapshot.defaultTopWordLimit
    ) {
        let top = Self.wholeWords(in: logProbs, tokenizer: tokenizer, limit: topWordLimit)
        self.init(
            contextKey: contextKey,
            prefetchMS: prefetchMS,
            topWords: top,
            logProbs: logProbs
        ) { word, rarity in
            Self.logProb(of: word, rarity: rarity, in: logProbs, tokenizer: tokenizer)
        }
    }

    public func topWords(limit: Int = 3) -> [Word] {
        Array(ranked.prefix(max(0, limit)))
    }

    public var allTopWords: [Word] { ranked }

    /// Single-token `ln P(word | context)` (summed over first-letter case variants), or `nil` for
    /// multi-token words and subword pieces guarded by `TypingLMBlend.wholeWordSlack`.
    public func logProb(of word: String, rarity: Double? = nil) -> Double? {
        lookup(word, rarity)
    }

    /// Extracts up to `limit` likeliest single-token whole words (preceded by a space in BPE) from `odds`.
    public static func wholeWords(
        in odds: [Float16],
        tokenizer: TypingLMTokenizer,
        limit: Int = defaultTopWordLimit
    ) -> [Word] {
        guard limit > 0, !odds.isEmpty else { return [] }
        let pool = limit * 4
        var best: [(logProb: Float, id: Int32)] = []
        best.reserveCapacity(pool)
        for (id, value) in odds.enumerated() {
            let logProb = Float(value)
            if best.count == pool, logProb <= best[pool - 1].logProb { continue }
            let at = best.firstIndex { logProb > $0.logProb } ?? best.count
            best.insert((logProb, Int32(id)), at: at)
            if best.count > pool { best.removeLast() }
        }
        var words: [Word] = []
        var seen: Set<String> = []
        words.reserveCapacity(limit)
        for candidate in best where words.count < limit {
            guard let text = tokenizer.text(of: candidate.id), text.hasPrefix(" ") else { continue }
            let word = String(text.dropFirst())
            guard (1...24).contains(word.count), word.allSatisfy({ $0.isLetter || $0 == "'" }),
                  word.first?.isLetter == true, word.last?.isLetter == true,
                  !word.contains("''"), seen.insert(word.lowercased()).inserted else { continue }
            words.append(Word(text: word, logProb: Double(candidate.logProb)))
        }
        return words
    }

    /// Single-token `ln P(word | context)` in either case of its first letter, guarded by `wholeWordSlack`.
    public static func logProb(
        of word: String,
        rarity: Double? = nil,
        in odds: [Float16],
        tokenizer: TypingLMTokenizer
    ) -> Double? {
        guard let first = word.first else { return nil }
        func single(_ form: String) -> Double? {
            guard let id = tokenizer.singleTokenID(for: form), id >= 0, Int(id) < odds.count else { return nil }
            if let rarity, rarity - tokenizer.pieceCost(id: id) > TypingLMBlend.wholeWordSlack { return nil }
            return Double(odds[Int(id)])
        }
        let rest = word.dropFirst()
        let lower = first.lowercased() + rest
        let upper = first.uppercased() + rest
        switch (single(lower), lower == upper ? nil : single(upper)) {
        case let (a?, b?):
            let peak = max(a, b)
            return peak + log(exp(a - peak) + exp(b - peak))
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }
}

/// Normalizes and windows the left context before the cursor so boundary prefetches match keystrokes.
public enum TypingLMContext {
    /// Maximum characters read on the current line before the cursor (~32 BPE tokens).
    public static let maxCharacters = 160

    /// Returns the normalized current-line context key before the cursor, or `""` at start of field
    /// or line (`word0` is excluded so causal LMs never degrade first-word typing accuracy).
    public static func key(_ leftContext: String) -> String {
        var line = leftContext.suffix(2 * maxCharacters)
        if let lineBreak = line.lastIndex(where: \.isNewline) {
            line = line[line.index(after: lineBreak)...]
        }
        let trimmed = plain(String(line)).trimmingCharacters(in: .whitespaces)
        guard trimmed.count > maxCharacters else { return trimmed }
        let tail = trimmed.suffix(maxCharacters)
        guard let space = tail.firstIndex(of: " ") else { return String(tail) }
        return String(tail[tail.index(after: space)...])
    }

    /// Replaces typographic quotes and apostrophes with ASCII equivalents matching model training data.
    public static func plain(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { curly[$0] != nil }) else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.map { curly[$0] ?? $0 }))
    }

    /// Returns the text before the active word token (or all of `before` at a word boundary),
    /// or `nil` when the cursor sits inside a non-word token such as a number or handle.
    public static func leftContext(before: String) -> String? {
        if let token = TypingWord.currentToken(in: before) {
            return String(before.dropLast(token.count))
        }
        guard before.last.map({ !$0.isLetter && !$0.isNumber }) ?? true else { return nil }
        return before
    }

    private static let curly: [Unicode.Scalar: Unicode.Scalar] = [
        "\u{2019}": "'", "\u{2018}": "'", "\u{02BC}": "'", "\u{201C}": "\"", "\u{201D}": "\"",
    ]
}

/// Seam between the typing/swipe engine and the Core ML neural typing model.
public protocol TypingLMScoring: AnyObject, Sendable {
    func prefetchBoundary(leftContext: String)
    func snapshot(leftContext: String) -> TypingLMSnapshot?
    func setBoundaryObserver(_ observer: (@Sendable (String) -> Void)?)
    func clearPrefetch()
}

/// Blending weights and safety margins between `.hextm` and the neural whole-line language model.
public enum TypingLMBlend {
    public static let weight = 0.65
    public static let cap = 18.0
    public static let validMargin = 3.0
    public static let accentMargin = 1.8
    public static let wholeWordSlack = 1.8

    public static func cost(hextm: Double, logProb: Double) -> Double {
        (1 - weight) * hextm + weight * min(cap, max(0, -logProb))
    }
}

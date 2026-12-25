// Neural whole-line blending for forward spatial autocorrect, next-word predictions, and prefix
// completions, adapted from Hex (github.com/anomalyco/hex,
// ios/HEXShared/FullKeyboard/TypingDecoder+NeuralLM.swift, TypingDecoder.swift, and
// Autocorrect/AutocorrectEngine+NeuralLM.swift), MIT License, Copyright (c) 2026 Christopher Langton.
import Foundation

public extension TypingDecoder {
    /// One decision's view of the boundary neural snapshot.
    struct NeuralFrame: Sendable {
        public let snapshot: TypingLMSnapshot
        /// `ln P(typed | context)` when the typed word has single-token odds.
        public let literalLogProb: Double?
        /// Blended minus `.hextm` language cost for the anchor word so gains stay on one scale.
        public let shift: Double
    }

    /// Single-token `ln P(word | context)` guarded by the word's `.hextm` unigram rarity.
    func neuralOdds(of word: String, in snapshot: TypingLMSnapshot) -> Double? {
        guard let index = model.index(of: word.lowercased()) else { return nil }
        return snapshot.logProb(of: word, rarity: model.unigramCost(index))
    }

    /// Builds the scoring frame for `typed`, returning `nil` for user `ownWords` or when no snapshot exists.
    func neuralFrame(
        typed: String,
        literalLM: Double,
        isKnownWord: Bool,
        isYours: Bool,
        readings: [(text: String, cost: Double, lm: Double)]
    ) -> NeuralFrame? {
        guard let neural, !isYours else { return nil }
        guard isKnownWord else {
            var shift = 0.0
            if let anchor = readings.filter({ neuralOdds(of: $0.text, in: neural) != nil }).min(by: { $0.cost < $1.cost }),
               let logProb = neuralOdds(of: anchor.text, in: neural) {
                shift = TypingLMBlend.cost(hextm: anchor.lm, logProb: logProb) - anchor.lm
            }
            return NeuralFrame(snapshot: neural, literalLogProb: nil, shift: shift)
        }
        guard let logProb = neuralOdds(of: typed, in: neural) else { return nil }
        let shift = TypingLMBlend.cost(hextm: literalLM, logProb: logProb) - literalLM
        return NeuralFrame(snapshot: neural, literalLogProb: logProb, shift: shift)
    }

    /// Blends `.hextm` cost with single-token neural odds shifted onto the frame's scale.
    func neuralLM(_ hextm: Double, word: String, frame: NeuralFrame?) -> Double {
        guard let frame, let logProb = neuralOdds(of: word, in: frame.snapshot) else { return hextm }
        return TypingLMBlend.cost(hextm: hextm, logProb: logProb) - frame.shift
    }

    /// Gates valid-word replacements on the neural model preferring `reading` by `validMargin`
    /// (`accentMargin` for accent-only fixes), while leaving multi-token words and `userWords` untouched.
    func neuralAllows(_ reading: String, accentOnly: Bool, frame: NeuralFrame?) -> Bool {
        guard let frame, let literal = frame.literalLogProb, !reading.contains(" "),
              let logProb = neuralOdds(of: reading, in: frame.snapshot) else { return true }
        if let codes = model.encode(reading.lowercased()), userWords.index(of: codes) != nil { return true }
        return logProb - literal >= (accentOnly ? TypingLMBlend.accentMargin : TypingLMBlend.validMargin)
    }
}

public extension TypingModel {
    /// Filters the boundary snapshot's top-24 whole words against `.hextm`, the rarity guard, and
    /// `allowing` (blocked/profanity filter), returning up to `limit` next-word suggestions.
    func neuralNextWords(
        from snapshot: TypingLMSnapshot,
        after previous: String? = nil,
        allowing: (String) -> Bool = { !TypingDecoder.isBlocked($0) },
        limit: Int = 3
    ) -> [String] {
        guard limit > 0 else { return [] }
        var out: [String] = []
        for candidate in snapshot.allTopWords where out.count < limit {
            let word = normalizeNextWordCase(candidate.text)
            guard !word.isEmpty, word.count <= 24, word.allSatisfy({ $0.isLetter || $0 == "'" }),
                  let index = index(of: word.lowercased()),
                  snapshot.logProb(of: word, rarity: unigramCost(index)) != nil,
                  allowing(word),
                  !out.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) else { continue }
            out.append(word)
        }
        _ = previous
        return out
    }

    /// Completes `prefix` (up to 6 chars without `neural`, up to 12 chars with `neural`) using
    /// `.hextm` bigram/unigram frequencies blended with the boundary `TypingLMSnapshot`.
    func completions(
        of prefix: String,
        after previous: String?,
        allowing: (String) -> Bool = { !TypingDecoder.isBlocked($0) },
        neural: TypingLMSnapshot? = nil,
        limit: Int = 2
    ) -> [String] {
        guard limit > 0, let codes = encode(prefix.lowercased()),
              (1...(neural == nil ? 6 : 12)).contains(codes.count) else { return [] }
        var lo = 0, hi = wordCount
        for (depth, code) in codes.enumerated() {
            (lo, hi) = narrow(lo, hi, depth: depth, byte: Int(code))
            if lo == hi { return [] }
        }
        var link = 0, end = 0
        if let previous, let a = index(of: previous), let range = pairRowRange(for: a) {
            link = range.lowerBound
            end = range.upperBound
            var upper = end
            while link < upper {
                let mid = (link + upper) / 2
                if pairWord(mid) < lo { link = mid + 1 } else { upper = mid }
            }
        }
        let keep = neural == nil ? limit : max(16, limit)
        var best: [(rank: Int, cost: Int, index: Int, text: String)] = []
        var next = link < end ? pairWord(link) : hi
        for i in lo..<hi {
            let unigram = unigramByte(i)
            var cost = unigram + 7 // 0.92 nats unigram backoff in eighths of a nat.
            if i == next {
                cost = min(cost, pairCostByte(link))
                link += 1
                next = link < end ? pairWord(link) : hi
            }
            let rank = cost * 256 + unigram
            guard length(i) > codes.count, length(i) <= codes.count + 8,
                  best.count < keep || rank < best[keep - 1].rank else { continue }
            let text = word(i)
            guard allowing(text) else { continue }
            let at = best.firstIndex { rank < $0.rank } ?? best.count
            best.insert((rank, cost, i, text), at: at)
            if best.count > keep { best.removeLast() }
        }
        guard let neural else { return Array(best.prefix(limit).map(\.text)) }
        return neuralCompletions(best, prefix: prefix, previous: previous, neural: neural, allowing: allowing, limit: limit)
    }

    private func neuralCompletions(
        _ best: [(rank: Int, cost: Int, index: Int, text: String)],
        prefix: String,
        previous: String?,
        neural: TypingLMSnapshot,
        allowing: (String) -> Bool,
        limit: Int
    ) -> [String] {
        var ranked: [(cost: Double, text: String)] = []
        var seen: Set<String> = []
        func add(_ word: String, hextm: Double, index: Int) {
            guard seen.insert(word.lowercased()).inserted,
                  let logProb = neural.logProb(of: word, rarity: unigramCost(index)) else { return }
            ranked.append((TypingLMBlend.cost(hextm: hextm, logProb: logProb), word))
        }
        for entry in best {
            add(entry.text, hextm: Double(entry.cost) / 8, index: entry.index)
        }
        let lower = prefix.lowercased()
        for candidate in neural.allTopWords
        where candidate.text.count > prefix.count && candidate.text.lowercased().hasPrefix(lower) {
            let word = normalizeNextWordCase(candidate.text)
            let lowerWord = word.lowercased()
            guard allowing(word), let i = index(of: lowerWord) else { continue }
            let hextm = calibratedPairCost(of: lowerWord, after: previous)
            add(word, hextm: hextm, index: i)
        }
        var out = Array(ranked.sorted { $0.cost < $1.cost }.prefix(limit).map(\.text))
        var kept = Set(out.map { $0.lowercased() })
        if out.count < limit {
            for entry in best where out.count < limit {
                guard kept.insert(entry.text.lowercased()).inserted else { continue }
                out.append(entry.text)
            }
        }
        return out
    }

    private func normalizeNextWordCase(_ word: String) -> String {
        if word == "I" || word == "i" { return "I" }
        if word.hasPrefix("i'") { return "I" + word.dropFirst() }
        guard word.count > 1, word.first?.isUppercase == true else { return word }
        let lower = word.lowercased()
        return index(of: lower) != nil ? lower : word
    }
}

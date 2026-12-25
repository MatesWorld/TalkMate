// Neural whole-line reranking for swipe typing, adapted from Hex
// (github.com/anomalyco/hex, ios/HEXShared/FullKeyboard/SwipeTyping+NeuralLM.swift),
// MIT License, Copyright (c) 2026 Christopher Langton.
import Foundation

/// Reranks `SwipeDecoder.Candidate` pools using a boundary `TypingLMSnapshot` without blocking the
/// main thread or altering behavior when no snapshot is available.
public enum SwipeNeuralBlend {
    public static let weight = TypingLMBlend.weight
    public static let maxBoost = 5.0
    public static let maxPenalty = 3.0
    public static let candidateLimit = 16
    public static let previewCandidateLimit = 8

    /// Evaluates single-token whole-word `ln P(word | context)` across lowercase, TitleCase,
    /// optional dictionary `spelling`, and `word` itself, guarded by `.hextm` rarity.
    public static func logProb(
        of word: String,
        model: TypingModel,
        spelling: String? = nil,
        in snapshot: TypingLMSnapshot
    ) -> Double? {
        let lower = word.lowercased()
        guard let index = model.index(of: lower), let first = lower.first else { return nil }
        let rarity = model.unigramCost(index)
        var best = snapshot.logProb(of: lower, rarity: rarity)
        let capitalised = first.uppercased() + lower.dropFirst()
        if capitalised != lower, let capProb = snapshot.logProb(of: capitalised, rarity: rarity) {
            best = best.map { max($0, capProb) } ?? capProb
        }
        if let spelling, spelling != lower, spelling != capitalised,
           let spelledProb = snapshot.logProb(of: spelling, rarity: rarity) {
            best = best.map { max($0, spelledProb) } ?? spelledProb
        }
        if word != lower, word != capitalised, word != spelling,
           let ownProb = snapshot.logProb(of: word, rarity: rarity) {
            best = best.map { max($0, ownProb) } ?? ownProb
        }
        return best
    }

    /// Applies `rareNameCost` first (preserving baseline order when `snapshot == nil`), then blends
    /// single-token neural odds with clamped boost/penalty and protection for user `ownWords`.
    public static func rank(
        _ candidates: [SwipeDecoder.Candidate],
        model: TypingModel,
        snapshot: TypingLMSnapshot?,
        rareNameCost: Double = 4.0,
        isRareName: (String) -> Bool = { _ in false },
        spelling: (String) -> String? = { _ in nil },
        weight: Double = SwipeNeuralBlend.weight,
        maxBoost: Double = SwipeNeuralBlend.maxBoost,
        maxPenalty: Double = SwipeNeuralBlend.maxPenalty
    ) -> [SwipeDecoder.Candidate] {
        let baseRanked: [SwipeDecoder.Candidate] = candidates
            .map { item in
                var adjusted = item
                if isRareName(item.text) { adjusted.cost += rareNameCost }
                return adjusted
            }
            .enumerated()
            .sorted { $0.element.cost != $1.element.cost ? $0.element.cost < $1.element.cost : $0.offset < $1.offset }
            .map(\.element)

        guard let snapshot, !baseRanked.isEmpty, weight > 0 else {
            return baseRanked
        }

        let protectTopCustomOwnWord = baseRanked[0].isOwnWord
            && model.index(of: baseRanked[0].text.lowercased()) == nil
        let customFloorCost = baseRanked[0].cost

        var blended: [SwipeDecoder.Candidate] = []
        blended.reserveCapacity(baseRanked.count)

        for (idx, item) in baseRanked.enumerated() {
            var updated = item
            let lower = item.text.lowercased()
            if let lp = logProb(of: item.text, model: model, spelling: spelling(lower), in: snapshot) {
                let neuralCost = min(TypingLMBlend.cap, max(0, -lp))
                let rawDelta = neuralCost - Double(item.lm)
                let clampedDelta = min(maxPenalty, max(-maxBoost, rawDelta))
                let costDelta = Double(item.lmWeight) * weight * clampedDelta
                if item.isOwnWord {
                    updated.cost += min(0, costDelta)
                } else {
                    updated.cost += costDelta
                }
            }
            if protectTopCustomOwnWord, idx > 0, updated.cost <= customFloorCost {
                updated.cost = customFloorCost + 1e-6 * Double(idx)
            }
            blended.append(updated)
        }

        return blended
            .enumerated()
            .sorted { $0.element.cost != $1.element.cost ? $0.element.cost < $1.element.cost : $0.offset < $1.offset }
            .map(\.element)
    }
}

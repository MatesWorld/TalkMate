// Dynamic hit targets, adapted from Hex (github.com/anomalyco/hex, ios/HEXShared/FullKeyboard/Engine/
// FullKeyboardEngine+Keys.swift and TypingDecoder.swift), MIT License, Copyright (c) 2026 Christopher Langton.
import CoreGraphics
import Foundation

/// Dynamic hit targets: the letter a tap near the border between two letter keys types. The keys
/// never move on screen, and the middle of every key always types that key.
public enum LetterHitTargets {
    /// How far past its own touch area a likelier next letter may reach, in points.
    public static let reach: CGFloat = 5
    /// Nats of odds (ln of how many times likelier) a letter needs for each point it claims.
    static let oddsPerPoint = 0.8
    /// The user's own centres: the share of each learned offset used, how far past a key's touch
    /// area (in key pitches) a tap may be read as that key, and by how many nats the neighbour's
    /// centre must fit the tap better than the centre of the key under it.
    static let personalShrink: CGFloat = 0.75
    static let personalReach: CGFloat = 0.2
    static let personalMargin = 0.5

    /// The letter a tap going down at `point`, on `under`'s key, types: `under`, or a neighbour.
    /// The user's own centres read it first (`personal`: Adaptive touch's offsets in points, none
    /// without a profile in use), then a neighbour within `reach` takes it when it is enough
    /// likelier to come next. `nextLetters` gives how often each letter follows what is typed
    /// (`TypingModel.nextLetters`), or nil to leave that out; it is asked only for a tap within
    /// `reach` of a neighbour.
    public static func letter(at point: CGPoint, under: Character, layout: LetterLayout,
                              personal: [Character: CGVector] = [:],
                              nextLetters: () -> [Character: Double]?) -> Character {
        let key = personalLetter(at: point, under: under, layout: layout, offsets: personal) ?? under
        let near = layout.keys.filter { $0.letter != key && distance(from: point, to: $0.hitArea) < reach }
        guard !near.isEmpty, let mass = nextLetters() else { return key }
        let total = mass.values.reduce(0, +)
        guard total > 0 else { return key }
        // A letter no word continues with keeps a small share, so its own key still types it.
        func odds(_ letter: Character) -> Double { log((mass[letter] ?? 0) + total * 1e-4) }
        var best = key
        var bestScore = odds(key)
        for other in near {
            let score = odds(other.letter) - oddsPerPoint * Double(distance(from: point, to: other.hitArea))
            if score > bestScore {
                best = other.letter
                bestScore = score
            }
        }
        return best
    }

    /// The neighbour whose own centre fits a tap at `point` better than the centre of `under`'s
    /// key, or nil. Only a tap within `personalReach` of the neighbour's touch area can move.
    static func personalLetter(at point: CGPoint, under: Character, layout: LetterLayout,
                               offsets: [Character: CGVector]) -> Character? {
        let pitch = layout.pitch
        guard !offsets.isEmpty, pitch.width > 0, pitch.height > 0,
              let stock = layout.keys.first(where: { $0.letter == under }) else { return nil }
        let spread = TypingDecoder.Parameters()
        let sx = pitch.width * CGFloat(spread.sigmaX), sy = pitch.height * CGFloat(spread.sigmaY)
        func cost(_ key: LetterKey, personal: Bool) -> Double {
            let offset = personal ? offsets[key.letter] ?? .zero : .zero
            let dx = (point.x - key.cap.midX - personalShrink * offset.dx) / sx
            let dy = (point.y - key.cap.midY - personalShrink * offset.dy) / sy
            return Double(0.5 * (dx * dx + dy * dy))
        }
        let personalStock = cost(stock, personal: true)
        let stockStock = cost(stock, personal: false)
        var best = stock
        var bestCost = personalStock - personalMargin
        for other in layout.keys where other.letter != under {
            let dx = max(other.hitArea.minX - point.x, 0, point.x - other.hitArea.maxX)
            let dy = max(other.hitArea.minY - point.y, 0, point.y - other.hitArea.maxY)
            guard dx <= personalReach * pitch.width, dy <= personalReach * pitch.height else { continue }
            let fit = cost(other, personal: true)
            // On staggered rows a corner of a key's touch area can already sit nearer a neighbour's
            // centre. Only what the offsets add counts, so offsets of zero never move a border.
            let stockAdvantage = max(0, stockStock - cost(other, personal: false))
            guard personalStock - fit > stockAdvantage + personalMargin else { continue }
            if fit < bestCost {
                best = other
                bestCost = fit
            }
        }
        return best.letter == under ? nil : best.letter
    }

    /// How far `point` is from `rect`, zero inside it.
    public static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY))
    }
}

extension TypingModel {
    /// How often each letter comes next after `prefix` in the model's words (the sum of those
    /// words' frequencies, by letter), or nil when no word continues it. An empty prefix gives
    /// the first letters of every word.
    public func nextLetters(after prefix: String) -> [Character: Double]? {
        guard let codes = encode(prefix.lowercased()) else { return nil }
        var lo = 0, hi = wordCount
        for (depth, code) in codes.enumerated() {
            (lo, hi) = narrow(lo, hi, depth: depth, byte: Int(code))
            if lo >= hi { return nil }
        }
        var mass = [Double](repeating: 0, count: characters.count)
        let apostrophe = apostropheCode.map(Int.init)
        for i in lo..<hi {
            let code = byte(i, codes.count)
            guard code > 0, code != apostrophe else { continue }
            mass[code] += Self.frequency[unigramByte(i)]
        }
        let letters = mass.indices.filter { mass[$0] > 0 }
        return letters.isEmpty ? nil : Dictionary(uniqueKeysWithValues: letters.map { (characters[$0], mass[$0]) })
    }

    /// exp(-cost) for each stored unigram cost byte (an eighth of a nat each).
    private static let frequency: [Double] = (0..<256).map { exp(-Double($0) / 8) }
}

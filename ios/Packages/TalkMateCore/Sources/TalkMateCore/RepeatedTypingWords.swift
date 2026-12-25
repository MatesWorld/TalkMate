// Repeated word learning follows Hex's AutocorrectEngine+OwnWords.swift and LearnedWordsStore
// (github.com/anomalyco/hex), MIT License, Copyright (c) 2026 Christopher Langton.
import Foundation

/// A spelling counts once while the keyboard is open, even when the user changes fields.
struct RepeatedTypingWords: Codable, Equatable, Sendable {
    struct Count: Codable, Equatable, Sendable {
        var sessions: Int
        var lastDay: Int
    }

    private(set) var pending: [String: Count] = [:]
    private(set) var learned: [String] = []
    private var seen = Set<String>()
    private enum CodingKeys: String, CodingKey { case pending, learned }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pending == rhs.pending && lhs.learned == rhs.learned
    }

    mutating func endSession() { seen.removeAll() }

    mutating func expire(at now: Date) {
        let day = Int(now.timeIntervalSince1970 / 86400)
        pending = pending.filter { day - $0.value.lastDay < 60 }
    }

    mutating func record(_ word: String, at now: Date) -> Bool {
        guard seen.insert(word).inserted, !learned.contains(word) else { return false }
        expire(at: now)
        let sessions = (pending[word]?.sessions ?? 0) + 1
        if sessions >= 3 {
            pending.removeValue(forKey: word)
            learned.append(word)
            if learned.count > 10_000 { learned.removeFirst() }
        } else {
            if pending[word] == nil, pending.count >= 300,
               let oldest = pending.min(by: { $0.value.lastDay < $1.value.lastDay }) {
                pending.removeValue(forKey: oldest.key)
            }
            pending[word] = Count(sessions: sessions, lastDay: Int(now.timeIntervalSince1970 / 86400))
        }
        return true
    }
}

/// In memory only. A word is confirmed when the next word ends in the same place.
public struct TypedWordCandidate: Sendable {
    public let word: String
    private let document: UUID
    private let boundary: String
    private let after: String?

    private static func allows(_ proxy: RetroactiveWordRepair.ProxySnapshot) -> Bool {
        let traits = proxy.traits
        return traits.fieldKind == .text && !traits.isSecure && !traits.isPrivateOrIdentifier
            && !traits.autocorrectionDisabled && proxy.selectedText?.isEmpty != false
    }

    public init?(word: String, separator: String, proxy: RetroactiveWordRepair.ProxySnapshot) {
        guard Self.allows(proxy), let document = proxy.document, let before = proxy.rawBefore,
              separator == " " || separator == "\n", before.hasSuffix(word),
              before.dropLast(word.count).last.map({ $0.isWhitespace || "([{“\"".contains($0) }) ?? true,
              proxy.after?.first.map({ $0.isWhitespace || ")]}”\"".contains($0) }) ?? true,
              (3...32).contains(word.count), word != word.uppercased(),
              word.first?.isLetter == true, word.last?.isLetter == true else { return nil }
        let plain = SmartPunctuation.plain(word)
        var previous: Character?
        var run = 0
        for letter in plain.lowercased() {
            guard letter.isLetter || (letter == "'" && previous?.isLetter == true) else { return nil }
            run = previous == letter ? run + 1 : 1
            guard run < 3 else { return nil }
            previous = letter
        }
        self.word = plain
        self.document = document
        // Hosts can trim the beginning of a long message on every keystroke.
        // Keep just the word and a short anchor on either side, never the whole buffer.
        boundary = String(before.suffix(word.count + 8)) + separator
        after = proxy.after.map { String($0.prefix(8)) }
    }

    private func continuation(in proxy: RetroactiveWordRepair.ProxySnapshot) -> String? {
        guard Self.allows(proxy), document == proxy.document,
              proxy.after.map({ String($0.prefix(8)) }) == after, let before = proxy.rawBefore else { return nil }
        let next = TypingWord.currentToken(in: before) ?? ""
        guard before.dropLast(next.count).hasSuffix(boundary) else { return nil }
        return next
    }

    public func stillPresent(in proxy: RetroactiveWordRepair.ProxySnapshot) -> Bool {
        continuation(in: proxy) != nil
    }

    /// A swipe or next-word pick supplies the next word at the boundary.
    public func confirmed(in proxy: RetroactiveWordRepair.ProxySnapshot, insertingNextWord: Bool = false) -> Bool {
        guard let next = continuation(in: proxy) else { return false }
        return insertingNextWord ? next.isEmpty : TypingWord.isEnglishWord(next)
    }

    /// Use the same per-letter costs as spatial autocorrect. Missing or off-centre taps don't count.
    public func tapsFit(_ taps: [KeyTap], keys: TypingDecoder.Keys, model: TypingModel) -> Bool {
        let letters = word.lowercased().filter(\.isLetter)
        guard !KeyTap.taps(taps, typing: letters).isEmpty, let codes = model.encode(letters),
              let costs = TypingDecoder.tapCostMatrix(taps: taps.map(\.point), model: model, keys: keys) else { return false }
        return zip(costs, codes).allSatisfy { $0[Int($1)] == 0 }
    }

    public func isUnfamiliar(known: (String) -> Bool, guesses: (String) -> [String]) -> Bool {
        guard !known(word) else { return false }
        if word.contains("'") {
            guard let part = word.split(separator: "'").max(by: { $0.count < $1.count }),
                  part.count >= 3, !known(String(part)) else { return false }
        }
        func folded(_ value: String) -> [Character] {
            Array(value.folding(options: .diacriticInsensitive, locale: nil).replacingOccurrences(of: "ł", with: "l"))
        }
        let lower = word.lowercased()
        let letters = lower.filter(\.isLetter)
        let typed = folded(letters)
        for guess in guesses(lower).prefix(6) {
            let plain = SmartPunctuation.plain(guess).lowercased().filter { $0 != "'" }
            guard plain != letters, plain.allSatisfy(\.isLetter), abs(plain.count - letters.count) <= 1 else { continue }
            if Autocorrection.distance(typed, folded(plain)) <= 1 { return false }
        }
        return true
    }
}

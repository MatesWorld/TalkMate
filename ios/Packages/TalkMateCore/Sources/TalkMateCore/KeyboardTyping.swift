import Foundation

/// A complete word immediately before the cursor, optionally followed by one space.
/// Requires a known word before the cursor; a missing after-context is common at document end.
public struct TypingWord: Equatable, Sendable {
    public let word: String
    public let trailingSpace: String
    public var replacedText: String { word + trailingSpace }

    /// `singleLetter` also takes one letter, which may be the end of a word split by a slipped space.
    public init?(before: String?, after: String?, selection: String?, singleLetter: Bool = false) {
        guard let before, selection?.isEmpty != false,
              after?.first.map({ !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }) ?? true else { return nil }
        let trailingSpace = before.hasSuffix(" ") ? " " : ""
        let text = trailingSpace.isEmpty ? before : String(before.dropLast())
        let token = String(text.reversed().prefix { !$0.isWhitespace }.reversed())
        // Allow opening sentence punctuation, but not embedded punctuation such as @, / or .
        let word = String(token.drop { "\"([{“‘.!?".contains($0) })
        // One dot starts a file name (".github"); three are an ellipsis.
        let opening = token.dropLast(word.count)
        guard !opening.hasSuffix(".") || opening.hasSuffix("..") else { return nil }
        // "i" is the one single letter autocorrect changes.
        guard Self.isEnglishWord(word),
              (2...32).contains(word.count) || (word.count == 1 && (singleLetter || word == "i") && trailingSpace.isEmpty) else { return nil }
        self.word = word
        self.trailingSpace = trailingSpace
    }

    /// The letters and apostrophes `text` ends with, or nil when it ends with anything else.
    public static func currentToken(in text: String?) -> String? {
        let token = String((text ?? "").reversed().prefix { $0.isLetter || $0 == "'" || $0 == "’" }.reversed())
        return token.isEmpty ? nil : token
    }

    public static func isEnglishWord(_ word: String) -> Bool {
        !word.isEmpty && word.unicodeScalars.allSatisfy {
            (65...90).contains($0.value) || (97...122).contains($0.value) || $0 == "'" || $0 == "’"
        } && word.first?.isLetter == true && word.last?.isLetter == true
    }

    public static func matchingCase(_ replacement: String, to original: String) -> String {
        if original == original.uppercased() { return replacement.uppercased() }
        if original.first?.isUppercase == true { return replacement.prefix(1).uppercased() + replacement.dropFirst() }
        return replacement
    }
}

/// Apple's Smart Punctuation: straight quotes become curly ones, and two hyphens become a dash.
public enum SmartPunctuation {
    /// Punctuation marks that close a clause or word boundary.
    public static let clauseClosing: Set<Character> = [".", ",", "!", "?", ";", ":"]

    /// Normalizes smart/curly quotes back to plain ASCII quotes for context matching.
    public static func plain(_ text: String) -> String {
        text
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "”", with: "\"")
            .replacingOccurrences(of: "“", with: "\"")
    }

    /// What to type for `text` given the text before the cursor: how many characters to delete
    /// first, then the text to insert. Other text passes through unchanged.
    public static func replacement(for text: String, before: String) -> (delete: Int, insert: String) {
        // A quote opens at the start, after a space, or after an opening bracket or quote.
        let opens = before.last.map { $0.isWhitespace || "([{“‘".contains($0) } ?? true
        switch text {
        case "\"": return (0, opens ? "“" : "”")
        case "'": return (0, opens ? "‘" : "’")
        case "-" where before.hasSuffix("-"): return (1, "—")
        default: return (0, text)
        }
    }
}

/// Apple-style autocorrection only replaces a word with a close spelling.
public enum Autocorrection {
    /// Whether `candidate` may replace `typed` automatically: a nearby spelling of a
    /// lowercase or capitalized word. Acronyms and mixed-case words are left alone.
    public static func permits(_ typed: String, _ candidate: String) -> Bool {
        guard typed.count >= 2, TypingWord.isEnglishWord(typed), TypingWord.isEnglishWord(candidate),
              typed.lowercased() != candidate.lowercased(),
              typed.dropFirst() == typed.dropFirst().lowercased() else { return false }
        return distance(Array(typed.lowercased()), Array(candidate.lowercased())) <= (typed.count <= 4 ? 1 : 2)
    }

    /// Optimal string alignment distance, which counts an adjacent transposition ("teh") as one edit.
    /// Apostrophes are free so "dont" can become "don't".
    static func distance(_ a: [Character], _ b: [Character]) -> Int {
        let a = a.filter { $0 != "'" && $0 != "’" }, b = b.filter { $0 != "'" && $0 != "’" }
        guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) }
        var table = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { table[i][0] = i }
        for j in 0...b.count { table[0][j] = j }
        for i in 1...a.count {
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                table[i][j] = min(table[i - 1][j] + 1, table[i][j - 1] + 1, table[i - 1][j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    table[i][j] = min(table[i][j], table[i - 2][j - 2] + 1)
                }
            }
        }
        return table[a.count][b.count]
    }
}

public struct EmojiEntry: Codable, Equatable, Sendable {
    public let symbol: String
    public let name: String
    public let category: String
    public let keywords: [String]
}

/// The sections of Apple's emoji keyboard, in its order.
public enum EmojiGroup: String, CaseIterable, Sendable {
    case recent, smileys, animals, food, activity, travel, objects, symbols, flags

    public var title: String {
        switch self {
        case .recent: "Frequently used"
        case .smileys: "Smileys & people"
        case .animals: "Animals & nature"
        case .food: "Food & drink"
        case .activity: "Activity"
        case .travel: "Travel & places"
        case .objects: "Objects"
        case .symbols: "Symbols"
        case .flags: "Flags"
        }
    }

    /// Apple merges Unicode's "Smileys & Emotion" and "People & Body".
    init?(unicodeCategory: String) {
        switch unicodeCategory {
        case "Smileys & Emotion", "People & Body": self = .smileys
        case "Animals & Nature": self = .animals
        case "Food & Drink": self = .food
        case "Activities": self = .activity
        case "Travel & Places": self = .travel
        case "Objects": self = .objects
        case "Symbols": self = .symbols
        case "Flags": self = .flags
        default: return nil
        }
    }

    /// Apple's default Frequently Used emoji for a new user, in reading order down each column.
    public static let defaultRecents = ["😂", "❤️", "😍", "😒", "👌", "☺️", "😊", "😘", "😭", "😩",
                                       "💕", "😔", "😏", "😁", "😳", "👍", "✌️", "😉", "😌", "💁",
                                       "🙈", "😎", "🎶", "👀", "😑", "😴", "😄", "😜", "😋", "👏"]

    /// Catalog sections after Frequently Used. Skin-tone variants are left out of browsing, as on
    /// Apple's keyboard; search still finds them.
    public static func sections(from entries: [EmojiEntry]) -> [(group: EmojiGroup, emoji: [String])] {
        var grouped: [EmojiGroup: [String]] = [:]
        for entry in entries where !entry.symbol.unicodeScalars.contains(where: { (0x1F3FB...0x1F3FF).contains($0.value) }) {
            if let group = EmojiGroup(unicodeCategory: entry.category) { grouped[group, default: []].append(entry.symbol) }
        }
        return allCases.dropFirst().compactMap { group in grouped[group].map { (group, $0) } }
    }

    /// Moves `emoji` to the front of the recent list, keeping at most 30.
    public static func recording(_ emoji: String, in recents: [String]) -> [String] {
        let base = EmojiText.withoutSkinTone(emoji)
        return Array(([emoji] + recents.filter { EmojiText.withoutSkinTone($0) != base }).prefix(30))
    }
}

public enum KeyboardResources {
    public static let emoji: [EmojiEntry] = {
        guard let url = Bundle.module.url(forResource: "emoji", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([EmojiEntry].self, from: data)) ?? []
    }()
    /// Every entry matching all query words, best first: names ending in the query ("red heart"),
    /// then whole-word name matches ("heart with arrow"), other name matches, and keywords
    /// ("heartbreaker" for a winking face); skin-tone
    /// variants follow their base emoji's rank group. The catalog order breaks ties.
    public static func searchEmoji(_ query: String, in entries: [EmojiEntry] = emoji) -> [EmojiEntry] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return entries }
        func rank(_ entry: EmojiEntry) -> Int? {
            let name = entry.name.lowercased()
            let text = ([entry.symbol, name, entry.category] + entry.keywords).joined(separator: " ").lowercased()
            guard terms.allSatisfy({ text.contains($0) }) else { return nil }
            let words = Set(name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
            let keywords = Set(entry.keywords.map { $0.lowercased() })
            let base: Int
            if name == terms.joined(separator: " ") || name.hasSuffix(" " + terms.joined(separator: " ")) { base = 0 }
            else if terms.allSatisfy(words.contains) { base = 1 }
            else if terms.allSatisfy({ name.contains($0) }) { base = 2 }
            else if terms.allSatisfy(keywords.contains) { base = 3 }
            else { base = 4 }
            let toned = entry.symbol.unicodeScalars.contains { (0x1F3FB...0x1F3FF).contains($0.value) }
            return base * 2 + (toned ? 1 : 0)
        }
        var ranked: [(entry: EmojiEntry, rank: Int, index: Int)] = []
        for (index, entry) in entries.enumerated() {
            if let value = rank(entry) { ranked.append((entry, value, index)) }
        }
        ranked.sort { $0.rank == $1.rank ? $0.index < $1.index : $0.rank < $1.rank }
        return ranked.map(\.entry)
    }
}

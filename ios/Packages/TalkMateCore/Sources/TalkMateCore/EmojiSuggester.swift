import CoreText
import Foundation

/// Memory-mapped emoji catalog and keyword index read from `emoji-index-en.txt`
/// (adapted from Hex's `EmojiLibrary.swift` and `EmojiSuggester.swift`).
///
/// The index stays in clean memory-mapped pages (`Data(contentsOf:options:.alwaysMapped)`),
/// keeping keyboard extension heap usage minimal. Immutable once loaded.
public final class EmojiLibrary: @unchecked Sendable {
    public struct Entry: Equatable, Sendable {
        public let emoji: String
        public let category: Int
        public let tones: [String]

        public var hasTones: Bool { !tones.isEmpty }
    }

    public struct Hit: Equatable, Sendable {
        public let entry: Int32
        public let weight: Float
    }

    public struct SearchResult: Equatable, Sendable {
        public let symbol: String
        public let name: String

        public init(symbol: String, name: String) {
            self.symbol = symbol
            self.name = name
        }
    }

    public let entries: [Entry]
    public let language: String
    /// Words too common to say anything about an emoji.
    public let stopwords: Set<String>
    /// Every emoji and skin-tone variant mapped to its entry index.
    public let entryByEmoji: [String: Int]
    /// The longest phrase indexed, in words.
    public let longestPhrase: Int

    private let data: Data
    private let families: [Int32]
    private let nameStart: [Int32]
    private let searchStart: [Int32]
    private let wordLines: [Int32]
    private let phraseLines: [Int32]
    /// File entry numbers mapped to `entries` indices; -1 for emoji this OS cannot draw.
    private let remap: [Int32]

    private init(
        data: Data,
        language: String,
        entries: [Entry],
        stopwords: Set<String>,
        families: [Int32],
        nameStart: [Int32],
        searchStart: [Int32],
        wordLines: [Int32],
        phraseLines: [Int32],
        longestPhrase: Int,
        remap: [Int32]
    ) {
        self.data = data
        self.language = language
        self.entries = entries
        self.stopwords = stopwords
        self.families = families
        self.nameStart = nameStart
        self.searchStart = searchStart
        self.wordLines = wordLines
        self.phraseLines = phraseLines
        self.longestPhrase = longestPhrase
        self.remap = remap
        var byEmoji: [String: Int] = [:]
        byEmoji.reserveCapacity(entries.count * 2)
        for (index, entry) in entries.enumerated() {
            byEmoji[entry.emoji] = index
            for tone in entry.tones { byEmoji[tone] = index }
        }
        entryByEmoji = byEmoji
    }

    /// The newest emoji version assumed drawable without checking CoreText.
    public static let assumedVersion = 15.1

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cachedShared: EmojiLibrary?

    /// Process-wide cached English index, loaded lazily via `.alwaysMapped` and dropped on memory warning.
    public static var shared: EmojiLibrary? {
        cacheLock.lock()
        if let cached = cachedShared {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let loaded = load(language: "en", bundle: .module)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let existing = cachedShared { return existing }
        cachedShared = loaded
        return loaded
    }

    /// Drops the cached process-wide index on a memory warning.
    public static func evictShared() {
        cacheLock.lock()
        cachedShared = nil
        cacheLock.unlock()
    }

    /// Loads `emoji-index-<language>.txt` from `bundle` (defaults to TalkMateCore's resource bundle)
    /// using memory mapping.
    public static func load(
        language: String = "en",
        bundle: Bundle? = nil,
        isDrawable: (String) -> Bool = EmojiLibrary.fontDraws
    ) -> EmojiLibrary? {
        let resolvedBundle = bundle ?? .module
        guard let url = resolvedBundle.url(forResource: "emoji-index-\(language)", withExtension: "txt"),
              let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        return load(data: data, language: language, isDrawable: isDrawable)
    }

    public static func load(
        data: Data,
        language: String = "en",
        isDrawable: (String) -> Bool = EmojiLibrary.fontDraws
    ) -> EmojiLibrary? {
        var entries: [Entry] = []
        var families: [Int32] = []
        var nameStart: [Int32] = []
        var searchStart: [Int32] = []
        var wordLines: [Int32] = []
        var phraseLines: [Int32] = []
        var stopwords: Set<String> = []
        var longestPhrase = 1
        var remap: [Int32] = []
        entries.reserveCapacity(2_000)
        remap.reserveCapacity(2_000)

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            var lineStart = 0
            while lineStart < count {
                var lineEnd = lineStart
                while lineEnd < count, bytes[lineEnd] != 10 { lineEnd += 1 }
                defer { lineStart = lineEnd + 1 }
                guard lineEnd - lineStart > 2, bytes[lineStart + 1] == 9 else { continue }
                let body = lineStart + 2
                switch bytes[lineStart] {
                case UInt8(ascii: "W"):
                    wordLines.append(Int32(body))
                case UInt8(ascii: "P"):
                    phraseLines.append(Int32(body))
                    var spaces = 1
                    var i = body
                    while i < lineEnd, bytes[i] != 9 {
                        if bytes[i] == 32 { spaces += 1 }
                        i += 1
                    }
                    longestPhrase = max(longestPhrase, spaces)
                case UInt8(ascii: "S"):
                    let text = String(decoding: UnsafeBufferPointer(rebasing: bytes[body..<lineEnd]), as: UTF8.self)
                    stopwords = Set(text.split(separator: " ").map(String.init))
                case UInt8(ascii: "E"):
                    var fields: [Range<Int>] = []
                    var start = body
                    for i in body...lineEnd where i == lineEnd || bytes[i] == 9 {
                        fields.append(start..<i)
                        start = i + 1
                    }
                    guard fields.count == 7 else { continue }
                    func string(_ range: Range<Int>) -> String {
                        String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self)
                    }
                    let emoji = string(fields[0])
                    let version = Double(string(fields[2])) ?? 0
                    guard version <= assumedVersion || isDrawable(emoji),
                          let category = Int(string(fields[1])) else {
                        remap.append(-1)
                        continue
                    }
                    let tones = fields[3].isEmpty ? [] : string(fields[3]).split(separator: " ").map(String.init)
                    remap.append(Int32(entries.count))
                    entries.append(Entry(emoji: emoji, category: category, tones: tones))
                    families.append(Int32(string(fields[4])) ?? -1)
                    nameStart.append(Int32(fields[5].lowerBound))
                    searchStart.append(Int32(fields[6].lowerBound))
                default:
                    break
                }
            }
        }
        guard !entries.isEmpty else { return nil }
        return EmojiLibrary(
            data: data,
            language: language,
            entries: entries,
            stopwords: stopwords,
            families: families,
            nameStart: nameStart,
            searchStart: searchStart,
            wordLines: wordLines,
            phraseLines: phraseLines,
            longestPhrase: longestPhrase,
            remap: remap
        )
    }

    /// Whether AppleColorEmoji draws `emoji` as a single glyph.
    public static func fontDraws(_ emoji: String) -> Bool {
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 20, nil)
        let attributed = NSAttributedString(
            string: emoji,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
        )
        let line = CTLineCreateWithAttributedString(attributed)
        guard CTLineGetGlyphCount(line) == 1,
              let run = (CTLineGetGlyphRuns(line) as? [CTRun])?.first else { return false }
        let attributes = CTRunGetAttributes(run) as NSDictionary
        guard let used = attributes[kCTFontAttributeName as String] else { return false }
        let name = CTFontCopyPostScriptName(used as! CTFont) as String
        var glyph = CGGlyph()
        CTRunGetGlyphs(run, CFRange(location: 0, length: 1), &glyph)
        return glyph != 0 && name == "AppleColorEmoji"
    }

    /// The emoji a folded word names or describes, strongest first; nil when none.
    public func hits(forWord word: String) -> [Hit]? {
        lookup(word, in: wordLines)
    }

    public func hits(forPhrase phrase: String) -> [Hit]? {
        lookup(phrase, in: phraseLines)
    }

    /// The emoji's English name ("party popper"), for VoiceOver.
    public func name(of index: Int) -> String {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let start = Int(nameStart[index])
            var end = start
            while end < bytes.count, bytes[end] != 9 { end += 1 }
            return String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<end]), as: UTF8.self)
        }
    }

    /// Family identifier shared by gender/direction variants so suggestions show at most one.
    public func family(of index: Int) -> Int32 {
        families[index]
    }

    /// The English name for `symbol` (base or skin-toned), for VoiceOver.
    public func name(for symbol: String) -> String? {
        entryByEmoji[symbol].map(name(of:))
    }

    /// The untoned base emoji for `symbol`, or `symbol` itself when unknown.
    public func baseEmoji(for symbol: String) -> String {
        entryByEmoji[symbol].map { entries[$0].emoji } ?? symbol
    }

    /// All skin-tone choices for `symbol` (default first, then the five Fitzpatrick tones), or empty
    /// when this emoji has no skin-tone variants.
    public func skinTones(for symbol: String) -> [String] {
        guard let index = entryByEmoji[symbol], entries[index].hasTones else { return [] }
        return [entries[index].emoji] + entries[index].tones
    }

    /// VoiceOver name for an option in `skinTones(for:)`.
    public static func skinToneLabel(at index: Int) -> String {
        switch index {
        case 0: "Default skin tone"
        case 1: "Light skin tone"
        case 2: "Medium-light skin tone"
        case 3: "Medium skin tone"
        case 4: "Medium-dark skin tone"
        case 5: "Dark skin tone"
        default: "Skin tone"
        }
    }

    /// Resolves `symbol` using the user's saved skin-tone preferences `[baseEmoji: variant]`.
    public func preferred(_ symbol: String, tones: [String: String]) -> String {
        guard let index = entryByEmoji[symbol] else { return symbol }
        let entry = entries[index]
        guard entry.hasTones, let chosen = tones[entry.emoji], entry.tones.contains(chosen) else {
            return entry.emoji
        }
        return chosen
    }

    /// The eight catalog sections after Frequently Used, in Apple's order, applying saved skin tones.
    public func sections(preferredTones: [String: String] = [:]) -> [(group: EmojiGroup, emoji: [String])] {
        let groups = Array(EmojiGroup.allCases.dropFirst())
        var grouped = Array(repeating: [String](), count: groups.count)
        for entry in entries where grouped.indices.contains(entry.category) {
            let symbol = entry.hasTones ? preferred(entry.emoji, tones: preferredTones) : entry.emoji
            grouped[entry.category].append(symbol)
        }
        return zip(groups, grouped).compactMap { group, list in list.isEmpty ? nil : (group, list) }
    }

    /// Searches the memory-mapped index by name and keywords, best matches first.
    /// Exact/suffix name matches rank ahead of name words, name prefixes, keyword words, keyword
    /// prefixes, and substring matches. Break ties by keyword weight, then catalog order.
    public func search(_ query: String, preferredTones: [String: String] = [:]) -> [SearchResult] {
        let terms = EmojiText.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return [] }
        let joined = terms.joined(separator: " ")
        let hits = terms.count == 1 ? hits(forWord: joined) : hits(forPhrase: joined)
        let weights = Dictionary((hits ?? []).map { (Int($0.entry), $0.weight) }, uniquingKeysWith: max)
        var ranked: [(index: Int, rank: Int, weight: Float)] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            for index in entries.indices {
                let start = Int(searchStart[index])
                var end = start
                while end < count, bytes[end] != 10 { end += 1 }
                let field = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<end]), as: UTF8.self)
                let entry = entries[index]
                let matchesDirect = terms.count == 1 && (terms[0] == entry.emoji || entry.tones.contains(terms[0]))
                if !matchesDirect, !terms.allSatisfy({ field.contains($0) }) { continue }
                let pipe = field.firstIndex(of: "|")
                let namePart = pipe.map { field[..<$0] } ?? field[...]
                let keywordPart = pipe.map { field[field.index(after: $0)...] } ?? ""[...]
                let rank: Int
                if matchesDirect || namePart == joined || namePart.hasSuffix(" " + joined) {
                    rank = 0
                } else {
                    let nameWords = namePart.split(separator: " ")
                    if terms.allSatisfy({ term in nameWords.contains(where: { $0 == term }) }) {
                        rank = 1
                    } else if terms.allSatisfy({ term in nameWords.contains(where: { $0.hasPrefix(term) }) }) {
                        rank = 2
                    } else {
                        let allWords = nameWords + keywordPart.split(separator: " ")
                        if terms.allSatisfy({ term in allWords.contains(where: { $0 == term }) }) {
                            rank = 3
                        } else if terms.allSatisfy({ term in allWords.contains(where: { $0.hasPrefix(term) }) }) {
                            rank = 4
                        } else {
                            rank = 5
                        }
                    }
                }
                ranked.append((index, rank, weights[index] ?? 0))
            }
        }
        ranked.sort {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            if $0.weight != $1.weight { return $0.weight > $1.weight }
            return $0.index < $1.index
        }
        return ranked.map { item in
            let entry = entries[item.index]
            let symbol = entry.hasTones ? preferred(entry.emoji, tones: preferredTones) : entry.emoji
            return SearchResult(symbol: symbol, name: name(of: item.index))
        }
    }

    private func lookup(_ key: String, in lines: [Int32]) -> [Hit]? {
        var key = key
        return key.withUTF8 { needle -> [Hit]? in
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Hit]? in
                let bytes = raw.bindMemory(to: UInt8.self)
                var low = 0
                var high = lines.count - 1
                while low <= high {
                    let mid = (low + high) / 2
                    let start = Int(lines[mid])
                    let order = Self.compare(needle, bytes, at: start)
                    if order == 0 {
                        return postings(bytes, from: start + needle.count + 1)
                    }
                    if order < 0 { high = mid - 1 } else { low = mid + 1 }
                }
                return nil
            }
        }
    }

    private static func compare(_ needle: UnsafeBufferPointer<UInt8>, _ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Int {
        var i = 0
        while true {
            let k = start + i < bytes.count ? bytes[start + i] : 9
            let keyEnded = k == 9
            let needleEnded = i == needle.count
            if keyEnded && needleEnded { return 0 }
            if needleEnded { return -1 }
            if keyEnded { return 1 }
            if needle[i] != k { return needle[i] < k ? -1 : 1 }
            i += 1
        }
    }

    private func postings(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> [Hit] {
        var hits: [Hit] = []
        var i = start
        var entry = 0
        var weight: Float = 0
        var scale: Float = 0
        var inWeight = false
        func flush() {
            if entry < remap.count, remap[entry] >= 0 {
                hits.append(Hit(entry: remap[entry], weight: weight))
            }
            entry = 0
            weight = 0
            scale = 0
            inWeight = false
        }
        while i < bytes.count, bytes[i] != 10 {
            let byte = bytes[i]
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                let digit = Float(byte - UInt8(ascii: "0"))
                if !inWeight {
                    entry = entry * 10 + Int(digit)
                } else if scale == 0 {
                    weight = weight * 10 + digit
                } else {
                    weight += digit * scale
                    scale /= 10
                }
            case UInt8(ascii: ":"):
                inWeight = true
            case UInt8(ascii: "."):
                scale = 0.1
            case UInt8(ascii: ","):
                flush()
            default:
                break
            }
            i += 1
        }
        if inWeight { flush() }
        return hits
    }
}

/// Folding and word splitting matching Hex's `emoji-index-en.txt` builder.
public enum EmojiText {
    /// NFD, combining marks dropped, lowercased, curly apostrophes straightened.
    public static func fold(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.replacingOccurrences(of: "\u{2019}", with: "'").decomposedStringWithCanonicalMapping.unicodeScalars
        where scalar.properties.canonicalCombiningClass.rawValue == 0 {
            scalars.append(scalar)
        }
        return String(scalars).lowercased()
    }

    /// Folded words: letters and digits, an apostrophe's tail dropped ("that's" -> "that").
    public static func words(in text: String) -> [String] {
        fold(text)
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") })
            .compactMap { part -> String? in
                let head = part.split(separator: "'", maxSplits: 1).first.map(String.init) ?? ""
                return head.isEmpty ? nil : head
            }
    }

    /// Collapses runs of 3+ identical characters to 2 and 1 ("soooo" -> ["soo", "so"]).
    public static func collapsingRepeats(_ word: String) -> [String] {
        var runs: [(Character, Int)] = []
        for character in word {
            if let last = runs.last, last.0 == character {
                runs[runs.count - 1].1 += 1
            } else {
                runs.append((character, 1))
            }
        }
        guard runs.contains(where: { $0.1 >= 3 }) else { return [] }
        func joined(_ cut: Int) -> String {
            String(runs.flatMap { Array(repeating: $0.0, count: $0.1 >= 3 ? cut : $0.1) })
        }
        return [joined(2), joined(1)]
    }
}

/// Inline emoji suggestions for typed words and finished words in the Keyboard Bar.
public enum EmojiSuggester {
    /// An emoji's one-word name scores 1, a chat word's emoji 0.9 to 1.2.
    public static let strongWeight: Float = 0.85

    /// A finished word's own emoji after a single trailing space ("pizza " -> 🍕): strong matches
    /// only, at most `limit`, one per family. Nothing after a stopword, number, or punctuation.
    public static func forFinishedWord(_ before: String?, library: EmojiLibrary, limit: Int = 3) -> [Int] {
        guard let before, before.hasSuffix(" "), !before.hasSuffix("  ") else { return [] }
        let trimmed = before.dropLast()
        guard trimmed.last?.isLetter == true,
              let word = EmojiText.words(in: String(trimmed.suffix(40))).last else { return [] }
        return forWord(word, library: library, limit: limit)
    }

    /// A word's own emoji ("pizza" -> 🍕, "lol" -> 😂): `word` is folded; stopwords return empty;
    /// at most `limit`, deduplicated by family.
    public static func forWord(_ word: String, library: EmojiLibrary, limit: Int = 3) -> [Int] {
        let folded = EmojiText.fold(word)
        guard !folded.isEmpty, !library.stopwords.contains(folded) else { return [] }
        for (form, factor) in forms(of: folded, language: library.language) {
            guard let hits = library.hits(forWord: form) else { continue }
            var picked: [Int] = []
            var families: Set<Int32> = []
            for hit in hits where hit.weight * factor >= strongWeight && picked.count < limit {
                let entry = Int(hit.entry)
                let family = library.family(of: entry)
                guard family < 0 || families.insert(family).inserted else { continue }
                picked.append(entry)
            }
            return picked
        }
        return []
    }

    /// Candidate morphological forms of a folded word with weighting factors.
    public static func forms(of word: String, language: String = "en") -> [(String, Float)] {
        var out: [(String, Float)] = [(word, 1)]
        func add(_ form: String, _ factor: Float = 0.85) {
            if form.count >= 2, !out.contains(where: { $0.0 == form }) { out.append((form, factor)) }
        }
        for collapsed in EmojiText.collapsingRepeats(word) { add(collapsed, 0.95) }
        guard word.count >= 4 else { return out }
        switch language {
        case "en":
            if word.hasSuffix("ies") { add(String(word.dropLast(3)) + "y") }
            if word.hasSuffix("es") { add(String(word.dropLast(2))) }
            if word.hasSuffix("s"), !word.hasSuffix("ss") { add(String(word.dropLast())) }
            for suffix in ["ing", "ed"] where word.hasSuffix(suffix) {
                let stem = String(word.dropLast(suffix.count))
                add(stem)
                add(stem + "e")
                if let last = stem.last, stem.dropLast().last == last { add(String(stem.dropLast())) }
            }
            if word.hasSuffix("y") { add(String(word.dropLast())) }
        default:
            for suffix in ["en", "er", "es", "e", "s", "n"] where word.hasSuffix(suffix) {
                add(String(word.dropLast(suffix.count)))
            }
        }
        return out
    }
}

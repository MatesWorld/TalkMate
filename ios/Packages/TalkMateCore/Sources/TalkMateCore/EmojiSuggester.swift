import CoreText
import Foundation

/// A colon starts a search only at the start of a word. Keep the exact spelling for Delete.
public struct InlineEmojiSearch: Equatable, Sendable {
    public let typed: String
    public let query: String

    public init?(before: String?, after: String?, selection: String?) {
        guard let before, selection?.isEmpty != false,
              after?.first.map({ $0.isWhitespace || ".,!?;)]}”’\"'".contains($0) }) ?? true else { return nil }
        let start = before.lastIndex(where: \.isWhitespace).map { before.index(after: $0) } ?? before.startIndex
        let token = before[start...].drop { "([{“‘\"'".contains($0) }
        guard token.first == ":" else { return nil }
        // Match the picker's 80-character limit without cutting off text we would replace.
        let name = token.dropFirst()
        guard name.count <= 80, let first = name.first, first.isLetter || first.isNumber,
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return nil }
        typed = String(token)
        query = name.split { $0 == "_" || $0 == "-" }.joined(separator: " ")
    }
}

/// Only counts for base emoji, never the search or surrounding text. Old preferences lose
/// half their weight every ten days, so a former favourite won't stay at the top forever.
public struct EmojiUsage: Codable, Sendable {
    private var counts: [String: Double] = [:]
    private var updatedAt = Date.distantPast

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        let saved = try values.decode([String: Double].self, forKey: .counts)
        for (symbol, count) in saved {
            counts[EmojiText.withoutSkinTone(symbol), default: 0] += count
        }
    }

    private func decay(at date: Date) -> Double {
        pow(0.5, max(0, date.timeIntervalSince(updatedAt)) / (10 * 86_400))
    }

    public mutating func record(_ symbol: String, at date: Date = Date()) {
        let base = EmojiText.withoutSkinTone(symbol)
        let factor = decay(at: date)
        counts = counts.mapValues { $0 * factor }.filter { $0.value >= 0.1 }
        // Keep the snapshot small enough to pass to the search task on every key.
        if counts.count >= 64, counts[base] == nil, let least = counts.min(by: { $0.value < $1.value }) {
            counts.removeValue(forKey: least.key)
        }
        counts[base, default: 0] += 1
        updatedAt = date
    }

    /// A favourite can move ahead of similar matches but never add an unrelated result.
    public func scores(at date: Date = Date()) -> [String: Double] {
        let factor = decay(at: date)
        return counts.compactMapValues { count in
            let current = count * factor
            return current >= 0.1 ? current / (current + 2) : nil
        }
    }
}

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
    private let searchData: Data
    private let searchLines: [Int32]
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
        searchData: Data?,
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
        self.searchData = searchData ?? data
        if let searchData {
            self.searchLines = searchData.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                var lines: [Int32] = []
                for i in bytes.indices where i == 0 || bytes[i - 1] == 10 {
                    lines.append(Int32(i))
                }
                return lines
            }
        } else {
            self.searchLines = wordLines
        }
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
        let search = resolvedBundle.url(forResource: "emoji-search", withExtension: "txt")
            .flatMap { try? Data(contentsOf: $0, options: .alwaysMapped) }
        return load(data: data, language: language, searchData: search, isDrawable: isDrawable)
    }

    public static func load(
        data: Data,
        language: String = "en",
        searchData: Data? = nil,
        isDrawable: (String) -> Bool = EmojiLibrary.fontDraws
    ) -> EmojiLibrary? {
        var entries: [Entry] = []
        var families: [Int32] = []
        var nameStart: [Int32] = []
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
            searchData: searchData,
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

    /// The picker and :name search the same four languages. Look up only words beginning
    /// with each term. In particular, "art" should never match every "heart".
    public func search(_ query: String, preferredTones: [String: String] = [:],
                       usage: EmojiUsage = EmojiUsage(), inline: Bool = false) -> [SearchResult] {
        func result(_ index: Int) -> SearchResult {
            let entry = entries[index]
            let symbol = entry.hasTones ? preferred(entry.emoji, tones: preferredTones) : entry.emoji
            return SearchResult(symbol: symbol, name: name(of: index))
        }
        if let direct = entryByEmoji[query.trimmingCharacters(in: .whitespacesAndNewlines)] { return [result(direct)] }
        let folded = query.lowercased().replacingOccurrences(of: "ß", with: "ss")
            .replacingOccurrences(of: "ø", with: "o").replacingOccurrences(of: "æ", with: "ae")
        let terms = EmojiText.words(in: folded)
        guard !terms.isEmpty else { return [] }

        // Match all terms, in any order, counting each emoji only once per term.
        var scores: [Int: Double] = [:]
        for (position, term) in terms.sorted(by: { $0.utf8.count > $1.utf8.count }).enumerated() {
            let matches = prefixScores(term)
            if position == 0 {
                scores = matches
            } else {
                for (index, score) in scores {
                    scores[index] = matches[index].map { score + $0 }
                }
            }
            if Task.isCancelled { return [] }
            if scores.isEmpty { break }
        }
        if terms.count == 1, terms[0].count == 1 {
            // One letter leaves hundreds of choices. Give familiar emoji a small head
            // start, less than a single personal pick, and only for a strong match.
            for symbol in EmojiGroup.defaultRecents + ["🔥", "🎉", "🍕"] {
                guard let index = entryByEmoji[symbol], let score = scores[index], score > 3 else { continue }
                scores[index] = score + 0.25
            }
        } else if terms.count > 1 {
            // A phrase can match even when one of its words has no standalone entry ("new year").
            let phrase = terms.joined(separator: " ")
            let matches = prefixScores("=" + phrase)
            for (index, score) in matches { scores[index, default: 0] += score }
            if matches.isEmpty, let exact = hits(forPhrase: phrase) {
                for hit in exact { scores[Int(hit.entry), default: 0] += Double(hit.weight) }
            }
        }
        for (symbol, boost) in usage.scores() {
            if let index = entryByEmoji[symbol] { scores[index]? += boost }
        }
        let ranked = scores.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        return ranked.prefix(inline ? 60 : ranked.count).map { result($0.key) }
    }

    /// The vocabulary is sorted by UTF-8 bytes. All completions are adjacent, starting at
    /// the insertion point of the typed prefix.
    private func prefixScores(_ term: String) -> [Int: Double] {
        var term = term
        return term.withUTF8 { needle in
            searchData.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let bytes = raw.bindMemory(to: UInt8.self)
                var scores: [Int: Double] = [:]
                let first = Self.lowerBound(needle, in: searchLines, bytes: bytes)
                for offset in searchLines[first...] {
                    if Task.isCancelled { return [:] }
                    let start = Int(offset)
                    guard bytes[start...].starts(with: needle) else { break }
                    var end = start + needle.count
                    while end < bytes.count, bytes[end] != 9, bytes[end] != 10 { end += 1 }
                    guard end < bytes.count, bytes[end] == 9 else { continue }
                    let remaining = end - start - needle.count
                    for hit in postings(bytes, from: end + 1) {
                        let weight = Double(hit.weight)
                        // 1 = keyword, 2 = name word, 3 = name start, 3.85+ = full name or alias.
                        // A whole name word ("joy") beats a prefix ("joystick"). For partial
                        // aliases, prefer a close completion ("heart" ahead of "heartbroken").
                        let score: Double
                        if remaining == 0 && needle.count > 1 {
                            // A repeated pick can beat a default alias, but one tap cannot.
                            if weight > 3 { score = weight + 0.3 }
                            else if weight >= 3 { score = 4.15 }
                            else { score = weight >= 2 ? 4.05 : 2.5 }
                        } else {
                            score = weight - 0.2 * Double(remaining) / Double(end - start)
                        }
                        let index = Int(hit.entry)
                        scores[index] = max(scores[index] ?? 0, score)
                    }
                }
                return scores
            }
        }
    }

    private func lookup(_ key: String, in lines: [Int32]) -> [Hit]? {
        var key = key
        return key.withUTF8 { needle -> [Hit]? in
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Hit]? in
                let bytes = raw.bindMemory(to: UInt8.self)
                let index = Self.lowerBound(needle, in: lines, bytes: bytes)
                guard index < lines.count else { return nil }
                let start = Int(lines[index])
                guard Self.compare(needle, bytes, at: start) == 0 else { return nil }
                return postings(bytes, from: start + needle.count + 1)
            }
        }
    }

    private static func lowerBound(_ needle: UnsafeBufferPointer<UInt8>, in lines: [Int32],
                                   bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if compare(needle, bytes, at: Int(lines[mid])) > 0 { low = mid + 1 }
            else { high = mid }
        }
        return low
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
    /// Whether `text` is drawn as emoji and nothing else, whatever invisible characters came with it.
    /// Digits, # and * can begin one but aren't one.
    public static func isOnlyEmoji(_ text: String) -> Bool {
        let symbols = text.filter {
            !$0.unicodeScalars.allSatisfy { $0.properties.isWhitespace || $0.properties.isDefaultIgnorableCodePoint }
        }
        return !symbols.isEmpty && symbols.allSatisfy { symbol in
            let asText = symbol.unicodeScalars.contains("\u{FE0E}")
            return symbol.unicodeScalars.contains {
                let isNewerThanThisSystem = $0.properties.generalCategory == .unassigned && (0x1F000...0x1FAFF).contains($0.value)
                return $0 == "\u{FE0F}" || $0 == "\u{20E3}" || isNewerThanThisSystem
                    || (!(asText && hasTextForm($0)) && ($0.properties.isEmojiPresentation || ($0.properties.isEmoji && ($0.value >= 0x2600 || drawnAsEmoji.contains($0)))))
            }
        }
    }

    /// Older symbols that iOS draws as emoji even without U+FE0F. The other ones, like © and ↔, are text.
    private static let drawnAsEmoji = Set("‼⁉ℹ↕↩↪⌨⏭⏮⏯⏱⏲⏸⏹⏺▪▫◻◼".unicodeScalars)

    /// Whether Apple's fonts can draw `scalar` as text when U+FE0E asks for it. The rest stay emoji.
    private static func hasTextForm(_ scalar: Unicode.Scalar) -> Bool {
        let isColourOnly = scalar.properties.isEmojiPresentation && ((0x2700...0x27BF).contains(scalar.value) || scalar.value == 0x2B55)
        return scalar.value < 0x10000 && !isColourOnly
    }

    /// A modifier replaces the presentation selector on text-default symbols (✌️ → ✌🏽).
    /// Restore it without loading the whole catalog when the keyboard reads its history.
    public static func withoutSkinTone(_ symbol: String) -> String {
        guard symbol.unicodeScalars.contains(where: { $0.properties.isEmojiModifier }) else { return symbol }
        var base = String.UnicodeScalarView()
        for scalar in symbol.unicodeScalars {
            if scalar.properties.isEmojiModifier {
                if let previous = base.last, previous.properties.isEmoji && !previous.properties.isEmojiPresentation {
                    base.append("\u{FE0F}")
                }
            } else {
                base.append(scalar)
            }
        }
        return String(base)
    }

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

// Learn how I type's journal, after Hex's (github.com/anomalyco/hex, ios/HEXShared/FullKeyboard/
// TypingJournal.swift and TypingJournalLearning.swift), MIT License, Copyright (c) 2026 Christopher Langton.
import CoreGraphics
import Foundation

/// Settings › Keyboard › Learn how I type: a private record of how the user types, kept on the
/// phone. It is not a keystroke log or a copy of what they write: taps are folded into per-key
/// averages, corrections are word pairs, and unfamiliar spellings have bounded session counts. The keys read
/// what they learn from it through `learning`.
public struct TypingJournal: Codable, Equatable, Sendable {
    public struct KeyStats: Codable, Equatable, Sendable {
        public var count = 0
        /// Sums of the tap's offset from the keycap's centre, in keycap widths and heights.
        public var dx = 0.0
        public var dy = 0.0
    }

    public struct Correction: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable {
            /// The user erased a word and typed another.
            case retyped
            /// Autocorrect replaced it.
            case autocorrected
            /// The user undid an autocorrection or typed the original word back.
            case undone
            /// The user picked a suggestion.
            case picked
            /// The user picked what they typed over the autocorrection space would apply.
            case keptTyped
        }
        public var kind: Kind
        public var typed: String
        public var final: String
        public var at: Date
    }

    static let correctionLimit = 2000
    /// Taps on a key before its average moves Spatial autocorrect's centre.
    static let offsetTaps = 20

    public private(set) var keys: [String: KeyStats] = [:]
    public private(set) var corrections: [Correction] = []
    /// The word being erased, until the next word ends: memory only.
    private var erasedWord: String?
    /// Only the last autocorrection can be taken back by retyping, until the next word ends.
    private var pendingAutocorrection: Correction?

    // Optional so a journal from before repeated word learning still decodes.
    private var repeated: RepeatedTypingWords?
    private enum CodingKeys: String, CodingKey { case keys, corrections, repeated }

    public init() {}

    /// One tap on `letter`'s key, `dx` and `dy` its offset from the keycap's centre in keycap widths and heights.
    public mutating func recordTap(_ letter: Character, dx: Double, dy: Double) {
        guard dx.isFinite, dy.isFinite, abs(dx) <= 1.5, abs(dy) <= 1.5 else { return }
        var stats = keys[String(letter), default: KeyStats()]
        stats.count += 1
        stats.dx += dx
        stats.dy += dy
        keys[String(letter)] = stats
    }

    /// A selection can replace the whole correction without a single Delete.
    public mutating func willReplaceSelection(_ selection: String) {
        guard let pendingAutocorrection, selection == pendingAutocorrection.final else { return }
        erasedWord = pendingAutocorrection.final
    }

    /// Delete is about to remove part of `word`, the word being typed.
    public mutating func willErase(_ word: String?) {
        guard let word, !word.isEmpty else { return }
        // The user may have backed through the start of the next word first.
        guard erasedWord == nil || word == pendingAutocorrection?.final else { return }
        erasedWord = word
    }

    /// The user erased the keyboard's replacement and put their original spelling back.
    public func isRestoring(_ word: String) -> Bool {
        guard let pendingAutocorrection, erasedWord == pendingAutocorrection.final, word != erasedWord else { return false }
        return pendingAutocorrection.typed.lowercased() == word.lowercased()
    }

    /// A word ended as `word`: one close to the word just erased is a fix. Returns whether it was one.
    /// A fix with a word `maySave` refuses is not kept in the journal.
    @discardableResult public mutating func didFinish(_ word: String?, at now: Date = Date(), maySave: (String) -> Bool = { _ in true }) -> Bool {
        defer { erasedWord = nil; pendingAutocorrection = nil }
        guard let erased = erasedWord, let word, !word.isEmpty else { return false }
        if isRestoring(word) {
            record(.undone, typed: erased, final: word, at: now, maySave: maySave)
            return true
        }
        guard erased.lowercased() != word.lowercased(),
              Self.distance(Array(erased.lowercased()), Array(word.lowercased())) <= max(2, word.count / 2) else { return false }
        record(.retyped, typed: erased, final: word, at: now, maySave: maySave)
        return true
    }

    public mutating func record(_ kind: Correction.Kind, typed: String, final: String, at now: Date = Date(),
                                maySave: (String) -> Bool = { _ in true }) {
        guard !typed.isEmpty, !final.isEmpty, typed != final else { return }
        if kind != .retyped { erasedWord = nil }
        let correction = Correction(kind: kind, typed: typed, final: final, at: now)
        pendingAutocorrection = kind == .autocorrected ? correction : nil
        guard maySave(typed), maySave(final) else { return }
        corrections.append(correction)
        if corrections.count > Self.correctionLimit { corrections.removeFirst(corrections.count - Self.correctionLimit) }
    }

    public mutating func endWordSession(at now: Date = Date()) {
        repeated?.endSession()
        repeated?.expire(at: now)
    }

    /// Returns true only for a new session's vote.
    public mutating func recordUnfamiliarWord(_ word: String, at now: Date = Date()) -> Bool {
        if repeated == nil { repeated = RepeatedTypingWords() }
        return repeated?.record(SmartPunctuation.plain(word).lowercased(), at: now) == true
    }

    /// Both explicit keeps and words learned through use receive the same protection.
    public var learning: TypingLearning {
        var result = TypingLearning.derive(from: corrections)
        if let repeated {
            result.rejected.formUnion(repeated.learned)
            result.typos = result.typos.filter { !result.rejected.contains($0.key) }
        }
        return result
    }

    /// Where the user lands on each letter key, as an offset in points from its keycap's centre on
    /// `layout`, for keys with `offsetTaps` taps or more, shrunk toward the centre while there are few.
    public func offsets(on layout: LetterLayout) -> [Character: CGVector] {
        var out: [Character: CGVector] = [:]
        for key in layout.keys {
            guard let stats = keys[String(key.letter)], stats.count >= Self.offsetTaps else { continue }
            let weight = Double(stats.count) / Double(stats.count + Self.offsetTaps)
            out[key.letter] = CGVector(dx: stats.dx / Double(stats.count) * key.cap.width * weight,
                                       dy: stats.dy / Double(stats.count) * key.cap.height * weight)
        }
        return out
    }

    /// Edit distance between two words.
    static func distance(_ a: [Character], _ b: [Character]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return previous[b.count]
    }
}

/// What the keys learn from the user's corrections: typos fixed the same way, and autocorrections
/// turned down.
public struct TypingLearning: Equatable, Sendable {
    static let minimumCount = 2

    /// Lowercased typo → the word the user fixed it to, at least twice and only that way.
    public var typos: [String: String] = [:]
    /// Lowercased words kept over a correction twice or confirmed in three separate sessions.
    public var rejected: Set<String> = []
    /// Evidence from explicit edits only. A preference never makes "its" a typo by itself.
    public private(set) var apostrophePreference: [String: Double] = [:]

    public init(typos: [String: String] = [:], rejected: Set<String> = []) {
        self.typos = typos
        self.rejected = rejected
    }

    public static func derive(from corrections: [TypingJournal.Correction]) -> TypingLearning {
        var rejections: [String: Int] = [:]
        var choices: [String: (with: Int, without: Int)] = [:]
        // typo → lowercased word → (spelling, count)
        var fixes: [String: [String: (spelling: String, count: Int)]] = [:]
        for correction in corrections where correction.kind != .autocorrected {
            let typo = correction.typed.lowercased(), word = correction.final.lowercased()
            if let pair = RetroactiveWordRepair.apostrophePair(typo, word) {
                if word == pair { choices[pair, default: (0, 0)].without += 1 }
                else { choices[pair, default: (0, 0)].with += 1 }
                continue
            }
            if correction.kind == .undone || correction.kind == .keptTyped {
                rejections[word, default: 0] += 1
                continue
            }
            // A completion is not a fix.
            guard typo.count >= 2, isWord(typo), isWord(word), typo != word, !word.hasPrefix(typo) else { continue }
            var entry = fixes[typo, default: [:]][word] ?? (spelling: correction.final, count: 0)
            entry.count += 1
            // Prefer the spelling without a sentence-start capital.
            if correction.final == word { entry.spelling = word }
            fixes[typo, default: [:]][word] = entry
        }
        let rejected = Set(rejections.filter { $0.value >= minimumCount }.keys)
        var typos: [String: String] = [:]
        for (typo, words) in fixes where words.count == 1 && !rejected.contains(typo) {
            // Never fixed two ways, and never the other way round.
            guard let only = words.first, only.value.count >= minimumCount, fixes[only.key]?[typo] == nil else { continue }
            typos[typo] = only.value.spelling
        }
        var learned = TypingLearning(typos: typos, rejected: rejected)
        learned.apostrophePreference = choices.mapValues {
            // Add one vote each way, then cap the influence below the normal context margin.
            min(2, max(-2, log(Double($0.with + 1) / Double($0.without + 1))))
        }
        return learned
    }

    private static func isWord(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isLetter || $0 == "'" || $0 == "’" }
    }
}

/// Follows a dictation the keyboard inserted, by the text around it, until it settles: the next
/// dictation, the keyboard going away, or a minute later. Then it gives what the dictation became,
/// for learning from the user's edits. It holds the text only in memory, and only while it follows.
public struct DictationEditWatch: Sendable {
    /// After a dictation goes in, edits count for this long.
    public static let editWindow: TimeInterval = 60
    static let anchorLength = 32

    /// A dictation as inserted, and as the user left it.
    public struct Edit: Equatable, Sendable {
        public let inserted: String
        public let final: String
        /// The dictation began a sentence, so its first word's capital says nothing.
        public let startsSentence: Bool
    }

    private struct Tracked: Sendable {
        let inserted: String
        let document: UUID
        let anchorBefore: String
        let anchorAfter: String
        let startsSentence: Bool
        let at: TimeInterval
        var latest: String?
    }

    private var tracked: Tracked?

    public init() {}

    public var isWatching: Bool { tracked != nil }

    /// The keyboard is about to insert `inserted` with `before` and `after` around the cursor.
    /// Settles the dictation before.
    public mutating func willInsert(_ inserted: String, document: UUID, before: String?, after: String?, now: TimeInterval) -> Edit? {
        let previous = settle()
        let before = before ?? ""
        let trimmed = before.trimmingCharacters(in: .whitespaces)
        tracked = Tracked(inserted: inserted, document: document, anchorBefore: String(before.suffix(Self.anchorLength)),
                          anchorAfter: String((after ?? "").prefix(Self.anchorLength)),
                          startsSentence: trimmed.isEmpty || ".!?\n".contains(trimmed.last!), at: now, latest: nil)
        return previous
    }

    /// The text around the cursor changed: follows the dictation to where it is now. Settles it
    /// once the edit window is over, or when the field empties (a message sent): what comes after
    /// is new writing, never an edit of it.
    public mutating func observe(
        document: UUID?, eligible: Bool, now: TimeInterval,
        selecting: @autoclosure () -> Bool = false,
        before readBefore: @autoclosure () -> String?, after readAfter: @autoclosure () -> String?
    ) -> Edit? {
        guard var current = tracked else { return nil }
        guard eligible, current.document == document, now >= current.at, now - current.at < Self.editWindow else {
            return settle()
        }
        // The host omits selected text from both sides. Wait for the actual edit.
        guard !selecting() else { return nil }
        let before = readBefore(), after = readAfter()
        if current.latest != nil, (before ?? "").isEmpty, (after ?? "").isEmpty { return settle() }
        if let span = Self.locate(current, before: before, after: after) { current.latest = span }
        tracked = current
        return nil
    }

    /// The keyboard is going away or the field changed: settles on where it was last seen.
    public mutating func finish() -> Edit? { settle() }

    /// Drops the watched dictation without settling it (for example when Undo dictation removes it).
    public mutating func cancel() { tracked = nil }

    private mutating func settle() -> Edit? {
        defer { tracked = nil }
        guard let current = tracked, let final = current.latest, final != current.inserted,
              !final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Edit(inserted: current.inserted, final: final, startsSentence: current.startsSentence)
    }

    /// The dictation between its anchors, or nil when the context is missing or an anchor is gone.
    private static func locate(_ tracked: Tracked, before: String?, after: String?) -> String? {
        guard before != nil || after != nil else { return nil }
        let text = (before ?? "") + (after ?? "")
        let starts = tracked.anchorBefore.isEmpty ? [text.startIndex] : text.ranges(of: tracked.anchorBefore).map(\.upperBound)
        let ends = tracked.anchorAfter.isEmpty ? [text.endIndex] : text.ranges(of: tracked.anchorAfter).map(\.lowerBound)
        // With repeated anchors, the pair whose gap is closest to the dictation's length.
        var best: (range: Range<String.Index>, miss: Int)?
        for start in starts.prefix(16) {
            for end in ends.prefix(16) where start <= end {
                let miss = abs(text.distance(from: start, to: end) - tracked.inserted.count)
                if best.map({ miss < $0.miss }) ?? true { best = (start..<end, miss) }
            }
        }
        guard let range = best?.range, text.distance(from: range.lowerBound, to: range.upperBound) <= tracked.inserted.count * 4 + 200
        else { return nil }
        return String(text[range])
    }
}

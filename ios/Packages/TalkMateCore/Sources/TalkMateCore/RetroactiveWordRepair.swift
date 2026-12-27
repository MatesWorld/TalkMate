import CoreGraphics
import Foundation

/// Retroactive word `t-1` context repair, adapted from Hex's `RetroactiveWordRepair.swift`,
/// `AutocorrectEngine+Context.swift`, and `AutocorrectEngine+TokenPolicy.swift` for English.
///
/// Captures a compact spatial candidate snapshot when word `t-1` commits on Space, evaluates
/// shifted pronoun repair, context/contraction disambiguation, and noisy-channel spatial
/// candidates once word `t` commits, enforces an 8-point pre-flight safety gate, and produces
/// minimal shared-prefix rewrite and undo/reapply plans with session suppression.
public enum RetroactiveWordRepair {
    public struct Candidate: Equatable, Sendable {
        public enum Kind: UInt8, Equatable, Sendable {
            case substitution
            case transposition
            case omission
        }

        public var wordIndex: Int32
        public var word: String
        public var deltaTouch: Double
        public var kind: Kind

        public init(wordIndex: Int32, word: String, deltaTouch: Double, kind: Kind) {
            self.wordIndex = wordIndex
            self.word = word
            self.deltaTouch = deltaTouch
            self.kind = kind
        }
    }

    public struct FinishedWord: Equatable, Sendable {
        public var text: String
        public var typed: String
        public var before: String
        public var rawBefore: String
        public var rawWord: String
        public var previous: String?
        public var startsSentence: Bool
        public var after: String?
        public var document: UUID?
        public var selectionEpoch: UInt64
        public var at: TimeInterval
        public var taps: [CGPoint]?
        public var candidates: [Candidate]
        /// Where the space after the word was tapped, when a tap typed it.
        public var space: CGPoint?

        public init(
            text: String,
            typed: String,
            before: String,
            rawBefore: String,
            rawWord: String,
            previous: String?,
            startsSentence: Bool,
            after: String?,
            document: UUID?,
            selectionEpoch: UInt64,
            at: TimeInterval,
            taps: [CGPoint]?,
            candidates: [Candidate]
        ) {
            self.text = text
            self.typed = typed
            self.before = before
            self.rawBefore = rawBefore
            self.rawWord = rawWord
            self.previous = previous
            self.startsSentence = startsSentence
            self.after = after
            self.document = document
            self.selectionEpoch = selectionEpoch
            self.at = at
            self.taps = taps
            self.candidates = candidates
        }
    }

    public struct FieldTraits: Equatable, Sendable {
        public var fieldKind: KeyboardFieldKind
        public var isSecure: Bool
        public var autocorrectionDisabled: Bool
        public var isPrivateOrIdentifier: Bool

        public init(
            fieldKind: KeyboardFieldKind = .text,
            isSecure: Bool = false,
            autocorrectionDisabled: Bool = false,
            isPrivateOrIdentifier: Bool = false
        ) {
            self.fieldKind = fieldKind
            self.isSecure = isSecure
            self.autocorrectionDisabled = autocorrectionDisabled
            self.isPrivateOrIdentifier = isPrivateOrIdentifier
        }
    }

    public struct ProxySnapshot: Equatable, Sendable {
        public var document: UUID?
        public var rawBefore: String?
        public var after: String?
        public var selectedText: String?
        public var now: TimeInterval
        public var traits: FieldTraits

        public init(
            document: UUID?,
            rawBefore: String?,
            after: String?,
            selectedText: String?,
            now: TimeInterval,
            traits: FieldTraits = FieldTraits()
        ) {
            self.document = document
            self.rawBefore = rawBefore
            self.after = after
            self.selectedText = selectedText
            self.now = now
            self.traits = traits
        }
    }

    public struct ProtectionPolicy: Equatable, Sendable {
        public var suppressedInSession: Set<String>
        public var rejected: Set<String>
        public var lexiconTerms: [String]
        public var shorthand: Set<String>
        public var addsCapitals: Bool
        public var apostrophePreference: [String: Double]

        public init(
            suppressedInSession: Set<String> = [],
            rejected: Set<String> = [],
            lexiconTerms: [String] = [],
            shorthand: Set<String> = TypingDecoder.shorthand,
            addsCapitals: Bool = true,
            apostrophePreference: [String: Double] = [:]
        ) {
            self.suppressedInSession = suppressedInSession
            self.rejected = rejected
            self.lexiconTerms = lexiconTerms
            self.shorthand = shorthand
            self.addsCapitals = addsCapitals
            self.apostrophePreference = apostrophePreference
        }

        public func mayOffer(_ candidate: String, after previous: String?) -> Bool {
            !TypingDecoder.isBlocked(candidate, after: previous)
                || lexiconTerms.contains { $0.caseInsensitiveCompare(candidate) == .orderedSame }
        }
    }

    public struct VerifiedSpan: Equatable, Sendable {
        public var rawBefore: String
        public var oldRawSpan: String
        public var charBeforeSpan: Character?
    }

    public struct EditStep: Equatable, Sendable {
        public var deleteCount: Int
        public var insertText: String

        public init(deleteCount: Int, insertText: String) {
            self.deleteCount = deleteCount
            self.insertText = insertText
        }
    }

    public struct UndoUnit: Equatable, Sendable {
        public var wrong: String
        public var right: String
        public var next: String
        public var restoredPlain: String
        public var correctedPlain: String
        public var ending: String
        public var renderedCorrectedFull: String
        public var renderedRestoredFull: String
        public var prefixPlain: String
        public var expectedBefore: String
        public var restoredExpectedBefore: String
        public var charBeforeSpan: Character?
        public var after: String?
        public var document: UUID?

        /// Minimal delete/insert edit to revert `right + next + ending` back to `wrong + next + ending`.
        public func undoEdit() -> EditStep {
            let shared = RetroactiveWordRepair.sharedASCIIPrefixLength(
                renderedCorrectedFull, renderedRestoredFull, limit: min(right.count, wrong.count)
            )
            return EditStep(
                deleteCount: renderedCorrectedFull.count - shared,
                insertText: String(renderedRestoredFull.dropFirst(shared))
            )
        }

        /// Minimal delete/insert edit to reapply `right + next + ending` from `wrong + next + ending`.
        public func reapplyEdit() -> EditStep {
            let shared = RetroactiveWordRepair.sharedASCIIPrefixLength(
                renderedRestoredFull, renderedCorrectedFull, limit: min(wrong.count, right.count)
            )
            return EditStep(
                deleteCount: renderedRestoredFull.count - shared,
                insertText: String(renderedCorrectedFull.dropFirst(shared))
            )
        }

        /// Whether the live proxy still matches the post-repair text so undo is safe.
        public func isUndoIntact(in proxy: ProxySnapshot) -> Bool {
            guard (proxy.selectedText ?? "").isEmpty,
                  proxy.after == after,
                  proxy.document == document,
                  let rawBefore = proxy.rawBefore else { return false }
            return rawBefore.utf16.count >= renderedCorrectedFull.utf16.count
                && rawBefore.utf16.suffix(renderedCorrectedFull.utf16.count).elementsEqual(renderedCorrectedFull.utf16)
                && SmartPunctuation.plain(rawBefore) == expectedBefore
        }

        /// Whether the live proxy still matches the post-undo text so reapply is safe.
        public func isReapplyIntact(in proxy: ProxySnapshot) -> Bool {
            guard (proxy.selectedText ?? "").isEmpty,
                  proxy.after == after,
                  proxy.document == document,
                  let rawBefore = proxy.rawBefore else { return false }
            return rawBefore.utf16.count >= renderedRestoredFull.utf16.count
                && rawBefore.utf16.suffix(renderedRestoredFull.utf16.count).elementsEqual(renderedRestoredFull.utf16)
                && SmartPunctuation.plain(rawBefore) == restoredExpectedBefore
        }
    }

    public struct RewritePlan: Equatable, Sendable {
        public var from: String
        public var to: String
        public var nextWord: String
        public var ending: String
        public var edit: EditStep
        public var undo: UndoUnit
    }

    public struct SuppressedPair: Equatable, Sendable {
        public var wrong: String
        public var right: String
    }

    public struct State: Equatable, Sendable {
        public static let maxSuppressed = 16
        public static let maxAgeSeconds: TimeInterval = 5.0
        public static let maxSpanUTF16 = 24
        public static let maxCandidates = 6

        public var selectionEpoch: UInt64 = 0
        public var liveUndo: UndoUnit?
        public var reapplyUnit: UndoUnit?
        public private(set) var suppressed: [SuppressedPair] = []

        public init() {}

        public mutating func clearTransient() {
            liveUndo = nil
            reapplyUnit = nil
        }

        public mutating func resetForField() {
            clearTransient()
            selectionEpoch &+= 1
        }

        public mutating func cursorMoved() {
            clearTransient()
            selectionEpoch &+= 1
        }

        public mutating func suppress(wrong: String, right: String) {
            let pair = SuppressedPair(wrong: wrong.lowercased(), right: right.lowercased())
            suppressed.removeAll { $0 == pair }
            suppressed.append(pair)
            while suppressed.count > Self.maxSuppressed {
                suppressed.removeFirst()
            }
        }

        public mutating func unsuppress(wrong: String, right: String) {
            let pair = SuppressedPair(wrong: wrong.lowercased(), right: right.lowercased())
            suppressed.removeAll { $0 == pair }
        }

        public func isSuppressed(wrong: String, right: String? = nil) -> Bool {
            let w = wrong.lowercased()
            guard let right else {
                return suppressed.contains { $0.wrong == w }
            }
            let r = right.lowercased()
            return suppressed.contains { $0.wrong == w && $0.right == r }
        }
    }

    // MARK: - Context / contraction tables

    public static let contextGroups: [[String]] = [
        ["id", "I'd"], ["ill", "I'll"], ["hell", "he'll"], ["shell", "she'll"],
        ["wed", "we'd"], ["lets", "let's"], ["well", "we'll"], ["were", "we're"],
        ["its", "it's"], ["your", "you're"], ["there", "their", "they're"], ["then", "than"],
    ]

    public static let contractionWords: [String: [[String]]] = [
        "i'd": [["i", "would"], ["i", "had"]],
        "i'll": [["i", "will"]],
        "he'll": [["he", "will"]],
        "she'll": [["she", "will"]],
        "we'd": [["we", "would"], ["we", "had"]],
        "let's": [["let", "us"]],
        "we'll": [["we", "will"]],
        "we're": [["we", "are"]],
        "it's": [["it", "is"], ["it", "has"]],
        "you're": [["you", "are"]],
        "they're": [["they", "are"]],
    ]

    private static let contextGroupOf: [String: [String]] = {
        var out: [String: [String]] = [:]
        for group in contextGroups {
            for word in group { out[word.lowercased()] = group }
        }
        return out
    }()

    /// Only ambiguous spellings with identical letters, never "dont" or "your".
    private static let contractions: [String: String] = Dictionary(uniqueKeysWithValues: contextGroups.compactMap { group in
        guard group.count == 2, group[1].lowercased().filter({ $0 != "'" }) == group[0] else { return nil }
        return (group[0], group[1])
    })

    static func apostrophePair(_ first: String, _ second: String) -> String? {
        if let form = contractions[first], form.lowercased() == SmartPunctuation.plain(second) { return first }
        if let form = contractions[second], form.lowercased() == SmartPunctuation.plain(first) { return second }
        return nil
    }

    public static func suggestedContraction(for word: String) -> String? {
        contractions[word.lowercased()].map { TypingWord.matchingCase($0, to: word) }
    }

    /// Only complete "I" contractions early when the text strongly favours the pronoun.
    /// Possessives and questions ("its color", "Were you") need the following word.
    public static func pronounContraction(_ word: String, after previous: String?, model: TypingModel) -> String? {
        guard word == "id" || word == "ill", let previous,
              !leftContractionBlockers.contains(previous), model.hasPair("i", after: previous),
              !model.hasPair(word, after: previous), let form = contractions[word],
              let expansions = contractionWords[form.lowercased()] else { return nil }
        let literal = model.calibratedPairCost(of: word, after: previous)
        let pronoun = model.calibratedPairCost(of: "i", after: previous)
        return expansions.contains { literal - pronoun - model.calibratedPairCost(of: $0[1], after: "i") >= 4 } ? form : nil
    }

    private static let contextRetroactiveMargin = 3.0
    private static let contextLetterRetroactiveMargin = 3.0
    private static let contextUnknownCost = 15.0
    private static let contextSentenceStart = 3.0
    private static let contextMissingFollower = 5.0
    private static let contextRichFollowers: Set<String> = ["will", "would", "had", "us"]
    private static let invertedSubjects: Set<String> = ["i", "you", "he", "she", "we", "they"]

    private static let wereQuestionFollowers: Set<String> = [
        "you", "they", "we", "there", "these", "those", "the", "your", "their",
        "his", "her", "my", "our", "any", "both", "some", "many", "two", "three",
    ]

    private static let wellDiscourseFollowers: Set<String> = [
        "yes", "no", "yeah", "nope", "nah", "ok", "okay", "then", "now", "maybe",
        "anyway", "actually", "honestly", "obviously", "clearly", "basically", "technically", "apparently", "though",
    ]

    private static let leftContractionBlockers: Set<String> = [
        "in", "on", "at", "of", "with", "by", "from", "into", "within", "without",
        "during", "despite", "the", "a", "an", "my", "your", "his", "her", "our",
        "their", "its", "these", "those",
        "can", "could", "will", "would", "shall", "should", "may", "might", "must", "to",
    ]

    private static let pronounPredicates: Set<String> = [
        "am", "was", "have", "had", "think", "know", "want", "need", "will", "would",
        "can", "just", "really", "tried", "rest", "didn't", "don't", "can't",
    ]

    public static let commonTLDs: Set<String> = [
        "com", "org", "net", "edu", "gov", "io", "co", "ai", "app", "dev", "ly", "me", "xyz",
    ]

    private static let sentenceClosers: Set<Character> = ["\"", "'", ")", "]", "”", "’"]

    // MARK: - Helpers

    public static func startsSentence(before: String, token: String) -> Bool {
        let rest = before.hasSuffix(token) ? Substring(before.dropLast(token.count)) : Substring(before)
        guard let last = rest.last else { return true }
        if last.isNewline { return true }
        guard last.isWhitespace else { return false }
        var trimmed = rest
        while let c = trimmed.last, c.isWhitespace, !c.isNewline { trimmed = trimmed.dropLast() }
        guard let lastWritten = trimmed.last else { return true }
        if lastWritten.isNewline { return true }
        while let c = trimmed.last, sentenceClosers.contains(c) { trimmed = trimmed.dropLast() }
        guard let ender = trimmed.last else { return false }
        return ".!?".contains(ender)
    }

    public static func sharedASCIIPrefixLength(_ first: String, _ second: String, limit: Int) -> Int {
        guard limit > 0 else { return 0 }
        var count = 0
        var i1 = first.startIndex
        var i2 = second.startIndex
        while count < limit, i1 < first.endIndex, i2 < second.endIndex {
            let c1 = first[i1]
            let c2 = second[i2]
            guard c1 == c2, c1.isASCII, c1.isLetter else { break }
            count += 1
            i1 = first.index(after: i1)
            i2 = second.index(after: i2)
        }
        return count
    }

    /// Captures a `FinishedWord` snapshot right after a space has been committed after a word.
    public static func makeFinishedWord(
        typed: String,
        taps: [CGPoint]?,
        rawBefore: String?,
        after: String?,
        document: UUID?,
        selectionEpoch: UInt64,
        now: TimeInterval,
        autocorrectEnabled: Bool,
        fieldAllowed: Bool,
        model: TypingModel?,
        keys: TypingDecoder.Keys?,
        parameters: TypingDecoder.Parameters = TypingDecoder.Parameters(),
        neverSuggest: TypingDecoder.NeverSuggest = TypingDecoder.NeverSuggest()
    ) -> FinishedWord? {
        guard let rawBefore, rawBefore.last == " " else { return nil }
        let plainBefore = SmartPunctuation.plain(rawBefore)
        let beforeWord = String(plainBefore.dropLast())
        guard let word = TypingWord.currentToken(in: beforeWord),
              rawBefore.count >= word.count + 1 else { return nil }
        let rawWord = String(rawBefore.dropLast().suffix(word.count))
        let previous = TypingDecoder.previousWord(beforeWord, word: word)
        let starts = startsSentence(before: beforeWord, token: word)

        guard word.filter({ $0 != "'" && $0 != "’" }).count == typed.count else {
            return FinishedWord(
                text: word, typed: word, before: plainBefore, rawBefore: rawBefore, rawWord: rawWord,
                previous: previous, startsSentence: starts, after: after, document: document,
                selectionEpoch: selectionEpoch, at: now, taps: nil, candidates: []
            )
        }

        var candidates: [Candidate] = []
        if word.caseInsensitiveCompare(typed) == .orderedSame, !typed.contains("'"), !typed.contains("’"),
           autocorrectEnabled, fieldAllowed {
            candidates = snapshotCandidates(
                typed: typed, taps: taps, model: model, keys: keys,
                parameters: parameters, neverSuggest: neverSuggest
            )
        }
        return FinishedWord(
            text: word, typed: typed, before: plainBefore, rawBefore: rawBefore, rawWord: rawWord,
            previous: previous, startsSentence: starts, after: after, document: document,
            selectionEpoch: selectionEpoch, at: now, taps: taps, candidates: candidates
        )
    }

    // MARK: - Spatial candidate snapshot & selection

    /// Captures up to `State.maxCandidates` spatially plausible runner-up words from `taps`
    /// (boundary substitutions, adjacent transpositions, and single omissions).
    public static func snapshotCandidates(
        typed: String,
        taps: [CGPoint]?,
        model: TypingModel?,
        keys: TypingDecoder.Keys?,
        parameters: TypingDecoder.Parameters = TypingDecoder.Parameters(),
        neverSuggest: TypingDecoder.NeverSuggest = TypingDecoder.NeverSuggest()
    ) -> [Candidate] {
        let lower = typed.lowercased()
        let n = lower.count
        guard n >= 2, let taps, taps.count == n, let model, let keys,
              let litCodes = model.encode(lower),
              !litCodes.contains(where: { $0 == model.apostropheCode }) else { return [] }

        guard let costs = TypingDecoder.tapCostMatrix(
            taps: taps, model: model, keys: keys, parameters: parameters
        ) else { return [] }

        var litSpatial = 0.0
        for (i, code) in litCodes.enumerated() {
            let c = costs[i][Int(code)]
            guard c.isFinite else { return [] }
            litSpatial += c
        }
        let litIndex = model.index(ofCodes: litCodes)
        let apostrophe = Int(model.apostropheCode ?? 0)
        var found: [Int: (deltaTouch: Double, kind: Candidate.Kind)] = [:]

        // 1. Boundary-ambiguous substitutions.
        let choices: [[(code: Int, cost: Double)]] = costs.map { row in
            row.enumerated()
                .filter { $0.offset > 0 && $0.offset != apostrophe && $0.element <= 4.5 }
                .sorted { $0.element < $1.element }
                .prefix(4)
                .map { ($0.offset, $0.element) }
        }

        func searchSubstitutions(depth: Int, lo: Int, hi: Int, spatial: Double) {
            if spatial - litSpatial > 3.6 { return }
            if depth == n {
                if model.length(lo) == n, lo != litIndex, !neverSuggest.words.contains(lo) {
                    let delta = spatial - litSpatial
                    if delta < (found[lo]?.deltaTouch ?? .infinity) {
                        found[lo] = (delta, .substitution)
                    }
                }
                return
            }
            for choice in choices[depth] {
                let (nlo, nhi) = model.narrow(lo, hi, depth: depth, byte: choice.code)
                if nlo < nhi {
                    searchSubstitutions(depth: depth + 1, lo: nlo, hi: nhi, spatial: spatial + choice.cost)
                }
            }
        }
        searchSubstitutions(depth: 0, lo: 0, hi: model.wordCount, spatial: 0)

        // 2. Adjacent letter transpositions (4+ letters).
        if n >= 4 {
            for swapAt in 0..<(n - 1) where litCodes[swapAt] != litCodes[swapAt + 1] {
                var lo = 0, hi = model.wordCount
                var spatial = 0.0
                var valid = true
                for d in 0..<n {
                    let srcTap = d == swapAt ? swapAt + 1 : (d == swapAt + 1 ? swapAt : d)
                    let code = d == swapAt ? litCodes[swapAt + 1] : (d == swapAt + 1 ? litCodes[swapAt] : litCodes[d])
                    (lo, hi) = model.narrow(lo, hi, depth: d, byte: Int(code))
                    if lo >= hi { valid = false; break }
                    spatial += costs[srcTap][Int(code)]
                }
                if valid, model.length(lo) == n, lo != litIndex, !neverSuggest.words.contains(lo) {
                    let delta = (spatial - litSpatial) + 3.5
                    if delta < (found[lo]?.deltaTouch ?? .infinity) {
                        found[lo] = (delta, .transposition)
                    }
                }
            }
        }

        // 3. Single omitted interior/trailing letter on 5+ letter words.
        if n >= 5, litSpatial <= 4.0 {
            for insAt in 1...n {
                var lo = 0, hi = model.wordCount
                var prefixOK = true
                for d in 0..<insAt {
                    (lo, hi) = model.narrow(lo, hi, depth: d, byte: Int(litCodes[d]))
                    if lo >= hi { prefixOK = false; break }
                }
                guard prefixOK else { continue }
                for extraCode in 1..<model.characters.count where extraCode != apostrophe {
                    var (lo2, hi2) = model.narrow(lo, hi, depth: insAt, byte: extraCode)
                    guard lo2 < hi2 else { continue }
                    var suffixOK = true
                    for d in insAt..<n {
                        (lo2, hi2) = model.narrow(lo2, hi2, depth: d + 1, byte: Int(litCodes[d]))
                        if lo2 >= hi2 { suffixOK = false; break }
                    }
                    if suffixOK, model.length(lo2) == n + 1, lo2 != litIndex, !neverSuggest.words.contains(lo2) {
                        let delta = 6.5
                        if delta < (found[lo2]?.deltaTouch ?? .infinity) {
                            found[lo2] = (delta, .omission)
                        }
                    }
                }
            }
        }

        return found
            .map { Candidate(wordIndex: Int32($0.key), word: model.word($0.key), deltaTouch: $0.value.deltaTouch, kind: $0.value.kind) }
            .sorted { $0.deltaTouch < $1.deltaTouch }
            .prefix(State.maxCandidates)
            .map { $0 }
    }

    public static func chooseCandidate(
        from candidates: [Candidate],
        literal: String,
        previous: String?,
        next: String,
        model: TypingModel,
        lmWeight: Double = 1.5,
        neverSuggest: TypingDecoder.NeverSuggest = TypingDecoder.NeverSuggest()
    ) -> String? {
        guard !candidates.isEmpty else { return nil }
        let litLower = literal.lowercased()
        guard let nextLower = next.lowercased().split(separator: " ").first.map(String.init), !nextLower.isEmpty else {
            return nil
        }
        let prevIdx = previous.flatMap { model.index(of: $0) }
        let nextIdx = model.index(of: nextLower)
        let clLit = model.calibratedPairCost(of: litLower, after: previous)
        let crLit = model.calibratedPairCost(of: nextLower, after: litLower)
        let hasLeftLit = previous.map { model.hasPair(litLower, after: $0) } ?? false
        let hasRightLit = model.hasPair(nextLower, after: litLower)

        var best: (word: String, netScore: Double)?
        for cand in candidates {
            let candIdx = Int(cand.wordIndex)
            guard model.hasPair(nextLower, after: cand.word),
                  !neverSuggest.follows(candIdx, after: prevIdx),
                  !(nextIdx.map { neverSuggest.follows($0, after: candIdx) } ?? false) else { continue }
            if let previous, hasLeftLit, !model.hasPair(cand.word, after: previous) { continue }
            let clCand = model.calibratedPairCost(of: cand.word, after: previous)
            let crCand = model.calibratedPairCost(of: nextLower, after: cand.word)
            let leftGain = clLit - clCand
            let rightGain = crLit - crCand
            let totalLM = leftGain + rightGain
            let strongRight = rightGain >= 1.5 || (!hasRightLit && rightGain >= 1.0 && totalLM >= 5.5)
            guard strongRight, leftGain >= -0.25 else { continue }

            let netScore = lmWeight * totalLM - cand.deltaTouch
            let passes: Bool = switch cand.kind {
            case .substitution:
                totalLM >= 4.5 && netScore >= 5.5
            case .transposition:
                totalLM >= 4.2 && netScore >= 2.75 && (!hasRightLit || previous != nil || rightGain >= 1.9)
            case .omission:
                totalLM >= 9.0 && netScore >= 6.5
            }
            if passes, netScore > (best?.netScore ?? -.infinity) {
                best = (cand.word, netScore)
            }
        }
        return best?.word
    }

    // MARK: - Context / contraction disambiguation & shifted pronoun repair

    public static func shiftedPronounRepair(
        _ word: String,
        next: String,
        taps: [CGPoint]?,
        keys: TypingDecoder.Keys?,
        model: TypingModel,
        policy: ProtectionPolicy = ProtectionPolicy()
    ) -> String? {
        guard ["J", "O", "U", "K"].contains(word),
              next.first?.isLowercase == true,
              !policy.suppressedInSession.contains(word.lowercased()),
              !policy.rejected.contains(word.lowercased()),
              !policy.lexiconTerms.contains(word),
              let taps, taps.count == 1, let keys,
              let iCentre = keys.centres["i"],
              let literalCentre = keys.centres[Character(word.lowercased())],
              keys.pitch.width > 0, keys.pitch.height > 0 else { return nil }
        let nextPlain = SmartPunctuation.plain(next)
        guard pronounPredicates.contains(nextPlain) else { return nil }
        let expanded = ["didn't": "did", "don't": "do", "can't": "can"][nextPlain] ?? nextPlain
        guard model.hasPair(expanded, after: "i") else { return nil }
        func distance(_ point: CGPoint) -> Double {
            hypot(Double((taps[0].x - point.x) / keys.pitch.width), Double((taps[0].y - point.y) / keys.pitch.height))
        }
        guard distance(literalCentre) >= 0.2,
              distance(iCentre) <= 0.85,
              distance(iCentre) - distance(literalCentre) <= 0.35 else { return nil }
        return "I"
    }

    public static func contextRevision(
        of word: String,
        previous: String?,
        next: String,
        startsSentence: Bool,
        model: TypingModel,
        policy: ProtectionPolicy = ProtectionPolicy()
    ) -> String? {
        guard word.count >= 2 else { return nil }
        let isAllCaps = word == word.uppercased() && word != word.lowercased() && !word.hasPrefix("I'")
        guard !isAllCaps, let nextWord = next.split(separator: " ").first.map(String.init) else { return nil }
        let lower = word.lowercased()
        guard let group = contextGroupOf[lower],
              !policy.suppressedInSession.contains(lower),
              !policy.rejected.contains(lower),
              !policy.lexiconTerms.contains(where: { $0.lowercased() == lower }) else { return nil }

        let nextLower = SmartPunctuation.plain(nextWord).lowercased()
        var bestChoice: (word: String, gain: Double)?
        for other in group where other.lowercased() != lower {
            let sameLetters = other.replacingOccurrences(of: "'", with: "").lowercased()
                == lower.replacingOccurrences(of: "'", with: "")
            guard let own = retroactiveContextCost(
                candidate: word, literalLower: lower, isLiteral: true, sameLetters: sameLetters,
                previous: previous, next: nextLower, startsSentence: startsSentence, model: model
            ), let cand = retroactiveContextCost(
                candidate: other, literalLower: lower, isLiteral: false, sameLetters: sameLetters,
                previous: previous, next: nextLower, startsSentence: startsSentence, model: model
            ) else { continue }
            // Wait for evidence on both sides. History may break a close call but cannot
            // override the grammar checks above or remove an apostrophe the user typed.
            let preference = sameLetters ? policy.apostrophePreference[lower] ?? 0 : 0
            let gain = own - cand + preference
            let undoingContraction = sameLetters && contractionWords[lower] != nil && contractionWords[other.lowercased()] == nil
            let margin = undoingContraction ? 1.5 : (sameLetters ? contextRetroactiveMargin : contextLetterRetroactiveMargin)
            if gain >= margin, gain > (bestChoice?.gain ?? -.infinity) {
                bestChoice = (other, gain)
            }
        }
        guard let bestChoice else { return nil }
        let cased = matchContextCase(of: word, onto: bestChoice.word)
        guard policy.mayOffer(cased, after: previous) else { return nil }
        return policy.addsCapitals || word.first?.isUppercase == true ? cased : cased.lowercased()
    }

    private static func retroactiveContextCost(
        candidate: String,
        literalLower: String,
        isLiteral: Bool,
        sameLetters: Bool,
        previous: String?,
        next: String,
        startsSentence: Bool,
        model: TypingModel
    ) -> Double? {
        let cl = candidate.lowercased()
        guard let expanded = contractionWords[cl] else {
            let cost = model.calibratedPairCost(of: cl, after: previous, unknownCost: contextUnknownCost)
                + model.calibratedPairCost(of: next, after: cl, unknownCost: contextUnknownCost)
            if !isLiteral, !sameLetters {
                let hasBoundary = model.hasPair(next, after: cl) || (previous.map { model.hasPair(cl, after: $0) } ?? false)
                guard hasBoundary else { return nil }
            }
            return cost
        }
        if !isLiteral {
            if let previous, leftContractionBlockers.contains(previous) { return nil }
            if literalLower == "wed", cl == "we'd", let previous, model.hasPair("wed", after: previous) { return nil }
            if literalLower == "were", cl == "we're", startsSentence, wereQuestionFollowers.contains(next) { return nil }
            if literalLower == "well", cl == "we'll", startsSentence, wellDiscourseFollowers.contains(next) { return nil }
        }
        var best = Double.infinity
        var matchedAny = false
        for words in expanded where words.count == 2 {
            let u1 = words[0], u2 = words[1]
            if !isLiteral {
                if literalLower == "wed", cl == "we'd", u2 == "had", next == "to" { continue }
                if u2 != "is", u2 != "has", invertedSubjects.contains(next) { continue }
                let leftOK = startsSentence || (previous.map { model.hasPair(u1, after: $0) } ?? false)
                let rightOK = model.hasPair(next, after: u2)
                    || (!contextRichFollowers.contains(u2)
                        && model.calibratedPairCost(of: next, after: u2, unknownCost: contextUnknownCost)
                            < model.calibratedPairCost(of: next, after: literalLower, unknownCost: contextUnknownCost))
                guard leftOK, rightOK else { continue }
                if literalLower == "well" || literalLower == "hell" {
                    let rightGain = model.calibratedPairCost(of: next, after: literalLower, unknownCost: contextUnknownCost)
                        - model.calibratedPairCost(of: next, after: u2, unknownCost: contextUnknownCost)
                    guard rightGain >= 1.35 else { continue }
                }
            }
            var cost = model.calibratedPairCost(of: u1, after: previous, unknownCost: contextUnknownCost)
                + model.calibratedPairCost(of: next, after: u2, unknownCost: contextUnknownCost)
            if isLiteral || !sameLetters {
                cost += model.calibratedPairCost(of: u2, after: u1, unknownCost: contextUnknownCost)
            }
            if contextRichFollowers.contains(u2), !model.hasPair(next, after: u2) {
                cost += contextMissingFollower
            }
            if startsSentence {
                cost -= contextSentenceStart
            }
            if cost < best {
                best = cost
                matchedAny = true
            }
        }
        return matchedAny ? best : nil
    }

    private static func matchContextCase(of word: String, onto target: String) -> String {
        let startsWithI = word.hasPrefix("I'") && word.dropFirst(2).allSatisfy(\.isLowercase)
        guard let first = word.first, first.isUppercase, !startsWithI, let t = target.first else { return target }
        return t.uppercased() + target.dropFirst()
    }

    // MARK: - 8-point safety gate

    public static func isProtected(
        _ finished: FinishedWord,
        state: State,
        policy: ProtectionPolicy
    ) -> Bool {
        let word = finished.text
        let lower = word.lowercased()
        if finished.typed.contains("'") || finished.typed.contains("’") { return true }
        if state.isSuppressed(wrong: lower) { return true }
        if policy.suppressedInSession.contains(lower)
            || policy.rejected.contains(lower)
            || policy.shorthand.contains(lower) {
            return true
        }
        if policy.lexiconTerms.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) {
            return true
        }
        if word.dropFirst().contains(where: \.isUppercase) { return true }
        if word.first?.isUppercase == true, !finished.startsSentence, word.count > 1,
           word != "I", !word.hasPrefix("I'"), !word.hasPrefix("I’") {
            return true
        }
        return false
    }

    /// 8-point pre-flight safety gate that must pass before any retroactive delete/insert is planned.
    public static func canRewriteFinishedWord(
        _ finished: FinishedWord,
        plainToken: String,
        ending: String,
        proxy: ProxySnapshot,
        state: State,
        policy: ProtectionPolicy
    ) -> VerifiedSpan? {
        // 1. Prose field & keyboard traits (excludes URL, email, webSearch, number/decimal, secure, private) + no TLD before `.`.
        guard proxy.traits.fieldKind == .text,
              !proxy.traits.isSecure,
              !proxy.traits.autocorrectionDisabled,
              !proxy.traits.isPrivateOrIdentifier,
              ending.isEmpty || ending == " " || (ending.count == 1 && SmartPunctuation.clauseClosing.contains(ending.first!)) else {
            return nil
        }
        if ending == ".", commonTLDs.contains(plainToken.lowercased()) {
            return nil
        }

        // 2. No active selection & unchanged after-context.
        guard (proxy.selectedText ?? "").isEmpty,
              proxy.after == finished.after else {
            return nil
        }

        // 3. Unchanged document ID, unchanged selection epoch, and <= 5-second age cap.
        let elapsed = proxy.now - finished.at
        guard proxy.document == finished.document,
              state.selectionEpoch == finished.selectionEpoch,
              elapsed >= 0, elapsed <= State.maxAgeSeconds else {
            return nil
        }

        // 4. Explicit-intent & protection lock + exact plain context continuity.
        guard let rawBefore = proxy.rawBefore,
              !isProtected(finished, state: state, policy: policy),
              SmartPunctuation.plain(rawBefore) == finished.before + plainToken else {
            return nil
        }

        // 5. Exact UTF-8 + UTF-16 suffix match, <= 24 UTF-16 span, no emoji/combining/attachment scalars.
        guard rawBefore.count >= plainToken.count else { return nil }
        let rawToken = String(rawBefore.suffix(plainToken.count))
        guard SmartPunctuation.plain(rawToken) == plainToken else { return nil }
        let oldRawSpan = finished.rawWord + " " + rawToken
        guard oldRawSpan.count == oldRawSpan.utf16.count,
              oldRawSpan.utf16.count <= State.maxSpanUTF16,
              !oldRawSpan.unicodeScalars.contains(where: {
                  $0.value > 0xFFFF || $0.value == 0xFFFC || $0.properties.isEmojiPresentation
                      || $0.properties.canonicalCombiningClass != .notReordered
              }),
              rawBefore.utf8.count >= oldRawSpan.utf8.count,
              rawBefore.utf8.suffix(oldRawSpan.utf8.count).elementsEqual(oldRawSpan.utf8),
              rawBefore.utf16.count >= oldRawSpan.utf16.count,
              rawBefore.utf16.suffix(oldRawSpan.utf16.count).elementsEqual(oldRawSpan.utf16) else {
            return nil
        }

        // 6. Zero drift in the context window preceding `w_{t-1}`.
        if finished.rawBefore.utf16.count <= 64 {
            let expectedFull = finished.rawBefore + rawToken
            guard rawBefore.utf16.elementsEqual(expectedFull.utf16) else { return nil }
        } else {
            let windowTail = String(finished.rawBefore.suffix(64)) + rawToken
            guard rawBefore.utf16.count >= windowTail.utf16.count,
                  rawBefore.utf16.suffix(windowTail.utf16.count).elementsEqual(windowTail.utf16) else {
                return nil
            }
        }

        // 7 & 8. Safe left boundary before `w_{t-1}` (not @, #, /, ., etc.), no nearby `\u{FFFC}`, even backticks.
        let prefixBeforeSpan = rawBefore.dropLast(oldRawSpan.count)
        let charBeforeSpan = prefixBeforeSpan.last
        if let prevChar = charBeforeSpan {
            guard prevChar == " " || prevChar == "\n" || "([{\"'“‘".contains(prevChar) else {
                return nil
            }
        }
        if prefixBeforeSpan.suffix(4).contains("\u{FFFC}") { return nil }
        if !prefixBeforeSpan.filter({ $0 == "`" }).count.isMultiple(of: 2) { return nil }

        return VerifiedSpan(rawBefore: rawBefore, oldRawSpan: oldRawSpan, charBeforeSpan: charBeforeSpan)
    }

    // MARK: - Full evaluation & minimal rewrite plan

    /// Evaluates whether `finished` (`w_{t-1}`) should be retroactively repaired now that `nextWord`
    /// (`w_t`) is committing with `ending`. Returns a minimal shared-prefix rewrite plan and undo unit.
    public static func evaluate(
        finished: FinishedWord,
        plainToken: String,
        nextWord: String,
        ending: String,
        proxy: ProxySnapshot,
        state: State,
        policy: ProtectionPolicy,
        model: TypingModel,
        keys: TypingDecoder.Keys?,
        lmWeight: Double = 1.5,
        neverSuggest: TypingDecoder.NeverSuggest = TypingDecoder.NeverSuggest(),
        render: (String) -> String = { $0 }
    ) -> RewritePlan? {
        guard let verified = canRewriteFinishedWord(
            finished, plainToken: plainToken, ending: ending,
            proxy: proxy, state: state, policy: policy
        ) else { return nil }

        let chosen: String
        if ending == " ", let pronoun = shiftedPronounRepair(
            finished.text, next: nextWord, taps: finished.taps, keys: keys, model: model, policy: policy
        ), !state.isSuppressed(wrong: finished.text, right: pronoun) {
            chosen = pronoun
        } else if let contextFixed = contextRevision(
            of: finished.text, previous: finished.previous, next: nextWord,
            startsSentence: finished.startsSentence, model: model, policy: policy
        ), contextFixed != finished.text, !state.isSuppressed(wrong: finished.text, right: contextFixed) {
            chosen = contextFixed
        } else if !finished.candidates.isEmpty,
                  let rawChoice = chooseCandidate(
                      from: finished.candidates, literal: finished.text, previous: finished.previous,
                      next: nextWord, model: model, lmWeight: lmWeight, neverSuggest: neverSuggest
                  ),
                  policy.mayOffer(rawChoice, after: finished.previous) {
            let cased = TypingWord.matchingCase(rawChoice, to: finished.text)
            let finalChoice = policy.addsCapitals || finished.text.first?.isUppercase == true ? cased : cased.lowercased()
            guard finalChoice != finished.text,
                  !state.isSuppressed(wrong: finished.text, right: finalChoice) else { return nil }
            chosen = finalChoice
        } else {
            return nil
        }

        let plainBefore = SmartPunctuation.plain(verified.rawBefore)
        let originalSpan = finished.text + " " + plainToken
        let correctedPlain = chosen + " " + nextWord
        let restoredPlain = finished.text + " " + nextWord
        let prefixPlain = String(plainBefore.dropLast(originalSpan.count))
        let renderedCorrectedFull = render(correctedPlain + ending)
        let renderedRestoredFull = render(restoredPlain + ending)

        let shared = sharedASCIIPrefixLength(
            verified.oldRawSpan, renderedCorrectedFull, limit: min(finished.text.count, chosen.count)
        )
        let edit = EditStep(
            deleteCount: verified.oldRawSpan.count - shared,
            insertText: String(renderedCorrectedFull.dropFirst(shared))
        )
        let undo = UndoUnit(
            wrong: finished.text,
            right: chosen,
            next: nextWord,
            restoredPlain: restoredPlain,
            correctedPlain: correctedPlain,
            ending: ending,
            renderedCorrectedFull: renderedCorrectedFull,
            renderedRestoredFull: renderedRestoredFull,
            prefixPlain: prefixPlain,
            expectedBefore: prefixPlain + SmartPunctuation.plain(renderedCorrectedFull),
            restoredExpectedBefore: prefixPlain + SmartPunctuation.plain(renderedRestoredFull),
            charBeforeSpan: verified.charBeforeSpan,
            after: proxy.after,
            document: proxy.document
        )
        return RewritePlan(
            from: finished.text,
            to: chosen,
            nextWord: nextWord,
            ending: ending,
            edit: edit,
            undo: undo
        )
    }
}

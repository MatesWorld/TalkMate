// Adaptive touch, ported from Hex (github.com/anomalyco/hex, ios/HEXShared/FullKeyboard/AdaptiveTouch.swift
// and AdaptiveTouchLabels.swift), MIT License, Copyright (c) 2026 Christopher Langton.
import CoreGraphics
import Foundation

/// The letter keys of one letters page, as Adaptive touch reads taps on it: their frames, rows and
/// pitch, from the real key frames on any iPhone or iPad layout. `key` names the keyboard coarsely
/// (its context and each letter's row), so a new layout of the same size keeps what was learned:
/// offsets are in keycap widths and heights.
public struct AdaptiveTouchGeometry: Equatable, Sendable {
    public var key: UInt64
    var letters: [Character]
    var frames: [CGRect]
    var hitFrames: [CGRect]
    /// Same row, for sharing evidence between neighbours.
    var groups: [Int]
    var pitch: CGSize

    public init?(layout: LetterLayout) {
        var signature = layout.context + "|"
        var letters: [Character] = [], frames: [CGRect] = [], hitFrames: [CGRect] = [], groups: [Int] = []
        for key in layout.keys where letters.count < AdaptiveTouchModel.slotLimit && !letters.contains(key.letter) {
            letters.append(key.letter)
            frames.append(key.cap)
            hitFrames.append(key.hitArea)
            groups.append(key.row)
            signature += "\(key.letter)\(key.row)"
        }
        let pitch = layout.pitch
        guard !letters.isEmpty, pitch.width > 0, pitch.height > 0 else { return nil }
        self.letters = letters
        self.frames = frames
        self.hitFrames = hitFrames
        self.groups = groups
        self.pitch = pitch
        key = Self.hash(signature)
    }

    /// FNV-1a, stable across launches (Swift's `Hasher` is seeded per process).
    static func hash(_ text: String) -> UInt64 {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in text.utf8 {
            h ^= UInt64(byte)
            h = h &* 0x100_0000_01B3
        }
        return h == 0 ? 1 : h
    }

    /// The key whose touch area holds `point`.
    func slot(at point: CGPoint) -> Int? { hitFrames.firstIndex { $0.contains(point) } }

    /// The key for `letter`.
    func slot(for letter: Character) -> Int? { letters.firstIndex(of: letter) }
}

/// Adaptive touch's averages: fixed-size sums per letter key, in four rotating bins of `binTaps`
/// labelled taps for each context (a keyboard geometry and one of two grip profiles), and the
/// frozen centre offsets the decoder reads. No letters, words, times or tap sequences; the whole
/// thing serializes to `byteCount` bytes.
public struct AdaptiveTouchModel: Equatable, Sendable {
    static let contextLimit = 8
    static let slotLimit = 40
    static let binCount = 4
    /// Labelled taps per bin: the newest 600–800 count once all four are full.
    static let binTaps = 200
    /// A profile forms from this many labelled taps in a context, and is refreshed every
    /// `promotionEvery` more.
    static let candidateTaps = 100
    static let promotionEvery = 25
    /// The decoder reads a context's centres only after this many labelled taps over
    /// `activeSessions` keyboard sessions.
    public static let activeTaps = 400
    static let activeSessions = 3
    /// Each axis of an offset stays within this many keycaps, and a refresh moves it at most `step`.
    static let bound: Float = 0.3
    static let step: Float = 0.05
    /// Prior strengths (in weak-label taps) pulling a key to its row, the row to the whole
    /// keyboard, and the keyboard to the stock centre.
    static let keyPrior: Float = 20
    static let groupPrior: Float = 50
    static let allPrior: Float = 40

    static let fieldsPerBin = 4
    static var statCount: Int { contextLimit * slotLimit * binCount * fieldsPerBin }
    static var snapshotCount: Int { contextLimit * slotLimit * 2 }

    struct Context: Equatable, Sendable {
        /// `AdaptiveTouchGeometry.key`; 0 for a free slot.
        var geometry: UInt64 = 0
        var regime: UInt8 = 0
        var hasSnapshot = false
        /// The decoder reads this context's snapshot.
        var inUse = false
        /// Labelled taps go to this regime of its geometry.
        var learning = false
        var bin: UInt8 = 0
        var binFill: UInt16 = 0
        var sessions: UInt16 = 0
        var lastUsed: UInt32 = 0
        var accepted: UInt32 = 0
        var sessionStamp: UInt32 = 0
        var sincePromotion: UInt32 = 0
        var promotions: UInt32 = 0
        /// Labelled taps by evidence: kept as typed, a picked suggestion, a retype or undo.
        var weak: UInt32 = 0
        var picked: UInt32 = 0
        var strong: UInt32 = 0

        var isActiveEligible: Bool {
            hasSnapshot && accepted >= UInt32(AdaptiveTouchModel.activeTaps)
                && sessions >= UInt16(AdaptiveTouchModel.activeSessions)
        }
    }

    /// The reset generation this model was learned under.
    public var generation: TimeInterval = 0
    var clock: UInt32 = 0
    var session: UInt32 = 0
    var contexts = [Context](repeating: Context(), count: contextLimit)
    /// [context][slot][bin][W, Σw², Σw·x, Σw·y], in keycaps.
    var stats = [Float](repeating: 0, count: statCount)
    /// [context][slot][x, y]: the frozen offsets, in keycaps.
    var snapshot = [Float](repeating: 0, count: snapshotCount)

    public init() {}

    @inline(__always) static func statIndex(_ context: Int, _ slot: Int, _ bin: Int) -> Int {
        ((context * slotLimit + slot) * binCount + bin) * fieldsPerBin
    }

    func offset(context: Int, slot: Int) -> (x: Float, y: Float) {
        let i = (context * Self.slotLimit + slot) * 2
        return (snapshot[i], snapshot[i + 1])
    }

    func context(geometry: UInt64, regime: UInt8) -> Int? {
        contexts.firstIndex { $0.geometry == geometry && $0.regime == regime }
    }

    /// The slot for a geometry and regime, taking the least recently used one if it is new.
    mutating func ensureContext(geometry: UInt64, regime: UInt8) -> Int {
        clock &+= 1
        if let found = context(geometry: geometry, regime: regime) {
            contexts[found].lastUsed = clock
            return found
        }
        let free = contexts.firstIndex { $0.geometry == 0 }
            ?? contexts.indices.min { contexts[$0].lastUsed < contexts[$1].lastUsed }!
        clear(free)
        contexts[free].geometry = geometry
        contexts[free].regime = regime
        contexts[free].lastUsed = clock
        return free
    }

    mutating func clear(_ c: Int) {
        contexts[c] = Context()
        let start = Self.statIndex(c, 0, 0)
        for i in start..<(start + Self.slotLimit * Self.binCount * Self.fieldsPerBin) { stats[i] = 0 }
        for i in (c * Self.slotLimit * 2)..<((c + 1) * Self.slotLimit * 2) { snapshot[i] = 0 }
    }

    /// One labelled tap, `x` and `y` its offset from the key's centre in keycaps. A full bin rotates.
    mutating func add(context c: Int, slot: Int, x: Float, y: Float, weight w: Float) {
        let bin = Int(contexts[c].bin)
        let i = Self.statIndex(c, slot, bin)
        stats[i] += w
        stats[i + 1] += w * w
        stats[i + 2] += w * x
        stats[i + 3] += w * y
        contexts[c].accepted &+= 1
        contexts[c].sincePromotion &+= 1
        contexts[c].binFill &+= 1
        if contexts[c].binFill >= UInt16(Self.binTaps) {
            let next = (bin + 1) % Self.binCount
            for s in 0..<Self.slotLimit {
                let j = Self.statIndex(c, s, next)
                for k in 0..<Self.fieldsPerBin { stats[j + k] = 0 }
            }
            contexts[c].bin = UInt8(next)
            contexts[c].binFill = 0
        }
    }

    /// Rebuilds a context's frozen offsets from its bins: each key's mean shrunk toward its row's
    /// (`keyPrior`), the row's toward the keyboard's (`groupPrior`), that toward zero (`allPrior`);
    /// bounded, and at most `step` from the last snapshot.
    mutating func promote(context c: Int, groups: [Int]) {
        let slots = min(groups.count, Self.slotLimit)
        var w = [Float](repeating: 0, count: slots), sx = w, sy = w
        var gw: [Int: Float] = [:], gx: [Int: Float] = [:], gy: [Int: Float] = [:]
        var aw: Float = 0, ax: Float = 0, ay: Float = 0
        for s in 0..<slots {
            for b in 0..<Self.binCount {
                let i = Self.statIndex(c, s, b)
                w[s] += stats[i]
                sx[s] += stats[i + 2]
                sy[s] += stats[i + 3]
            }
            gw[groups[s], default: 0] += w[s]
            gx[groups[s], default: 0] += sx[s]
            gy[groups[s], default: 0] += sy[s]
            aw += w[s]; ax += sx[s]; ay += sy[s]
        }
        let allX = ax / (aw + Self.allPrior), allY = ay / (aw + Self.allPrior)
        for s in 0..<slots {
            let g = groups[s]
            let rowW = gw[g] ?? 0
            let rowX = ((gx[g] ?? 0) + Self.groupPrior * allX) / (rowW + Self.groupPrior)
            let rowY = ((gy[g] ?? 0) + Self.groupPrior * allY) / (rowW + Self.groupPrior)
            let keyX = (sx[s] + Self.keyPrior * rowX) / (w[s] + Self.keyPrior)
            let keyY = (sy[s] + Self.keyPrior * rowY) / (w[s] + Self.keyPrior)
            let i = (c * Self.slotLimit + s) * 2
            let oldX = snapshot[i], oldY = snapshot[i + 1]
            snapshot[i] = Self.clamp(Self.clamp(keyX, -Self.bound, Self.bound), oldX - Self.step, oldX + Self.step)
            snapshot[i + 1] = Self.clamp(Self.clamp(keyY, -Self.bound, Self.bound), oldY - Self.step, oldY + Self.step)
        }
        contexts[c].hasSnapshot = true
        contexts[c].sincePromotion = 0
        contexts[c].promotions &+= 1
    }

    private static func clamp(_ v: Float, _ lo: Float, _ hi: Float) -> Float { min(hi, max(lo, v)) }

    // MARK: File

    static let magic: UInt32 = 0x5441_4D54 // "TMAT"
    static let version: UInt32 = 1
    static let headerBytes = 32
    static let contextBytes = 64
    /// The serialized size: always this, whatever was learned.
    public static var byteCount: Int { headerBytes + contextLimit * contextBytes + 4 * (statCount + snapshotCount) + 4 }

    public func serialized() -> Data {
        var out = Data(capacity: Self.byteCount)
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        put(Self.magic)
        put(Self.version)
        put(generation.bitPattern)
        put(clock)
        put(session)
        put(UInt32(Self.contextLimit))
        put(UInt32(Self.slotLimit))
        for c in contexts {
            let start = out.count
            put(c.geometry)
            put(c.regime)
            put(UInt8((c.hasSnapshot ? 1 : 0) | (c.inUse ? 2 : 0) | (c.learning ? 4 : 0)))
            put(c.bin)
            put(UInt8(0))
            put(c.binFill)
            put(c.sessions)
            for v in [c.lastUsed, c.accepted, c.sessionStamp, c.sincePromotion, c.promotions, c.weak, c.picked, c.strong] { put(v) }
            out.append(contentsOf: [UInt8](repeating: 0, count: Self.contextBytes - (out.count - start)))
        }
        for v in stats { put(v.bitPattern) }
        for v in snapshot { put(v.bitPattern) }
        put(Self.checksum(out))
        return out
    }

    /// Nil for anything but a whole, unchanged file of this version.
    public init?(data: Data) {
        guard data.count == Self.byteCount else { return nil }
        let bytes = [UInt8](data)
        guard Self.checksum(Data(bytes[0..<(bytes.count - 4)])) == Self.read(UInt32.self, bytes, bytes.count - 4) else { return nil }
        var at = 0
        func get<T: FixedWidthInteger>(_: T.Type) -> T {
            let v = Self.read(T.self, bytes, at)
            at += MemoryLayout<T>.size
            return v
        }
        guard get(UInt32.self) == Self.magic, get(UInt32.self) == Self.version else { return nil }
        generation = TimeInterval(bitPattern: get(UInt64.self))
        clock = get(UInt32.self)
        session = get(UInt32.self)
        guard get(UInt32.self) == UInt32(Self.contextLimit), get(UInt32.self) == UInt32(Self.slotLimit) else { return nil }
        for i in 0..<Self.contextLimit {
            let start = at
            var c = Context()
            c.geometry = get(UInt64.self)
            c.regime = get(UInt8.self)
            let flags = get(UInt8.self)
            c.hasSnapshot = flags & 1 != 0
            c.inUse = flags & 2 != 0
            c.learning = flags & 4 != 0
            c.bin = min(get(UInt8.self), UInt8(Self.binCount - 1))
            _ = get(UInt8.self)
            c.binFill = get(UInt16.self)
            c.sessions = get(UInt16.self)
            c.lastUsed = get(UInt32.self)
            c.accepted = get(UInt32.self)
            c.sessionStamp = get(UInt32.self)
            c.sincePromotion = get(UInt32.self)
            c.promotions = get(UInt32.self)
            c.weak = get(UInt32.self)
            c.picked = get(UInt32.self)
            c.strong = get(UInt32.self)
            at = start + Self.contextBytes
            contexts[i] = c
        }
        for i in 0..<Self.statCount { stats[i] = Float(bitPattern: get(UInt32.self)) }
        for i in 0..<Self.snapshotCount { snapshot[i] = Float(bitPattern: get(UInt32.self)) }
        guard stats.allSatisfy(\.isFinite), snapshot.allSatisfy({ $0.isFinite && abs($0) <= Self.bound }) else { return nil }
    }

    private static func read<T: FixedWidthInteger>(_: T.Type, _ bytes: [UInt8], _ at: Int) -> T {
        var v = T.zero
        withUnsafeMutableBytes(of: &v) { raw in
            for k in 0..<MemoryLayout<T>.size { raw[k] = bytes[at + k] }
        }
        return T(littleEndian: v)
    }

    private static func checksum(_ data: Data) -> UInt32 {
        var h: UInt32 = 0x811C_9DC5
        for byte in data { h = (h ^ UInt32(byte)) &* 0x0100_0193 }
        return h
    }
}

/// One letter typed with a tap, for Adaptive touch: where the finger went down, the letter its key
/// typed, and, when it retyped a letter just erased at the same place in the word, that erased tap.
struct AdaptiveTouchTap: Equatable, Sendable {
    var point: CGPoint
    var letter: Character
    /// False when the touch slid onto its key: its point says nothing about where the user aims.
    var usable: Bool
    var erasedPoint = CGPoint.zero
    var erasedLetter: Character?
}

/// What Adaptive touch keeps of what is typed, in memory only: the word being typed and the last
/// finished word, as taps and the letters they ended up as, until the next word shows it stood.
/// Anything it can't follow (the cursor moved, the host changed the text, a swipe, a new geometry,
/// `timeout`) is forgotten, and a tap teaches only with evidence of the letter meant:
///
/// - a word left as typed (weak), but only letters the key under the finger typed;
/// - a suggestion of the same length picked in its place, changing at most two letters;
/// - a word kept over an autocorrection, by undoing it or tapping it, and a letter erased and
///   retyped at the same place (strong): the erased tap is labelled with the letter that replaced it.
///
/// An autocorrection left in place teaches nothing: a model can't confirm itself.
struct AdaptiveTouchSpans: Sendable {
    enum Outcome: Equatable, Sendable {
        /// Left as typed.
        case typed
        /// Kept as typed over an autocorrection.
        case kept
        /// A suggestion of the same length went in its place.
        case picked
        /// Autocorrect replaced it: nothing to learn, kept only for its undo.
        case corrected
    }

    struct Span: Equatable, Sendable {
        var taps: [AdaptiveTouchTap]
        /// The letters the word ended as, one per tap (empty when corrected).
        var labels: [Character]
        /// What the field shows for it: the letters, or the correction that replaced them.
        var shown: [Character]
        var outcome: Outcome
        var geometry: UInt64
        var at: TimeInterval
        /// The word was erased and retyped back to its length, changing at most two letters.
        var retyped: Bool
    }

    static let wordLimit = 32
    static let erasedLimit = 8
    static let timeout: TimeInterval = 30
    static let changedLetterLimit = 2

    private(set) var word: [AdaptiveTouchTap] = []
    private(set) var pending: [Span] = []
    private var erased: [(position: Int, tap: AdaptiveTouchTap)] = []
    private var wordGeometry: UInt64 = 0
    private var wordKept = false
    private var wordBroken = false
    /// The word's length when the current run of erasing began.
    private var eraseBase: Int?
    private var lastAt: TimeInterval = 0

    var isEmpty: Bool { word.isEmpty && pending.isEmpty }

    mutating func forget() {
        word.removeAll(keepingCapacity: true)
        erased.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)
        resetWordState()
    }

    private mutating func resetWordState() {
        wordKept = false
        wordBroken = false
        eraseBase = nil
    }

    /// A letter key typed `tap.letter`.
    mutating func typed(_ tap: AdaptiveTouchTap, geometry: UInt64, now: TimeInterval) {
        if !word.isEmpty, geometry != wordGeometry || now - lastAt > Self.timeout {
            word.removeAll(keepingCapacity: true)
            erased.removeAll(keepingCapacity: true)
            resetWordState()
        }
        if word.isEmpty { wordGeometry = geometry }
        lastAt = now
        guard word.count < Self.wordLimit else {
            wordBroken = true
            return
        }
        var tap = tap
        if let i = erased.lastIndex(where: { $0.position == word.count }) {
            tap.erasedPoint = erased[i].tap.point
            tap.erasedLetter = erased[i].tap.letter
            erased.remove(at: i)
        }
        word.append(tap)
    }

    /// Delete is about to remove the last character of `before`.
    mutating func willDelete(before: String?) {
        guard let before, let last = before.last else { return forget() }
        if last.isLetter {
            guard !word.isEmpty else { return forget() }
            if eraseBase == nil { eraseBase = word.count }
            var tap = word.removeLast()
            wordKept = false
            // A retyped letter erased again: its first attempt is the touch that meant it.
            if let letter = tap.erasedLetter {
                tap = AdaptiveTouchTap(point: tap.erasedPoint, letter: letter, usable: true)
            }
            guard tap.usable else { return }
            if erased.count == Self.erasedLimit { erased.remove(at: 0) }
            erased.append((word.count, tap))
        } else if last == " ", word.isEmpty, let span = pending.last, span.outcome == .typed || span.outcome == .kept,
                  Self.endsWithWord(Substring(before.dropLast()), span.labels) {
            // Back into the word just finished: it is being typed again.
            pending.removeLast()
            word.append(contentsOf: span.taps)
            wordGeometry = span.geometry
            erased.removeAll(keepingCapacity: true)
            resetWordState()
            wordKept = span.outcome == .kept
        } else {
            forget()
        }
    }

    /// Undo put back what was typed in place of the autocorrection just applied.
    mutating func undone(original: String) {
        guard word.isEmpty, let span = pending.last, span.outcome == .corrected,
              Self.matches(span.taps, original) else { return forget() }
        pending.removeLast()
        word.append(contentsOf: span.taps)
        wordGeometry = span.geometry
        erased.removeAll(keepingCapacity: true)
        resetWordState()
        wordKept = true
    }

    /// The word being typed ended as `token` (what the field shows; nil when it isn't a word) and,
    /// when autocorrect replaced it, `corrected`; or, with `picked`, a suggestion went in its place
    /// (`overCorrection`: the typed word was picked over the autocorrection). Returns the earlier
    /// word this one shows stood: `before`, the text before the cursor still ending in this word,
    /// has it just before.
    mutating func finish(token: String?, corrected: String? = nil, picked: String? = nil, overCorrection: Bool = false,
                         before: String?, now: TimeInterval) -> [Span] {
        guard !word.isEmpty else { return [] }
        let previous = Self.withoutLastWord(before ?? "")
        let stood = pending.filter { now - $0.at <= Self.timeout && Self.endsWithWord(previous, $0.labels) }
        pending.removeAll(keepingCapacity: true)
        if let span = span(token: token, corrected: corrected, picked: picked, overCorrection: overCorrection, now: now) {
            pending.append(span)
        }
        word.removeAll(keepingCapacity: true)
        erased.removeAll(keepingCapacity: true)
        resetWordState()
        return stood
    }

    /// The host changed the text or moved the cursor: what can't be followed any more goes.
    mutating func hostChanged(before: String?) {
        if !word.isEmpty {
            if wordBroken || !Self.matches(word, TypingWord.currentToken(in: before) ?? "") { forget() }
        } else if let span = pending.last {
            // Hosts that report the keyboard's own edits show the word, or its correction, still there.
            if !Self.endsWithWord(Self.trailingSeparatorsRemoved(Substring(before ?? "")), span.shown) { forget() }
        }
    }

    private func span(token: String?, corrected: String?, picked: String?, overCorrection: Bool, now: TimeInterval) -> Span? {
        guard !wordBroken, let token, Self.matches(word, token) else { return nil }
        let typed = word.map(\.letter)
        var outcome: Outcome = wordKept ? .kept : .typed
        var labels = typed
        var shown = typed
        if let corrected {
            outcome = .corrected
            labels = []
            shown = Array(corrected.lowercased())
        } else if let picked {
            let letters = Array(picked.lowercased())
            if letters == typed {
                if overCorrection { outcome = .kept }
            } else {
                guard letters.count == typed.count, letters.allSatisfy(\.isLetter),
                      zip(letters, typed).filter({ $0 != $1 }).count <= Self.changedLetterLimit else { return nil }
                outcome = .picked
                labels = letters
                shown = letters
            }
        }
        let changes = word.filter { $0.erasedLetter != nil && $0.erasedLetter != $0.letter }.count
        let retyped = eraseBase == word.count && changes <= Self.changedLetterLimit
        return Span(taps: word, labels: labels, shown: shown, outcome: outcome, geometry: wordGeometry, at: now, retyped: retyped)
    }

    /// Whether `taps` typed exactly `text`'s letters, ignoring case.
    static func matches(_ taps: [AdaptiveTouchTap], _ text: String) -> Bool {
        let letters = Array(text.lowercased())
        return letters.count == taps.count && zip(taps, letters).allSatisfy { $0.letter == $1 }
    }

    /// `text` without the word it ends with, and the spaces and marks before that word.
    static func withoutLastWord(_ text: String) -> Substring {
        var s = Substring(text)
        while let last = s.last, last.isLetter || last == "'" || last == "’" { s = s.dropLast() }
        return trailingSeparatorsRemoved(s)
    }

    static func trailingSeparatorsRemoved(_ text: Substring) -> Substring {
        var s = text
        while let last = s.last, !last.isLetter { s = s.dropLast() }
        return s
    }

    /// Whether `text` ends with the word `letters` (ignoring case), standing alone.
    static func endsWithWord(_ text: Substring, _ letters: [Character]) -> Bool {
        guard !letters.isEmpty else { return false }
        let letters = letters.map { $0 == "’" ? "'" : $0 }
        let tail = Array(String(text.suffix(letters.count + 1)).lowercased()).map { $0 == "’" ? "'" : $0 }
        guard tail.count >= letters.count, Array(tail.suffix(letters.count)) == letters else { return false }
        if tail.count == letters.count { return text.count == letters.count }
        return !tail[tail.count - letters.count - 1].isLetter
    }
}

/// Adaptive touch for one keyboard process: the model, the labels it admits, which grip profile
/// fits, and the personal centres Spatial autocorrect reads. Storage is the keyboard's: it saves
/// `model` when `unsaved` grows, and passes the reset generation in.
public final class AdaptiveTouch {
    /// Grip profiles: the one in use falls back to the stock centres once it fits recent taps
    /// worse than they do (mean log-likelihood gain per tap and axis, nats, over the last
    /// `monitorWindow` labels). Labels then teach the other profile, and a profile is taken back
    /// once it fits better again on both axes.
    static let monitorWindow = 32
    static let monitorMinimum = 16
    static let disengageAxis: Float = -0.06
    static let disengageGain: Float = -0.1
    static let switchAxis: Float = -0.08
    static let switchGain: Float = -0.12
    static let engageAxis: Float = -0.02
    /// Label weights: a word kept as typed, a picked suggestion, a retype or an undone fix.
    static let weakQuality: Float = 1
    static let pickedQuality: Float = 2
    static let strongQuality: Float = 3
    /// Residuals past this many key pitches are misses, not aims; past `huberPitches` they count less.
    static let missPitches: CGFloat = 1.5
    static let huberPitches: CGFloat = 0.6
    /// How far an erased tap may be from the key of the letter that replaced it: a neighbour.
    static let neighbourPitches: CGFloat = 1.25

    public private(set) var model: AdaptiveTouchModel
    /// Labels admitted since the keyboard last saved.
    public var unsaved = 0
    /// Bumped when the centres the decoder should read changed (a refresh, a fallback).
    public private(set) var version = 0
    public private(set) var geometry: AdaptiveTouchGeometry?
    var spans = AdaptiveTouchSpans()
    /// [context][window][x, y]: each recent label's log-likelihood gain of the context's centres
    /// over the stock ones, per axis. Memory only.
    private var gains = [Float](repeating: 0, count: AdaptiveTouchModel.contextLimit * AdaptiveTouch.monitorWindow * 2)
    private var gainCount = [Int](repeating: 0, count: AdaptiveTouchModel.contextLimit)
    private var gainHead = [Int](repeating: 0, count: AdaptiveTouchModel.contextLimit)
    private var offsetsCache: (geometry: UInt64, version: Int, offsets: [Character: CGVector])?

    /// `model` is what was saved, dropped when learned before `generation` (a reset since).
    public init(model: AdaptiveTouchModel? = nil, generation: TimeInterval = 0) {
        var model = model.flatMap { $0.generation >= generation ? $0 : nil } ?? AdaptiveTouchModel()
        model.generation = max(model.generation, generation)
        self.model = model
    }

    // MARK: Decoder

    /// The personal centre offsets (points, by letter) for `layout`, or none when it has no profile
    /// in use: thin evidence, a new size, or a grip the profile doesn't fit.
    public func offsets(for layout: LetterLayout) -> [Character: CGVector] {
        sync(layout)
        guard let geometry else { return [:] }
        if let cache = offsetsCache, cache.geometry == geometry.key, cache.version == version { return cache.offsets }
        var out: [Character: CGVector] = [:]
        if let c = model.contexts.firstIndex(where: { $0.geometry == geometry.key && $0.inUse && $0.hasSnapshot }) {
            for s in geometry.letters.indices {
                let o = model.offset(context: c, slot: s)
                guard o.x != 0 || o.y != 0 else { continue }
                out[geometry.letters[s]] = CGVector(dx: CGFloat(o.x) * geometry.frames[s].width,
                                                    dy: CGFloat(o.y) * geometry.frames[s].height)
            }
        }
        offsetsCache = (geometry.key, version, out)
        return out
    }

    /// A new letters page: keeps its geometry, and forgets taps typed on another.
    public func sync(_ layout: LetterLayout) {
        let next = AdaptiveTouchGeometry(layout: layout)
        guard next != geometry else { return }
        if next?.key != geometry?.key || next?.frames != geometry?.frames { spans.forget() }
        offsetsCache = nil
        geometry = next
    }

    /// Whether personal centres are in use for the current geometry.
    public var isActive: Bool {
        guard let geometry else { return false }
        return model.contexts.contains { $0.geometry == geometry.key && $0.inUse }
    }

    /// For Settings: the most labelled taps on one keyboard, and whether personal centres are in use.
    public var summary: (taps: Int, active: Bool) {
        (Int(model.contexts.map(\.accepted).max() ?? 0), model.contexts.contains(where: \.inUse))
    }

    // MARK: Sessions and reset

    /// A keyboard session began (the keyboard appeared).
    public func beginSession() {
        spans.forget()
        model.session &+= 1
    }

    /// Forgets everything learned before `generation`. Returns whether anything was dropped.
    @discardableResult public func reset(to generation: TimeInterval) -> Bool {
        guard generation > model.generation else { return false }
        let hadProfile = model.contexts.contains(where: \.inUse)
        model = AdaptiveTouchModel()
        model.generation = generation
        spans.forget()
        for i in gainCount.indices { gainCount[i] = 0; gainHead[i] = 0 }
        unsaved = 0
        if hadProfile { version += 1 }
        return true
    }

    // MARK: What the keys report

    /// A letter key typed `letter` on a tap that went down at `down`.
    public func typed(_ letter: Character, down: CGPoint, slid: Bool, now: TimeInterval) {
        guard let geometry else { return }
        spans.typed(AdaptiveTouchTap(point: down, letter: letter, usable: !slid), geometry: geometry.key, now: now)
    }

    /// Delete is about to remove the last character of `before`.
    public func willDelete(before: String?) { spans.willDelete(before: before) }

    /// Undo put back `original` in place of the autocorrection just applied.
    public func undone(original: String) { spans.undone(original: original) }

    /// Something no tap can follow happened: a swipe, a slide on the space bar, an emoji, a word erased.
    public func forget() { spans.forget() }

    /// The host changed the text or moved the cursor.
    public func hostChanged(before: String?) {
        guard !spans.isEmpty else { return }
        spans.hostChanged(before: before)
    }

    /// The word being typed ended (space, return, a mark); `corrected` when autocorrect replaced
    /// it. The word before it, if it stood, teaches now; this one waits for the next.
    public func finish(token: String?, corrected: String? = nil, before: String?, now: TimeInterval) {
        admit(spans.finish(token: token, corrected: corrected, before: before, now: now))
    }

    /// A suggestion is about to replace `token`, the word being typed.
    public func picked(token: String, replacement: String, overCorrection: Bool, before: String?, now: TimeInterval) {
        admit(spans.finish(token: token, picked: replacement, overCorrection: overCorrection, before: before, now: now))
    }

    private func admit(_ stood: [AdaptiveTouchSpans.Span]) {
        guard let geometry else { return }
        for span in stood where span.geometry == geometry.key && span.outcome != .corrected {
            var weak = 0
            for (i, tap) in span.taps.enumerated() where i < span.labels.count {
                let label = span.labels[i]
                if span.retyped, let erased = tap.erasedLetter, erased != tap.letter {
                    // The erased tap meant the letter that replaced it: a neighbour, not a miss.
                    let at = tap.erasedPoint
                    if let slot = geometry.slot(for: label), geometry.slot(at: at) != slot,
                       Self.pitches(at, geometry.frames[slot], geometry) <= Self.neighbourPitches {
                        admit(slot: slot, point: at, quality: Self.strongQuality)
                    }
                }
                guard tap.usable, let slot = geometry.slot(for: label) else { continue }
                switch span.outcome {
                case .typed:
                    // Only what the key under the finger typed.
                    guard geometry.slot(at: tap.point) == slot, weak < 12 else { continue }
                    weak += 1
                    admit(slot: slot, point: tap.point, quality: Self.weakQuality)
                case .kept:
                    admit(slot: slot, point: tap.point, quality: Self.strongQuality)
                case .picked:
                    admit(slot: slot, point: tap.point, quality: Self.pickedQuality)
                case .corrected:
                    break
                }
            }
        }
    }

    private static func pitches(_ point: CGPoint, _ frame: CGRect, _ geometry: AdaptiveTouchGeometry) -> CGFloat {
        let x = (point.x - frame.midX) / geometry.pitch.width
        let y = (point.y - frame.midY) / geometry.pitch.height
        return (x * x + y * y).squareRoot()
    }

    /// One tap with evidence of the letter it meant: sums, a bin and the fit monitor; a refresh
    /// every `promotionEvery` taps.
    func admit(slot: Int, point: CGPoint, quality: Float) {
        guard let geometry, geometry.letters.indices.contains(slot) else { return }
        let frame = geometry.frames[slot]
        guard frame.width > 0, frame.height > 0 else { return }
        let x = (point.x - frame.midX) / frame.width
        let y = (point.y - frame.midY) / frame.height
        let px = (point.x - frame.midX) / geometry.pitch.width
        let py = (point.y - frame.midY) / geometry.pitch.height
        let distance = (px * px + py * py).squareRoot()
        guard x.isFinite, y.isFinite, distance <= Self.missPitches else { return }
        let shrink = Float(min(1, Self.huberPitches / max(0.000_1, distance)))

        // How each profile of this geometry fits the tap, before the tap teaches anything.
        let parameters = TypingDecoder.Parameters()
        let sx = Float(parameters.sigmaX * geometry.pitch.width / frame.width)
        let sy = Float(parameters.sigmaY * geometry.pitch.height / frame.height)
        let rx = Float(x) * shrink, ry = Float(y) * shrink
        for c in model.contexts.indices where model.contexts[c].geometry == geometry.key && model.contexts[c].hasSnapshot {
            let o = model.offset(context: c, slot: slot)
            pushGain(x: (rx * o.x - 0.5 * o.x * o.x) / (sx * sx), y: (ry * o.y - 0.5 * o.y * o.y) / (sy * sy), context: c)
        }

        let learning = learningContext(for: geometry.key)
        if model.contexts[learning].sessionStamp != model.session {
            model.contexts[learning].sessionStamp = model.session
            model.contexts[learning].sessions &+= 1
        }
        model.add(context: learning, slot: slot, x: Float(x), y: Float(y), weight: quality * shrink)
        if quality >= Self.strongQuality {
            model.contexts[learning].strong &+= 1
        } else if quality >= Self.pickedQuality {
            model.contexts[learning].picked &+= 1
        } else {
            model.contexts[learning].weak &+= 1
        }
        let ctx = model.contexts[learning]
        if ctx.accepted >= UInt32(AdaptiveTouchModel.candidateTaps), ctx.sincePromotion >= UInt32(AdaptiveTouchModel.promotionEvery) {
            model.promote(context: learning, groups: geometry.groups)
            if model.contexts[learning].inUse { version += 1 }
        }
        unsaved += 1
        decideRegime(geometry: geometry.key)
    }

    /// The profile of `geometry` labels go to, making its first one.
    private func learningContext(for geometry: UInt64) -> Int {
        if let c = model.contexts.firstIndex(where: { $0.geometry == geometry && $0.learning }) {
            model.clock &+= 1
            model.contexts[c].lastUsed = model.clock
            return c
        }
        let c = model.ensureContext(geometry: geometry, regime: 0)
        model.contexts[c].learning = true
        return c
    }

    /// Falls back to the stock centres when the profile in use fits recent taps worse than they
    /// do; lets labels teach the other profile when the learning one stopped fitting (a new grip);
    /// takes a profile into use once it has the evidence and fits.
    private func decideRegime(geometry: UInt64) {
        let regimes = model.contexts.indices.filter { model.contexts[$0].geometry == geometry }
        var didChange = false
        for c in regimes where model.contexts[c].inUse && gainCount[c] >= Self.monitorMinimum
            && misfits(c, axis: Self.disengageAxis, total: Self.disengageGain) {
            model.contexts[c].inUse = false
            didChange = true
        }
        // The window and its newest quarter agree the learning profile, which had the evidence to
        // be used, stopped fitting.
        if let learning = regimes.first(where: { model.contexts[$0].learning }),
           model.contexts[learning].isActiveEligible, gainCount[learning] >= Self.monitorMinimum + 8,
           misfits(learning, axis: Self.switchAxis, total: Self.switchGain), recentGain(learning) < 0 {
            let regime: UInt8 = model.contexts[learning].regime == 0 ? 1 : 0
            let next: Int
            if let other = model.context(geometry: geometry, regime: regime) {
                // The other profile fits the newest taps: that grip is back. One that doesn't is a
                // third grip's to learn from scratch.
                if model.contexts[other].hasSnapshot, !(gainCount[other] > 0 && recentGain(other) > 0) {
                    model.clear(other)
                    model.contexts[other].geometry = geometry
                    model.contexts[other].regime = regime
                    resetGains(other)
                }
                next = other
            } else {
                next = model.ensureContext(geometry: geometry, regime: regime)
                resetGains(next)
            }
            model.contexts[learning].learning = false
            model.contexts[next].learning = true
        }
        if !model.contexts.indices.contains(where: { model.contexts[$0].geometry == geometry && model.contexts[$0].inUse }) {
            let ready = model.contexts.indices.filter {
                guard model.contexts[$0].geometry == geometry, model.contexts[$0].isActiveEligible,
                      gainCount[$0] >= Self.monitorMinimum else { return false }
                let g = meanGain($0)
                return g.x + g.y > 0 && min(g.x, g.y) > Self.engageAxis && recentGain($0) > 0
            }
            if let best = ready.max(by: { meanGain($0).x + meanGain($0).y < meanGain($1).x + meanGain($1).y }) {
                model.contexts[best].inUse = true
                for c in model.contexts.indices where model.contexts[c].geometry == geometry {
                    model.contexts[c].learning = c == best
                }
                didChange = true
            }
        }
        if didChange { version += 1 }
    }

    private func pushGain(x: Float, y: Float, context c: Int) {
        let i = (c * Self.monitorWindow + gainHead[c]) * 2
        gains[i] = x
        gains[i + 1] = y
        gainHead[c] = (gainHead[c] + 1) % Self.monitorWindow
        gainCount[c] = min(Self.monitorWindow, gainCount[c] + 1)
    }

    /// The profile fits worse than the stock centres along one axis, or overall.
    private func misfits(_ c: Int, axis: Float, total: Float) -> Bool {
        let g = meanGain(c)
        return min(g.x, g.y) < axis || g.x + g.y < total
    }

    private func resetGains(_ c: Int) {
        gainCount[c] = 0
        gainHead[c] = 0
    }

    private func meanGain(_ c: Int) -> (x: Float, y: Float) {
        guard gainCount[c] > 0 else { return (0, 0) }
        var x: Float = 0, y: Float = 0
        for k in 0..<gainCount[c] {
            x += gains[(c * Self.monitorWindow + k) * 2]
            y += gains[(c * Self.monitorWindow + k) * 2 + 1]
        }
        return (x / Float(gainCount[c]), y / Float(gainCount[c]))
    }

    /// The newest quarter of the window, both axes: a second, later window that must agree.
    private func recentGain(_ c: Int) -> Float {
        let n = min(gainCount[c], Self.monitorWindow / 4)
        guard n > 0 else { return 0 }
        var sum: Float = 0
        for k in 1...n {
            let i = (c * Self.monitorWindow + (gainHead[c] - k + Self.monitorWindow) % Self.monitorWindow) * 2
            sum += gains[i] + gains[i + 1]
        }
        return sum / Float(n)
    }
}

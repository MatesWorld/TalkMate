import CoreGraphics
import Foundation

/// A letter typed by a tap on the letters page, in the keys' own points.
public struct KeyTap: Equatable, Sendable {
    /// The lowercase letter its key typed.
    public let letter: Character
    /// Where Spatial autocorrect reads the tap: where the finger went down, or lifted after a slide.
    public let point: CGPoint
    /// Where the finger went down, for Adaptive touch.
    public let down: CGPoint
    /// The finger slid onto this key from another, so `down` says nothing about where it aimed.
    public let slid: Bool
    /// The finger went down on a neighbouring key and dynamic hit targets read it as this one
    /// (`LetterHitTargets`), so `down` is not where this key is aimed for.
    public let claimed: Bool
    /// Whether `down` shows where the user lands on this key, for the keys to learn from.
    public var showsAim: Bool { !slid && !claimed }

    public init?(letter: String, point: CGPoint, down: CGPoint, slid: Bool, claimed: Bool = false) {
        guard letter.count == 1, let lower = letter.lowercased().first, lower.isASCII, lower.isLetter,
              point.x.isFinite, point.y.isFinite, down.x.isFinite, down.y.isFinite else { return nil }
        self.letter = lower
        self.point = point
        self.down = down
        self.slid = slid
        self.claimed = claimed
    }

    /// An apostrophe joins two runs of letters without contributing a letter tap.
    public static func update(_ taps: inout [KeyTap], inserting text: String, tap: KeyTap?) {
        if let tap { taps.append(tap) }
        else if text != "'" && text != "’" { taps = [] }
    }

    /// `taps` when they typed exactly `word`, else none: a word changed any other way has no taps.
    public static func taps(_ taps: [KeyTap], typing word: String) -> [KeyTap] {
        String(taps.map(\.letter)) == word.lowercased() ? taps : []
    }
}

/// One letter key as drawn: the visible keycap and the area that takes its touches.
public struct LetterKey: Equatable, Sendable {
    public let letter: Character
    public let cap: CGRect
    public let hitArea: CGRect
    /// Rows count from the top of the keys.
    public let row: Int

    public init(letter: Character, cap: CGRect, hitArea: CGRect, row: Int) {
        self.letter = letter
        self.cap = cap
        self.hitArea = hitArea
        self.row = row
    }
}

/// The letters page as laid out, on any iPhone or iPad layout: what Spatial autocorrect and
/// Adaptive touch read taps against, taken from the real key frames.
public struct LetterLayout: Equatable, Sendable {
    public let keys: [LetterKey]
    /// The space bar's keycap, for a tap meant for space that landed on the bottom letter row.
    public let space: CGRect?
    /// Names the keyboard coarsely (family, orientation, width), so learned aims stay with it.
    public let context: String

    public init(keys: [LetterKey], space: CGRect?, context: String) {
        self.keys = keys
        self.space = space
        self.context = context
    }

    /// The distance between neighbouring keys' centres: across a row, and from one row to the next.
    public var pitch: CGSize {
        func centre(_ letter: Character) -> CGPoint? {
            keys.first { $0.letter == letter }.map { CGPoint(x: $0.cap.midX, y: $0.cap.midY) }
        }
        let width = zip("fgh", "ghj").compactMap { a, b -> CGFloat? in
            guard let p = centre(a), let q = centre(b) else { return nil }
            return q.x - p.x
        }.first ?? keys.first.map(\.hitArea.width) ?? 0
        let height = centre("q").flatMap { q in centre("a").map { $0.y - q.y } } ?? keys.first.map(\.hitArea.height) ?? 0
        return CGSize(width: width, height: height)
    }
}

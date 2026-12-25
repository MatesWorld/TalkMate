import CoreGraphics
import Foundation

/// Horizontal swipe left from Delete removes whole words by Option-Delete boundaries,
/// sliding back right restores popped words in LIFO order, and lifting keeps the result.
public struct DeleteWordSwipe: Equatable, Sendable {
    public let startX: CGFloat
    public let step: CGFloat
    /// Words removed during this gesture, oldest first; sliding right pops and re-inserts from the end.
    public private(set) var deleted: [String] = []
    /// Character or selection removed on Delete touch-down, restored when sliding all the way back to 0.
    private var initialDeleted: String?
    private var initialRestored = false
    /// Becomes true once the finger has travelled at least one step left of touch-down.
    public private(set) var isActive = false

    public init(startX: CGFloat, step: CGFloat, initialDeleted: String? = nil) {
        self.startX = startX
        self.step = max(1, step)
        self.initialDeleted = (initialDeleted?.isEmpty == false) ? initialDeleted : nil
    }

    public var deletedWordCount: Int { deleted.count }

    /// Target number of deleted words for finger position `x`.
    public func wantedCount(at x: CGFloat) -> Int {
        max(0, Int(((startX - x) / step).rounded(.down)))
    }

    /// Updates the gesture for finger position `x`, deleting or restoring words as needed.
    /// Returns whether the slide is active and whether any text edit occurred.
    @discardableResult
    public mutating func move(
        to x: CGFloat,
        readBefore: () -> String?,
        deleteBackward: (Int) -> Void,
        insertText: (String) -> Void,
        onStep: () -> Void = {}
    ) -> (active: Bool, changed: Bool) {
        let wanted = wantedCount(at: x)
        if !isActive {
            guard wanted > 0 else { return (false, false) }
            isActive = true
        }
        var changed = false
        if wanted > 0, initialRestored, let initial = initialDeleted {
            deleteBackward(initial.count)
            initialRestored = false
            changed = true
        }
        while deleted.count < wanted {
            guard let before = readBefore(),
                  let count = Self.wordLength(before: before),
                  count > 0 else { break }
            let removed = String(before.suffix(count))
            deleteBackward(count)
            deleted.append(removed)
            onStep()
            changed = true
        }
        while deleted.count > wanted, let restored = deleted.popLast() {
            insertText(restored)
            onStep()
            changed = true
        }
        if wanted == 0, deleted.isEmpty, !initialRestored, let initial = initialDeleted {
            insertText(initial)
            initialRestored = true
            onStep()
            changed = true
        }
        return (true, changed)
    }

    /// Ends the gesture, keeping whatever remains deleted, and returns how many words stayed deleted.
    @discardableResult
    public mutating func finish() -> Int {
        let count = deleted.count
        deleted.removeAll()
        initialDeleted = nil
        initialRestored = false
        isActive = false
        return count
    }

    /// Number of trailing characters in `before` making up the last word together with any trailing
    /// spaces or punctuation, matching macOS Option-Delete (`"Hello, world. "` -> `"world. "`).
    /// Returns `nil` when `before` is empty.
    public static func wordLength(before: String) -> Int? {
        guard !before.isEmpty else { return nil }
        var count = 0
        var index = before.endIndex
        while index > before.startIndex, !isWordCharacter(before[before.index(before: index)]) {
            index = before.index(before: index)
            count += 1
        }
        while index > before.startIndex, isWordCharacter(before[before.index(before: index)]) {
            index = before.index(before: index)
            count += 1
        }
        return count
    }

    /// Letters, digits, underscores, emoji, and apostrophes inside contractions belong to a word.
    private static func isWordCharacter(_ character: Character) -> Bool {
        if character.isLetter || character.isNumber || character == "_" { return true }
        if character == "'" || character == "’" { return true }
        return character.unicodeScalars.first?.properties.isEmojiPresentation == true
    }
}

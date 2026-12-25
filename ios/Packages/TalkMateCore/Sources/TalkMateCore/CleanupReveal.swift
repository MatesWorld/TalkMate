import Foundation

/// How AI Text Cleanup changed what was said, word by word, for setup's practice to play back: the
/// words it removed drop out and the ones it added come in. Ported from the desktop's
/// `CleanupReveal.tsx` and `diffWords.ts`.
public struct CleanupReveal: Equatable, Sendable {
    public struct Change: Equatable, Sendable {
        public enum Kind: Sendable { case keep, drop, add }
        /// The word as it was said, or for an added word, as it was written.
        public let text: String
        public let kind: Kind
    }

    public let changes: [Change]
    /// What cleanup removed, with words removed side by side as one phrase.
    public let phrases: [String]

    /// Longer than any real word: a language written without spaces.
    private static let longestWord = 20

    /// Nil when a word-by-word reveal wouldn't read well: nothing changed, nothing was kept, or
    /// the text is written without spaces, such as Chinese or Japanese.
    public init?(said: String, written: String) {
        // Punctuation on its own, such as a bullet, isn't a word to show.
        let changes = Self.diff(said, written).filter { $0.text.contains { $0.isLetter || $0.isNumber } }
        guard changes.contains(where: { $0.kind == .keep }), changes.contains(where: { $0.kind != .keep }),
              changes.allSatisfy({ $0.text.count <= Self.longestWord }) else { return nil }
        var phrases: [String] = []
        for (index, change) in changes.enumerated() where change.kind == .drop {
            if index > 0, changes[index - 1].kind == .drop { phrases[phrases.count - 1] += " " + change.text }
            else { phrases.append(change.text) }
        }
        self.changes = changes
        self.phrases = phrases
    }

    /// Lines up what was said with what was written, word by word, using the longest common
    /// subsequence.
    private static func diff(_ said: String, _ written: String) -> [Change] {
        let before = said.split(whereSeparator: \.isWhitespace).map(String.init)
        let after = written.split(whereSeparator: \.isWhitespace).map(String.init)
        let a = before.map(comparable), b = after.map(comparable)
        // Two bits of bare punctuation are not the same word.
        func same(_ i: Int, _ j: Int) -> Bool { !a[i].isEmpty && a[i] == b[j] }
        var lengths = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in a.indices.reversed() {
            for j in b.indices.reversed() {
                lengths[i][j] = same(i, j) ? lengths[i + 1][j + 1] + 1 : max(lengths[i + 1][j], lengths[i][j + 1])
            }
        }
        var changes: [Change] = []
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, same(i, j) {
                changes.append(.init(text: before[i], kind: .keep))
                i += 1
                j += 1
            } else if i < a.count, j == b.count || lengths[i + 1][j] >= lengths[i][j + 1] {
                changes.append(.init(text: before[i], kind: .drop))
                i += 1
            } else {
                changes.append(.init(text: after[j], kind: .add))
                j += 1
            }
        }
        return changes
    }

    private static let numbers = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                                  "eleven", "twelve"]

    /// Case, punctuation and "two" for "2" don't make two words different.
    private static func comparable(_ word: String) -> String {
        let letters = word.lowercased().filter { !"'’".contains($0) }
        let bare = String(letters.drop { !$0.isLetter && !$0.isNumber }).trimmingTrailing { !$0.isLetter && !$0.isNumber }
        return numbers.firstIndex(of: bare).map(String.init) ?? bare
    }
}

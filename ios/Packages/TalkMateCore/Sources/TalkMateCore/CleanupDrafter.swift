import Foundation

/// Drafts what the model writes next from the text being cleaned, which a cleaned transcript
/// mostly copies: the tokens that followed the output's last one to three tokens there, preferring
/// the longest match. Of equally long matches, the nearest at or after where the last accepted
/// draft ended wins, then the nearest before it, so drafts move forward through the source as the
/// output does. Before the output starts, a prompt that matches nothing drafts the source from its
/// beginning. The model verifies each draft in one batch and keeps only what it would have written.
public struct CleanupDrafter: Sendable {
    static let longestMatch = 3
    private let source: [Int32]
    /// The prompt's tail and the output so far; only the last few matter.
    private var recent: [Int32]
    private var started = false
    private var cursor = 0
    private var proposedAt = 0

    public init(source: [Int32], prompt: [Int32]) {
        self.source = source
        recent = Array(prompt.suffix(Self.longestMatch))
    }

    /// Records a token the model wrote.
    public mutating func observe(_ token: Int32) {
        recent.append(token)
        started = true
    }

    /// The latest token, of the output or else the prompt, which is never empty.
    public var last: Int32 { recent.last! }

    public mutating func propose(_ limit: Int) -> [Int32] {
        guard limit > 0, let start = continuation() ?? (started ? nil : 0) else { return [] }
        proposedAt = start
        return Array(source[start..<min(start + limit, source.count)])
    }

    /// How many of the last proposal's tokens the model accepted.
    public mutating func accepted(_ count: Int) {
        if count > 0 { cursor = proposedAt + count }
    }

    /// Where the source continues the longest matching suffix of `recent`.
    private func continuation() -> Int? {
        for length in stride(from: min(Self.longestMatch, recent.count), through: 1, by: -1) where source.count >= length {
            let suffix = recent.suffix(length)
            var best: (end: Int, key: (Int, Int))?
            for start in 0...(source.count - length) where source[start..<(start + length)].elementsEqual(suffix) {
                let end = start + length
                guard end < source.count else { continue }
                let key = (end < cursor ? 1 : 0, abs(end - cursor))
                if best.map({ key < $0.key }) ?? true { best = (end, key) }
            }
            if let best { return best.end }
        }
        return nil
    }
}

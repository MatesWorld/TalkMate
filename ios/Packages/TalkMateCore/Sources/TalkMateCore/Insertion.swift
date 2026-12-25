import Foundation

/// The text either side of the cursor. Read at Stop for AI Text Cleanup, and again at delivery for
/// spacing, since the cursor may move in between.
public struct DocumentContext: Codable, Equatable, Sendable {
    public let before: String?
    public let after: String?
    public init(before: String?, after: String?) {
        self.before = before.map { String($0.suffix(ContextualCleanup.charactersPerSide)) }
        self.after = after.map { String($0.prefix(ContextualCleanup.charactersPerSide)) }
    }
}


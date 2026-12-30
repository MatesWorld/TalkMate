import Foundation

/// The text either side of the cursor. Read at Stop for AI Text Cleanup, and again at delivery for
/// spacing, since the cursor may move in between.
public struct DocumentContext: Codable, Equatable, Sendable {
    public let before: String?
    public let after: String?
    /// True when the full untrimmed text around the cursor (including any selected text) contained
    /// private or omitted content before the 350-character truncation. Nil otherwise so Codable and
    /// Equatable remain unchanged for ordinary text.
    public let isPrivate: Bool?

    public init(before: String?, after: String?, selection: String? = nil, isPrivate: Bool? = nil) {
        self.before = before.map { String($0.suffix(ContextualCleanup.charactersPerSide)) }
        self.after = after.map { String($0.prefix(ContextualCleanup.charactersPerSide)) }
        if let isPrivate {
            self.isPrivate = isPrivate ? true : nil
        } else {
            let rawPrivate = ContextualCleanup.isPrivate(before: before, selected: selection, after: after)
            self.isPrivate = rawPrivate ? true : nil
        }
    }
}


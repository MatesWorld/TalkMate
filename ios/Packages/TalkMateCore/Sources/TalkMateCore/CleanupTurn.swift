import Foundation

/// Reads a cleanup model's turn one token at a time, the way TextCleaner's llama.cpp loop does, so
/// every backend that runs the model stops where native TalkMate stops: at the end marker, at an
/// end-of-generation token, or once `finished` accepts the text so far (see `CleanupPipeline`).
///
/// A turn may take at most `limit + 1` tokens, where `limit` is the smaller of `replyLimit` and
/// `remaining`, the room the model's context has left after the prompt. One that takes them all
/// without stopping ran on (`replyLimit < remaining`) or ran out of context.
public struct CleanupTurnReader: Sendable {
    private var bytes: [UInt8] = []

    public init() {}

    /// The text taken so far.
    public var text: String { String(decoding: bytes, as: UTF8.self) }

    /// Takes the bytes of one token that does not end generation. Returns the finished turn once
    /// the text holds the end marker (cut before it) or `finished` accepts it.
    public mutating func take(_ piece: [UInt8], finished: (String) -> Bool) -> CleanupCompletion? {
        bytes += piece
        let text = text
        if let range = text.range(of: CleanupPrompt.endMarker) { return .finished(String(text[..<range.lowerBound])) }
        if finished(text) { return .finished(text) }
        return nil
    }

    /// The turn, once the model chose an end-of-generation token.
    public var ended: CleanupCompletion { .finished(text) }

    /// How many tokens a turn may take at most.
    public static func tokenBudget(replyLimit: Int, remaining: Int) -> Int {
        min(remaining, replyLimit) + 1
    }

    /// A turn that took its whole budget without stopping.
    public static func ranOut(replyLimit: Int, remaining: Int) -> CleanupCompletion {
        replyLimit < remaining ? .ranOn : .contextLimit
    }

    /// Reads a turn another backend generated whole: `pieces` are the bytes of every token it took
    /// that does not end generation, in order, and `endedByModel` whether an end-of-generation
    /// token came after them. `remaining` below zero means the prompt did not fit the context.
    /// Nil when the turn does not add up: it stopped early without a reason, or went past its
    /// budget, so the backend cannot be trusted.
    public static func replay(pieces: [[UInt8]], endedByModel: Bool, replyLimit: Int, remaining: Int,
                              finished: (String) -> Bool) -> CleanupCompletion? {
        guard remaining >= 0 else { return pieces.isEmpty && !endedByModel ? .contextLimit : nil }
        let budget = tokenBudget(replyLimit: replyLimit, remaining: remaining)
        guard pieces.count + (endedByModel ? 1 : 0) <= budget else { return nil }
        var reader = Self()
        for piece in pieces {
            if let done = reader.take(piece, finished: finished) { return done }
        }
        if endedByModel { return reader.ended }
        // A backend stops short of its budget only at the end marker, which `take` has found, or
        // because `finished` accepted the text there; anything else is not a turn.
        return pieces.count == budget ? ranOut(replyLimit: replyLimit, remaining: remaining) : nil
    }
}

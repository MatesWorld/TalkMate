import Testing
@testable import TalkMateCore

private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }
private func never(_: String) -> Bool { false }

@Test func aTurnStopsAtTheEndMarkerAndCutsIt() {
    var reader = CleanupTurnReader()
    #expect(reader.take(bytes("Hello"), finished: never) == nil)
    #expect(reader.take(bytes(" there<|im"), finished: never) == nil)
    #expect(reader.take(bytes("_end|>\n"), finished: never) == .finished("Hello there"))
}

@Test func aTurnStopsOnceFinishedAcceptsTheText() {
    var reader = CleanupTurnReader()
    let finished: (String) -> Bool = { $0.hasSuffix("two") }
    #expect(reader.take(bytes("one "), finished: finished) == nil)
    #expect(reader.take(bytes("two"), finished: finished) == .finished("one two"))
}

@Test func aTurnThatRanOutSaysWhy() {
    #expect(CleanupTurnReader.tokenBudget(replyLimit: 10, remaining: 100) == 11)
    #expect(CleanupTurnReader.tokenBudget(replyLimit: 10, remaining: 4) == 5)
    #expect(CleanupTurnReader.ranOut(replyLimit: 10, remaining: 100) == .ranOn)
    #expect(CleanupTurnReader.ranOut(replyLimit: 10, remaining: 10) == .contextLimit)
}

@Test func aReplayedTurnEndsWhereTheNativeLoopEnds() {
    let pieces = ["A", " cat", " sat", "<|im_end|>"].map(bytes)
    // The end marker, the model's end-of-generation token, and `finished`.
    #expect(CleanupTurnReader.replay(pieces: pieces, endedByModel: false, replyLimit: 10, remaining: 100, finished: never) == .finished("A cat sat"))
    #expect(CleanupTurnReader.replay(pieces: Array(pieces.prefix(3)), endedByModel: true, replyLimit: 10, remaining: 100, finished: never)
        == .finished("A cat sat"))
    // Pieces past the point `finished` accepts, as a backend that cannot ask it runs on, are dropped.
    #expect(CleanupTurnReader.replay(pieces: pieces, endedByModel: false, replyLimit: 10, remaining: 100,
                                     finished: { $0 == "A cat" }) == .finished("A cat"))
    // A whole budget without a stop ran on, or out of context.
    let run = Array(repeating: bytes("a"), count: 4)
    #expect(CleanupTurnReader.replay(pieces: run, endedByModel: false, replyLimit: 3, remaining: 100, finished: never) == .ranOn)
    #expect(CleanupTurnReader.replay(pieces: run, endedByModel: false, replyLimit: 3, remaining: 3, finished: never) == .contextLimit)
    // A prompt that did not fit the context.
    #expect(CleanupTurnReader.replay(pieces: [], endedByModel: false, replyLimit: 3, remaining: -1, finished: never) == .contextLimit)
}

@Test func aReplayedTurnThatDoesNotAddUpIsRefused() {
    // Stopped short with no reason, or went past its budget.
    #expect(CleanupTurnReader.replay(pieces: [bytes("a")], endedByModel: false, replyLimit: 3, remaining: 100, finished: never) == nil)
    let over = Array(repeating: bytes("a"), count: 5)
    #expect(CleanupTurnReader.replay(pieces: over, endedByModel: false, replyLimit: 3, remaining: 100, finished: never) == nil)
    #expect(CleanupTurnReader.replay(pieces: Array(over.prefix(4)), endedByModel: true, replyLimit: 3, remaining: 100, finished: never) == nil)
    #expect(CleanupTurnReader.replay(pieces: [bytes("a")], endedByModel: false, replyLimit: 3, remaining: -1, finished: never) == nil)
}

import Testing
@testable import TalkMateCore

private let second = SpeechWindow.sampleRate

/// Constant speech-level audio with silence over `quiet`.
private func audio(seconds: Double, quiet: Range<Int>? = nil) -> [Float] {
    (0..<Int(seconds * Double(second))).map { quiet?.contains($0) == true ? 0 : 0.3 }
}

@Test func shortRecordingsAreOneWindow() {
    #expect(SpeechWindow.cut(audio(seconds: 15)[...]) == nil)
}

@Test func cutLandsInThePause() {
    let pause = 9 * second..<9 * second + 4_000
    let cut = SpeechWindow.cut(audio(seconds: 40, quiet: pause)[...])
    #expect(cut.map(pause.contains) == true)
}

@Test func cutLeavesRoomForTheLookahead() {
    // Quietest after 11 seconds, where a cut would leave no room for the 3 seconds that follow it.
    let cut = try! #require(SpeechWindow.cut(audio(seconds: 40, quiet: 12 * second..<13 * second)[...]))
    #expect(cut <= 11 * second)
}

@Test func cutIsAnIndexOfTheSlice() {
    let samples = audio(seconds: 60, quiet: 27 * second..<27 * second + 4_000)
    let rest = samples[(18 * second)...]
    let cut = try! #require(SpeechWindow.cut(rest))
    #expect((27 * second..<27 * second + 4_000).contains(cut))
}

@Test func lookaheadIsTheWindowAndThreeSecondsMore() {
    let rest = audio(seconds: 60)[(18 * second)...]
    #expect(SpeechWindow.lookahead(rest, cut: 27 * second).indices == 18 * second..<30 * second)
}

@Test func cohereDecodesUpTo35SecondsInOnePass() {
    #expect(SpeechWindow.bounds(for: .cohereNano) == SpeechWindow.cohere)
    #expect(SpeechWindow.bounds(for: .cohere) == SpeechWindow.cohere)
    #expect(SpeechWindow.bounds(for: .balanced) == SpeechWindow.parakeet)
    #expect(SpeechWindow.bounds(for: nil) == SpeechWindow.parakeet)
    // A 22.8 s or 35 s recording stays one pass for Cohere instead of splitting at 15 s.
    #expect(SpeechWindow.cut(audio(seconds: 22.8)[...], bounds: .cohere) == nil)
    #expect(SpeechWindow.cut(audio(seconds: 35)[...], bounds: .cohere) == nil)
    // Longer audio cuts in the quietest pause between 25 s and 31 s, leaving room for 3 s lookahead.
    let pause = 28 * second..<28 * second + 4_000
    let cut = SpeechWindow.cut(audio(seconds: 40, quiet: pause)[...], bounds: .cohere)
    #expect(cut.map(pause.contains) == true)
    let lateCut = try! #require(SpeechWindow.cut(audio(seconds: 40, quiet: 33 * second..<34 * second)[...], bounds: .cohere))
    #expect(lateCut <= 31 * second)
}

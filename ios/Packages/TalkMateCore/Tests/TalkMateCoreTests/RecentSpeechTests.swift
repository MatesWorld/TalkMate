import Foundation
import Testing
@testable import TalkMateCore

private let rate = SpeechWindow.sampleRate
private func tone(_ seconds: Double, level: Float = 0.3) -> [Float] {
    (0..<Int(seconds * Double(rate))).map { level * sin(Float($0) * 0.05) }
}
private func padded(_ speech: [Float]) -> [Float] {
    let silence = [Float](repeating: 0, count: rate / 2)
    return silence + speech + silence
}

@Test func recentSpeechKeepsTheLastSixSecondsWithoutSilence() throws {
    var recent = RecentSpeech()
    #expect(recent.leadIn() == nil)
    recent.remember([Float](repeating: 0, count: rate))
    #expect(recent.leadIn() == nil)
    recent.remember(padded(tone(1)))
    let first = try #require(recent.leadIn())
    // The tone with its 100 ms margins, then the pause before the new word.
    let speech = rate * 12 / 10
    #expect(first.audio.count == speech + rate)
    #expect(first.audio[speech...].allSatisfy { $0 == 0 })
    #expect(first.keepFrom == 1.7)
    // The newest speech is what stays.
    recent.remember(padded(tone(5, level: 0.05) + tone(5, level: 0.5)))
    let full = try #require(recent.leadIn())
    #expect(full.audio.count == rate * 7)
    #expect(full.audio[..<(rate / 2)].map(abs).max()! < 0.06)
    #expect(full.audio[(rate * 2)..<(rate * 3)].map(abs).max()! > 0.4)
}

@Test func savedRecentSpeechRestoresItsLastSixSeconds() {
    var recent = RecentSpeech()
    recent.remember(padded(tone(2)))
    #expect(RecentSpeech(samples: recent.samples).leadIn() == recent.leadIn())
    let long = tone(8)
    #expect(RecentSpeech(samples: long).samples == Array(long.suffix(rate * 6)))
    #expect(RecentSpeech(samples: [0.1, .nan]).leadIn() == nil)
}

@Test func onlyWordsStartingInTheRecordingAreKept() {
    let tokens: [(text: String, start: TimeInterval)] = [(" hello", 0.5), (" wor", 1.4), ("ld", 1.6), (" six", 2.0), ("ty", 2.1)]
    #expect(RecentSpeech.keptText(tokens: tokens, from: 2) == "sixty")
    // A word is kept or dropped whole, by where it starts.
    #expect(RecentSpeech.keptText(tokens: tokens, from: 1.5) == "sixty")
    #expect(RecentSpeech.keptText(tokens: tokens, from: 3) == "")
    #expect(RecentSpeech.keptText(tokens: [], from: 0) == "")
    // A word right at the start belongs to the recording, despite rounding.
    #expect(RecentSpeech.keptText(tokens: [(" six", 1.9995)], from: 2) == "six")
    #expect(RecentSpeech.keptText(tokens: [(" hi", 0.5), ("▁six", 2)], from: 2) == "six")
}

@Test func wordsAfterRecentSpeechReadLikeARecordingAlone() {
    #expect(RecentSpeech.standalone(" six,", vocabulary: []) == "Six.")
    #expect(RecentSpeech.standalone("Nine.", vocabulary: []) == "Nine.")
    #expect(RecentSpeech.standalone("iPhone", vocabulary: []) == "iPhone")
    #expect(RecentSpeech.standalone("npm install", vocabulary: [VocabularyTerm("npm")]) == "npm install")
}

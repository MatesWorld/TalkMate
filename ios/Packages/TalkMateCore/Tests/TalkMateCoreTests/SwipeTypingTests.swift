import CoreGraphics
import Foundation
import Testing
@testable import TalkMateCore

/// An upright iPhone's letter keys: 39-point pitch, 54-point rows, Apple's row stagger.
private let keys: TypingDecoder.Keys = {
    var centres: [Character: CGPoint] = [:]
    for (row, letters) in ["qwertyuiop", "asdfghjkl", "zxcvbnm"].enumerated() {
        for (column, letter) in letters.enumerated() {
            centres[letter] = CGPoint(x: (CGFloat(column) + [0.5, 1.0, 2.0][row]) * 39, y: (CGFloat(row) + 0.5) * 54)
        }
    }
    return TypingDecoder.Keys(centres: centres, pitch: CGSize(width: 39, height: 54), bottomRowY: 2.5 * 54)
}()

/// A finger's path through `word`'s keys, a few points between each, wobbling off the centres.
private func path(_ word: String, wobble: CGFloat = 4) -> [CGPoint] {
    let stops = word.lowercased().filter(\.isLetter).compactMap { keys.centres[$0] }
    var points: [CGPoint] = []
    for (index, (a, b)) in zip(stops, stops.dropFirst()).enumerated() {
        for step in 0..<6 {
            let t = CGFloat(step) / 6
            let side: CGFloat = (index + step).isMultiple(of: 2) ? wobble : -wobble
            points.append(CGPoint(x: a.x + (b.x - a.x) * t + side, y: a.y + (b.y - a.y) * t - side / 2))
        }
    }
    if let last = stops.last { points.append(last) }
    return points
}

private func decoder(ownWords: [String] = []) throws -> SwipeDecoder {
    SwipeDecoder(model: try #require(TypingModel.english), ownWords: ownWords)
}

@Test func swipeReadsPathsWithTheTypingModel() throws {
    let decoder = try decoder()
    for word in ["hello", "world", "keyboard", "thanks", "tomorrow", "please", "meeting", "morning"] {
        #expect(decoder.decode(path(word), keys: keys).first?.text == word, "\(word): \(decoder.decode(path(word), keys: keys))")
    }
    // A tap, no path, or a path off the keys reads as nothing.
    let e = try #require(keys.centres["e"])
    #expect(decoder.decode([e, CGPoint(x: e.x + 3, y: e.y)], keys: keys).isEmpty)
    #expect(decoder.decode([], keys: keys).isEmpty)
    #expect(decoder.decode([CGPoint(x: CGFloat.nan, y: 0), e], keys: keys).isEmpty)
}

@Test func swipeReadsContractionsTheWordBeforeAndTheUsersWords() throws {
    let plain = try decoder()
    let decoder = try decoder(ownWords: ["Ziri"])
    #expect(decoder.decode(path("im"), keys: keys).first?.text == "I'm")
    #expect(decoder.decode(path("dont"), keys: keys).first?.text == "don't")
    // The same path through G, O and D: the word before chooses.
    #expect(decoder.decode(path("god"), keys: keys, previous: "my").first?.text == "god")
    #expect(decoder.decode(path("god"), keys: keys, previous: "very").first?.text == "good")
    #expect(decoder.decode(path("ziri"), keys: keys).first?.text == "Ziri")
    #expect(!plain.decode(path("ziri"), keys: keys).contains { $0.text.lowercased() == "ziri" })
    // One of the user's words the model also has is read once, as the user spells it.
    let bell = SwipeDecoder(model: try #require(TypingModel.english), ownWords: ["Bell"]).decode(path("bell"), keys: keys).map(\.text)
    #expect(bell.first == "Bell" && !bell.contains("bell"))
}

@Test func swipeNeverReadsBlockedWords() throws {
    let decoder = try decoder()
    for word in ["fuck", "duck", "shit", "shut"] {
        #expect(!decoder.decode(path(word), keys: keys, limit: 8).contains { TypingDecoder.isBlocked($0.text) }, "\(word)")
    }
}

@Test func aSwipedWordSpacesLikeApplesKeyboard() {
    #expect(SwipeSpacing.needsSpace(before: "hello"))
    #expect(!SwipeSpacing.needsSpace(before: nil) && !SwipeSpacing.needsSpace(before: ""))
    #expect(!SwipeSpacing.needsSpace(before: "hello ") && !SwipeSpacing.needsSpace(before: "line\n"))
    #expect(!SwipeSpacing.needsSpace(before: "(") && !SwipeSpacing.needsSpace(before: "@"))
    #expect(!SwipeSpacing.needsSpace(before: "say \"") && SwipeSpacing.needsSpace(before: "said\""))
    // After a swiped word, closing marks go against it; anything else starts the next word.
    for mark in [",", ".", "!", "?", ")", "'", "-"] { #expect(SwipeSpacing.joins(mark)) }
    for text in ["w", "(", "\"", "1", "@"] { #expect(!SwipeSpacing.joins(text)) }
}

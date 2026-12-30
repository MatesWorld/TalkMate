import CoreGraphics
import Foundation
import Testing
@testable import TalkMateCore

/// A letters page laid out like an upright iPhone (39-point pitch, 54-point rows) or, with
/// `stagger`, another keyboard's rows. Keycaps are 6 points narrower than their touch areas.
func qwertyLayout(stagger: [CGFloat] = [0.5, 1.0, 2.0], pitch: CGSize = CGSize(width: 39, height: 54),
                    context: String = "phone", includeSpace: Bool = true) -> LetterLayout {
    var keys: [LetterKey] = []
    for (row, letters) in ["qwertyuiop", "asdfghjkl", "zxcvbnm"].enumerated() {
        for (column, letter) in letters.enumerated() {
            let centre = CGPoint(x: (CGFloat(column) + stagger[row]) * pitch.width, y: (CGFloat(row) + 0.5) * pitch.height)
            let hit = CGRect(x: centre.x - pitch.width / 2, y: centre.y - pitch.height / 2, width: pitch.width, height: pitch.height)
            keys.append(LetterKey(letter: letter, cap: hit.insetBy(dx: 3, dy: 5.5), hitArea: hit, row: row))
        }
    }
    let space = CGRect(x: 2.5 * pitch.width, y: 3 * pitch.height + 5.5, width: 5 * pitch.width, height: pitch.height - 11)
    return LetterLayout(keys: keys, space: includeSpace ? space : nil, context: context)
}

/// Taps at each letter's keycap centre, `nudges` moving one by a share of the pitch (x, y).
func tapPoints(_ letters: String, on layout: LetterLayout, nudges: [Int: (CGFloat, CGFloat)] = [:]) -> [CGPoint] {
    let pitch = layout.pitch
    return letters.enumerated().map { index, letter in
        let cap = layout.keys.first { $0.letter == letter }!.cap
        let nudge = nudges[index] ?? (0, 0)
        return CGPoint(x: cap.midX + nudge.0 * pitch.width, y: cap.midY + nudge.1 * pitch.height)
    }
}

private func decide(_ typed: String, nudges: [Int: (CGFloat, CGFloat)] = [:], after previous: String? = nil,
                    valid: Bool = false, layout: LetterLayout = qwertyLayout(), decoder: TypingDecoder? = nil) throws -> TypingDecoder.Decision? {
    let model = try #require(TypingModel.english)
    let decoder = decoder ?? TypingDecoder(model: model)
    return decoder.decide(taps: tapPoints(typed, on: layout, nudges: nudges), typed: typed, previous: previous,
                          literalIsValid: valid, keys: TypingDecoder.Keys(layout: layout))
}

@Test func spatialAutocorrectFixesSlipsByWhereTheTapsLanded() throws {
    // A finger on a neighbouring key, swapped letters, and an apostrophe never typed.
    #expect(try decide("thw", nudges: [2: (0.3, 0)])?.replacement == "the")
    #expect(try decide("hrllo", nudges: [1: (-0.3, 0)])?.replacement == "hello")
    #expect(try decide("teh")?.replacement == "the")
    #expect(try decide("dont")?.replacement == "don't")
    // The user's own words are read too, as they spell them.
    let model = try #require(TypingModel.english)
    var decoder = TypingDecoder(model: model)
    #expect(try decide("zuri", decoder: decoder)?.replacement != "Ziri")
    decoder.userWords = TypingDecoder.UserWords(["Ziri"], model: model)
    #expect(try decide("zuri", decoder: decoder)?.replacement == "Ziri")
    // Taps that don't match the word, or a letter the model lacks, give no reading.
    #expect(model.contains("hello") && !model.contains("hrllo"))
    let keys = TypingDecoder.Keys(layout: qwertyLayout())
    #expect(decoder.decide(taps: [.zero], typed: "ab", previous: nil, literalIsValid: false, keys: keys) == nil)
    #expect(decoder.decide(taps: [.zero, .zero], typed: "a1", previous: nil, literalIsValid: false, keys: keys) == nil)
}

@Test func slursAndSwearWordsAreNeverReadingsButStillWords() throws {
    let model = try #require(TypingModel.english)
    #expect(try decide("fuvk", nudges: [2: (-0.4, 0)])?.replacement == "fuck")
    var decoder = TypingDecoder(model: model)
    decoder.neverSuggest = TypingDecoder.NeverSuggest(TypingDecoder.blocked, model: model)
    let blocked = try #require(try decide("fuvk", nudges: [2: (-0.4, 0)], decoder: decoder))
    #expect(blocked.replacement != "fuck" && !blocked.readings.contains { $0.text == "fuck" })
    // Typed in full, it is still read as the word it is.
    #expect(try decide("fuck", valid: true, decoder: decoder)?.replacement == nil)
    #expect(TypingDecoder.isBlocked("Fuck") && TypingDecoder.isBlocked("job", after: "blow") && !TypingDecoder.isBlocked("job"))
    // The word before is found whether or not a space follows the word.
    #expect(TypingDecoder.previousWord("blow jbo", word: "jbo") == "blow")
    #expect(TypingDecoder.previousWord("blow jbo ", word: "jbo") == "blow")
}

@Test func aSpaceTapJoinsWordsOnlyAtTheBarsTopEdge() throws {
    let layout = qwertyLayout(), keys = TypingDecoder.Keys(layout: layout)
    let decoder = TypingDecoder(model: try #require(TypingModel.english))
    let bar = try #require(layout.space), c = try #require(keys.centres["c"])
    func merge(_ first: String, _ second: String, depth: CGFloat) -> String? {
        decoder.merge(first: first, firstTaps: tapPoints(first, on: layout), space: CGPoint(x: c.x, y: bar.minY + depth * bar.height),
                      second: second, secondTaps: tapPoints(second, on: layout), previous: "the",
                      firstIsValid: true, secondIsValid: true, keys: keys)
    }
    #expect(merge("deli", "ate", depth: 0) == "delicate")
    #expect(merge("deli", "ate", depth: 0.5) == nil)
    // A tap at the edge still separates two words that make no longer one.
    #expect(merge("red", "car", depth: 0) == nil)
}

@Test func wordsRunTogetherAreReadWithASlip() throws {
    #expect(try decide("specialchsracter")?.replacement == "special character")
    #expect(try decide("seeyoutomorrow")?.replacement == "see you tomorrow")
}

@Test func spatialAutocorrectFindsAMissedSpace() throws {
    #expect(try decide("thecar")?.replacement == "the car")
    // A tap on the bottom row's upper half, above the space bar, read as the space it missed.
    #expect(try decide("ofbthe")?.replacement == "of the")
}

@Test func theWordBeforeChoosesBetweenReadings() throws {
    // The same tap, high on K between I and O.
    let high = [0: (CGFloat(0), CGFloat(-0.45))]
    #expect(try decide("kn", nudges: high, after: "depends")?.replacement == "on")
    #expect(try decide("kn", nudges: high, after: "interested")?.replacement == "in")
    #expect(try decide("uf", nudges: [0: (0.45, 0)], after: "what")?.replacement == "if")
    // "Of" typed in full is a word: after "what" the model still rates it above "if".
    #expect(try decide("of", nudges: [0: (-0.49, 0)], after: "what", valid: true)?.replacement == nil)
}

@Test func aRealWordIsReplacedOnlyByAMuchBetterReading() throws {
    // "Car" is offered for taps that lean from T toward R, but a word as typed stays.
    let leaning = try #require(try decide("cat", nudges: [2: (-0.45, 0)], after: "the", valid: true))
    #expect(leaning.replacement == nil)
    #expect(leaning.readings.map(\.text) == ["car"])
    // The same letters as a non-word clear the smaller margin.
    #expect(try decide("tge")?.replacement == "the")
}

@Test func iPadKeysReadTapsFromTheirOwnFrames() throws {
    // An iPad's rows are staggered differently from an iPhone's, on a larger pitch.
    let pad = qwertyLayout(stagger: [1.0, 1.3, 1.8], pitch: CGSize(width: 66, height: 73.5), context: "pad")
    #expect(pad.pitch == CGSize(width: 66, height: 73.5))
    #expect(try decide("thw", nudges: [2: (0.3, 0)], layout: pad)?.replacement == "the")
    #expect(try decide("kn", nudges: [0: (0, -0.45)], after: "depends", layout: pad)?.replacement == "on")
    // Each keyboard learns its own aims.
    let phoneKey = try #require(AdaptiveTouchGeometry(layout: qwertyLayout())).key
    let padKey = try #require(AdaptiveTouchGeometry(layout: pad)).key
    #expect(phoneKey != padKey)
}

// MARK: Dynamic hit targets

@Test func aLikelierNextLetterClaimsATapNearItsBorder() throws {
    let model = try #require(TypingModel.english)
    let keys = qwertyLayout()
    func area(_ letter: Character) -> CGRect { keys.keys.first { $0.letter == letter }!.hitArea }
    func typed(_ point: CGPoint, on under: Character, after prefix: String) -> Character {
        LetterHitTargets.letter(at: point, under: under, layout: keys) { model.nextLetters(after: prefix) }
    }
    // Just inside D's top edge, under E.
    let d = area("d")
    let high = CGPoint(x: d.minX + 10, y: d.minY + 2)
    #expect(typed(high, on: "d", after: "th") == "e")
    // The middle of a key always types it, and so does a tap beyond the neighbour's reach.
    #expect(typed(CGPoint(x: d.midX, y: d.midY), on: "d", after: "th") == "d")
    #expect(typed(CGPoint(x: d.minX + 10, y: d.minY + LetterHitTargets.reach + 1), on: "d", after: "th") == "d")
    // The same tap stays D where D is the likelier letter, and where no word says which is.
    #expect(typed(high, on: "d", after: "ha") == "d")
    #expect(typed(high, on: "d", after: "qzx") == "d")
    // Across a row: after "q", a tap just inside I types U.
    let i = area("i")
    #expect(typed(CGPoint(x: i.minX + 2, y: i.midY), on: "i", after: "q") == "u")
    // The text is read only for a tap near a border.
    var asked = false
    let centre = LetterHitTargets.letter(at: CGPoint(x: d.midX, y: d.midY), under: "d", layout: keys) {
        asked = true
        return nil
    }
    #expect(centre == "d" && !asked)
}

@Test func nextLettersAddUpTheWordsThatContinueAPrefix() throws {
    let model = try #require(TypingModel.english)
    let afterTh = try #require(model.nextLetters(after: "Th"))
    #expect(afterTh["e"]! > afterTh["a"]! && afterTh["d"] == nil)
    // An apostrophe is never a letter key's to claim.
    let afterDon = try #require(model.nextLetters(after: "don"))
    #expect(afterDon["e"] != nil && afterDon["'"] == nil)
    let starts = try #require(model.nextLetters(after: ""))
    #expect(starts["t"]! > starts["x"]!)
    #expect(model.nextLetters(after: "qzx") == nil && model.nextLetters(after: "caf\u{E9}") == nil)
}

@Test func personalCentresClaimATapOnlyNearABorder() {
    let keys = qwertyLayout()
    let d = keys.keys.first { $0.letter == "d" }!.hitArea
    let high = CGPoint(x: d.minX + 10, y: d.minY + 3)
    func typed(_ point: CGPoint, _ offsets: [Character: CGVector]) -> Character {
        LetterHitTargets.letter(at: point, under: "d", layout: keys, personal: offsets) { nil }
    }
    func offsets(_ dy: CGFloat) -> [Character: CGVector] {
        Dictionary(uniqueKeysWithValues: keys.keys.map { ($0.letter, CGVector(dx: 0, dy: dy * keys.pitch.height)) })
    }
    // A thumb that lands a third of a row low: a tap just under E's key was meant for E.
    #expect(typed(high, offsets(0.3)) == "e")
    #expect(typed(CGPoint(x: d.midX, y: d.midY), offsets(0.3)) == "d")
    // No profile, or centres that sit where the keys are, move nothing.
    #expect(typed(high, [:]) == "d")
    #expect(typed(high, offsets(0)) == "d")
    // The same in a staggered corner, nearer a neighbour's centre than its own.
    #expect(typed(CGPoint(x: d.minX + 1, y: d.minY + 1), offsets(0)) == "d")
}

@Test func aClaimedTapDoesNotShowWhereItsKeyIsAimedFor() throws {
    let point = CGPoint(x: 100, y: 60)
    let plain = try #require(KeyTap(letter: "e", point: point, down: point, slid: false))
    let claimed = try #require(KeyTap(letter: "e", point: point, down: point, slid: false, claimed: true))
    let slid = try #require(KeyTap(letter: "e", point: point, down: point, slid: true))
    #expect(plain.showsAim && !claimed.showsAim && !slid.showsAim)
}

// MARK: Adaptive touch

private let phone = qwertyLayout()

/// Adaptive touch on the iPhone layout, with its own clock.
private final class Typist {
    let touch: AdaptiveTouch
    var clock: TimeInterval = 1000

    init(_ touch: AdaptiveTouch = AdaptiveTouch()) {
        self.touch = touch
        touch.sync(phone)
    }

    var accepted: Int { touch.summary.taps }

    /// Taps `word`, each `shift` keycaps right of its key's centre.
    func tap(_ word: String, shift: CGFloat = 0, slid: Bool = false) {
        for letter in word {
            let cap = phone.keys.first { $0.letter == letter }!.cap
            touch.typed(letter, down: CGPoint(x: cap.midX + shift * cap.width, y: cap.midY), slid: slid, now: clock)
        }
    }

    /// Taps `word`, then ends it with a space after `before`.
    func type(_ word: String, shift: CGFloat = 0, slid: Bool = false, corrected: String? = nil, before: String) {
        tap(word, shift: shift, slid: slid)
        clock += 1
        touch.finish(token: word, corrected: corrected, before: before + word, now: clock)
    }

    /// Words typed over `sessions` keyboard sessions.
    func teach(shift: CGFloat, sessions: Int, words: Int) {
        let text = ["the", "quick", "brown", "fox", "jumps", "over", "lazy", "dog"]
        for _ in 0..<sessions {
            touch.beginSession()
            var before = ""
            for i in 0..<words {
                type(text[i % text.count], shift: shift, before: before)
                before = String((before + text[i % text.count] + " ").suffix(100))
            }
        }
    }
}

@Test func adaptiveTouchLearnsOnlyFromTapsWithEvidence() {
    let t = Typist()
    // A word teaches once the next word shows it stood.
    t.type("the", before: "")
    #expect(t.accepted == 0)
    t.type("cat", before: "the ")
    #expect(t.accepted == 3)
    // An autocorrection left in place teaches nothing.
    t.type("thw", corrected: "the", before: "the cat ")
    t.type("dog", before: "the cat the ")
    #expect(t.accepted == 6) // "cat" only
    // A slide onto a key says nothing about where the finger aimed.
    t.type("sat", slid: true, before: "the cat the dog ")
    t.type("on", before: "the cat the dog sat ")
    #expect(t.accepted == 9) // "dog" only
    // The host changed the text: the word waiting is dropped.
    t.touch.hostChanged(before: "something else ")
    t.type("it", before: "something else ")
    #expect(t.accepted == 9)
    // A word waits at most 30 seconds.
    t.clock += 31
    t.type("now", before: "something else it ")
    #expect(t.accepted == 9)
}

@Test func anUndoneAutocorrectionTeachesEvenWhenTheHostReportsTheKeyboardsEdits() {
    let t = Typist()
    t.type("thw", corrected: "the", before: "")
    // Some apps report the keyboard's own edit: the correction is still where it was put.
    t.touch.hostChanged(before: "the ")
    t.touch.undone(original: "thw")
    t.touch.finish(token: "thw", before: "thw", now: t.clock)
    t.type("go", before: "thw ")
    #expect(t.touch.model.contexts.contains { $0.strong == 3 })
}

@Test func adaptiveTouchLearnsFromUndoPicksAndRetypes() {
    let t = Typist()
    // Undoing an autocorrection keeps the word as typed: strong evidence for its taps.
    t.type("thw", corrected: "the", before: "")
    t.touch.undone(original: "thw")
    t.touch.finish(token: "thw", before: "thw", now: t.clock)
    t.type("go", before: "thw ")
    #expect(t.touch.model.contexts.contains { $0.strong == 3 })
    // A picked suggestion of the same length labels each tap with the letter it became.
    t.tap("thw")
    t.touch.picked(token: "thw", replacement: "the", overCorrection: false, before: "thw go thw", now: t.clock)
    t.type("ok", before: "thw go the ")
    #expect(t.touch.model.contexts.contains { $0.picked == 3 })
    // An erased W retyped as E teaches that the W tap meant E.
    t.tap("thw")
    t.touch.willDelete(before: "thw")
    t.tap("e")
    t.touch.finish(token: "the", before: "the", now: t.clock)
    t.type("is", before: "the ")
    #expect(t.touch.model.contexts.contains { $0.strong == 4 })
}

@Test func adaptiveTouchIsUsedOnlyWithEnoughEvidenceAndWhileItFits() throws {
    let t = Typist()
    // Hundreds of taps in one session are not enough.
    t.teach(shift: 0.25, sessions: 1, words: 200)
    #expect(t.accepted >= AdaptiveTouchModel.activeTaps)
    #expect(!t.touch.isActive && t.touch.offsets(for: phone).isEmpty)
    // Over three sessions they are: centres move right, toward where this user lands.
    t.teach(shift: 0.25, sessions: 2, words: 60)
    #expect(t.touch.isActive)
    let original = try #require(t.touch.offsets(for: phone)["e"]?.dx)
    #expect(original > 3)
    // Same profile, slightly wider keycaps. The learned fraction must scale with them.
    let wider = qwertyLayout(pitch: CGSize(width: 39.25, height: 54))
    let resized = try #require(t.touch.offsets(for: wider)["e"]?.dx)
    #expect(abs(resized - original * 33.25 / 33) < 0.0001)
    #expect(t.touch.offsets(for: phone)["e"]?.dx == original)
    // A new grip that lands left of centre stops fitting, and the stock centres return.
    t.teach(shift: -0.25, sessions: 1, words: 30)
    #expect(!t.touch.isActive && t.touch.offsets(for: phone).isEmpty)
}

@Test func personalCentresNeverMakeACorrectionTheStockOnesWouldNot() throws {
    let model = try #require(TypingModel.english)
    let decoder = TypingDecoder(model: model)
    let stock = TypingDecoder.Keys(layout: phone)
    let typed = tapPoints("cat", on: phone, nudges: [2: (-0.45, 0)])
    // Personal centres that put R where this tap landed, and T farther right.
    let personal = TypingDecoder.Keys(layout: phone, offsets: ["r": CGVector(dx: 21.5, dy: 0), "t": CGVector(dx: 28, dy: 0)])
    let alone = decoder.decide(taps: typed, typed: "cat", previous: "the", literalIsValid: true, keys: personal)
    #expect(alone?.replacement == "car")
    let guarded = SpatialAutocorrect.decide(decoder, taps: typed, typed: "cat", previous: "the", literalIsValid: true,
                                            keys: personal, baseline: stock)
    #expect(guarded?.replacement == nil)
    #expect(guarded?.readings.first?.text == "car")
}

@Test func adaptiveTouchSavesAFixedSizeFileAndHonoursReset() throws {
    let t = Typist(AdaptiveTouch(generation: 5))
    let touch = t.touch
    t.teach(shift: 0.2, sessions: 1, words: 40)
    let data = touch.model.serialized()
    #expect(data.count == AdaptiveTouchModel.byteCount)
    #expect(AdaptiveTouchModel(data: data) == touch.model)
    var damaged = data
    damaged[100] ^= 0xFF
    #expect(AdaptiveTouchModel(data: damaged) == nil)
    // A model learned before a reset is dropped on load, and a reset drops what is in memory.
    #expect(AdaptiveTouch(model: touch.model, generation: 6).summary.taps == 0)
    #expect(touch.reset(to: 7) && touch.summary.taps == 0 && touch.model.generation == 7)
    #expect(!touch.reset(to: 7))
}

@Test func aTypedWordCandidateRequiresEveryTapToMatchItsNearestKey() throws {
    let model = try #require(TypingModel.english)
    let keys = TypingDecoder.Keys(layout: qwertyLayout())
    let proxy = RetroactiveWordRepair.ProxySnapshot(document: UUID(), rawBefore: "bilkul", after: nil, selectedText: nil, now: 0)
    let word = try #require(TypedWordCandidate(word: "bilkul", separator: " ", proxy: proxy))
    func reading(_ points: [CGPoint]) -> [KeyTap] {
        zip(word.word, points).compactMap { KeyTap(letter: String($0), point: $1, down: $1, slid: false) }
    }
    #expect(word.tapsFit(reading(tapPoints(word.word, on: qwertyLayout())), keys: keys, model: model))
    #expect(!word.tapsFit([], keys: keys, model: model))
    #expect(!word.tapsFit(reading(tapPoints(word.word, on: qwertyLayout(), nudges: [1: (0.8, 0)])), keys: keys, model: model))
    for apostrophe in ["'", "’"] {
        let spelling = "bil" + apostrophe + "kul"
        var context = proxy
        context.rawBefore = spelling
        let candidate = try #require(TypedWordCandidate(word: spelling, separator: " ", proxy: context))
        var typed: [KeyTap] = []
        for tap in reading(tapPoints(word.word, on: qwertyLayout())) {
            if typed.count == 3 { KeyTap.update(&typed, inserting: apostrophe, tap: nil) }
            KeyTap.update(&typed, inserting: String(tap.letter), tap: tap)
        }
        #expect(candidate.tapsFit(typed, keys: keys, model: model))
        KeyTap.update(&typed, inserting: "-", tap: nil)
        #expect(typed.isEmpty)
    }
}

import CoreGraphics
import Foundation
import Testing
@testable import TalkMateCore

@Test func aTypoBecomesAFixOnlyWhenFixedTheSameWayTwice() {
    var journal = TypingJournal()
    journal.record(.picked, typed: "teh", final: "the")
    #expect(journal.learning.typos.isEmpty)
    journal.record(.picked, typed: "Teh", final: "The")
    #expect(journal.learning.typos == ["teh": "the"])
    // Fixed another way once: no longer sure.
    journal.record(.picked, typed: "teh", final: "tea")
    #expect(journal.learning.typos.isEmpty)

    // A completion is not a fix, and neither is a pair fixed both ways round.
    var other = TypingJournal()
    for _ in 0..<2 { other.record(.picked, typed: "hel", final: "hello") }
    for _ in 0..<2 { other.record(.picked, typed: "form", final: "from"); other.record(.picked, typed: "from", final: "form") }
    #expect(other.learning.typos.isEmpty)
}

@Test func apostropheChoicesAdjustContextWithoutForcingEitherSpelling() throws {
    let model = try #require(TypingModel.english)
    var journal = TypingJournal()
    func revision(_ previous: String?, _ next: String) -> String? {
        RetroactiveWordRepair.contextRevision(of: "its", previous: previous, next: next,
            startsSentence: previous == nil, model: model,
            policy: .init(apostrophePreference: journal.learning.apostrophePreference))
    }
    journal.record(.autocorrected, typed: "its", final: "it's")
    #expect(journal.learning.apostrophePreference.isEmpty)
    #expect(revision("that", "fine") == nil)
    journal.record(.picked, typed: "Its", final: "It’s")
    journal.record(.retyped, typed: "its", final: "it's")
    #expect(revision("that", "fine") == "it's")
    #expect(journal.learning.typos["its"] == nil)
    for _ in 0..<20 { journal.record(.picked, typed: "its", final: "it's") }
    #expect(revision(nil, "color") == nil)
    #expect(revision("wagged", "tail") == nil)
    #expect(revision("on", "way") == nil)
    for _ in 0..<40 { journal.record(.undone, typed: "it’s", final: "its") }
    #expect(!journal.learning.rejected.contains("its"))
    #expect(revision("that", "fine") == nil)
    #expect(revision(nil, "a") == "it's")
    #expect(RetroactiveWordRepair.pronounContraction("id", after: "think", model: model) == "I'd")
    #expect(RetroactiveWordRepair.pronounContraction("id", after: "my", model: model) == nil)
    #expect(RetroactiveWordRepair.pronounContraction("ill", after: "am", model: model) == nil)
}

@Test func aWordKeptTwiceIsNeverCorrectedAgain() {
    var journal = TypingJournal()
    journal.record(.undone, typed: "bring", final: "brb")
    #expect(journal.learning.rejected.isEmpty)
    journal.record(.keptTyped, typed: "bring", final: "BRB")
    #expect(journal.learning.rejected == ["brb"])
    // An autocorrection left in place teaches nothing.
    journal.record(.autocorrected, typed: "thw", final: "the")
    journal.record(.autocorrected, typed: "thw", final: "the")
    #expect(journal.learning.typos.isEmpty)
}

@Test func retypingTheOriginalRejectsAutocorrectInsteadOfTeachingTheReverseTypo() throws {
    var journal = TypingJournal()
    for original in ["Kal", "kal"] {
        journal.record(.autocorrected, typed: original, final: "Pal")
        #expect(!journal.isRestoring("kal"))
        journal.willErase("m")
        journal.willErase(nil)
        journal.willErase("Pal")
        journal.willErase("Pa")
        #expect(journal.isRestoring("kal"))
        journal.didFinish("kal")
        #expect(!journal.isRestoring("kal"))
        #expect(journal.corrections.last?.kind == .undone)
        #expect(journal.learning.typos.isEmpty)
        journal = try JSONDecoder().decode(TypingJournal.self, from: JSONEncoder().encode(journal))
    }
    #expect(journal.learning.rejected == ["kal"])
}

@Test func typingOverTheSelectedCorrectionCountsOnce() {
    var journal = TypingJournal()
    journal.record(.autocorrected, typed: "hai", final: "hat")
    journal.willReplaceSelection("another word")
    #expect(!journal.isRestoring("hai"))
    journal.willReplaceSelection("hat")
    #expect(journal.isRestoring("hai"))
    journal.didFinish("hai")
    journal.didFinish("hai")
    #expect(journal.corrections.last?.kind == .undone)
    #expect(journal.learning.rejected.isEmpty)
    journal.record(.keptTyped, typed: "hat", final: "Hai")
    #expect(journal.learning.rejected == ["hai"])
}

@Test func aLaterEditOfTheSameWordIsNotAnUndo() throws {
    var journal = TypingJournal()
    journal.record(.autocorrected, typed: "kal", final: "pal")
    journal.didFinish("today")
    journal.willErase("pal")
    journal.didFinish("kal")
    #expect(journal.corrections.last?.kind == .retyped)

    journal.record(.autocorrected, typed: "kal", final: "pal")
    var reopened = try JSONDecoder().decode(TypingJournal.self, from: JSONEncoder().encode(journal))
    reopened.willErase("pal")
    reopened.didFinish("kal")
    #expect(reopened.corrections.last?.kind == .retyped)
    #expect(reopened.learning.rejected.isEmpty)
}

@Test func aWordErasedAndRetypedIsAFix() {
    var journal = TypingJournal()
    for _ in 0..<2 {
        journal.willErase("recieve")
        journal.didFinish("receive")
    }
    #expect(journal.learning.typos == ["recieve": "receive"])
    // A different word typed after erasing is not a fix.
    journal.willErase("cat")
    journal.didFinish("elephant")
    #expect(journal.corrections.count == 2)
    // Only what is stored survives: never the word being erased.
    journal.willErase("secret")
    let restored = try? JSONDecoder().decode(TypingJournal.self, from: JSONEncoder().encode(journal))
    #expect(restored?.corrections == journal.corrections)
    var after = restored ?? TypingJournal()
    let retyped = after.didFinish("secrets")
    #expect(!retyped)
}

@Test func tapOffsetsMoveKeysOnlyWithEnoughTaps() {
    let cap = CGRect(x: 100, y: 0, width: 30, height: 40)
    let layout = LetterLayout(keys: [LetterKey(letter: "e", cap: cap, hitArea: cap.insetBy(dx: -4, dy: -6), row: 0)],
                              space: nil, context: "test")
    var journal = TypingJournal()
    for _ in 0..<19 { journal.recordTap("e", dx: 0.2, dy: -0.1) }
    #expect(journal.offsets(on: layout).isEmpty)
    journal.recordTap("e", dx: 0.2, dy: -0.1)
    let offset = journal.offsets(on: layout)["e"]
    // 20 taps weigh half: 0.2 keycap × 30 points × ½.
    #expect(abs((offset?.dx ?? 0) - 3) < 1e-9 && abs((offset?.dy ?? 0) + 2) < 1e-9)
    journal.recordTap("e", dx: .nan, dy: 0)
    #expect(journal.keys["e"]?.count == 20)
}

@Test func dictationLearningStopsBeforeReadingAnotherFieldOrExpiredText() {
    let document = UUID()
    let stops: [(UUID?, Bool, TimeInterval)] = [(UUID(), true, 1.0), (nil, true, 1), (document, false, 1), (document, true, 60)]
    for (id, eligible, now) in stops {
        var watch = DictationEditWatch()
        func unrelated() -> String {
            Issue.record("Read text outside the original learning window")
            return "another message"
        }
        for edited in [false, true] {
            _ = watch.willInsert("talk mate", document: document, before: "", after: "", now: 0)
            if edited {
                _ = watch.observe(document: document, eligible: true, now: 0.5, before: "TalkMate", after: "")
            }
            let edit = watch.observe(document: id, eligible: eligible, now: now, before: unrelated(), after: unrelated())
            #expect(edit?.final == (edited ? "TalkMate" : nil))
            #expect(!watch.isWatching)
        }
    }
}

@Test func selectingTextDoesNotCountAsDeletingIt() {
    var watch = DictationEditWatch()
    let document = UUID()
    _ = watch.willInsert("talk mate works", document: document, before: "", after: "", now: 0)
    _ = watch.observe(document: document, eligible: true, now: 1, selecting: true, before: "", after: " works")
    #expect(watch.isWatching)
    _ = watch.observe(document: document, eligible: true, now: 2, before: "TalkMate works", after: "")
    _ = watch.observe(document: document, eligible: true, now: 3, selecting: true, before: "TalkMate", after: "")
    #expect(watch.finish()?.final == "TalkMate works")
}

@Test func aDictationIsFollowedToWhereTheUserLeftIt() {
    let document = UUID()
    var watch = DictationEditWatch()
    #expect(watch.willInsert("talk mate works well", document: document, before: "I think ", after: " today.", now: 0) == nil)
    // The user fixes it; the context is all the keyboard sees.
    #expect(watch.observe(document: document, eligible: true, now: 5, before: "I think TalkMate", after: " works well today.") == nil)
    let edit = watch.finish()
    #expect(edit == .init(inserted: "talk mate works well", final: "TalkMate works well", startsSentence: false))
    // Left as inserted, or gone: nothing to learn.
    #expect(watch.willInsert("hello", document: document, before: "", after: "", now: 10) == nil)
    #expect(watch.observe(document: document, eligible: true, now: 11, before: "hello", after: "") == nil)
    #expect(watch.willInsert("next one", document: document, before: "hello ", after: "", now: 12) == nil)
    // A minute later it settles by itself.
    #expect(watch.observe(document: document, eligible: true, now: 20, before: "hello next onw", after: "") == nil)
    #expect(watch.observe(document: document, eligible: true, now: 80, before: "hello next onw", after: "")?.final == "next onw")
    #expect(!watch.isWatching)
    // A message sent empties the field: the next one typed is new writing, not an edit.
    #expect(watch.willInsert("talk mate is great", document: document, before: "", after: "", now: 100) == nil)
    #expect(watch.observe(document: document, eligible: true, now: 101, before: "talk mate is great", after: "") == nil)
    #expect(watch.observe(document: document, eligible: true, now: 102, before: "", after: "") == nil)
    #expect(!watch.isWatching)
}

@Test func aDictationFixMadeTwiceInAMonthJoinsPersonalVocabulary() throws {
    let edit = DictationEditWatch.Edit(inserted: "talk mate works", final: "TalkMate works", startsSentence: true)
    let correction = try #require(VocabularyLearning.correction(in: edit, vocabulary: [], shortcuts: []))
    #expect(correction.heard == "talk mate" && correction.term == "TalkMate" && correction.newTerm)
    let day: TimeInterval = 24 * 60 * 60
    let first = VocabularyLearning.due(state: "", heard: correction.heard, term: correction.term, now: Date(timeIntervalSince1970: 0))
    #expect(!first.learn)
    let second = VocabularyLearning.due(state: first.state, heard: correction.heard, term: correction.term,
                                        now: Date(timeIntervalSince1970: 29 * day))
    #expect(second.learn)
    let learned = VocabularyLearning.adding(heard: correction.heard, term: correction.term, to: [])
    #expect(learned.map(\.term) == ["TalkMate"] && learned[0].aliases == ["talk mate"] && learned[0].addedFromSuggestion)
    // Once saved, the same fix has nothing more to teach; another mishearing becomes a misspelling.
    #expect(VocabularyLearning.correction(in: edit, vocabulary: learned, shortcuts: []) == nil)
    let other = VocabularyLearning.adding(heard: "Torque Mate", term: "TalkMate", to: learned)
    #expect(other.count == 1 && other[0].aliases == ["talk mate", "torque mate"] && other[0].id == learned[0].id)
}

@Test func unfamiliarWordsNeedThreeSessionsAndSurviveKeyboardRestarts() throws {
    let original = Data(#"{"keys":{},"corrections":[]}"#.utf8)
    var journal = try JSONDecoder().decode(TypingJournal.self, from: original)
    for session in 1...3 {
        let first = journal.recordUnfamiliarWord("Bilkul")
        let duplicate = journal.recordUnfamiliarWord("bilkul")
        #expect(first && !duplicate)
        let restored = try JSONDecoder().decode(TypingJournal.self, from: JSONEncoder().encode(journal))
        #expect(restored == journal)
        journal = restored
        #expect(journal.learning.rejected.contains("bilkul") == (session == 3))
    }
    let alreadyLearned = journal.recordUnfamiliarWord("bilkul")
    #expect(!alreadyLearned)
}

@Test func unfamiliarWordCountsExpireAndStayBounded() {
    var words = RepeatedTypingWords()
    let day = Date(timeIntervalSince1970: 1000 * 86400)
    for index in 0..<300 { _ = words.record("term\(index)", at: day) }
    words.endSession()
    _ = words.record("bilkul", at: day.addingTimeInterval(86400))
    #expect(words.pending.count == 300)
    words.endSession()
    _ = words.record("bilkul", at: day.addingTimeInterval(61 * 86400))
    #expect(words.pending.count == 1)
    #expect(words.pending["bilkul"]?.sessions == 1)
    for _ in 0..<2 {
        words.endSession()
        _ = words.record("bilkul", at: day.addingTimeInterval(62 * 86400))
    }
    #expect(words.learned == ["bilkul"])
    #expect(words.pending.isEmpty)
}

@Test func aTypedWordCandidateNeedsAnUnchangedWordAndTheSameProseField() throws {
    let document = UUID()
    func proxy(_ text: String, traits: RetroactiveWordRepair.FieldTraits = .init()) -> RetroactiveWordRepair.ProxySnapshot {
        .init(document: document, rawBefore: text, after: nil, selectedText: nil, now: 1, traits: traits)
    }
    let candidate = try #require(TypedWordCandidate(word: "bilkul", separator: " ", proxy: proxy("haan bilkul")))
    #expect(!candidate.confirmed(in: proxy("haan bilkul ")))
    #expect(candidate.confirmed(in: proxy("haan bilkul hai")))
    #expect(candidate.confirmed(in: proxy("haan bilkul "), insertingNextWord: true))
    #expect(!candidate.confirmed(in: proxy("haan bilku hai")))
    #expect(!candidate.confirmed(in: proxy("haan bilkul @home")))
    let long = try #require(TypedWordCandidate(word: "bilkul", separator: "\n", proxy: proxy("a long message says bilkul")))
    #expect(long.confirmed(in: proxy("message says bilkul\nhai")))
    #expect(!long.confirmed(in: proxy("message says bilkul\n")))
    var changed = proxy("haan bilkul hai")
    changed.document = UUID()
    #expect(!candidate.confirmed(in: changed))
    changed = proxy("haan bilkul hai")
    changed.selectedText = "hai"
    #expect(!candidate.confirmed(in: changed))
    let excluded: [RetroactiveWordRepair.FieldTraits] = [
        .init(isSecure: true), .init(isPrivateOrIdentifier: true), .init(autocorrectionDisabled: true),
        .init(fieldKind: .url), .init(fieldKind: .email), .init(fieldKind: .webSearch), .init(fieldKind: .numberPad)
    ]
    for traits in excluded {
        #expect(TypedWordCandidate(word: "bilkul", separator: " ", proxy: proxy("bilkul", traits: traits)) == nil)
        #expect(!candidate.confirmed(in: proxy("haan bilkul hai", traits: traits)))
    }
    for prefix in ["@", "user.", "foo-", "/", "123"] {
        #expect(TypedWordCandidate(word: "bilkul", separator: " ", proxy: proxy(prefix + "bilkul")) == nil)
    }
    for separator in [".", "-", "/", "1"] {
        #expect(TypedWordCandidate(word: "bilkul", separator: separator, proxy: proxy("bilkul")) == nil)
    }
}

@Test func aTypedWordCandidateSkipsTyposAndKnownContractions() throws {
    func candidate(_ word: String) -> TypedWordCandidate? {
        let proxy = RetroactiveWordRepair.ProxySnapshot(document: UUID(), rawBefore: word, after: nil, selectedText: nil, now: 1)
        return TypedWordCandidate(word: word, separator: " ", proxy: proxy)
    }
    for word in ["ji", "ABC", "haaan", "abc123", "y''all", "abc'", String(repeating: "ab", count: 17)] {
        #expect(candidate(word) == nil)
    }
    for (word, guess) in [("recieve", "receive"), ("definitly", "definitely"), ("helo", "hello"), ("cafe", "café")] {
        let item = try #require(candidate(word))
        #expect(!item.isUnfamiliar(known: { _ in false }, guesses: { _ in [guess] }))
    }
    let contraction = try #require(candidate("y’all"))
    #expect(!contraction.isUnfamiliar(known: { $0 == "all" }, guesses: { _ in [] }))
    let newWord = try #require(candidate("bilkul"))
    #expect(newWord.isUnfamiliar(known: { _ in false }, guesses: { _ in ["bulk"] }))
}

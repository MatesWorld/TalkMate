import Foundation
import Testing
@testable import TalkMateCore

@Test func aliasesAreNormalized() {
    #expect(Vocabulary.normalizedAliases(["  Talk  Mate ", "talk mate", "TalkMate", "ok"], term: "TalkMate") == ["talk mate"])
}

@Test func typedMisspellingsAreSplitAndNormalized() throws {
    #expect(try Vocabulary.validateMisspellings(["Sara", " sera,  SERAH ", "sara", ""], term: "Sarah", existing: []) == ["sara", "sera", "serah"])
}

@Test func typedMisspellingsAreRefusedRatherThanDropped() {
    let validate = { (box: String) in try Vocabulary.validateMisspellings([box], term: "Sarah", existing: [VocabularyTerm("Will", aliases: ["wil"])]) }
    #expect(throws: TextValidationError.tooShort) { try validate("sa") }
    #expect(throws: TextValidationError.sameAsWord) { try validate("SARAH") }
    #expect(throws: TextValidationError.duplicate("Will")) { try validate("will") }
    #expect(throws: TextValidationError.alreadyCorrected("wil", to: "Will")) { try validate("wil") }
}

@Test func aWordCannotBeAnotherEntrysMisspelling() {
    #expect(throws: TextValidationError.alreadyCorrected("sera", to: "Sarah")) {
        try Vocabulary.validate("Sera", existing: [VocabularyTerm("Sarah", aliases: ["sera"])])
    }
}

@Test func shortcutMisspellingsLeadToOneShortcut() throws {
    let brb = VoiceShortcut(phrase: "brb", replacement: "be right back", aliases: ["bee are bee"])
    #expect(try ShortcutMisspellings.validate(["My  Linkdin", "my linkdin, linked in", ""], phrase: "my LinkedIn", others: [brb])
            == ["my linkdin", "linked in"])
    #expect(throws: TextValidationError.tooShort) { try ShortcutMisspellings.validate(["ab"], phrase: "omw", others: []) }
    #expect(throws: TextValidationError.sameAsWord) { try ShortcutMisspellings.validate(["OMW"], phrase: "omw", others: []) }
    #expect(throws: TextValidationError.alreadyCorrected("bee are bee", to: "brb")) {
        try ShortcutMisspellings.validate(["bee are bee"], phrase: "omw", others: [brb])
    }
    #expect(throws: TextValidationError.alreadyCorrected("brb", to: "brb")) {
        try ShortcutMisspellings.validate(["brb"], phrase: "omw", others: [brb])
    }
}

@Test func shortcutsSavedBeforeMisspellingsLoadWithNone() throws {
    let saved = try JSONDecoder().decode(VoiceShortcut.self, from: Data(#"{"phrase":"omw","replacement":"On my way!"}"#.utf8))
    #expect((saved.phrase, saved.replacement, saved.aliases) == ("omw", "On my way!", []))
    #expect(saved.typedVersion == nil && saved.typedPhrase == "omw")
}

@Test func typedVersionsFollowTheSpokenPhraseUntilCustomised() {
    let shared = VoiceShortcut(phrase: "running late", replacement: "Soon", typedVersion: " RUNNING  late ")
    #expect(shared.typedVersion == nil && shared.typedPhrase == "running late")
    #expect(VoiceShortcut(phrase: "omw", replacement: "On my way", typedVersion: " ").typedVersion == nil)
    let custom = VoiceShortcut(phrase: "my email", replacement: "sam@example.com", aliases: ["my mail"], typedVersion: "mag")
    #expect(VoiceShortcut.typedConflict(phrase: "mag", typedVersion: nil, others: [custom])
        == "“mag” is already used by the shortcut my email")
    #expect(VoiceShortcut.typedConflict(phrase: "other", typedVersion: "MAG", others: [custom]) != nil)
    #expect(VoiceShortcut.typedConflict(phrase: "other", typedVersion: "running late", others: [shared]) != nil)
    #expect(VoiceShortcut.typedConflict(phrase: "other", typedVersion: "my email", others: [custom]) == nil)
    #expect(VoiceShortcut.typedConflict(phrase: "other", typedVersion: "my mail", others: [custom]) == nil)
}

@Test func correctingAMisspellingNeedsOne() throws {
    #expect(throws: TextValidationError.noMisspelling) { try Vocabulary.validate("Sarah", misspellings: ["", " , "], existing: []) }
    #expect(throws: TextValidationError.noMisspelling) { try ShortcutMisspellings.validate("omw", misspellings: [""], others: []) }
    // Off, the word is saved with none.
    #expect(try Vocabulary.validate(" Sarah ", misspellings: nil, existing: []) == ("Sarah", []))
    #expect(try Vocabulary.validate("Sarah", misspellings: ["Sera", ""], existing: []) == ("Sarah", ["sera"]))
    #expect(try ShortcutMisspellings.validate(" my  email ", misspellings: nil, others: []) == ("my email", []))
}

@Test func aShortcutsPhraseIsFree() {
    let email = VoiceShortcut(phrase: "my email", replacement: "sam@example.com", aliases: ["my mail"])
    #expect(throws: TextValidationError.duplicate("my email")) {
        try ShortcutMisspellings.validate("My  Email", misspellings: nil, others: [email])
    }
    #expect(throws: TextValidationError.alreadyCorrected("my mail", to: "my email")) {
        try ShortcutMisspellings.validate("my mail", misspellings: nil, others: [email])
    }
}

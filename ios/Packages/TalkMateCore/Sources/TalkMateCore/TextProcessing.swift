import Foundation

public enum TextValidationError: Error, Equatable {
    case tooShort, empty
    /// Another entry already has this word.
    case duplicate(String)
    /// A misspelling with the same letters as its own word.
    case sameAsWord
    /// Another entry already corrects this misspelling to its word.
    case alreadyCorrected(String, to: String)
    /// Correct a misspelling is on, with every box empty.
    case noMisspelling
}

public enum Vocabulary {
    public static func validate(_ raw: String, existing: [VocabularyTerm]) throws -> String {
        let term = Vocabulary.collapsed(raw)
        guard term.count >= 3 else { throw TextValidationError.tooShort }
        try requireFree(term.lowercased(), existing: existing)
        return term
    }

    /// The word and misspellings to save from what the editor holds. `misspellings` is nil while
    /// Correct a misspelling is off, which leaves the word with none.
    public static func validate(_ raw: String, misspellings: [String]?, existing: [VocabularyTerm]) throws -> (term: String, aliases: [String]) {
        guard let misspellings else { return (try validate(raw, existing: existing), []) }
        guard misspellings.contains(where: hasSpelling) else { throw TextValidationError.noMisspelling }
        let term = try validate(raw, existing: existing)
        return (term, try validateMisspellings(misspellings, term: term, existing: existing))
    }

    /// Whether a misspelling box holds more than spaces and commas.
    static func hasSpelling(_ box: String) -> Bool {
        box.contains { !$0.isWhitespace && $0 != "," }
    }

    /// The misspellings typed into the boxes for `term`, normalized like `normalizedAliases` but
    /// refused rather than dropped when one is too short, the word itself, or taken. A comma inside
    /// a box separates two. Mirrors the desktop's `validated_aliases`.
    public static func validateMisspellings(_ boxes: [String], term: String, existing: [VocabularyTerm]) throws -> [String] {
        let typed = boxes.flatMap { $0.split(separator: ",") }
            .map { Vocabulary.collapsed(String($0)).lowercased() }
            .filter { !$0.isEmpty }
        guard typed.allSatisfy({ $0.count >= 3 }) else { throw TextValidationError.tooShort }
        guard !typed.contains(term.lowercased()) else { throw TextValidationError.sameAsWord }
        let aliases = normalizedAliases(typed, term: term)
        for alias in aliases { try requireFree(alias, existing: existing) }
        return aliases
    }

    /// Each spelling leads to exactly one word, so no other entry may hold the lowercased `spelling`
    /// as its word or a misspelling. Mirrors the desktop's `spelling_owner`.
    private static func requireFree(_ spelling: String, existing: [VocabularyTerm]) throws {
        for entry in existing {
            if entry.term.lowercased() == spelling { throw TextValidationError.duplicate(entry.term) }
            if entry.aliases.contains(spelling) { throw TextValidationError.alreadyCorrected(spelling, to: entry.term) }
        }
    }

    /// Misspellings are lowercased, de-duplicated, at least three
    /// characters, and never repeat the term itself. Mirrors the desktop's
    /// `normalized_aliases`.
    public static func normalizedAliases(_ aliases: [String], term: String) -> [String] {
        var seen: Set = [term.lowercased()]
        return aliases.map { Vocabulary.collapsed($0).lowercased() }
            .filter { $0.count >= 3 && seen.insert($0).inserted }
    }

    /// `text` with each run of whitespace as one space, and none at either end.
    static func collapsed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Shortcut misspellings, checked as the desktop's `validated_aliases` checks them: each
/// spelling leads to exactly one shortcut.
public enum ShortcutMisspellings {
    /// The misspellings typed into the boxes for `phrase`, lowercased and de-duplicated, or an error
    /// when one is too short, the phrase itself, or another shortcut's phrase or misspelling. A comma
    /// inside a box separates two.
    public static func validate(_ boxes: [String], phrase: String, others: [VoiceShortcut]) throws -> [String] {
        var seen = Set<String>()
        let typed = boxes.flatMap { $0.split(separator: ",") }
            .map { Vocabulary.collapsed(String($0)).lowercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        for misspelling in typed {
            guard misspelling.count >= 3 else { throw TextValidationError.tooShort }
            guard misspelling != phrase.lowercased() else { throw TextValidationError.sameAsWord }
            if let owner = owner(of: misspelling, in: others) {
                throw TextValidationError.alreadyCorrected(misspelling, to: owner.phrase)
            }
        }
        return typed
    }

    /// The phrase and misspellings to save from what the editor holds. `misspellings` is nil while
    /// Correct a misspelling is off, which leaves the shortcut with none.
    public static func validate(_ raw: String, misspellings: [String]?, others: [VoiceShortcut]) throws -> (phrase: String, aliases: [String]) {
        if let misspellings, !misspellings.contains(where: Vocabulary.hasSpelling) { throw TextValidationError.noMisspelling }
        let phrase = Vocabulary.collapsed(raw)
        guard !phrase.isEmpty else { throw TextValidationError.empty }
        if let owner = owner(of: phrase, in: others) {
            throw owner.phrase.lowercased() == phrase.lowercased()
                ? TextValidationError.duplicate(owner.phrase) : TextValidationError.alreadyCorrected(phrase.lowercased(), to: owner.phrase)
        }
        return (phrase, try validate(misspellings ?? [], phrase: phrase, others: others))
    }

    /// The shortcut that already uses `spelling` as its phrase or a misspelling.
    public static func owner(of spelling: String, in shortcuts: [VoiceShortcut]) -> VoiceShortcut? {
        let spelling = Vocabulary.collapsed(spelling).lowercased()
        return shortcuts.first { $0.phrase.lowercased() == spelling || $0.aliases.contains(spelling) }
    }
}

extension StringProtocol {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    func trimmingTrailing(while predicate: (Character) -> Bool) -> String {
        var end = endIndex
        while end > startIndex, predicate(self[index(before: end)]) { end = index(before: end) }
        return String(self[startIndex..<end])
    }
}

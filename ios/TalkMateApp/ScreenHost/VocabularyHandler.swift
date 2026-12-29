import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract

/// `vocabulary.*`: the user's words, and saving one as Add word and Edit word do. The checks are
/// `TalkMateCore`'s; the screens get a code and write the sentence.
@MainActor
final class VocabularyHandler {
    private let feed: ChangeFeed<Wire.Vocabulary>

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        let (coordinator, deletes) = (app.coordinator, app.deletes)
        /// The words without those that wait to be deleted.
        let terms = { coordinator.settings.vocabulary.filter { !deletes.hidden.contains(.init(.word, $0.id)) } }
        let feed = ChangeFeed(.vocabularyChanged, app) {
            Wire.Vocabulary(terms: terms().map(Self.wire))
        }
        feed.follow(coordinator.$settings)
        feed.follow(deletes.$hidden)
        self.feed = feed

        handlers.answer(.vocabularyList) { feed.value() }
        handlers.answer(.vocabularySave) { (save: Wire.VocabularySave) in
            let original = try save.originalId.map { id in
                guard let term = terms().first(where: { $0.id == id }) else { throw BridgeError.notFound }
                return term
            }
            if let shown = save.original, original.map(Self.wire) != shown { throw BridgeError.notFound }
            let checked: (term: String, aliases: [String])
            do {
                checked = try Vocabulary.validate(save.term, misspellings: save.misspellings, existing: terms().filter { $0.id != original?.id })
            } catch {
                return Wire.VocabularySaved(error: Self.problem(error))
            }
            // A word that waits to be deleted goes first, so its spellings are free. Not when the
            // edit leaves them as they were.
            if original?.term != checked.term || original?.aliases != checked.aliases { await deletes.finish(.word) }
            let word = original?.edited(term: checked.term, aliases: checked.aliases)
                ?? VocabularyTerm(checked.term, aliases: checked.aliases)
            do { try await coordinator.saveSettings { try $0.save(word, replacing: original) } }
            catch is StaleEdit { throw BridgeError.notFound }
            return Wire.VocabularySaved(error: nil)
        }
    }

    private nonisolated static func wire(_ item: VocabularyTerm) -> Wire.VocabularyTerm {
        Wire.VocabularyTerm(id: item.id, term: item.term, aliases: item.aliases, addedFromSuggestion: item.addedFromSuggestion)
    }

    private static func problem(_ error: any Error) -> Wire.VocabularyProblem {
        switch error {
        case TextValidationError.noMisspelling: .init(code: .noMisspelling)
        case TextValidationError.duplicate(let term): .init(code: .duplicate, term: term)
        case TextValidationError.sameAsWord: .init(code: .sameAsWord)
        case TextValidationError.alreadyCorrected(let misspelling, let term): .init(code: .alreadyCorrected, term: term, misspelling: misspelling)
        default: .init(code: .tooShort)
        }
    }
}

import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract

/// `shortcuts.*`: the user's Shortcuts, and saving one as Add shortcut and Edit shortcut do.
/// The checks are `TalkMateCore`'s; the screens get a code and write the sentence.
@MainActor
final class ShortcutsHandler {
    private let feed: ChangeFeed<Wire.Shortcuts>

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        let (coordinator, deletes) = (app.coordinator, app.deletes)
        /// The shortcuts without those that wait to be deleted.
        let shortcuts = { coordinator.settings.shortcuts.filter { !deletes.hidden.contains(.init(.shortcut, $0.id)) } }
        let feed = ChangeFeed(.shortcutsChanged, app) {
            Wire.Shortcuts(shortcuts: shortcuts().map(Self.wire))
        }
        feed.follow(coordinator.$settings)
        feed.follow(deletes.$hidden)
        self.feed = feed

        handlers.answer(.shortcutsList) { feed.value() }
        handlers.answer(.shortcutsSave) { (save: Wire.ShortcutSave) in
            guard !save.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BridgeError.badParams }
            let original = try save.originalId.map { id in
                guard let shortcut = shortcuts().first(where: { $0.id == id }) else { throw BridgeError.notFound }
                return shortcut
            }
            if let shown = save.original, original.map(Self.wire) != shown { throw BridgeError.notFound }
            let others = shortcuts().filter { $0.id != original?.id }
            let checked: (phrase: String, aliases: [String])
            do {
                checked = try ShortcutMisspellings.validate(save.phrase, misspellings: save.misspellings, others: others)
            } catch {
                return Wire.ShortcutSaved(error: Self.problem(error))
            }
            if let conflict = VoiceShortcut.typedConflict(phrase: checked.phrase, typedVersion: save.typedVersion, others: others) {
                return Wire.ShortcutSaved(error: .init(code: .typedConflict, message: conflict))
            }
            // A shortcut that waits to be deleted goes first, so its words are free. Not when only
            // the inserted text changes: no word is taken then.
            if original?.phrase != checked.phrase || original?.aliases != checked.aliases || original?.typedVersion != save.typedVersion {
                await deletes.finish(.shortcut)
            }
            let shortcut = original?.edited(phrase: checked.phrase, replacement: save.replacement,
                                            aliases: checked.aliases, typedVersion: save.typedVersion)
                ?? VoiceShortcut(phrase: checked.phrase, replacement: save.replacement,
                                 aliases: checked.aliases, typedVersion: save.typedVersion)
            do { try await coordinator.saveSettings { try $0.save(shortcut, replacing: original) } }
            catch is StaleEdit { throw BridgeError.notFound }
            return Wire.ShortcutSaved(error: nil)
        }
    }

    private nonisolated static func wire(_ item: VoiceShortcut) -> Wire.VoiceShortcut {
        Wire.VoiceShortcut(id: item.id, phrase: item.phrase, typedVersion: item.typedVersion, replacement: item.replacement, aliases: item.aliases)
    }

    private static func problem(_ error: any Error) -> Wire.ShortcutProblem {
        switch error {
        case TextValidationError.noMisspelling: .init(code: .noMisspelling)
        case TextValidationError.duplicate: .init(code: .duplicate)
        case TextValidationError.sameAsWord: .init(code: .sameAsWord)
        case TextValidationError.alreadyCorrected(let misspelling, let phrase): .init(code: .alreadyCorrected, phrase: phrase, misspelling: misspelling)
        default: .init(code: .tooShort)
        }
    }
}

import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract

/// `deletes.*`: delete with Undo, through the one `UndoDelete` the Swift pages share. The
/// screens give the banner's words; what each delete does is here, as in the SwiftUI screens.
@MainActor
final class DeletesHandler {
    init(_ app: BridgeApp, _ handlers: BridgeHandlers, history: HistoryHandler, models: ModelsHandler) {
        let deletes = app.deletes
        let feed = ChangeFeed(.deletesChanged, app) {
            Wire.Deletes(hidden: deletes.hidden.map(Self.wire).sorted { ($0.kind.rawValue, $0.id) < ($1.kind.rawValue, $1.id) },
                         offer: deletes.offer.map { Wire.DeleteOffer(key: Self.wire($0.key), text: $0.text) },
                         covered: !deletes.isFront(nil))
        }
        feed.follow(deletes.objectWillChange)

        handlers.answer(.deletesGet) { feed.value() }
        handlers.run(.deletesDelete) { (request: Wire.DeleteRequest) in
            guard (1...300).contains(request.text.count) else { throw BridgeError.badParams }
            let (id, text, coordinator) = (request.id, request.text, app.coordinator)
            switch request.kind {
            case .dictation:
                try await history.delete(id, text: text)
            case .clipboard:
                guard let uuid = UUID(uuidString: id) else { throw BridgeError.badParams }
                deletes.delete(.init(.clipboard, uuid.uuidString), text: text) {
                    await coordinator.deleteClipboard(uuid)
                }
            case .note:
                guard coordinator.notes.contains(where: { $0.id == id }) else { throw BridgeError.notFound }
                deletes.delete(.init(.note, id), text: text) {
                    await coordinator.deleteNote(id) ? nil : NoteEditorView.deleteFailed
                }
            case .word:
                guard let term = coordinator.settings.vocabulary.first(where: { $0.id == id }) else { throw BridgeError.notFound }
                deletes.delete(.init(.word, id), text: text) {
                    await coordinator.deleteWord(term)
                }
            case .shortcut:
                guard let shortcut = coordinator.settings.shortcuts.first(where: { $0.id == id }) else { throw BridgeError.notFound }
                deletes.delete(.init(.shortcut, id), text: text) {
                    await coordinator.deleteShortcut(shortcut)
                }
            case .model:
                guard let kind = request.modelKind else { throw BridgeError.badParams }
                try models.delete(kind, id, text: text)
            }
        }
        handlers.run(.deletesUndo) { (undo: Wire.DeleteUndo) in
            _ = deletes.keep(.init(Self.kind(undo.key.kind), undo.key.id))
        }
        handlers.run(.deletesFinish) { (request: Wire.DeleteFinish) in
            await deletes.finish(Self.kind(request.kind))
        }
        handlers.run(.deletesKeepAll) { deletes.keepAll() }
    }

    private static func wire(_ key: UndoDelete.Key) -> Wire.DeleteKey {
        let kind: Wire.DeleteKind = switch key.kind {
        case .dictation: .dictation
        case .clipboard: .clipboard
        case .note: .note
        case .shortcut: .shortcut
        case .word: .word
        case .model: .model
        }
        return Wire.DeleteKey(kind: kind, id: key.id)
    }

    private static func kind(_ kind: Wire.DeleteKind) -> UndoDelete.Kind {
        switch kind {
        case .dictation: .dictation
        case .clipboard: .clipboard
        case .note: .note
        case .shortcut: .shortcut
        case .word: .word
        case .model: .model
        }
    }
}

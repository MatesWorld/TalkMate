import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract

/// `notes.*`: the Notes list, and opening the Swift editor on a note.
@MainActor
final class NotesHandler {
    private let feed: ChangeFeed<Wire.Notes>

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        let (coordinator, deletes) = (app.coordinator, app.deletes)
        let feed = ChangeFeed(.notesChanged, app) {
            // The notes without those that wait to be deleted, newest first.
            Wire.Notes(notes: coordinator.notes.filter { !deletes.hidden.contains(.init(.note, $0.id)) }.map { note in
                let (title, preview, searchText) = NoteText.summary(note.html)
                return Wire.NoteRow(id: note.id, title: title, preview: preview, searchText: searchText, updatedAt: note.updated)
            })
        }
        feed.follow(coordinator.$notes)
        feed.follow(deletes.$hidden)
        self.feed = feed

        handlers.answer(.notesList) { feed.value() }
        handlers.run(.notesOpen) { (open: Wire.OpenNote) in
            if let id = open.id {
                guard coordinator.notes.contains(where: { $0.id == id }) else { throw BridgeError.notFound }
                app.presenter.openNote(id: id, title: nil)
            } else {
                guard (open.title?.count ?? 0) <= 200 else { throw BridgeError.badParams }
                app.presenter.openNote(id: nil, title: open.title)
            }
        }
    }
}

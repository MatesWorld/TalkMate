import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract

/// `notes.*`: the Notes list, and opening the Swift editor on a note.
@MainActor
final class NotesHandler {
    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        let (coordinator, deletes) = (app.coordinator, app.deletes)
        let summaries = NoteSummaries()
        let feed = ChangeFeed(.notesChanged, app) {
            // The notes without those that wait to be deleted, newest first.
            let notes = coordinator.notes.filter { !deletes.hidden.contains(.init(.note, $0.id)) }
            return Wire.Notes(notes: summaries.rows(notes).map { id, row in
                Wire.NoteRow(id: id, title: row.title, preview: row.preview, searchText: row.searchText, updatedAt: row.updated)
            })
        }
        feed.follow(coordinator.$notes)
        feed.follow(deletes.$hidden)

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

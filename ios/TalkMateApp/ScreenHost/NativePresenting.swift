import Foundation
import TalkMateCore

/// What the bridge handlers ask of the Swift pages and dialogs that stay native. Each opens over
/// whatever is on screen, a form sheet of the screens included. Nothing typed, pasted or scanned
/// in them is handed to JavaScript: a handler gets it here and answers only with the outcome.
@MainActor
protocol NativePresenting: AnyObject {
    func openPasteGuide()

    /// Opens Add key for `provider`. With `use`, a saved key is used for that job at once, as
    /// from a Model Picker; without, it is only saved. `APIKeys.changed` says when one was saved.
    func addAPIKey(provider: APIProvider, use: ModelKind?)

    /// Opens Connect ChatGPT, which says what is shared and signs in only if the user continues.
    /// `APIKeys.changed` says when the plan was connected.
    func connectChatGPT()

    /// Opens Add model for speech or cleanup.
    func addModel(kind: ModelKind)

    /// Shows the camera until it sees a code `accepts` takes, and gives that code's text. Nil when
    /// the user closed it. Camera access is already allowed when this is called.
    func scanCode(accepts: @escaping (String) -> Bool) async -> String?

    /// Pushes the note editor on the Notes tab: the note with `id`, or a new note, which may
    /// start with `title`.
    func openNote(id: String?, title: String?)

    /// Shows the delete dialog over everything, the tab bar included. Whether the user confirmed.
    func confirmDelete(title: String, message: String) async -> Bool
}

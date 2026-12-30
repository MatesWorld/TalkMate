import Observation
import SwiftUI
import TalkMateCore
import UIKit

/// What the Notes tab's editor is open on. A new note gets its id with its first text.
enum NoteRoute: Hashable {
    case note(String)
    case new(UUID, title: String?)
}

/// Opens the Swift pages and dialogs that stay native, for the bridge handlers. Each opens from
/// the top-most view controller, so it also comes up over a form sheet of the screens.
@MainActor
@Observable
final class NativePresenter: NativePresenting {
    /// The Notes tab's navigation: empty at the list, or the one note the editor shows.
    var notePath: [NoteRoute] = []

    @ObservationIgnored private var coordinator: DictationCoordinator?
    @ObservationIgnored private var deletes: UndoDelete?
    /// Whether a question or the scanner is open. There is one at a time: two quick taps ask once.
    @ObservationIgnored private var asking = false

    /// `ScreenHost` gives what the pages need before any surface is shown.
    func attach(coordinator: DictationCoordinator, deletes: UndoDelete) {
        self.coordinator = coordinator
        self.deletes = deletes
    }

    func addAPIKey(provider: APIProvider, use: ModelKind?) {
        let sheet = Sheet()
        open(sheet) {
            // The page was made for a navigation bar: its title, and Cancel where Back was.
            NavigationStack {
                AddAPIKeyView(provider: provider, kind: use)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { sheet.shown = false } } }
            }
        }
    }

    func connectChatGPT() {
        let sheet = Sheet()
        open(sheet) { ChatGPTConnectView { sheet.shown = false } }
    }

    func addModel(kind: ModelKind) {
        guard let coordinator else { return }
        open(Sheet(), showsUndo: true) { AddModelView(coordinator: coordinator, kind: kind) }
    }

    func scanCode(accepts: @escaping (String) -> Bool) async -> String? {
        guard !asking else { return nil }
        asking = true
        defer { asking = false }
        let sheet = Sheet()
        var found: String?
        return await withCheckedContinuation { continuation in
            let answer = Answer(continuation, otherwise: nil)
            open(sheet, closed: { answer.give(found) }) {
                CodeScanner(accepts: accepts) { text in
                    found = text
                    sheet.shown = false
                }
                .ignoresSafeArea()
            }
        }
    }

    /// `RootView` goes to the Notes tab when this fills.
    func openNote(id: String?, title: String?) {
        deletes?.keepAll()
        notePath = [id.map(NoteRoute.note) ?? .new(UUID(), title: title)]
    }

    func confirmDelete(title: String, message: String) async -> Bool {
        guard !asking, let top = Self.top else { return false }
        asking = true
        defer { asking = false }
        // The keyboard would keep typing behind the dialog.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        // The dialog covers the Undo banner, so nothing is deleted behind it.
        deletes?.keepAll()
        var confirmed = false
        return await withCheckedContinuation { continuation in
            let answer = Answer(continuation, otherwise: false)
            let dialog = UIHostingController(rootView: AnyView(EmptyView()))
            let request = DeleteRequest(title: title, message: message) { confirmed = true }
            dialog.rootView = AnyView(DeleteDialog(request: request) { [weak dialog] in
                dialog?.dismiss(animated: true)
                answer.give(confirmed)
            }
            .modifier(Dressing(presenter: self, deletes: deletes)))
            dialog.view.backgroundColor = .clear
            dialog.modalPresentationStyle = .overFullScreen
            dialog.modalTransitionStyle = .crossDissolve
            top.present(dialog, animated: true)
        }
    }

    // MARK: Opening over whatever is on screen

    /// Whether a sheet is open, for the code that closes it.
    @MainActor
    @Observable
    final class Sheet {
        var shown = false
    }

    /// Opens a SwiftUI sheet over whatever is on screen. An unseen page goes on top and the sheet
    /// opens from it, so the sheet is SwiftUI's own, with its detents and its own way to close,
    /// and the page goes with it. `closed` runs once the sheet has gone.
    private func open(_ sheet: Sheet, showsUndo: Bool = false, closed: @escaping () -> Void = {}, @ViewBuilder content: @escaping () -> some View) {
        guard let top = Self.top else { return }
        if !showsUndo { deletes?.keepAll() }
        let anchor = Self.anchor()
        let dressing = Dressing(presenter: self, deletes: deletes)
        anchor.rootView = AnyView(SheetAnchor(sheet: sheet, content: { content().modifier(dressing) }) { [weak anchor] in
            anchor?.dismiss(animated: false)
            closed()
        })
        top.present(anchor, animated: false)
    }

    private static func anchor() -> UIHostingController<AnyView> {
        let anchor = UIHostingController(rootView: AnyView(EmptyView()))
        anchor.view.backgroundColor = .clear
        anchor.modalPresentationStyle = .overFullScreen
        return anchor
    }

    /// The view controller in front of everything in the window the user is looking at.
    private static var top: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var controller = scene?.keyWindow?.rootViewController
        while let presented = controller?.presentedViewController, !presented.isBeingDismissed { controller = presented }
        return controller
    }
}

/// Answers a waiting request once. A page that never opened, or went away without being closed,
/// takes this with it, and the request then gets `otherwise`: none is left waiting.
@MainActor
private final class Answer<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Never>?
    private let otherwise: Value

    init(_ continuation: CheckedContinuation<Value, Never>, otherwise: Value) {
        self.continuation = continuation
        self.otherwise = otherwise
    }

    func give(_ value: Value) {
        continuation?.resume(returning: value)
        continuation = nil
    }

    deinit { continuation?.resume(returning: otherwise) }
}

/// What every page of `RootView` gets from it, for pages opened outside it.
private struct Dressing: ViewModifier {
    let presenter: NativePresenter
    let deletes: UndoDelete?

    func body(content: Content) -> some View {
        let dressed = content
            .font(.sans(.body))
            .tint(Palette.accent)
            .environment(\.askToDelete) { request in
                Task {
                    if await presenter.confirmDelete(title: request.title, message: request.message) { request.confirm() }
                }
            }
        if let deletes { dressed.environmentObject(deletes) } else { dressed }
    }
}

private struct SheetAnchor<Content: View>: View {
    @Bindable var sheet: NativePresenter.Sheet
    @ViewBuilder let content: () -> Content
    let closed: () -> Void

    var body: some View {
        Color.clear
            .sheet(isPresented: $sheet.shown, onDismiss: closed, content: content)
            .onAppear { sheet.shown = true }
    }
}

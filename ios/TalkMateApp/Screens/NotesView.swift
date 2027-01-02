import SwiftUI
import TalkMateCore
import UniformTypeIdentifiers

/// Each new note gets its own editor, optionally with a starter title from the promo.
enum NoteRoute: Hashable {
    case note(String)
    case new(UUID, title: String? = nil)

    @MainActor func editor(_ coordinator: DictationCoordinator) -> some View {
        let note: Note?
        let title: String?
        switch self {
        case .note(let id):
            note = coordinator.notes.first { $0.id == id }
            title = nil
        case .new(_, let starter):
            note = nil
            title = starter
        }
        return NoteEditorView(coordinator: coordinator, note: note, title: title).id(self)
    }
}

/// The desktop's Notes: text the user keeps, as a searchable list. A note opens in the editor.
struct NotesView: View {
    @ObservedObject var coordinator: DictationCoordinator
    @State private var query = ""
    @State private var order = CollectionOrder.newest
    @State private var path: [NoteRoute] = []
    /// The notes with their titles and search text, read from their HTML once per change.
    @State private var rows: [Row] = []
    @EnvironmentObject private var deletes: UndoDelete
    @AppStorage("notes.promoHidden") private var promoHidden = false

    /// The promo's starters; tapping one opens a new note with that title.
    private static let starters = ["Meeting", "To-do list", "Journal"]

    struct Row: Identifiable {
        let note: Note
        let title: String
        let preview: String
        let searchText: String
        var id: String { note.id }
        var name: String { title.isEmpty ? "Empty note" : title }

        init(_ note: Note) {
            self.note = note
            (title, preview, searchText) = NoteText.summary(note.html)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    PageTitle(title: "Notes", action: "New note") { path.append(.new(UUID())) }
                    if promoHidden {
                        PromoReopenChip(label: "Show more about Notes") { promoHidden = false }
                    } else {
                        PromoBanner(backdrop: "backdrop-notes.jpg",
                                    title: Text("Think out loud, keep it"),
                                    close: { promoHidden = true }) {
                            FlowLayout {
                                ForEach(Self.starters, id: \.self) { title in
                                    Button { path.append(.new(UUID(), title: title)) } label: { OnInkChip(text: title) }
                                        .buttonStyle(.press)
                                        .accessibilityHint("Start this note")
                                }
                            }
                        }
                    }
                    if !visible.isEmpty {
                        CollectionHeader(prompt: "Search notes", query: $query, order: $order)
                        CollectionCount(text: shown.count == 1 ? "1 note" : "\(shown.count) notes")
                    }
                    list
                }
                .padding(.horizontal, 16).padding(.bottom, 24)
                .readableWidth()
            }
            .canvasBackground()
            .onChange(of: visible.isEmpty) { if visible.isEmpty { query = "" } }
            // The page draws its own title, with the button beside it. The name stays for the
            // editor's back button.
            .navigationTitle("Notes")
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: NoteRoute.self) { $0.editor(coordinator) }
        }
        .onChange(of: coordinator.notes, initial: true) { _, notes in rows = notes.map(Row.init) }
    }

    /// The notes without those that wait to be deleted.
    private var visible: [Row] { rows.filter { !deletes.hidden.contains(.init(.note, $0.id)) } }

    private var shown: [Row] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        // `rows` is newest first; the orders expect oldest first.
        return order.apply(visible.filter { needle.isEmpty || $0.searchText.contains(needle) }.reversed(), name: \.title)
    }

    @ViewBuilder private var list: some View {
        let shown = self.shown
        if visible.isEmpty {
            // While the promo shows, it is the empty state.
            if promoHidden { EmptyState(title: "No notes yet", icon: AppTab.notes.icon) }
        } else if shown.isEmpty {
            EmptyState(title: "No matching notes")
        } else {
            VStack(spacing: 0) {
                ForEach(shown) { row in
                    CollectionRow(name: row.name, edit: { path.append(.note(row.id)) }, delete: { delete(row) }) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.name).font(.sans(.subheadline, .medium)).foregroundStyle(Palette.text)
                            HStack(spacing: 10) {
                                Text(row.preview).foregroundStyle(Palette.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if let updated = row.note.updated { Text(Self.day(updated)).foregroundStyle(Palette.muted).fixedSize() }
                            }
                            .font(.sans(.footnote))
                        }
                        .lineLimit(1)
                    }
                    if row.id != shown.last?.id { Divider().overlay(Palette.border) }
                }
            }
            .card()
        }
    }

    /// "Today", "Yesterday" or "Nov 3", with the year when it isn't this year.
    private static func day(_ date: Date) -> String {
        let calendar = Calendar.current
        return if calendar.isDateInToday(date) {
            "Today"
        } else if calendar.isDateInYesterday(date) {
            "Yesterday"
        } else if calendar.isDate(date, equalTo: Date(), toGranularity: .year) {
            date.formatted(.dateTime.month(.abbreviated).day())
        } else {
            date.formatted(.dateTime.month(.abbreviated).day().year())
        }
    }

    private func delete(_ row: Row) {
        deletes.delete(.init(.note, row.id), text: "Deleted “\(row.name)”") {
            await coordinator.deleteNote(row.id) ? nil : NoteEditorView.deleteFailed
        }
    }
}

/// One note open in the editor. It saves itself a moment after typing stops and when the screen is
/// left, as on the desktop. A new note is created with its first text.
struct NoteEditorView: View {
    @ObservedObject var coordinator: DictationCoordinator
    @StateObject private var page = NoteEditorPage()
    /// The note on screen: nil for a new note until its first text is saved.
    @State private var id: String?
    /// What the editor opens with: the note's text, or a new note's title from the promo. A title
    /// is saved with the first text typed, so one left untouched creates no note.
    private let initial: String
    /// What the editor shows now, saved or not.
    @State private var text: String
    /// The text this editor last loaded or saved.
    @State private var saved: String
    /// Typing still to be saved.
    @State private var pending: String?
    @State private var saving: Task<Void, Never>?
    @State private var deleted = false
    /// Delete was tapped and stores the note first. The note and its buttons take nothing
    /// meanwhile, as on the desktop, so the text that is stored is all of it.
    @State private var deleting = false
    @State private var toast: ConfirmToast?
    @State private var linking = false
    @State private var link = ""
    @AppStorage("notes.formattingVisible") private var showsFormatting = false
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var deletes: UndoDelete
    @Environment(\.scenePhase) private var scenePhase

    /// Typing pause after which the note is saved.
    private static let saveDelay = Duration.milliseconds(600)
    static let deleteFailed = "Couldn't delete the note. Try again."

    init(coordinator: DictationCoordinator, note: Note?, title: String? = nil) {
        self.coordinator = coordinator
        initial = note?.html ?? title.map { "<h1>\($0)</h1><p></p>" } ?? ""
        _id = State(initialValue: note?.id)
        _saved = State(initialValue: note?.html ?? "")
        _text = State(initialValue: initial)
    }

    var body: some View {
        NoteEditorWeb(page: page)
            // Inside the inset, so it stays clear of the formatting bar and the keyboard.
            .confirmToast($toast)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if showsFormatting { FormattingBar(page: page) { link = ""; linking = true } }
            }
            .canvasBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { showsFormatting.toggle() } label: { Label("Formatting", icon: .textFont) }
                        .accessibilityAddTraits(showsFormatting ? .isSelected : [])
                    Button(action: copy) { Label("Copy", icon: .copy) }
                    Button(action: delete) { Label("Delete", icon: .delete) }
                }
            }
            .alert("Link", isPresented: $linking) {
                TextField("Paste a link", text: $link).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                Button("Add") { page.setLink(link) }
                Button("Cancel", role: .cancel) {}
            }
            .keepsDeletes(when: linking)
            .disabled(deleting)
            .onAppear {
                page.onEdit = edited
                page.open(html: initial, focus: id == nil)
            }
            .onDisappear {
                save()
                // The page would otherwise keep this screen, and so itself, alive.
                page.onEdit = { _ in }
            }
            .onChange(of: scenePhase) { _, phase in if phase != .active { save() } }
            .onChange(of: coordinator.notes) { _, notes in
                guard let id, !deleted else { return }
                guard let note = notes.first(where: { $0.id == id }) else {
                    // Deleted on another device: nothing is left to edit.
                    deleted = true
                    return dismiss()
                }
                // Another device changed this note: show its text. Typing still to be saved stays;
                // it is saved next and replaces that text.
                if note.html != saved, pending == nil {
                    saved = note.html
                    text = note.html
                    page.setContent(note.html)
                }
            }
    }


    /// A new note with no text, or only its title from the promo, has nothing to keep. Formatting
    /// alone does not count.
    private func untouched(_ html: String) -> Bool {
        let lines = NoteText.lines(html)
        return lines.isEmpty || lines == NoteText.lines(initial)
    }

    private func edited(_ html: String) {
        pending = html
        text = html
        saving?.cancel()
        saving = Task {
            try? await Task.sleep(for: Self.saveDelay)
            if !Task.isCancelled { save() }
        }
    }

    /// Saves the typing still to be saved. False when it cannot be: the note is gone.
    @discardableResult
    private func save() -> Bool {
        saving?.cancel()
        guard !deleted else { return false }
        guard let html = pending else { return true }
        pending = nil
        // A new note with nothing in it is never created.
        if id == nil, untouched(html) { return true }
        guard let note = coordinator.saveNote(html: html, id: id) else { return false }
        id = note.id
        saved = html
        return true
    }

    /// Rich apps take the formatting; plain-text fields take the text.
    private func copy() {
        UIPasteboard.general.setItems([[UTType.html.identifier: text, UTType.utf8PlainText.identifier: NoteText.plainText(text)]])
        KeyboardPreferences.clipboard.markOwnedCopy()
        toast = ConfirmToast(text: "Copied")
    }

    private func delete() {
        // A new note with nothing in it has nothing to lose, and leaving creates none.
        if id == nil, untouched(text) { return dismiss() }
        guard save(), let id else { return }
        deleting = true
        let outOfReach = deletes.outOfReach
        Task {
            // Stored first, so Undo brings back all of the text. A note that storage refuses stays
            // open with its text, to edit again, and nothing is deleted.
            guard await coordinator.noteStored(id) else {
                deleting = false
                return deletes.failure = Self.deleteFailed
            }
            // Undo went out of reach during the save, as when TalkMate left the foreground: the
            // note stays open, to edit again. `active` is asked too: the save can return before
            // the count changes.
            guard outOfReach == deletes.outOfReach, deletes.active() else { return deleting = false }
            let title = NoteText.summary(text).title
            deletes.delete(.init(.note, id), text: "Deleted “\(title.isEmpty ? "Empty note" : title)”") {
                await coordinator.deleteNote(id) ? nil : Self.deleteFailed
            }
            dismiss()
        }
    }
}

/// The desktop's formatting bar: marks, lists, quote and link, each showing whether it applies at
/// the cursor. It scrolls sideways on a narrow screen.
private struct FormattingBar: View {
    @ObservedObject var page: NoteEditorPage
    /// Asks for an address to link to.
    let addLink: () -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 2) {
                ForEach(NoteFormat.allCases, id: \.self) { format in
                    if format == .bulletList || format == .link { Palette.border.frame(width: 1, height: 20).padding(.horizontal, 6) }
                    let active = page.formats.contains(format)
                    Button {
                        if format == .link, !active { addLink() } else { page.toggle(format) }
                    } label: {
                        Icon(format.icon, size: 18)
                            .foregroundStyle(active ? Palette.navSelectionText : Palette.secondary)
                            .frame(width: 44, height: 40)
                            .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(active ? Palette.navSelection : .clear))
                            // A finger-sized target around the 40pt tile.
                            .padding(.vertical, 2).contentShape(Rectangle()).padding(.vertical, -2)
                    }
                    .buttonStyle(.pressIcon)
                    .accessibilityLabel(format.title)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(.horizontal, 4)
        }
        .scrollIndicators(.hidden)
        .frame(height: 48)
        .card()
        .padding(.horizontal, 16).padding(.vertical, 8)
        .readableWidth()
    }
}

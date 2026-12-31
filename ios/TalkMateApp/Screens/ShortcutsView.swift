import SwiftUI
import TalkMateCore

/// The same shortcuts work when speaking and typing.
struct ShortcutsView: View {
    @ObservedObject var coordinator: DictationCoordinator
    @State private var query = ""
    @State private var order = CollectionOrder.newest
    @State private var editing: Editing?
    @EnvironmentObject private var deletes: UndoDelete
    @AppStorage("shortcuts.promoHidden") private var promoHidden = false

    struct Editing: Identifiable {
        let id = UUID()
        var original: VoiceShortcut?
        var phrase: String
        var replacement: String
        /// Nil while When I type is closed. Opened, it starts empty.
        var typedVersion: String?
        var misspellings: [String] = []
    }

    /// Starter examples; tapping one opens the editor with it filled in.
    private static let starters = [
        VoiceShortcut(phrase: "email sign off", replacement: "Best regards, [Your name]"),
        VoiceShortcut(phrase: "running late", replacement: "I'm running about 10 minutes late. Sorry for the delay."),
        VoiceShortcut(phrase: "my LinkedIn", replacement: "linkedin.com/in/your-name")
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    PageTitle(title: "Shortcuts", action: "New shortcut", compactAction: "New") {
                        editing = Editing(phrase: "", replacement: "")
                    }
                    if promoHidden {
                        PromoReopenChip(label: "Show more about Shortcuts") { promoHidden = false }
                    } else {
                        PromoBanner(backdrop: "backdrop-shortcuts.jpg",
                                    title: Text("Say or type a word, get a whole phrase"),
                                    close: { promoHidden = true }) {
                            VStack(spacing: 8) {
                                ForEach(Self.starters, id: \.phrase) { starter in
                                    Button { editing = Editing(phrase: starter.phrase, replacement: starter.replacement) } label: {
                                        // The phrase over all of its text, across the banner.
                                        HStack(spacing: 12) {
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text("“\(starter.phrase)”").font(.sansItalic(.subheadline))
                                                Text(starter.replacement).font(.sans(.footnote)).opacity(0.8)
                                            }
                                            .multilineTextAlignment(.leading)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            Icon(.add, size: 16)
                                        }
                                        .foregroundStyle(Palette.onInk)
                                        .padding(.horizontal, 16).padding(.vertical, 11).frame(minHeight: 44)
                                        .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(Color.white.opacity(0.14)))
                                        .contentShape(RoundedRectangle(cornerRadius: Corner.control, style: .continuous))
                                    }
                                    .buttonStyle(.press)
                                    .accessibilityHint("Add this shortcut")
                                }
                            }
                        }
                    }
                    if !shortcuts.isEmpty {
                        CollectionHeader(prompt: "Search your shortcuts", query: $query, order: $order)
                        CollectionCount(text: shown.count == 1 ? "1 shortcut" : "\(shown.count) shortcuts")
                    }
                    list
                }
                .padding(.horizontal, 16).padding(.bottom, 24)
                .readableWidth()
            }
            .canvasBackground()
            .onChange(of: shortcuts.isEmpty) { if shortcuts.isEmpty { query = "" } }
            // The page draws its own title, with the button beside it.
            .navigationTitle("Shortcuts")
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: $editing) { editing in ShortcutEditor(editing: editing, existing: shortcuts, save: save) }
        }
    }

    /// The shortcuts without those that wait to be deleted.
    private var shortcuts: [VoiceShortcut] {
        coordinator.settings.shortcuts.filter { !deletes.hidden.contains(.init(.shortcut, $0.id)) }
    }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var shown: [VoiceShortcut] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        return order.apply(shortcuts.filter {
            needle.isEmpty || $0.phrase.localizedCaseInsensitiveContains(needle) || $0.replacement.localizedCaseInsensitiveContains(needle)
                || $0.typedVersion?.localizedCaseInsensitiveContains(needle) == true
        }, name: \.phrase)
    }

    @ViewBuilder private var list: some View {
        let shown = self.shown
        if shown.isEmpty {
            if searching {
                EmptyState(title: "No matching shortcuts")
            } else if promoHidden {
                // While the promo shows, it is the empty state.
                EmptyState(title: "No shortcuts yet", icon: AppTab.shortcuts.icon)
            }
        } else {
            VStack(spacing: 0) {
                ForEach(shown, id: \.phrase) { shortcut in
                    CollectionRow(name: shortcut.phrase, edit: {
                        editing = Editing(original: shortcut, phrase: shortcut.phrase, replacement: shortcut.replacement,
                                          typedVersion: shortcut.typedVersion,
                                          misspellings: shortcut.aliases)
                    }, delete: { delete(shortcut) }) {
                        MappedRow(lead: shortcut.phrase,
                                  trail: shortcut.replacement.split(whereSeparator: \.isNewline).joined(separator: " ↵ "),
                                  typedVersion: shortcut.typedVersion)
                    }
                    if shortcut.phrase != shown.last?.phrase { Divider().overlay(Palette.border) }
                }
            }
            .card()
        }
    }

    private func delete(_ shortcut: VoiceShortcut) {
        deletes.delete(.init(.shortcut, shortcut.id), text: "Deleted “\(shortcut.phrase)”") {
            await coordinator.deleteShortcut(shortcut)
        }
    }

    /// Replaces the edited shortcut in place, or adds a new one at the end (newest). A shortcut that
    /// waits to be deleted goes first, so its words are free. Not when only the inserted text
    /// changes: no word is taken then.
    private func save(_ editing: Editing, phrase: String, aliases: [String]) async throws {
        let original = editing.original
        if original?.phrase != phrase || original?.aliases != aliases || original?.typedVersion != editing.typedVersion {
            await deletes.finish(.shortcut)
        }
        let shortcut = original?.edited(phrase: phrase, replacement: editing.replacement, aliases: aliases, typedVersion: editing.typedVersion)
            ?? VoiceShortcut(phrase: phrase, replacement: editing.replacement, aliases: aliases, typedVersion: editing.typedVersion)
        try await coordinator.saveSettings { try $0.save(shortcut, replacing: original) }
    }
}

/// The desktop's Add shortcut and Edit shortcut dialog. Misspellings work as in Vocabulary. The
/// keyboard icon in the phrase's box adds When I type, a shorter version for typing.
private struct ShortcutEditor: View {
    private enum Field: Hashable { case phrase, box(UUID), typedVersion, replacement }

    @State private var editing: ShortcutsView.Editing
    @State private var correcting: Bool
    @State private var boxes: [MisspellingBox]
    @State private var error: String?
    @State private var detent: PresentationDetent
    @FocusState private var focus: Field?
    let existing: [VoiceShortcut]
    let save: (ShortcutsView.Editing, String, [String]) async throws -> Void

    init(editing: ShortcutsView.Editing, existing: [VoiceShortcut], save: @escaping (ShortcutsView.Editing, String, [String]) async throws -> Void) {
        _editing = State(initialValue: editing)
        _correcting = State(initialValue: !editing.misspellings.isEmpty)
        _boxes = State(initialValue: MisspellingBox.boxes(for: editing.misspellings))
        // The extra fields need the taller sheet.
        _detent = State(initialValue: editing.typedVersion != nil || !editing.misspellings.isEmpty ? .large : .medium)
        self.existing = existing
        self.save = save
    }

    var body: some View {
        let adding = editing.original == nil
        EditorSheet(title: adding ? "Add shortcut" : "Edit shortcut", action: adding ? "Add shortcut" : "Save changes",
                    canSave: hasPhrase && !editing.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    error: error, save: submit, detent: $detent) {
            MisspellingFields(label: phraseLabel, example: "my e mail", correcting: $correcting, boxes: $boxes,
                              focus: $focus, word: .phrase, box: Field.box) { phraseBox }
            if editing.typedVersion != nil { typedField }
            EditorField(label: "Insert this instead") {
                TextField("sam@example.com", text: $editing.replacement, axis: .vertical)
                    .lineLimit(3...8)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focus, equals: .replacement)
                    .accessibilityLabel("Insert this instead")
            }
        }
        .onAppear { if adding, !hasPhrase { focus = .phrase } }
        .onChange(of: typed) { error = nil }
        .onChange(of: correcting) { _, on in
            error = nil
            if on { detent = .large }
        }
    }

    private var hasPhrase: Bool { !editing.phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var phraseLabel: String { editing.typedVersion == nil ? "When I say or type" : "When I say" }

    private var typed: [String] {
        [editing.phrase, editing.typedVersion ?? "", editing.replacement] + boxes.map(\.text)
    }

    private var phraseBox: some View {
        HStack(spacing: 6) {
            TextField("my email", text: $editing.phrase)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($focus, equals: .phrase)
                .accessibilityLabel(phraseLabel)
            if editing.typedVersion == nil, hasPhrase {
                EditorBoxButton(icon: .keyboard, size: 18, label: "Type something shorter") {
                    editing.typedVersion = ""
                    detent = .large
                    // Once the new field is there to take it.
                    Task { focus = .typedVersion }
                }
            }
        }
        .editorBox()
    }

    private var typedField: some View {
        EditorField(label: "When I type") {
            HStack(spacing: 6) {
                // What the field says as it closes must not open it again.
                TextField("", text: Binding(get: { editing.typedVersion ?? "" },
                                            set: { if editing.typedVersion != nil { editing.typedVersion = $0 } }))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focus, equals: .typedVersion)
                    .accessibilityLabel("When I type")
                EditorBoxButton(icon: .dismiss, size: 13, label: "Remove typed version") {
                    if focus == .typedVersion { focus = .phrase }
                    editing.typedVersion = nil
                }
            }
        }
    }

    /// Saves what is typed, or says the first problem with it, so nothing is silently dropped.
    private func submit() async -> Bool {
        let others = existing.filter { $0.id != editing.original?.id }
        do {
            let checked = try ShortcutMisspellings.validate(editing.phrase, misspellings: correcting ? boxes.map(\.text) : nil, others: others)
            if let conflict = VoiceShortcut.typedConflict(phrase: checked.phrase, typedVersion: editing.typedVersion, others: others) {
                error = conflict
                return false
            }
            try await save(editing, checked.phrase, checked.aliases)
            return true
        } catch is StaleEdit {
            self.error = "This shortcut changed. Reopen it to see the latest version."
            return false
        } catch {
            self.error = error is TextValidationError ? Self.message(for: error) : "Could not save this shortcut. Try again."
            return false
        }
    }

    private static func message(for error: any Error) -> String {
        switch error {
        case TextValidationError.noMisspelling: "Enter a misspelling first"
        case TextValidationError.duplicate: "You already have this shortcut"
        case TextValidationError.sameAsWord: "A misspelling can't be the same as the shortcut"
        case TextValidationError.alreadyCorrected(let spelling, let phrase): "“\(spelling)” is already used by the shortcut \(phrase)"
        default: "Misspellings need at least 3 characters"
        }
    }
}

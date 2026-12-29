import SwiftUI
import TalkMateCore

/// The desktop's Vocabulary: terms TalkMate should spell the user's way, each with any
/// misspellings it should correct to that term.
struct VocabularyView: View {
    @ObservedObject var coordinator: DictationCoordinator
    @State private var query = ""
    @State private var order = CollectionOrder.newest
    @State private var editing: Editing?
    @EnvironmentObject private var deletes: UndoDelete
    @AppStorage("vocabulary.promoHidden") private var promoHidden = false

    /// The sheet's subject: a new term (optionally suggested) or an existing one.
    struct Editing: Identifiable {
        let id = UUID()
        var original: VocabularyTerm?
        var term: String
        var aliases: [String]
    }

    private static let suggestions = ["TalkMate", "ChatGPT", "Reddit", "iOS"]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    PageTitle(title: "Vocabulary", action: "New word", compactAction: "New") {
                        editing = Editing(term: "", aliases: [])
                    }
                    if promoHidden {
                        PromoReopenChip(label: "Show more about Vocabulary") { promoHidden = false }
                    } else {
                        PromoBanner(backdrop: "backdrop-vocab.jpg",
                                    title: Text("TalkMate learns your words"),
                                    message: "Add names, jargon and acronyms once. TalkMate spells them the same way after that.",
                                    close: { promoHidden = true }) {
                            FlowLayout {
                                ForEach(Self.suggestions, id: \.self) { term in
                                    Button { editing = Editing(term: term, aliases: []) } label: { OnInkChip(text: term) }
                                        .buttonStyle(.press)
                                        .accessibilityHint("Add this term")
                                }
                            }
                        }
                    }
                    CollectionHeader(prompt: "Search your vocabulary", query: $query, order: $order)
                    if !terms.isEmpty { CollectionCount(text: shown.count == 1 ? "1 term" : "\(shown.count) terms") }
                    list
                }
                .padding(.horizontal, 16).padding(.bottom, 24)
                .readableWidth()
            }
            .canvasBackground()
            // The page draws its own title, with the button beside it.
            .navigationTitle("Vocabulary")
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: $editing) { editing in VocabularyEditor(editing: editing, existing: terms, save: save) }
        }
    }

    /// The words without those that wait to be deleted.
    private var terms: [VocabularyTerm] {
        coordinator.settings.vocabulary.filter { !deletes.hidden.contains(.init(.word, $0.id)) }
    }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var shown: [VocabularyTerm] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        return order.apply(terms.filter {
            needle.isEmpty || $0.term.localizedCaseInsensitiveContains(needle)
                || $0.aliases.contains { $0.localizedCaseInsensitiveContains(needle) }
        }, name: \.term)
    }

    @ViewBuilder private var list: some View {
        let shown = self.shown
        if shown.isEmpty {
            if searching {
                EmptyState(title: "No matching words")
            } else if promoHidden {
                // While the promo shows, it is the empty state.
                EmptyState(title: "No words yet", icon: AppTab.vocabulary.icon)
            }
        } else {
            VStack(spacing: 0) {
                ForEach(shown, id: \.term) { term in
                    CollectionRow(name: term.term, edit: { editing = Editing(original: term, term: term.term, aliases: term.aliases) },
                                  delete: { delete(term) }) {
                        VocabularyRow(term: term)
                    }
                    if term.term != shown.last?.term { Divider().overlay(Palette.border) }
                }
            }
            .card()
        }
    }

    private func delete(_ term: VocabularyTerm) {
        deletes.delete(.init(.word, term.id), text: "Deleted “\(term.term)”") {
            await coordinator.deleteWord(term)
        }
    }

    /// Replaces the edited term in place, or adds a new one at the end (newest). A word that waits
    /// to be deleted goes first, so its spellings are free. Not when the edit leaves them as they were.
    private func save(_ editing: Editing, term: String) async throws {
        let original = editing.original
        if original?.term != term || original?.aliases != editing.aliases { await deletes.finish(.word) }
        let word = original?.edited(term: term, aliases: editing.aliases) ?? VocabularyTerm(term, aliases: editing.aliases)
        try await coordinator.saveSettings { try $0.save(word, replacing: original) }
    }
}

/// A word, over its misspellings.
private struct VocabularyRow: View {
    let term: VocabularyTerm

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(term.term).font(.sans(.subheadline, .medium)).foregroundStyle(Palette.text)
                // Learned from the user's edits to a dictation, not typed in.
                if term.addedFromSuggestion {
                    Text("Learned").font(.sans(.caption)).foregroundStyle(Palette.muted)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Palette.tile, in: RoundedRectangle(cornerRadius: Corner.small, style: .continuous))
                        .layoutPriority(1)
                }
            }
            if !term.aliases.isEmpty {
                Text(term.aliases.joined(separator: ", ")).font(.sans(.footnote)).foregroundStyle(Palette.muted)
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The desktop's Add word and Edit word dialog. Turning Correct a misspelling off and saving clears
/// the word's misspellings.
private struct VocabularyEditor: View {
    private enum Field: Hashable { case word, box(UUID) }

    @State private var editing: VocabularyView.Editing
    @State private var correcting: Bool
    @State private var boxes: [MisspellingBox]
    @State private var error: String?
    @State private var detent: PresentationDetent
    @FocusState private var focus: Field?
    let existing: [VocabularyTerm]
    let save: (VocabularyView.Editing, String) async throws -> Void

    init(editing: VocabularyView.Editing, existing: [VocabularyTerm], save: @escaping (VocabularyView.Editing, String) async throws -> Void) {
        _editing = State(initialValue: editing)
        _correcting = State(initialValue: !editing.aliases.isEmpty)
        _boxes = State(initialValue: MisspellingBox.boxes(for: editing.aliases))
        // A long list needs the taller sheet.
        _detent = State(initialValue: editing.aliases.count > 2 ? .large : .medium)
        self.existing = existing
        self.save = save
    }

    var body: some View {
        let adding = editing.original == nil
        EditorSheet(title: adding ? "Add word" : "Edit word", action: adding ? "Add word" : "Save changes",
                    canSave: !editing.term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    error: error, save: submit, detent: $detent) {
            MisspellingFields(label: "Word", example: "Pria Ragunathan", correcting: $correcting, boxes: $boxes,
                              focus: $focus, word: .word, box: Field.box) {
                TextField("Priya Raghunathan", text: $editing.term)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focus, equals: .word)
                    .accessibilityLabel("Word")
                    .editorBox()
            }
        }
        .onAppear { if adding { focus = .word } }
        .onChange(of: typed) { error = nil }
        .onChange(of: correcting) { error = nil }
    }

    private var typed: [String] { [editing.term] + boxes.map(\.text) }

    /// Saves what is typed, or says the first problem with it, so nothing is silently dropped.
    private func submit() async -> Bool {
        let others = existing.filter { $0.id != editing.original?.id }
        do {
            let checked = try Vocabulary.validate(editing.term, misspellings: correcting ? boxes.map(\.text) : nil, existing: others)
            var edited = editing
            edited.aliases = checked.aliases
            try await save(edited, checked.term)
            return true
        } catch is StaleEdit {
            self.error = "This word changed. Reopen it to see the latest version."
            return false
        } catch {
            self.error = error is TextValidationError ? Self.message(for: error) : "Could not save this word. Try again."
            return false
        }
    }

    private static func message(for error: any Error) -> String {
        switch error {
        case TextValidationError.noMisspelling: "Enter a misspelling first"
        case TextValidationError.duplicate(let term): "“\(term)” is already in your vocabulary"
        case TextValidationError.sameAsWord: "A misspelling can't be the same as the word"
        case TextValidationError.alreadyCorrected(let misspelling, let term): "“\(misspelling)” already corrects to \(term)"
        default: "Use at least 3 characters"
        }
    }
}

/// One misspelling box. Its ID keeps focus and typing on the right box as others come and go.
struct MisspellingBox: Identifiable {
    let id = UUID()
    var text = ""

    /// A box for each saved misspelling, or one empty box.
    static func boxes(for misspellings: [String]) -> [MisspellingBox] {
        misspellings.isEmpty ? [MisspellingBox()] : misspellings.map { MisspellingBox(text: $0) }
    }
}

private extension VerticalAlignment {
    enum Boxes: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[VerticalAlignment.center] }
    }

    /// The middle of the boxes, whatever the labels over them take.
    static var boxes: VerticalAlignment { VerticalAlignment(Boxes.self) }
}

/// The desktop's misspelling layout, shared by Vocabulary and Shortcuts: the word's box, then the
/// Correct a misspelling switch. While the switch is on, one box per misspelling stands on the left,
/// pointing at the word, which is level with the middle of the list.
///
/// The word never moves while boxes come and go: the space over the list is what the list still has
/// to grow by, half of it upwards. A longer list scrolls inside itself. Accessibility text sizes
/// stack the two instead, word first.
struct MisspellingFields<Field: Hashable, Word: View>: View {
    private let label: String
    private let example: String
    @Binding private var correcting: Bool
    @Binding private var boxes: [MisspellingBox]
    private let focus: FocusState<Field?>.Binding
    private let word: Field
    private let box: (UUID) -> Field
    private let wordBox: Word
    /// How many boxes show at once, the same for as long as the sheet is open: two leave room for
    /// the keyboard, and a longer saved list shows up to four.
    @State private var rows: Int
    @ScaledMetric(relativeTo: .subheadline) private var line: CGFloat = EditorBox.line
    @Environment(\.dynamicTypeSize) private var typeSize

    /// `label` names the word's field and `example` is what an empty misspelling box shows. `word`
    /// and `box` are the focus values of the word and of each misspelling box.
    init(label: String, example: String, correcting: Binding<Bool>, boxes: Binding<[MisspellingBox]>,
         focus: FocusState<Field?>.Binding, word: Field, box: @escaping (UUID) -> Field, @ViewBuilder wordBox: () -> Word) {
        self.label = label
        self.example = example
        _correcting = correcting
        _boxes = boxes
        self.focus = focus
        self.word = word
        self.box = box
        self.wordBox = wordBox()
        _rows = State(initialValue: min(max(boxes.wrappedValue.count, 2), 4))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if typeSize.isAccessibilitySize { stacked } else { columns }
            if correcting { addButton }
        }
        // A moment later, once the new box is there to take it.
        .onChange(of: boxes.count) { old, new in
            guard new > old, let added = boxes.last else { return }
            Task { focus.wrappedValue = box(added.id) }
        }
        Toggle("Correct a misspelling", isOn: $correcting)
            .font(.sans(.subheadline, .medium)).foregroundStyle(Palette.text)
            .toggleStyle(AccentSwitchStyle())
            // A moment later, once the boxes are there to take it.
            .onChange(of: correcting) { _, on in
                Task { focus.wrappedValue = on ? boxes.first.map { box($0.id) } : word }
            }
    }

    private var columns: some View {
        HStack(alignment: .boxes, spacing: 10) {
            if correcting {
                list
                Icon(.arrowRight, size: 15).foregroundStyle(Palette.whisper)
            }
            wordColumn
        }
        .accessibilityElement(children: .contain)
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 18) {
            wordColumn
            if correcting {
                VStack(alignment: .leading, spacing: 8) {
                    EditorLabel(text: "Misspellings")
                    ForEach($boxes) { $item in boxField($item) }
                }
            }
        }
    }

    /// VoiceOver reads the word first, then its misspellings.
    private var wordColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            EditorLabel(text: label)
            wordBox.alignmentGuide(.boxes) { $0[VerticalAlignment.center] }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilitySortPriority(1)
    }

    private var list: some View {
        let height = listHeight(min(boxes.count, rows))
        return VStack(alignment: .leading, spacing: 8) {
            EditorLabel(text: "Misspellings")
            scrollingBoxes
                .frame(height: height)
                .alignmentGuide(.boxes) { $0[VerticalAlignment.center] }
        }
        .padding(.top, (listHeight(rows) - height) / 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var scrollingBoxes: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 8) {
                    ForEach($boxes) { $item in boxField($item) }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicatorsFlash(trigger: boxes.count)
            .onChange(of: boxes.count) { old, new in
                guard new > old, let added = boxes.last else { return }
                Task { proxy.scrollTo(added.id, anchor: .bottom) }
            }
        }
    }

    /// The height of `count` boxes with 8pt between them.
    private func listHeight(_ count: Int) -> CGFloat {
        CGFloat(count) * (EditorBox.height(line: line) + 8) - 8
    }

    private func boxField(_ item: Binding<MisspellingBox>) -> some View {
        let typed = item.wrappedValue.text.trimmingCharacters(in: .whitespaces)
        return HStack(spacing: 6) {
            TextField(example, text: item.text)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused(focus, equals: box(item.wrappedValue.id))
                .accessibilityLabel("Misspelling")
            if boxes.count > 1 {
                EditorBoxButton(icon: .dismiss, size: 13, label: typed.isEmpty ? "Remove misspelling" : "Remove “\(typed)”") {
                    remove(item.wrappedValue)
                }
            }
        }
        .editorBox()
    }

    private var addButton: some View {
        Button(action: addBox) {
            HStack(spacing: 6) {
                Icon(.add, size: 16)
                Text("Add another misspelling")
            }
            .font(.sans(.subheadline, .semibold)).foregroundStyle(Palette.accent)
            // A finger-sized target around the words.
            .padding(.vertical, 12).contentShape(Rectangle()).padding(.vertical, -12)
        }
        .buttonStyle(.press)
    }

    /// Adds a box, which takes focus once it is there, or goes back to the last one while it is still empty.
    private func addBox() {
        if let last = boxes.last, last.text.trimmingCharacters(in: .whitespaces).isEmpty {
            focus.wrappedValue = box(last.id)
        } else {
            boxes.append(MisspellingBox())
        }
    }

    /// Removes a box and moves to the one before it.
    private func remove(_ item: MisspellingBox) {
        guard let index = boxes.firstIndex(where: { $0.id == item.id }) else { return }
        boxes.remove(at: index)
        focus.wrappedValue = box(boxes[max(0, index - 1)].id)
    }
}

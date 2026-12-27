import SwiftUI
import TalkMateCore

/// TalkMate's black-and-white accent, like the app icon, from the desktop theme (`src/styles/theme.css`):
/// near-black in light, and white in dark and on TalkMate's dark backdrops, where it takes a near-black label.
enum TalkMateBrand {
    /// The design's ink and cream (`DESIGN.md`): the accent in light and in dark.
    static let accentLight = Color(red: 32 / 255, green: 29 / 255, blue: 29 / 255)
    static let accentDark = Color(red: 253 / 255, green: 252 / 255, blue: 252 / 255)
    static let accentMutedDark = Color(red: 94 / 255, green: 90 / 255, blue: 90 / 255)
    /// The label on the accent: cream on ink in light, ink on cream in dark.
    static let onAccentLight = accentDark
    static let onAccentDark = accentLight
    /// Errors and destructive actions, the app's `Palette.error`.
    static let errorLight = Color(red: 212 / 255, green: 51 / 255, blue: 47 / 255)
    static let errorDark = Color(red: 255 / 255, green: 115 / 255, blue: 105 / 255)
}

extension CleanupStyle {
    var title: String {
        switch self {
        case .semiCasual: "very casual"
        case .semiFormal: "Casual"
        case .formal: "Formal."
        }
    }
}

/// The five bars of TalkMate's logo: short, tall, tallest, tall, short, in the foreground style.
struct LogoBars: View {
    static let shape: [CGFloat] = [0.35, 0.7, 1, 0.7, 0.35]
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width / 9
            HStack(alignment: .center, spacing: width) {
                ForEach(0..<5, id: \.self) { index in
                    Capsule().fill(.foreground)
                        .frame(width: width, height: max(width, geometry.size.height * Self.shape[index]))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }
}

// MARK: Talk

@MainActor
final class DictationButtonState {
    /// `blocked`: Talk cannot dictate now; `blockedLabel` says why.
    enum Mode { case blocked, ready, recording, working }
    /// A dictation's progress.
    enum Phase: Equatable {
        case starting, recording, transcribing, cleaning
        /// After the Done Button, until the text is in.
        var processing: Bool { self == .transcribing || self == .cleaning }
        /// Talk is gray under the spinner: the microphone is starting, or the text is processed.
        var waiting: Bool { self == .starting || processing }
    }
    var onChange: (() -> Void)?
    var mode = Mode.blocked { didSet { if mode != oldValue { onChange?() } } }
    /// Set while dictation is active, when Talk is gray with a spinner until the microphone records,
    /// then the Done Button, then gray with a spinner again.
    var phase: Phase? { didSet { if phase != oldValue { onChange?() } } }
    /// Why Talk cannot dictate, as the Keyboard Bar says it.
    var blockedLabel: String?
    /// A finger on Talk, which shows its pressed look.
    var pressed = false { didSet { if pressed != oldValue { onChange?() } } }

    /// What VoiceOver calls Talk.
    var talkLabel: String {
        if let phase { return phase.processing ? "Processing dictation" : phase == .starting ? "Starting dictation" : "Done" }
        if mode == .blocked, let blockedLabel { return "Talk, \(blockedLabel)" }
        return "Talk"
    }

    /// Whether a tap on Talk does anything now: not while a dictation is processing.
    /// The tap and Talk's press feedback both read this.
    var talkActs: Bool { phase?.processing != true }

    /// A tap on Talk, which `dictate` handles: it starts, stops, or says why it cannot.
    func tapTalk(dictate: () -> Void) {
        guard talkActs else { return }
        dictate()
    }
}

/// Builds the SwiftUI Options Screen host lazily when a tool is selected so
/// SwiftUI is never booted during cold keyboard launch.
@MainActor
enum OptionsScreenHost {
    static func make(model: OptionsScreenModel) -> UIViewController {
        let host = UIHostingController(rootView: OptionsScreenView(model: model))
        host.view.backgroundColor = .clear
        host.view.isHidden = true
        host.sizingOptions = []
        // The keyboard's safe area is not the Options Screen's: it shifted the rows.
        host.safeAreaRegions = []
        return host
    }
}

// MARK: Options Screen

/// Recents and Shortcuts share one browsing and search surface.
@MainActor
final class OptionsScreenModel: ObservableObject {
    enum Page { case recents, shortcuts }
    enum Filter: String, CaseIterable {
        case all = "All", clipboard = "Clipboard", dictations = "Dictations"
        var icon: IconName {
            switch self {
            case .all: .clock
            case .clipboard: .clipboard
            case .dictations: .mic
            }
        }
    }

    enum Item: Identifiable {
        case dictation(HistoryEntry)
        case clipboard(ClipboardEntry)
        case shortcut(VoiceShortcut)

        var id: String {
            switch self {
            case .dictation(let entry): "dictation-\(entry.id)"
            case .clipboard(let copy): "clipboard-\(copy.id)"
            case .shortcut(let shortcut): "shortcut-\(shortcut.id)"
            }
        }

        var date: Date? {
            switch self {
            case .dictation(let entry): entry.createdAt
            case .clipboard(let copy):
                copy.copiedAt.flatMap { $0 > 0 ? Date(timeIntervalSince1970: Double($0) / 1000) : nil }
            case .shortcut: nil
            }
        }
    }

    struct Insertion: Equatable {
        let text: String
        let verbatim: Bool
    }

    enum Field { case phrase, typedVersion, replacement }
    /// A Shortcut being added, or edited when `original` is set. The keys type into `field`.
    struct ShortcutScreen: Equatable {
        var original: VoiceShortcut?
        var phrase = ""
        var typedVersion: String?
        var replacement = ""
        var field = Field.phrase
        /// The screen's title, which the button that adds a shortcut repeats.
        var title: String { original == nil ? "Add shortcut" : "Edit shortcut" }
        /// The keyboard icon shows once there is a phrase to type something shorter for.
        var canAddTypedVersion: Bool {
            typedVersion == nil && !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var canSave: Bool {
            !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
    /// A short note over the bottom of the list, such as a deletion that Undo reverses.
    struct Notice: Equatable {
        let id = UUID()
        let text: String
        let undoable: Bool
    }

    /// The open Options Screen, or nil while the keys type into the app.
    @Published var page: Page?
    @Published private(set) var searching = false
    @Published private(set) var filter: Filter = .all
    @Published var query = ""
    @Published var shortcutScreen: ShortcutScreen?
    @Published var history: [HistoryEntry] = []
    @Published var recorded: Set<UUID> = []
    @Published private(set) var retranscribing: UUID?
    private(set) var retranscription: Task<Void, Never>?
    var onRetranscribe: (@MainActor (HistoryEntry) async throws -> HistoryEntry)?
    @Published var clipboard: [ClipboardEntry] = []
    @Published var shortcuts: [VoiceShortcut] = []
    @Published var rawShown: Set<UUID> = []
    /// The row swiped open to show its button.
    @Published var swiped: AnyHashable?
    @Published var notice: Notice?
    @Published var available = true
    @Published var loaded = false
    /// The Keyboard Bar's `edgeInset`, so the rows and buttons line up with the keys.
    @Published var edgeInset = KeyboardMetrics.phone.edgeInset
    /// Changes with each load and search, so the list starts again at its first row.
    @Published private(set) var listID = UUID()
    var onInsert: (Insertion) -> Void = { _ in }
    var onCopy: (String) -> Void = { _ in }
    var onSaveToNotes: (String) -> Void = { _ in }
    var onDeleteHistory: (UUID) -> Void = { _ in }
    var onSave: (ShortcutScreen) -> Void = { _ in }
    var onDeleteShortcut: (VoiceShortcut) -> Void = { _ in }
    var onDeleteClipboard: (ClipboardEntry) -> Void = { _ in }
    var onClose: () -> Void = {}
    var onLayoutChange: () -> Void = {}
    /// What the keys type into changed, so Return's label and Shift may change too.
    var onKeysChange: () -> Void = {}
    private var undo: (() -> Void)?
    private var onUndoExpired: (() -> Void)?
    private var noticeReset: Task<Void, Never>?

    /// The version shown and inserted: the AI-cleaned text, or the original after Undo AI edits.
    func text(for entry: HistoryEntry) -> String { rawShown.contains(entry.id) ? entry.rawText : entry.finalText }

    private var search: String { query.trimmingCharacters(in: .whitespaces) }
    private func matches(_ text: String) -> Bool { search.isEmpty || text.localizedStandardContains(search) }
    var shownHistory: [HistoryEntry] { history.filter { matches(text(for: $0)) } }
    var shownClipboard: [ClipboardEntry] { clipboard.filter { matches($0.text) } }
    /// A search finds a shortcut by what you say or by what it inserts.
    var shownShortcuts: [VoiceShortcut] {
        shortcuts.filter { matches($0.phrase) || matches($0.replacement) || matches($0.typedPhrase) }
    }

    var items: [Item] {
        switch page {
        case .recents:
            let dictations = filter == .clipboard ? [] : shownHistory.map(Item.dictation)
            let copies = filter == .dictations ? [] : shownClipboard.map(Item.clipboard)
            return (dictations + copies).sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        case .shortcuts: return shownShortcuts.map(Item.shortcut)
        case nil: return []
        }
    }

    func insertion(for item: Item) -> Insertion? {
        switch item {
        case .dictation(let entry):
            guard entry.hasTranscript else { return nil }
            return Insertion(text: text(for: entry), verbatim: false)
        case .clipboard(let copy): return Insertion(text: copy.text, verbatim: true)
        case .shortcut(let shortcut): return Insertion(text: shortcut.replacement, verbatim: false)
        }
    }

    private var firstInsertion: Insertion? {
        items.lazy.compactMap { self.insertion(for: $0) }.first
    }
    var firstText: String? { firstInsertion?.text }
    var returnEnabled: Bool { shortcutScreen != nil || firstInsertion != nil }

    func selectFilter(_ selection: Filter) {
        guard filter != selection else { return }
        filter = selection
        swiped = nil
        listID = UUID()
        onKeysChange()
    }

    func beginSearch() {
        guard available, page != nil else { return }
        swiped = nil
        searching = true
        listID = UUID()
        onLayoutChange()
    }

    /// Why the Shortcut Screen's phrase can't be saved, as the app's editor says it: another shortcut already
    /// has it as its phrase or a misspelling, or this shortcut's misspellings no longer fit it.
    var shortcutScreenError: String? {
        guard let shortcutScreen else { return nil }
        let phrase = shortcutScreen.phrase.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !phrase.isEmpty else { return nil }
        let others = shortcuts.filter { $0.id != shortcutScreen.original?.id }
        if let owner = ShortcutMisspellings.owner(of: phrase, in: others) {
            return owner.phrase.lowercased() == phrase.lowercased()
                ? "You already have this shortcut" : "“\(phrase.lowercased())” is already a misspelling of \(owner.phrase)"
        }
        if let aliases = shortcutScreen.original?.aliases, !aliases.isEmpty,
           (try? ShortcutMisspellings.validate(aliases, phrase: phrase, others: others)) == nil {
            return "Its misspellings no longer fit. Edit it in TalkMate."
        }
        return nil
    }
    var typedVersionError: String? {
        guard let shortcutScreen else { return nil }
        return VoiceShortcut.typedConflict(phrase: shortcutScreen.phrase, typedVersion: shortcutScreen.typedVersion,
                                           others: shortcuts.filter { $0.id != shortcutScreen.original?.id })
    }
    var canSave: Bool { shortcutScreen?.canSave == true && shortcutScreenError == nil && typedVersionError == nil }
    /// The inserted text starts a sentence, so its first letter is a capital; search and the phrases start lowercase.
    var startsSentence: Bool { shortcutScreen?.field == .replacement && shortcutScreen?.replacement.isEmpty == true }

    /// Shows `page` afresh, as a top-row button opens it.
    func open(_ page: Page) {
        cancelRetranscription()
        self.page = page
        filter = .all
        searching = false
        query = ""
        shortcutScreen = nil
        swiped = nil
        rawShown = []
        recorded = []
        clearNotice()
        loaded = false
        listID = UUID()
    }

    func close() {
        cancelRetranscription()
        page = nil
        searching = false
        query = ""
        shortcutScreen = nil
        swiped = nil
        clearNotice()
    }

    func load(history: [HistoryEntry], recorded: Set<UUID>, clipboard: [ClipboardEntry], shortcuts: [VoiceShortcut]) {
        self.history = history
        self.recorded = recorded
        self.clipboard = clipboard
        self.shortcuts = shortcuts
        loaded = true
        listID = UUID()
    }

    // MARK: Re-transcribe

    enum RetranscriptionError: Error {
        case unavailable, deleted, message(String)
    }

    /// Keep the search and scroll position. Only tapping the text or pressing Return inserts it.
    func retranscribe(_ entry: HistoryEntry) {
        guard page == .recents, recorded.contains(entry.id), retranscribing == nil, let onRetranscribe else { return }
        clearNotice()
        retranscribing = entry.id
        retranscription = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result: Result<HistoryEntry, Error>
            do { result = .success(try await onRetranscribe(entry)) }
            catch { result = .failure(error) }
            guard !Task.isCancelled, let self else { return }
            self.retranscription = nil
            self.retranscribing = nil
            switch result {
            case .success(let updated):
                guard let index = self.history.firstIndex(where: { $0.id == entry.id }) else { return }
                self.rawShown.remove(entry.id)
                self.history[index] = updated
                self.notify("Re-transcribed")
                self.onKeysChange()
            case .failure(RetranscriptionError.unavailable):
                self.recorded.remove(entry.id)
                self.notify("This recording isn't available")
            case .failure(RetranscriptionError.deleted):
                self.history.removeAll { $0.id == entry.id }
                self.notify("This dictation is no longer in History")
                self.onKeysChange()
            case .failure(RetranscriptionError.message(let message)):
                self.notify(message)
            case .failure:
                self.notify("Something went wrong. Try again.")
            }
        }
    }

    func cancelRetranscription() {
        guard let retranscription else { return }
        retranscription.cancel()
        self.retranscription = nil
        retranscribing = nil
    }

    // MARK: Typing from the keys

    func type(_ text: String) {
        swiped = nil
        if var shortcutScreen {
            switch shortcutScreen.field {
            case .phrase: shortcutScreen.phrase = String((shortcutScreen.phrase + text).prefix(200))
            case .typedVersion: shortcutScreen.typedVersion = String(((shortcutScreen.typedVersion ?? "") + text).prefix(200))
            case .replacement: shortcutScreen.replacement = String((shortcutScreen.replacement + text).prefix(5000))
            }
            self.shortcutScreen = shortcutScreen
        } else {
            query = String((query + text).prefix(80))
            listID = UUID()
        }
        onKeysChange()
    }

    func clearSearch() {
        swiped = nil
        query = ""
        listID = UUID()
        onKeysChange()
    }

    func deleteBackward() {
        if var shortcutScreen {
            switch shortcutScreen.field {
            case .phrase: if !shortcutScreen.phrase.isEmpty { shortcutScreen.phrase.removeLast() }
            case .typedVersion: if shortcutScreen.typedVersion?.isEmpty == false { shortcutScreen.typedVersion?.removeLast() }
            case .replacement: if !shortcutScreen.replacement.isEmpty { shortcutScreen.replacement.removeLast() }
            }
            self.shortcutScreen = shortcutScreen
        } else if !query.isEmpty {
            query.removeLast()
            listID = UUID()
        }
        onKeysChange()
    }

    /// In a list, inserts the first row; on the Shortcut Screen, Return moves through the fields until Insert, where it starts a new line.
    func pressReturn() {
        if let shortcutScreen {
            switch shortcutScreen.field {
            case .phrase: focus(shortcutScreen.typedVersion == nil ? .replacement : .typedVersion)
            case .typedVersion: focus(.replacement)
            case .replacement: type("\n")
            }
        } else if let firstInsertion {
            onInsert(firstInsertion)
        }
    }

    // MARK: Rows

    /// A tap on a row inserts it, unless a row is swiped open: then the tap closes that row.
    func tap(_ item: Item) {
        guard swiped == nil else { swiped = nil; return }
        if let insertion = insertion(for: item) { onInsert(insertion) }
    }

    func copy(_ text: String) {
        swiped = nil
        onCopy(text)
        notify("Copied")
    }

    /// Switches a Recents row between its AI-cleaned text and its original transcript.
    func toggleAIEdits(for entry: HistoryEntry) {
        swiped = nil
        if rawShown.contains(entry.id) { rawShown.remove(entry.id) } else { rawShown.insert(entry.id) }
        onKeysChange()
    }

    /// Keep the stored transcript and its recording intact while Undo is available.
    func deleteHistory(_ entry: HistoryEntry) {
        guard page == .recents, retranscribing != entry.id,
              let index = history.firstIndex(where: { $0.id == entry.id }) else { return }
        history.remove(at: index)
        onKeysChange()
        notify("Dictation deleted", undo: { [weak self] in
            guard let self else { return }
            history.insert(entry, at: min(index, history.count))
            onKeysChange()
        }, onExpire: { [weak self] in
            self?.rawShown.remove(entry.id)
            self?.recorded.remove(entry.id)
            self?.onDeleteHistory(entry.id)
        })
    }

    // MARK: Shortcuts

    /// Opens the Shortcut Screen, filled in from `shortcut` to edit it, or empty to add one.
    func openShortcutScreen(editing shortcut: VoiceShortcut?) {
        swiped = nil
        clearNotice()
        searching = false
        shortcutScreen = ShortcutScreen(original: shortcut, phrase: shortcut?.phrase ?? "",
                                        typedVersion: shortcut?.typedVersion, replacement: shortcut?.replacement ?? "")
        onLayoutChange()
    }

    func setTypedVersionVisible(_ visible: Bool) {
        shortcutScreen?.typedVersion = visible ? "" : nil
        focus(visible ? .typedVersion : .phrase)
    }

    /// Moves the caret to `field`, where the keys type next.
    func focus(_ field: Field) {
        shortcutScreen?.field = field
        onKeysChange()
    }

    /// Leaves the Shortcut Screen for the list, as its Cancel Button does and saving or deleting does once stored.
    func closeShortcutScreen() {
        shortcutScreen = nil
        onLayoutChange()
    }

    func save() {
        guard let shortcutScreen, canSave else { return }
        onSave(shortcutScreen)
    }

    // MARK: Notices

    /// Shows `text` for five seconds. With `undo`, the notice has an Undo button that calls it;
    /// `onExpire` runs if the notice ends or is replaced without Undo.
    func notify(_ text: String, undo: (() -> Void)? = nil, onExpire: (() -> Void)? = nil) {
        clearNotice(runExpire: true)
        self.undo = undo
        onUndoExpired = onExpire
        notice = Notice(text: text, undoable: undo != nil)
        noticeReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.clearNotice(runExpire: true)
        }
    }

    func undoLast() {
        let undo = self.undo
        clearNotice(runExpire: false)
        undo?()
    }

    private func clearNotice(runExpire: Bool = true) {
        noticeReset?.cancel()
        noticeReset = nil
        notice = nil
        undo = nil
        let expire = onUndoExpired
        onUndoExpired = nil
        if runExpire { expire?() }
    }
}

extension OptionsScreenModel.Page {
    var title: String { self == .recents ? "Recents" : "Shortcuts" }
    var icon: IconName { KeyboardAppearance.icon(self == .recents ? .recentDictations : .shortcuts) }
}

/// The list replaces the typing surface. Search restores the keys below a horizontal strip.
struct OptionsScreenView: View {
    @ObservedObject var model: OptionsScreenModel
    @Environment(\.colorScheme) private var scheme

    /// Only the existing shortcut editor needs extra room above the full-size keys.
    static let listHeight = KeyboardAppearance.size(.optionsListHeight)
    /// The toolbar above the list or the editor action row.
    static let navHeight = KeyboardAppearance.size(.optionsNavHeight)
    private static let rowHeight = KeyboardAppearance.size(.optionsRowHeight)
    private static let shortcutRowHeight = KeyboardAppearance.size(.optionsShortcutRowHeight)
    /// A row's text, and the smaller line in a Shortcut's row.
    private static let rowFont = KeyboardAppearance.size(.optionsFont)
    private static let detailFont = KeyboardAppearance.size(.optionsDetailFont)

    static var searchHeight: CGFloat { KeyboardBarView.topSpace + navHeight + 44 }

    var body: some View {
        VStack(spacing: 0) {
            if let screen = model.shortcutScreen {
                shortcutScreenView(screen)
                navRow.frame(height: Self.navHeight)
            } else if let page = model.page {
                toolbar(page).frame(height: Self.navHeight)
                if !model.available {
                    empty(.lockClosed, "Allow Full Access in Settings")
                } else if model.searching {
                    results
                } else {
                    listView
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, KeyboardBarView.topSpace)
        .overlay(alignment: .bottom) { noticeView }
        .clipped()
        .accessibilityAction(.escape) { model.onClose() }
    }

    private func title(_ page: OptionsScreenModel.Page) -> String {
        page == .recents && model.filter != .all ? model.filter.rawValue : page.title
    }

    private func toolbar(_ page: OptionsScreenModel.Page) -> some View {
        HStack(spacing: 0) {
            Button { model.onClose() } label: {
                Icon(.dismiss, filled: true, size: 22, fixed: true)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Close")
            if model.searching {
                searchField(page).padding(.horizontal, 4)
            } else {
                Text(title(page)).font(.system(size: 18, weight: .semibold))
                    .padding(.leading, 4)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            if page == .recents && model.available { filterMenu }
            if !model.searching && model.available {
                Button { model.beginSearch() } label: {
                    Image(systemName: "magnifyingglass").font(.system(size: 19, weight: .medium))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Search")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .padding(.horizontal, model.edgeInset + 4)
    }

    private var filterMenu: some View {
        Menu {
            Picker("Filter recents", selection: Binding(get: { model.filter }, set: { model.selectFilter($0) })) {
                ForEach(OptionsScreenModel.Filter.allCases, id: \.self) { filter in
                    Label(filter.rawValue, icon: filter.icon, size: 20).tag(filter)
                }
            }
        } label: {
            Image(systemName: model.filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                .font(.system(size: 21, weight: .medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Filter recents")
        .accessibilityValue(model.filter.rawValue)
    }

    @ViewBuilder private var listView: some View {
        let items = model.items
        if items.isEmpty {
            empty(model.page?.icon ?? .clock, model.loaded ? emptyMessage : "")
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(items) { item in
                        listRow(item)
                            .overlay(alignment: .bottom) {
                                Divider().padding(.leading, model.page == .shortcuts ? 0 : 32)
                            }
                    }
                }
                .padding(.horizontal, model.edgeInset + 12)
            }
            .scrollEdgeEffectHidden(true, for: .all)
            .id(model.listID)
        }
    }

    private var emptyMessage: String {
        if model.page == .shortcuts { return "No shortcuts yet" }
        switch model.filter {
        case .all: return "No recents yet"
        case .clipboard: return "Nothing copied yet"
        case .dictations: return "No dictations yet"
        }
    }

    @ViewBuilder private func listRow(_ item: OptionsScreenModel.Item) -> some View {
        switch item {
        case .dictation:
            row(item)
        case .clipboard(let copy):
            SwipeRow(id: copy.id, open: $model.swiped, icon: .delete, label: "Delete", tint: .red) {
                model.onDeleteClipboard(copy)
            } content: { row(item) }
        case .shortcut(let shortcut):
            SwipeRow(id: shortcut.id, open: $model.swiped, icon: .edit, label: "Edit", tint: nil) {
                model.openShortcutScreen(editing: shortcut)
            } content: { row(item) }
        }
    }

    private func row(_ item: OptionsScreenModel.Item) -> some View {
        Button { model.tap(item) } label: {
            HStack(spacing: 12) {
                switch item {
                case .shortcut(let shortcut):
                    shortcutLabel(shortcut)
                    Spacer(minLength: 0)
                    Image(systemName: "return").font(.system(size: 15)).foregroundStyle(.secondary)
                case .dictation(let entry):
                    Icon(.mic, filled: true, size: 20, fixed: true).foregroundStyle(.secondary)
                    Text(entry.hasTranscript ? model.text(for: entry) : "No transcript")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if model.retranscribing == entry.id { ProgressView().controlSize(.small) }
                case .clipboard(let copy):
                    Icon(KeyboardAppearance.icon(.clipboard), filled: true, size: 20, fixed: true).foregroundStyle(.secondary)
                    Text(copy.text).frame(maxWidth: .infinity, alignment: .leading)
                }
                if let date = item.date {
                    Text(Self.age(date)).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize()
                }
            }
            .lineLimit(1)
            .font(.system(size: Self.rowFont))
            .frame(maxWidth: .infinity, minHeight: model.page == .shortcuts ? Self.shortcutRowHeight : Self.rowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { actions(item) }
    }

    private static func age(_ date: Date) -> String {
        let minutes = Int(max(0, -date.timeIntervalSinceNow) / 60)
        if minutes < 1 { return "Now" }
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 1440 { return "\(minutes / 60)h" }
        return "\(minutes / 1440)d"
    }

    private func shortcutLabel(_ shortcut: VoiceShortcut) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Text(highlighted(shortcut.phrase, size: Self.rowFont)).fontWeight(.medium)
                if let typed = shortcut.typedVersion {
                    Text(highlighted(typed, size: Self.detailFont)).foregroundStyle(.secondary)
                }
            }
            Text(highlighted(shortcut.replacement, size: Self.detailFont)).foregroundStyle(.secondary)
        }
        .lineLimit(1)
    }

    @ViewBuilder private var results: some View {
        let items = model.items.filter { model.insertion(for: $0) != nil }
        if items.isEmpty {
            if model.loaded { Text("No results").foregroundStyle(.secondary).frame(height: 44) }
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 0) {
                    ForEach(items) { item in
                        if item.id != items.first?.id { Divider().frame(height: 26) }
                        Button { model.tap(item) } label: {
                            Group {
                                if case .shortcut(let shortcut) = item {
                                    shortcutLabel(shortcut)
                                } else if let text = model.insertion(for: item)?.text {
                                    Text(highlighted(text, size: 15)).lineLimit(1)
                                }
                            }
                            .frame(minWidth: 44, maxWidth: 220, minHeight: 44)
                            .padding(.horizontal, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: 44)
            .id(model.listID)
        }
    }

    @ViewBuilder private func actions(_ item: OptionsScreenModel.Item) -> some View {
        if let text = model.insertion(for: item)?.text {
            Button { model.copy(text) } label: { Label("Copy", icon: .copy, size: 20) }
        }
        switch item {
        case .clipboard(let copy):
            Button(role: .destructive) { model.onDeleteClipboard(copy) } label: {
                Label("Delete", icon: .delete, size: 20)
            }
        case .shortcut(let shortcut):
            Button { model.openShortcutScreen(editing: shortcut) } label: {
                Label("Edit shortcut", icon: .edit, size: 20)
            }
            Button(role: .destructive) { model.onDeleteShortcut(shortcut) } label: {
                Label("Delete shortcut", icon: .delete, size: 20)
            }
        case .dictation(let entry):
            let text = model.text(for: entry)
            if entry.hasTranscript {
                Button {
                    model.swiped = nil
                    model.onSaveToNotes(text)
                } label: {
                    Label("Save to Notes", icon: .noteEdit, size: 20)
                }
            }
            if model.recorded.contains(entry.id) {
                Button {
                    model.swiped = nil
                    model.retranscribe(entry)
                } label: {
                    Label("Re-transcribe", icon: .refresh, size: 20)
                }
                .disabled(model.retranscribing != nil)
            }
            if entry.hasAIEdit {
                let raw = model.rawShown.contains(entry.id)
                Button {
                    model.toggleAIEdits(for: entry)
                } label: {
                    Label(raw ? "Redo AI edits" : "Undo AI edits", icon: raw ? .sparkle : .undo, size: 20)
                }
            }
            Button(role: .destructive) {
                model.swiped = nil
                model.deleteHistory(entry)
            } label: {
                Label("Delete transcript", icon: .delete, size: 20)
            }
            .disabled(model.retranscribing == entry.id)
        }
    }

    /// `text` on one line, with what the search matched in bold.
    private func highlighted(_ text: String, size: CGFloat) -> AttributedString {
        let line = text.replacingOccurrences(of: "\n", with: " ")
        var result = AttributedString(line)
        result.font = .system(size: size)
        let search = model.query.trimmingCharacters(in: .whitespaces)
        guard !search.isEmpty else { return result }
        var remaining = line.startIndex..<line.endIndex
        while let match = line.range(of: search, options: [.caseInsensitive, .diacriticInsensitive], range: remaining) {
            if let range = Range(match, in: result) { result[range].font = .system(size: size, weight: .bold) }
            remaining = match.upperBound..<line.endIndex
        }
        return result
    }

    private func empty(_ icon: IconName, _ title: String) -> some View {
        HStack(spacing: 8) {
            if !title.isEmpty {
                Icon(icon, size: 20, fixed: true)
                Text(title).font(.system(size: 16, weight: .medium))
            }
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Shortcut Screen

    private static let fieldHeight: CGFloat = 42
    private static let insertHeight: CGFloat = 62

    /// Fits the list's place with the typed version open and an error showing, as nothing here scrolls:
    /// the two phrases share a row. A sideways iPhone, short on room, puts every field in one row.
    private func shortcutScreenView(_ screen: OptionsScreenModel.ShortcutScreen) -> some View {
        GeometryReader { geometry in
            let sideways = geometry.size.height < 150
            let fields = sideways ? AnyLayout(HStackLayout(alignment: .top, spacing: 8))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            VStack(alignment: .leading, spacing: 0) {
                if !sideways {
                    Text(screen.title)
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.bottom, 10)
                        .accessibilityAddTraits(.isHeader)
                }
                fields {
                    phraseFields(screen)
                    field("Insert this instead", screen.replacement, prompt: "linkedin.com/in/your-name", .replacement,
                          focused: screen.field == .replacement, lines: sideways ? 1 : 2)
                }
                if let error = model.shortcutScreenError ?? model.typedVersionError {
                    Text(error).font(.system(size: 13)).foregroundStyle(errorColor).lineLimit(2)
                        .padding(.horizontal, 6).padding(.top, 6)
                }
            }
            .padding(.top, 6)
            .padding(.horizontal, model.edgeInset + 6)
        }
    }

    /// The phrase, and beside it the typed version once the keyboard icon has opened it.
    private func phraseFields(_ screen: OptionsScreenModel.ShortcutScreen) -> some View {
        HStack(alignment: .top, spacing: 8) {
            field(screen.typedVersion == nil ? "When I say or type" : "When I say", screen.phrase, prompt: "my LinkedIn", .phrase,
                  focused: screen.field == .phrase, hasButton: screen.canAddTypedVersion)
                .overlay(alignment: .bottomTrailing) {
                    if screen.canAddTypedVersion { typedVersionButton(add: true) }
                }
            if let typedVersion = screen.typedVersion {
                field("When I type", typedVersion, prompt: "", .typedVersion,
                      focused: screen.field == .typedVersion, hasButton: true)
                    .overlay(alignment: .bottomTrailing) { typedVersionButton(add: false) }
            }
        }
    }

    private func typedVersionButton(add: Bool) -> some View {
        Button { model.setTypedVersionVisible(add) } label: {
            Icon(add ? .keyboard : .dismiss, size: add ? 20 : 14, fixed: true)
                .foregroundStyle(hintColor)
                .frame(width: 44, height: Self.fieldHeight).contentShape(Rectangle())
        }
        .buttonStyle(.pressIcon)
        .accessibilityLabel(add ? "Type something shorter" : "Remove typed version")
    }

    /// A boxed field the keys type into while it has the caret. A tap moves the caret to it.
    /// `hasButton` leaves room for the button over its trailing end.
    private func field(_ label: String, _ value: String, prompt: String, _ which: OptionsScreenModel.Field,
                       focused: Bool, lines: Int = 1, hasButton: Bool = false) -> some View {
        let box = RoundedRectangle(cornerRadius: KeyboardAppearance.size(.optionsFieldRadius), style: .continuous)
        return Button { model.focus(which) } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(label).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                    .padding(.horizontal, 6)
                CaretText(value: value, prompt: prompt, focused: focused, size: 16, lines: lines)
                    .padding(.top, 11).padding(.leading, 12).padding(.trailing, hasButton ? 44 : 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: lines == 1 ? Self.fieldHeight : Self.insertHeight, alignment: .top)
                    .background(box.fill(highlightColor))
                    .overlay(box.strokeBorder(focused ? filledColor : Color.clear, lineWidth: 1.5))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(value.isEmpty ? prompt : value)
    }

    // MARK: Row under the list

    @ViewBuilder private var navRow: some View {
        HStack(spacing: 6) {
            if let shortcutScreen = model.shortcutScreen {
                roundButton(.dismiss, label: "Cancel") { model.closeShortcutScreen() }
                if let original = shortcutScreen.original {
                    roundButton(.delete, label: "Delete shortcut", tint: errorColor) { model.onDeleteShortcut(original) }
                }
                Spacer(minLength: 0)
                saveButton(shortcutScreen.original == nil ? shortcutScreen.title : "Save")
                    .disabled(!model.canSave)
            }
        }
        .padding(.horizontal, model.edgeInset)
        .foregroundStyle(.primary)
    }

    /// The Search Field: what the keys typed. Its prompt names the open Options Screen.
    private func searchField(_ page: OptionsScreenModel.Page) -> some View {
        HStack(spacing: 6) {
            // Apple's magnifier, as in the emoji keyboard's search.
            Image(systemName: "magnifyingglass").font(.system(size: 16, weight: .medium)).foregroundStyle(hintColor)
            CaretText(value: model.query, prompt: "Search " + title(page).lowercased(), focused: true, size: 16, lines: 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !model.query.isEmpty {
                Button { model.clearSearch() } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 17)).foregroundStyle(hintColor)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.pressIcon)
            }
        }
        .padding(.leading, 14).padding(.trailing, model.query.isEmpty ? 14 : 0)
        .frame(height: KeyboardBarView.roundButtonSize)
        .background(Capsule().fill(Color.primary.opacity(scheme == .dark ? 0.1 : 0.06)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Search " + title(page).lowercased())
        .accessibilityValue(model.query)
        .accessibilityActions {
            if !model.query.isEmpty { Button("Clear search") { model.clearSearch() } }
        }
    }

    /// Saves the Shortcut Screen's shortcut, spelled out in Talk's accent.
    private func saveButton(_ title: String) -> some View {
        Button { model.save() } label: {
            Text(title).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                .foregroundStyle(filledLabel)
                .padding(.horizontal, 22)
                .frame(height: KeyboardBarView.roundButtonSize)
        }
        .buttonStyle(RoundButtonStyle(fill: filledColor, pressed: filledColor.opacity(0.7)))
    }

    private func roundButton(_ icon: IconName, label: String, tint: Color? = nil, filled: Bool = false, bare: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Icon(icon, size: KeyboardBarView.iconSize, fixed: true)
                .foregroundStyle(filled ? AnyShapeStyle(filledLabel) : tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary))
                .frame(width: KeyboardBarView.roundButtonSize, height: KeyboardBarView.roundButtonSize)
        }
        // A Back Button is a bare icon everywhere; its circle shows only under a finger.
        .buttonStyle(RoundButtonStyle(fill: filled ? filledColor : bare ? .clear : highlightColor,
                                      pressed: filled ? filledColor.opacity(0.7) : pressedColor))
        .accessibilityLabel(label)
    }

    // MARK: Notice

    @ViewBuilder private var noticeView: some View {
        if let notice = model.notice {
            HStack(spacing: 12) {
                Text(notice.text).font(.system(size: 15)).lineLimit(1)
                Spacer(minLength: 0)
                if notice.undoable {
                    Button("Undo") { model.undoLast() }.font(.system(size: 15, weight: .semibold)).buttonStyle(.press)
                }
            }
            .foregroundStyle(Color(uiColor: .systemBackground))
            .padding(.horizontal, 18)
            .frame(height: 44)
            .background(Capsule().fill(Color(uiColor: .label)))
            .padding(.horizontal, model.edgeInset + 6)
            .padding(.bottom, 6)
            .id(notice.id)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: Colors

    private var palette: KeyPalette { KeyPalette(dark: scheme == .dark) }
    /// The keycap color: the first row's highlight, the round buttons and the Shortcut Screen's fields, so they
    /// read as part of the keyboard.
    private var highlightColor: Color { Color(uiColor: palette.key) }
    /// A held round button: the pressed keycap color.
    private var pressedColor: Color { Color(uiColor: palette.pressed) }
    private var hintColor: Color { Color(uiColor: palette.hint) }
    private var errorColor: Color { scheme == .dark ? TalkMateBrand.errorDark : TalkMateBrand.errorLight }
    /// Save and ＋ in Talk's accent, and the label on it. Built in: white in dark, near-black in light.
    private var filledColor: Color { Color(uiColor: KeyboardBarView.accentColor(dark: scheme == .dark)) }
    private var filledLabel: Color { Color(uiColor: KeyboardBarView.onAccentColor(dark: scheme == .dark)) }
}

/// An Options Screen's round button: a circle, or a capsule around a word, that takes its pressed
/// color the moment a finger lands, with no fade, as the Keyboard Bar's round buttons do.
private struct RoundButtonStyle: ButtonStyle {
    let fill: Color
    let pressed: Color
    /// How far past the button a touch still lands, so the target is 44 points: 1 around the
    /// built-in 42-point button.
    private static let reach = max(0, (44 - KeyboardBarView.roundButtonSize) / 2)
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Capsule().fill(configuration.isPressed ? pressed : fill))
            // A finger-sized target around the button, without moving its neighbours.
            .padding(Self.reach).contentShape(Rectangle()).padding(-Self.reach)
            .opacity(isEnabled ? 1 : 0.4)
            .transaction { $0.animation = nil }
    }
}

/// Text the keys type into: `value` with a blinking caret after it, or the caret before a gray
/// `prompt` while empty. Long text keeps its end, where the caret is, in view.
private struct CaretText: View {
    let value: String
    let prompt: String
    let focused: Bool
    let size: CGFloat
    let lines: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = KeyPalette(dark: scheme == .dark)
        let ink = Color(uiColor: palette.primary)
        let hint = Color(uiColor: palette.hint)
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let on = focused && Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
            let caret = Text("|").foregroundStyle(ink.opacity(on ? 1 : 0))
            Group {
                if value.isEmpty { Text("\(caret)\(Text(prompt).foregroundStyle(hint))") }
                else { Text("\(Text(value))\(caret)") }
            }
            .font(.system(size: size))
            .lineLimit(lines)
            .truncationMode(.head)
        }
    }
}

/// A row that slides left under a finger to show one round button, as in T3 Code. Only one row
/// shows its button at a time; a tap anywhere else in the list closes it.
private struct SwipeRow<Content: View>: View {
    let id: AnyHashable
    @Binding var open: AnyHashable?
    let icon: IconName
    let label: String
    let tint: Color?
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var scheme
    @State private var drag: CGFloat = 0

    private static var width: CGFloat { 60 }

    var body: some View {
        let start: CGFloat = open == id ? -Self.width : 0
        let offset = min(0, max(-Self.width - 24, start + drag))
        ZStack(alignment: .trailing) {
            Button {
                open = nil
                action()
            } label: {
                Icon(icon, size: 18, fixed: true)
                    .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary))
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Color.primary.opacity(scheme == .dark ? 0.14 : 0.08)))
            }
            .buttonStyle(.pressIcon)
            .frame(width: Self.width)
            .opacity(min(1, -offset / Self.width))
            .accessibilityHidden(true)
            content().offset(x: offset)
        }
        .clipped()
        .gesture(HorizontalPan(changed: { drag = $0 }, ended: { translation, velocity in
            let end = start + translation
            withAnimation(.snappy(duration: 0.25)) {
                drag = 0
                if end < -Self.width / 2 || velocity < -400 { open = id } else if open == id { open = nil }
            }
        }))
        .animation(.snappy(duration: 0.25), value: open == id)
        .accessibilityAction(named: label, action)
    }
}

/// A pan that starts only when the finger moves sideways, so the list still scrolls up and down.
private struct HorizontalPan: UIGestureRecognizerRepresentable {
    let changed: (CGFloat) -> Void
    let ended: (_ translation: CGFloat, _ velocity: CGFloat) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let translation = pan.translation(in: pan.view).x
        switch pan.state {
        case .changed: changed(translation)
        case .ended: ended(translation, pan.velocity(in: pan.view).x)
        case .cancelled, .failed: ended(0, 0)
        default: break
        }
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y) * 1.5
        }
    }
}

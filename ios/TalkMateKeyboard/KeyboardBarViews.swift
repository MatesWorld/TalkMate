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

/// Builds the SwiftUI Options Screen host lazily when the user opens an Options Row button so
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

/// An Options Screen, opened over the keys by an Options Row button: Recent Dictations, Clipboard, or
/// Shortcuts, with a Search Field under it that the keys type into. Shortcuts also has the
/// Shortcut Screen, which adds or edits one. The keyboard fills it and acts on its callbacks.
@MainActor
final class OptionsScreenModel: ObservableObject {
    /// The Options Screens. The Keyboard look orders their buttons in the Options Row (`KeyboardBarView`):
    /// built in, the ones people open most come first.
    enum Page: CaseIterable { case history, shortcuts, clipboard }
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
    /// The row just copied, which shows a checkmark for a moment.
    @Published var copied: AnyHashable?
    /// The row swiped open to show its button.
    @Published var swiped: AnyHashable?
    @Published var notice: Notice?
    @Published var available = true
    @Published var loaded = false
    /// The Keyboard Bar's `edgeInset`, so the rows and buttons line up with the keys.
    @Published var edgeInset = KeyboardMetrics.phone.edgeInset
    /// Changes with each load and search, so the list starts again at its first row.
    @Published private(set) var listID = UUID()
    var onInsert: (String) -> Void = { _ in }
    var onCopy: (String) -> Void = { _ in }
    var onSaveToNotes: (String) -> Void = { _ in }
    var onDeleteHistory: (UUID) -> Void = { _ in }
    var onSave: (ShortcutScreen) -> Void = { _ in }
    var onDeleteShortcut: (VoiceShortcut) -> Void = { _ in }
    var onDeleteClipboard: (ClipboardEntry) -> Void = { _ in }
    var onClose: () -> Void = {}
    /// What the keys type into changed, so Return's label and Shift may change too.
    var onKeysChange: () -> Void = {}
    private var undo: (() -> Void)?
    private var onUndoExpired: (() -> Void)?
    private var copyReset: Task<Void, Never>?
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

    /// What Return inserts: the list's first row, which shows highlighted.
    var firstText: String? {
        switch page {
        case .history?: shownHistory.first.flatMap { $0.hasTranscript ? text(for: $0) : nil }
        case .clipboard?: shownClipboard.first?.text
        case .shortcuts?: shownShortcuts.first?.replacement
        case nil: nil
        }
    }
    var returnEnabled: Bool { shortcutScreen != nil || firstText != nil }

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
        query = ""
        shortcutScreen = nil
        swiped = nil
        rawShown = []
        recorded = []
        copied = nil
        clearNotice()
        loaded = false
        listID = UUID()
    }

    func close() {
        cancelRetranscription()
        page = nil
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
        guard page == .history, recorded.contains(entry.id), retranscribing == nil, let onRetranscribe else { return }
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
        } else if let firstText {
            onInsert(firstText)
        }
    }

    // MARK: Rows

    /// A tap on a row inserts it, unless a row is swiped open: then the tap closes that row.
    func tap(_ text: String) {
        guard swiped == nil else { swiped = nil; return }
        onInsert(text)
    }

    /// Copies `text` and briefly marks the row `key` as copied.
    func copy(_ text: String, key: AnyHashable) {
        swiped = nil
        onCopy(text)
        copied = key
        copyReset?.cancel()
        copyReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.copied = nil
        }
    }

    /// Switches a Recents row between its AI-cleaned text and its original transcript.
    func toggleAIEdits(for entry: HistoryEntry) {
        swiped = nil
        if rawShown.contains(entry.id) { rawShown.remove(entry.id) } else { rawShown.insert(entry.id) }
        onKeysChange()
    }

    /// Keep the stored transcript and its recording intact while Undo is available.
    func deleteHistory(_ entry: HistoryEntry) {
        guard page == .history, retranscribing != entry.id,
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
        shortcutScreen = ShortcutScreen(original: shortcut, phrase: shortcut?.phrase ?? "",
                                        typedVersion: shortcut?.typedVersion, replacement: shortcut?.replacement ?? "")
        onKeysChange()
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
        onKeysChange()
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
    var title: String {
        switch self {
        case .history: "Recent dictations"
        case .clipboard: "Clipboard"
        case .shortcuts: "Shortcuts"
        }
    }
    var icon: IconName {
        switch self {
        case .history: KeyboardAppearance.icon(.recentDictations)
        case .clipboard: KeyboardAppearance.icon(.clipboard)
        case .shortcuts: KeyboardAppearance.icon(.shortcuts)
        }
    }
    var searchPrompt: String {
        switch self {
        case .history: "Search recents"
        case .clipboard: "Search clipboard"
        case .shortcuts: "Search shortcuts"
        }
    }
}

/// The open Options Screen: its list over its search row, or the Shortcut Screen over its Cancel and Save Buttons. Rows sit on the
/// keyboard's own background; the first one is highlighted in the keycap color, since Return inserts
/// it. Tapping a row inserts it at the cursor.
struct OptionsScreenView: View {
    @ObservedObject var model: OptionsScreenModel
    @Environment(\.colorScheme) private var scheme

    /// The list's rows, about four of them, above its search row.
    static let listHeight = KeyboardAppearance.size(.optionsListHeight)
    /// The row under the list: the Back Button, the Search Field and the New Button, or the Shortcut Screen's buttons.
    static let navHeight = KeyboardAppearance.size(.optionsNavHeight)
    private static let rowHeight = KeyboardAppearance.size(.optionsRowHeight)
    private static let shortcutRowHeight = KeyboardAppearance.size(.optionsShortcutRowHeight)
    /// A row's text, and the smaller line in a Shortcut's row.
    private static let rowFont = KeyboardAppearance.size(.optionsFont)
    private static let detailFont = KeyboardAppearance.size(.optionsDetailFont)

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let shortcutScreen = model.shortcutScreen { shortcutScreenView(shortcutScreen) } else { listView }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .overlay(alignment: .bottom) { noticeView }
            .clipped()
            navRow.frame(height: Self.navHeight)
        }
        .padding(.top, KeyboardBarView.topSpace)
    }

    // MARK: Lists

    @ViewBuilder private var listView: some View {
        if !model.available {
            empty(.lockClosed, "Allow Full Access in Settings")
        } else {
            switch model.page {
            case .history?:
                let rows = model.shownHistory
                if rows.isEmpty { empty(.mic, emptyTitle(model.history.isEmpty, "No dictations yet")) }
                else {
                    scroll {
                        ForEach(Self.days(rows)) { day in
                            header(day.title)
                            ForEach(day.entries) { historyRow($0, first: $0.id == rows.first?.id) }
                        }
                    }
                }
            case .clipboard?:
                let rows = model.shownClipboard
                if rows.isEmpty { empty(.clipboard, emptyTitle(model.clipboard.isEmpty, "Nothing copied yet")) }
                else {
                    scroll {
                        header("Clipboard")
                        ForEach(rows) { clipboardRow($0, first: $0.id == rows.first?.id) }
                    }
                }
            case .shortcuts?:
                let rows = model.shownShortcuts
                if rows.isEmpty { empty(.bolt, emptyTitle(model.shortcuts.isEmpty, "No shortcuts yet")) }
                else {
                    scroll {
                        header("Shortcuts")
                        ForEach(rows, id: \.id) { shortcutRow($0, first: $0.id == rows.first?.id) }
                    }
                }
            case nil: EmptyView()
            }
        }
    }

    /// Nothing while the list loads; then "No results" for a search that finds nothing.
    private func emptyTitle(_ none: Bool, _ title: String) -> String {
        guard model.loaded else { return "" }
        return none ? title : "No results"
    }

    private func scroll<Content: View>(@ViewBuilder _ rows: () -> Content) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, content: rows)
                .padding(.horizontal, model.edgeInset)
                .padding(.bottom, 8)
        }
        // iOS fades a scroll view's top edge as if a toolbar sat over it, which hid the first row.
        .scrollEdgeEffectHidden(true, for: .all)
        // A reused list kept its old scroll position, which hid the first row.
        .id(model.listID)
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private struct Day: Identifiable {
        let title: String
        var entries: [HistoryEntry]
        var id: String { title }
    }

    /// Dictations grouped by the day they were made, newest first.
    private static func days(_ entries: [HistoryEntry]) -> [Day] {
        var days: [Day] = []
        for entry in entries {
            let title = dayTitle(entry.createdAt)
            if days.last?.title == title { days[days.count - 1].entries.append(entry) } else { days.append(Day(title: title, entries: [entry])) }
        }
        return days
    }

    private static func dayTitle(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
    }

    private func historyRow(_ entry: HistoryEntry, first: Bool) -> some View {
        let text = model.text(for: entry)
        return row(entry.hasTranscript ? text : nil, first: first && entry.hasTranscript, hint: "Inserts this dictation") {
            if model.retranscribing == entry.id {
                ProgressView().controlSize(.small).frame(width: 30, height: 30)
                    .accessibilityLabel("Re-transcribing")
            }
            if entry.hasTranscript {
                copyButton(text, key: "history-\(entry.id)", label: "Copy transcript")
            }
            moreMenu {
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
    }

    private func clipboardRow(_ item: ClipboardEntry, first: Bool) -> some View {
        SwipeRow(id: item.id, open: $model.swiped, icon: .delete, label: "Delete", tint: .red) {
            model.onDeleteClipboard(item)
        } content: {
            row(item.text, first: first, hint: "Inserts this text") {
                copyButton(item.text, key: "clipboard-\(item.id)", label: "Copy")
                moreMenu {
                    Button(role: .destructive) {
                        model.swiped = nil
                        model.onDeleteClipboard(item)
                    } label: {
                        Label("Delete", icon: .delete, size: 20)
                    }
                }
            }
        }
    }

    private func shortcutRow(_ shortcut: VoiceShortcut, first: Bool) -> some View {
        SwipeRow(id: shortcut.id, open: $model.swiped, icon: .edit, label: "Edit", tint: nil) {
            model.openShortcutScreen(editing: shortcut)
        } content: {
            row(shortcut.replacement, phrase: shortcut.phrase, typedVersion: shortcut.typedVersion, first: first, hint: "Inserts this shortcut") {
                copyButton(shortcut.replacement, key: "shortcut-\(shortcut.id)", label: "Copy text")
                moreMenu {
                    Button {
                        model.openShortcutScreen(editing: shortcut)
                    } label: {
                        Label("Edit shortcut", icon: .edit, size: 20)
                    }
                    Button(role: .destructive) {
                        model.swiped = nil
                        model.onDeleteShortcut(shortcut)
                    } label: {
                        Label("Delete shortcut", icon: .delete, size: 20)
                    }
                }
            }
        }
    }

    /// One line of `text`, which inserts it when tapped, followed by the row's bare trailing controls.
    /// A shortcut leads with its `phrase`, with the text it inserts small underneath.
    private func row<Trailing: View>(_ text: String?, phrase: String? = nil, typedVersion: String? = nil, first: Bool, hint: String,
                                     @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 2) {
            // A button rather than a tap gesture, so the tap that stops a moving list does not insert.
            if let text {
                Button { model.tap(text) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        if let phrase {
                            HStack(spacing: 8) {
                                Text(highlighted(phrase, size: Self.rowFont))
                                if let typedVersion {
                                    HStack(spacing: 4) {
                                        Icon(.keyboard, size: 12, fixed: true)
                                        Text(highlighted(typedVersion, size: Self.detailFont))
                                    }
                                    .foregroundStyle(.secondary)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel("When I type, \(typedVersion)")
                                }
                            }
                            .lineLimit(1)
                            Text(highlighted(text, size: Self.detailFont)).foregroundStyle(.secondary).lineLimit(1)
                        } else {
                            Text(highlighted(text, size: Self.rowFont)).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(hint)
            } else {
                Text("No transcript").font(.system(size: Self.rowFont)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 2) {
                trailing()
            }
            .foregroundStyle(.secondary)
        }
        .padding(.leading, 12).padding(.trailing, 4)
        .frame(height: phrase == nil ? Self.rowHeight : Self.shortcutRowHeight)
        .background(RoundedRectangle(cornerRadius: KeyboardAppearance.size(.optionsRowRadius), style: .continuous).fill(first ? highlightColor : .clear))
        .foregroundStyle(.primary)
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

    private func copyButton(_ text: String, key: AnyHashable, label: String) -> some View {
        Button { model.copy(text, key: key) } label: {
            Icon(model.copied == key ? .checkmark : .copy, size: 17, fixed: true)
                .frame(width: 34, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressIcon)
        .accessibilityLabel(label)
    }

    private func moreMenu<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Menu(content: content) {
            Icon(.moreVertical, size: 18, fixed: true)
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 30)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More options")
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
            } else if let page = model.page {
                roundButton(KeyboardAppearance.icon(.back), label: "Back", bare: true) { model.onClose() }
                searchField(page)
                if page == .shortcuts, model.available {
                    roundButton(.add, label: "Add shortcut", filled: true) { model.openShortcutScreen(editing: nil) }
                }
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
            CaretText(value: model.query, prompt: page.searchPrompt, focused: true, size: 16, lines: 1)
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
        .frame(height: KeyboardBarView.talkSize)
        .background(Capsule().fill(Color.primary.opacity(scheme == .dark ? 0.1 : 0.06)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(page.searchPrompt)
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
                .frame(height: KeyboardBarView.talkSize)
        }
        .buttonStyle(RoundButtonStyle(fill: filledColor, pressed: filledColor.opacity(0.7)))
    }

    private func roundButton(_ icon: IconName, label: String, tint: Color? = nil, filled: Bool = false, bare: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Icon(icon, size: KeyboardBarView.iconSize, fixed: true)
                .foregroundStyle(filled ? AnyShapeStyle(filledLabel) : tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary))
                .frame(width: KeyboardBarView.talkSize, height: KeyboardBarView.talkSize)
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
    private static let reach = max(0, (44 - KeyboardBarView.talkSize) / 2)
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

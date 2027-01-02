import AVFAudio
import SwiftUI
import TalkMateCore

/// The desktop Home, stacked for iPhone: the setup notice, the hero card, the three stats
/// cards, then Recents grouped by day. With room for both, such as a 13-inch iPad or an unfolded
/// iPhone Duo held sideways, the stats move to a column of their own, as on the desktop.
struct HomeView: View {
    @ObservedObject var coordinator: DictationCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var deletes: UndoDelete
    @State private var entries: [RecentEntry] = []
    /// The dictations whose recording is still kept, which Re-transcribe can run on.
    @State private var recorded: Set<UUID> = []
    /// Why Re-transcribe last failed, until the user has read it.
    @State private var retranscribeFailure: String?
    @State private var stats: DictationStats?
    @State private var loaded = false
    @State private var query = ""
    @State private var keyboardReady = KeyboardPreferences.keyboardReady
    @State private var showsSetup = false
    @State private var roomForStats = false
    @AppStorage("onboardingComplete") private var onboardingComplete = false
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The stats column, and the narrowest Home, inside the safe area, that keeps the main column as
    /// wide as on a 375-point iPhone.
    private static let statsWidth: CGFloat = 300
    private static let statsBesideFrom: CGFloat = 692

    var body: some View {
        // Accessibility text sizes need the full width for the stats.
        let statsBeside = roomForStats && !typeSize.isAccessibilitySize
        NavigationStack {
            ScrollView {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 16) {
                        if !keyboardReady {
                            SetupBanner { showsSetup = true }
                        }
                        HeroCard(coordinator: coordinator)
                        if loaded {
                            if let stats, !statsBeside { StatsColumn(stats: stats) }
                            HistoryList(entries: visible, query: $query, recorded: recorded, retranscribing: coordinator.retranscribing,
                                        saveToNotes: { coordinator.saveNote(html: NoteText.html(fromPlainText: $0)) },
                                        retranscribe: retranscribe, delete: delete).padding(.top, 8)
                        }
                    }
                    if loaded, let stats, statsBeside {
                        StatsColumn(stats: stats).frame(width: Self.statsWidth)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .onGeometryChange(for: Bool.self) {
                $0.size.width - $0.safeAreaInsets.leading - $0.safeAreaInsets.trailing >= Self.statsBesideFrom
            } action: { roomForStats = $0 }
            .canvasBackground()
        }
        .task(id: coordinator.historyRevision) { await reload() }
        // A dictation that waits to be deleted leaves the stats with the list.
        .onChange(of: deletes.hidden) { updateStats() }
        // First-run setup can ready the keyboard, and nothing else tells Home.
        .onChange(of: onboardingComplete) { keyboardReady = KeyboardPreferences.keyboardReady }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            keyboardReady = KeyboardPreferences.keyboardReady
            Task { await reload() }
        }
        .sheet(isPresented: $showsSetup, onDismiss: { keyboardReady = KeyboardPreferences.keyboardReady }) {
            NavigationStack { KeyboardSetupView() }.undoBanner()
        }
        .alert(retranscribeFailure ?? "", isPresented: Binding(get: { retranscribeFailure != nil }, set: { if !$0 { retranscribeFailure = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }

    private func reload() async {
        entries = await coordinator.recents()
        recorded = coordinator.recordingIDs()
        updateStats()
        loaded = true
    }

    /// Recents without the items that wait to be deleted.
    private var visible: [RecentEntry] {
        deletes.hidden.isEmpty ? entries : entries.filter { !deletes.hidden.contains($0.id) }
    }

    /// Counted once per change rather than on every redraw.
    private func updateStats() {
        stats = DictationStats(entries: visible.compactMap(\.dictation).map { (date: $0.createdAt, text: $0.finalText) }, now: Date(), activityDays: Heatmap.dayCount)
    }

    private func retranscribe(_ entry: HistoryEntry) {
        Task { retranscribeFailure = await coordinator.retranscribe(entry) }
    }

    private func delete(_ entry: RecentEntry) {
        deletes.delete(entry.id, text: entry.dictation == nil ? "Deleted from Clipboard" : "Dictation deleted") {
            switch entry {
            case .clipboard(let copy):
                if let failure = await coordinator.deleteClipboard(copy.id) { return failure }
            case .dictation(let dictation):
                guard await coordinator.deleteHistory(dictation.id) else { return "Couldn't delete the dictation. Try again." }
            }
            // A reload that started before the delete may have put the row back.
            await reload()
            return nil
        }
    }
}

// MARK: Notices

/// Like the desktop's permission banner: shown until the keyboard has run with Full Access.
private struct SetupBanner: View {
    let fix: () -> Void
    var body: some View {
        Button(action: fix) {
            HStack(spacing: 8) {
                Icon(.warning, size: 20).foregroundStyle(Palette.warning)
                Text("Keyboard setup needed").font(.sans(.subheadline, .medium)).foregroundStyle(Palette.text)
                Spacer()
                Text("Fix").font(.sans(.subheadline, .semibold)).underline().foregroundStyle(Palette.accent)
            }
            .padding(.leading, 12).padding(.trailing, 16).padding(.vertical, 12).frame(minHeight: 48)
            .background(RoundedRectangle(cornerRadius: Corner.card, style: .continuous).fill(Palette.warning.opacity(0.1)))
            .overlay(RoundedRectangle(cornerRadius: Corner.card, style: .continuous).strokeBorder(Palette.warning.opacity(0.4)))
        }
        .buttonStyle(.press)
    }
}

// MARK: Hero

/// "TalkMate's ready to listen" on the desktop's backdrop, with where to dictate: the TalkMate
/// keyboard. Before the models are in, it offers their download instead.
private struct HeroCard: View {
    @ObservedObject var coordinator: DictationCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            title
                .font(.sans(.title, .semibold))
                .tracking(-0.42)
                .foregroundStyle(Palette.onInk)
                .accessibilityAddTraits(.isHeader)
            detail
        }
        .padding(24)
        .frame(maxWidth: .infinity, minHeight: 190, alignment: .leading)
        .background(Backdrop(name: "backdrop-home.jpg"))
        .clipShape(RoundedRectangle(cornerRadius: Corner.banner, style: .continuous))
    }

    @ViewBuilder private var title: some View {
        if coordinator.ready {
            Text("TalkMate’s ready to listen")
        } else if coordinator.progress != nil {
            Text("Getting ready…")
        } else {
            Text("Get TalkMate ready")
        }
    }

    /// Status lines that only restate what the card already shows.
    private static let quietStatus: Set<String> = ["Ready", "Done", "Download models to begin", "Downloading models", "Cancelled"]

    @ViewBuilder private var detail: some View {
        if !coordinator.ready {
            if let progress = coordinator.progress {
                ProgressView(value: progress).tint(TalkMateBrand.accentDark)
                Button("Cancel") { coordinator.cancelDownload() }.buttonStyle(OnInkButtonStyle())
            } else {
                Button("Download · \(coordinator.downloadSize)") { coordinator.downloadModels() }
                    .buttonStyle(OnInkButtonStyle())
            }
            if !Self.quietStatus.contains(coordinator.status) {
                Text(coordinator.status).font(.sans(.footnote, .medium)).foregroundStyle(TalkMateBrand.accentDark)
            }
        } else {
            Text("Tap \(Text("Talk").font(.sans(.subheadline, .semibold)).foregroundStyle(TalkMateBrand.accentDark)) on the TalkMate keyboard and speak")
                .font(.sans(.subheadline))
                .foregroundStyle(Palette.onInk.opacity(0.72))
        }
    }
}

/// The desktop hero's outlined button on the dark backdrop.
private struct OnInkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.sans(.subheadline, .medium))
            .foregroundStyle(Palette.onInk)
            .padding(.horizontal, 16).padding(.vertical, 9).frame(minHeight: 38)
            .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(Color.white.opacity(configuration.isPressed ? 0.12 : 0)))
            .overlay(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).strokeBorder(Color.white.opacity(0.3)))
            // The whole button takes taps, not just its label.
            .contentShape(RoundedRectangle(cornerRadius: Corner.control, style: .continuous))
            .pressFeedback(configuration.isPressed)
    }
}

// MARK: Stats

/// The desktop's stats rail: today, the last seven days, and the streak, each on its own card.
private struct StatsColumn: View {
    let stats: DictationStats

    var body: some View {
        VStack(spacing: 16) {
            StatCard {
                StatLine(title: "Today", words: stats.today.words, dictations: stats.today.dictations)
            }
            StatCard {
                StatLine(title: "Last 7 days", words: stats.weekWords, dictations: stats.weekDictations)
                WeekBars(days: stats.week).padding(.top, 18)
            }
            StatCard {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(stats.currentStreak)-day streak")
                        .font(.sans(.title3, .medium)).tracking(-0.16).foregroundStyle(Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Text("Best \(stats.bestStreak)").font(.sans(.caption, .medium)).monospacedDigit().foregroundStyle(Palette.whisper)
                }
                Heatmap(days: stats.activity).padding(.top, 18)
            }
        }
    }
}

/// Sits on the plain surface, as on the desktop, where empty heatmap days stay visible.
private struct StatCard<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card(fill: Palette.surface)
    }
}

private struct StatLine: View {
    let title: String
    let words: Int
    let dictations: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow(text: title)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(words.formatted()).font(.sans(.title, .semibold)).tracking(-0.42).monospacedDigit().foregroundStyle(Palette.text)
                Text("words").font(.sans(.subheadline)).foregroundStyle(Palette.muted)
            }
            .padding(.top, 14)
            Text(dictations == 1 ? "1 dictation" : "\(dictations) dictations")
                .font(.sans(.footnote)).foregroundStyle(Palette.muted).padding(.top, 8)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Seven bars, oldest first: today in bright green, every other day with words in soft green.
private struct WeekBars: View {
    let days: [DictationStats.Day]
    private let plot: CGFloat = 80

    var body: some View {
        let most = max(days.map(\.words).max() ?? 0, 1)
        HStack(alignment: .bottom, spacing: 9) {
            ForEach(days.indices, id: \.self) { index in
                let day = days[index]
                let today = index == days.count - 1
                let fill = day.words == 0 ? Palette.barIdle : today ? Palette.chart : Palette.chartMuted
                VStack(spacing: 9) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(fill)
                        .frame(height: day.words > 0 ? max(8, plot * CGFloat(day.words) / CGFloat(most)) : 5)
                        .frame(height: plot, alignment: .bottom)
                    Text(String(day.date.formatted(.dateTime.weekday(.narrow)).prefix(1)))
                        .font(.sans(.caption2, today ? .bold : .medium))
                        .foregroundStyle(today ? Palette.text : Palette.whisper)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The desktop's streak calendar: a column per week and a row per weekday from Sunday, labelled with
/// the months and three weekdays. It shows five weeks, not the desktop's ten, because history is
/// kept for 30 days on iPhone, so the earliest days of the first week can stay empty.
private struct Heatmap: View {
    private static let weeks = 5
    private static let rows = 7
    static let dayCount = weeks * rows
    /// An even ramp of the graph green, as on the desktop.
    static let levels = [Palette.heatEmpty, Palette.chart.opacity(0.25), Palette.chart.opacity(0.55), Palette.chart]

    /// Oldest first, ending today.
    let days: [DictationStats.Day]
    private let cell: CGFloat = 22
    private let gap: CGFloat = 5

    var body: some View {
        let columns = weekColumns
        let months = monthLabels(columns)
        HStack(alignment: .bottom, spacing: 8) {
            VStack(spacing: gap) {
                ForEach(0..<Self.rows, id: \.self) { row in
                    // Monday, Wednesday, and Friday carry a label.
                    Text(row % 2 == 1 ? Calendar.current.veryShortStandaloneWeekdaySymbols[row] : " ")
                        .frame(height: cell)
                }
            }
            HStack(alignment: .top, spacing: gap) {
                ForEach(columns.indices, id: \.self) { column in
                    // Today's week can be short, so every week hangs from the top.
                    VStack(alignment: .leading, spacing: gap) {
                        Text(months[column] ?? " ").fixedSize().frame(width: cell, alignment: .leading)
                        ForEach(columns[column].indices, id: \.self) { row in square(columns[column][row]) }
                    }
                }
            }
        }
        .font(.sans(.caption2))
        .foregroundStyle(Palette.whisper)
        .accessibilityHidden(true)
    }

    private func square(_ day: DictationStats.Day) -> some View {
        RoundedRectangle(cornerRadius: Corner.small, style: .continuous).fill(Self.levels[day.words == 0 ? 0 : day.words < 900 ? 1 : day.words < 2000 ? 2 : 3])
            .frame(width: cell, height: cell)
            .overlay {
                if day == days.last {
                    // Concentric with the cell: its corner plus the ring's outset.
                    RoundedRectangle(cornerRadius: Corner.small + 2.5, style: .continuous).strokeBorder(Palette.chart, lineWidth: 1.5).padding(-2.5)
                }
            }
    }

    /// Whole weeks back from today, so every row is one weekday.
    private var weekColumns: [[DictationStats.Day]] {
        guard let today = days.last else { return [] }
        let sundayFirstWeekday = Calendar.current.component(.weekday, from: today.date)
        let shown = Array(days.suffix(Self.rows * (Self.weeks - 1) + sundayFirstWeekday))
        return stride(from: 0, to: shown.count, by: Self.rows).map { Array(shown[$0..<min($0 + Self.rows, shown.count)]) }
    }

    /// A month's name sits over the first week that starts in it. The month the grid opens on is
    /// named only if it has room before the next one.
    private func monthLabels(_ columns: [[DictationStats.Day]]) -> [String?] {
        let starts = columns.map { $0[0].date }
        let months = starts.map { Calendar.current.component(.month, from: $0) }
        let changes = months.indices.filter { $0 > 0 && months[$0] != months[$0 - 1] }
        return starts.indices.map { column in
            changes.contains(column) || (column == 0 && (changes.first ?? Self.weeks) >= 2)
                ? starts[column].formatted(.dateTime.month(.abbreviated)) : nil
        }
    }
}

// MARK: History

/// Home plays one local recording at a time. The keyboard can use it again as soon as playback ends.
@MainActor
final class HistoryPlayback: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playing: UUID?
    @Published var failed = false
    var changed: (UUID?, Bool) -> Void = { _, _ in }
    private var player: AVAudioPlayer?
    private var access: DictationRecordings.Access?

    func toggle(_ id: UUID) {
        let wasPlaying = playing == id
        stop()
        guard !wasPlaying else { return }
        guard let recordings = DictationRecordings.shared, let access = recordings.acquire(id),
              let player = try? AVAudioPlayer(contentsOf: recordings.recording(id)) else { fail(); return }
        player.delegate = self
        guard player.play() else { fail(); return }
        self.access = access
        self.player = player
        playing = id
        changed(id, false)
    }

    private func fail() {
        failed = true
        changed(nil, true)
    }

    func stop() {
        guard player != nil || playing != nil else { return }
        end()
    }

    private func end(failed: Bool = false) {
        player?.stop()
        player = nil
        access = nil
        playing = nil
        changed(nil, failed)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == finished else { return }
            self.end(failed: !flag)
            self.failed = !flag
        }
    }
}

/// Recents grouped by day, newest first, with the desktop's copy, Undo AI edits, and delete.
/// The first heading shares its row with the search field.
private struct HistoryList: View {
    let entries: [RecentEntry]
    @Binding var query: String
    /// The dictations whose recording is still kept.
    let recorded: Set<UUID>
    /// The dictation Re-transcribe works on now.
    let retranscribing: UUID?
    /// Keeps a dictation's text as a new note.
    let saveToNotes: (String) -> Void
    let retranscribe: (HistoryEntry) -> Void
    let delete: (RecentEntry) -> Void
    @State private var filter = OptionsScreenModel.Filter.all
    @StateObject private var playback = HistoryPlayback()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let groups = groups(filtered)
        // Accessibility text sizes need the full width for the search field.
        let stacked = typeSize.isAccessibilitySize
        let header = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout())
        VStack(alignment: .leading, spacing: 12) {
            // Stays in one place across day groups and results, keeping its focus. Appears with the first item.
            if !entries.isEmpty {
                header {
                    Eyebrow(text: title(for: groups.first?.day ?? Date()))
                    if !stacked { Spacer(minLength: 16) }
                    HStack(spacing: 4) {
                        Menu {
                            Picker("Filter recents", selection: $filter) {
                                ForEach(OptionsScreenModel.Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }
                        } label: {
                            Icon(.filter, size: 22, fixed: true)
                                .foregroundStyle(filter == .all ? Palette.secondary : Palette.actionText)
                                .frame(width: 36, height: 36)
                                .background(filter == .all ? Palette.tile : Palette.action, in: Circle())
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Filter recents")
                        .accessibilityValue(filter.rawValue)
                        SearchField(prompt: searchPrompt, text: $query)
                    }
                    .frame(maxWidth: stacked ? .infinity : 244)
                }
            }
            if groups.isEmpty {
                if searching { EmptyState(title: "No matches") }
                else if filter == .clipboard { EmptyState(title: "Nothing copied yet", icon: .clipboard) }
                else if filter == .dictations { EmptyState(title: "No dictations yet", icon: .mic) }
                else { EmptyState(title: "Nothing recent yet", icon: .clock) }
            } else {
                LazyVStack(alignment: .leading, spacing: 26) {
                    ForEach(groups, id: \.day) { group in
                        VStack(alignment: .leading, spacing: 12) {
                            if group.day != groups.first?.day { Eyebrow(text: title(for: group.day)) }
                            VStack(spacing: 0) {
                                ForEach(group.entries) { entry in
                                    let spoken = entry.dictation
                                    let playing = spoken != nil && playback.playing == spoken?.id
                                    HistoryRow(entry: entry, recorded: spoken.map { recorded.contains($0.id) } ?? false,
                                               retranscribing: retranscribing, playing: playing,
                                               play: { if let spoken { playback.toggle(spoken.id) } },
                                               saveToNotes: saveToNotes, retranscribe: {
                                                   if let spoken { playback.stop(); retranscribe(spoken) }
                                               }, delete: {
                                                   if playing { playback.stop() }
                                                   delete(entry)
                                               })
                                        .onDisappear { if playing { playback.stop() } }
                                    if entry.id != group.entries.last?.id { Divider().overlay(Palette.border) }
                                }
                            }
                            .card()
                        }
                    }
                }
            }
        }
        .onChange(of: scenePhase) { if scenePhase != .active { playback.stop() } }
        .onChange(of: entries.isEmpty) { if entries.isEmpty { filter = .all; query = "" } }
        .alert("This recording isn't available or is already in use", isPresented: $playback.failed) { Button("OK", role: .cancel) {} }
    }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var searchPrompt: String {
        switch filter {
        case .all: "Search recents"
        case .clipboard: "Search clipboard"
        case .dictations: "Search dictations"
        }
    }

    private var filtered: [RecentEntry] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        return entries.filter { entry in
            if filter == .clipboard && entry.dictation != nil { return false }
            if filter == .dictations && entry.dictation == nil { return false }
            return needle.isEmpty || entry.text.localizedCaseInsensitiveContains(needle)
                || entry.dictation?.rawText.localizedCaseInsensitiveContains(needle) == true
        }
    }

    /// Search results form one group; otherwise one group per day.
    private func groups(_ shown: [RecentEntry]) -> [(day: Date, entries: [RecentEntry])] {
        guard !searching else { return shown.isEmpty ? [] : [(Date.distantPast, shown)] }
        var result: [(day: Date, entries: [RecentEntry])] = []
        for entry in shown {
            let day = Calendar.current.startOfDay(for: entry.createdAt)
            if result.last?.day == day { result[result.count - 1].entries.append(entry) }
            else { result.append((day, [entry])) }
        }
        return result
    }

    private func title(for day: Date) -> String {
        if searching { return "Results" }
        if Calendar.current.isDateInToday(day) { return "Today" }
        if Calendar.current.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.month(.wide).day().year())
    }
}

private struct HistoryRow: View {
    let entry: RecentEntry
    /// Whether its recording is still kept, for Re-transcribe, as on the desktop.
    let recorded: Bool
    /// The dictation Re-transcribe works on now, this one or another.
    let retranscribing: UUID?
    let playing: Bool
    let play: () -> Void
    /// Keeps the text shown as a new note.
    let saveToNotes: (String) -> Void
    let retranscribe: () -> Void
    let delete: () -> Void
    @State private var showsOriginal = false
    @State private var copied = false
    @State private var savedToNotes = 0

    var body: some View {
        let spoken = entry.dictation
        let text = showsOriginal ? spoken?.rawText ?? entry.text : entry.text
        let hasText = spoken?.hasTranscript ?? true
        let busy = spoken != nil && retranscribing == spoken?.id
        VStack(alignment: .leading, spacing: 8) {
            if hasText {
                Text(text).font(.sans(.subheadline)).foregroundStyle(Palette.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    // The row's trailing space is smaller by what the finger-sized buttons add.
                    .padding(.trailing, 5)
            } else {
                Text("No transcript").font(.sans(.subheadline)).foregroundStyle(Palette.muted)
            }
            // Undo comes first, so Play, Copy and More keep their place on every row.
            HStack(spacing: 0) {
                Icon(spoken == nil ? .clipboard : .mic, size: 14)
                    .foregroundStyle(Palette.muted)
                    .accessibilityLabel(spoken == nil ? "Clipboard" : "Dictation")
                    .padding(.trailing, 5)
                Text(entry.createdAt.formatted(date: .omitted, time: .shortened))
                    .font(.sans(.caption, .medium)).monospacedDigit().foregroundStyle(Palette.muted)
                Spacer()
                if spoken?.hasAIEdit == true {
                    icon(showsOriginal ? .sparkle : .undo, label: showsOriginal ? "Redo AI edits" : "Undo AI edits") {
                        showsOriginal.toggle()
                    }
                }
                if busy {
                    ProgressView().controlSize(.small).frame(width: 44, height: 30).accessibilityLabel("Re-transcribing")
                } else if recorded {
                    icon(playing ? .stop : .play, label: playing ? "Stop playback" : "Play recording", action: play)
                }
                if hasText {
                    icon(copied ? .checkmark : .copy, label: spoken == nil ? "Copy" : "Copy transcript") {
                        UIPasteboard.general.string = text
                        KeyboardPreferences.clipboard.markOwnedCopy()
                        copied = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                    }
                }
                Menu {
                    if hasText {
                        Button {
                            saveToNotes(text)
                            savedToNotes += 1
                        } label: {
                            Label("Save to Notes", icon: AppTab.notes.icon, size: 20)
                        }
                    }
                    if recorded {
                        Button(action: retranscribe) { Label("Re-transcribe", icon: .refresh, size: 20) }
                            .disabled(retranscribing != nil)
                    }
                    Button(role: .destructive, action: delete) { Label(spoken == nil ? "Delete from Clipboard" : "Delete transcript", icon: .delete, size: 20) }
                        .disabled(busy)
                } label: {
                    Icon(.moreVertical, size: 18).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .padding(.vertical, -7)
                .accessibilityLabel("More options")
            }
            .foregroundStyle(Palette.whisper)
        }
        .padding(.leading, 16).padding(.trailing, 3).padding(.vertical, 14)
        .sensoryFeedback(.success, trigger: savedToNotes)
        // New text from Re-transcribe shows as it is, as on the desktop.
        .onChange(of: entry) { showsOriginal = false }
    }

    /// A 44pt target for a finger that keeps the row at the height its 30pt buttons gave it.
    private func icon(_ icon: IconName, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Icon(icon, size: 17).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.pressIcon)
        .padding(.vertical, -7)
        .accessibilityLabel(label)
    }
}

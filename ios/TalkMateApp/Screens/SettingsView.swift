import SwiftUI
import TalkMateCore
import UniformTypeIdentifiers

/// The pages that open from Settings.
private enum SettingsPage: Hashable {
    case setup, dictation, cleanup, keyboard, devices, apiKeys, usage, about
}

/// TalkMate's settings: a short overview, where each row says what is set now and opens the page
/// that changes it. While setup is unfinished, a banner on top opens what is left.
struct SettingsView: View {
    @ObservedObject var coordinator: DictationCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @State private var deviceNames: [String] = []
    @State private var keyboardReady = KeyboardPreferences.keyboardSetUp
    /// What this device uses its own API keys for, with only the keys that are saved.
    @State private var api = PersonalAPI.choice
    /// The providers with a key saved, read once the page shows.
    @State private var keys: Set<APIProvider> = []

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    // 16pt to the first card, as on the other pages.
                    PageTitle(title: "Settings").padding(.bottom, -6)
                    if stepsLeft > 0 { link(.setup) { FinishSetupBanner(stepsLeft: stepsLeft) } }
                    SettingsCard {
                        link(.dictation) { NavRow(icon: .mic, title: "Dictation", value: coordinator.speechTitle(api)) }
                        link(.cleanup) { NavRow(icon: .sparkle, title: "AI Text Cleanup", value: cleanup) }
                        link(.keyboard) {
                            NavRow(icon: .keyboard, title: "Keyboard", value: keyboardReady ? "Ready" : "Not set up", warning: !keyboardReady)
                        }
                    }
                    SettingsCard {
                        link(.devices) { NavRow(icon: .devices, title: "Devices", value: devices) }
                        link(.apiKeys) { NavRow(icon: .lockClosed, title: "API keys", value: savedKeys) }
                        link(.usage) { NavRow(icon: .histogram, title: "Usage") }
                        link(.about) { NavRow(icon: .info, title: "About", value: "Version \(Self.version)") }
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 24)
                .readableWidth()
            }
            .canvasBackground()
            // The page draws its own title, in line with its cards. The name stays for the back
            // button of the pages it opens.
            .navigationTitle("Settings")
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: SettingsPage.self, destination: destination)
            .onAppear { refresh() }
        }
        // The keyboard is set up in iOS Settings, and a computer on its own page, so check again on coming back.
        .onChange(of: scenePhase) { _, phase in if phase == .active { refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: ComputerStore.changed).receive(on: RunLoop.main)) { _ in refresh() }
        .onReceive(coordinator.network.$computers.receive(on: RunLoop.main)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: APIKeys.changed).receive(on: RunLoop.main)) { _ in refresh() }
    }

    /// By value, so a page stays open when the row or banner that opened it goes away.
    private func link(_ page: SettingsPage, @ViewBuilder label: () -> some View) -> some View {
        NavigationLink(value: page, label: label).buttonStyle(.plain)
    }

    @ViewBuilder private func destination(_ page: SettingsPage) -> some View {
        switch page {
        case .setup: FinishSetupView(coordinator: coordinator)
        case .dictation: DictationSettingsView(coordinator: coordinator)
        case .cleanup: CleanupSettingsView(coordinator: coordinator)
        case .keyboard: KeyboardSettingsView()
        case .devices: DevicesView(network: coordinator.network)
        case .apiKeys: APIKeysView()
        case .usage: UsageView()
        case .about: AboutView()
        }
    }

    private func refresh() {
        deviceNames = coordinator.network.computers.map(\.name) + coordinator.network.legacyComputers.map(\.name)
        keyboardReady = KeyboardPreferences.keyboardSetUp
        api = PersonalAPI.choice
        keys = APIKeys.saved
    }

    private var stepsLeft: Int { [coordinator.needsModels, !keyboardReady].count { $0 } }

    /// What the Devices row says: the computers this iPhone syncs with directly.
    private var devices: String {
        switch deviceNames.count {
        case 0: "None"
        case 1: deviceNames[0]
        default: "\(deviceNames.count) computers"
        }
    }

    /// What the API keys row says: whose keys are saved, after ChatGPT when it is connected. The
    /// rows above say what is in use.
    private var savedKeys: String {
        let names = (ChatGPT.status == .connected ? ["ChatGPT"] : []) + APIProvider.allCases.filter(keys.contains).map(\.name)
        return names.isEmpty ? "None" : names.joined(separator: ", ")
    }

    private var cleanup: String {
        if api.usesSmart { return "Gemini Smart" }
        let settings = coordinator.settings
        return SettingsSummary.cleanup(on: api.usesRealtime || settings.cleanup, model: coordinator.cleanupTitle(api),
                                       style: coordinator.cleanupFollowsStyle(api) ? settings.style.title : nil, format: settings.format)
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "1.0") (\(info?["CFBundleVersion"] as? String ?? "1"))"
    }
}

/// What the overview and its pages both say about the models in use, given what the API keys do (`api`).
extension DictationCoordinator {
    /// Whether the speech or cleanup model is still to download, once storage knows.
    var needsModels: Bool { prepared && !ready }

    func speechTitle(_ api: PersonalAPIChoice) -> String {
        let model = availableSettings.speechModel
        return api.title(for: .speech) ?? imports.first { $0.model == .speech(model) }?.name
            ?? (installed.contains(.speech(model)) ? model.title : SettingsSummary.notDownloaded)
    }

    /// Nil until this device's own model is downloaded, when no provider cleans.
    func cleanupTitle(_ api: PersonalAPIChoice) -> String? {
        api.title(for: .cleanup) ?? cleanupInUse.flatMap { chosen in imports.first { $0.model == .cleanup(chosen) }?.name ?? chosen.title }
    }

    func cleanupFollowsStyle(_ api: PersonalAPIChoice) -> Bool {
        SettingsSummary.followsStyle(api: api, model: cleanupInUse ?? settings.cleanupModel)
    }
}

/// Opens Finish setup, and says how much of it is left.
private struct FinishSetupBanner: View {
    let stepsLeft: Int

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Finish setup").font(.sans(.subheadline, .medium)).foregroundStyle(Palette.onInk)
                Text(stepsLeft == 1 ? "1 step left" : "\(stepsLeft) steps left").font(.sans(.footnote))
            }
            Spacer(minLength: 0)
            Icon(.chevronRight, size: 15)
        }
        .foregroundStyle(Palette.onInk.opacity(0.72))
        .padding(.horizontal, 16).padding(.vertical, 12)
        .card(radius: Corner.banner, fill: Palette.ink)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

/// Settings › Finish setup: a card for each thing TalkMate still needs, gone once it is done.
private struct FinishSetupView: View {
    @ObservedObject var coordinator: DictationCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @State private var keyboardReady = KeyboardPreferences.keyboardSetUp

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                if coordinator.needsModels { ModelDownloadCard(coordinator: coordinator) }
                if !keyboardReady {
                    AttentionCard(icon: .keyboard) {
                        Text("Finish keyboard setup")
                    } action: {
                        NavigationLink("Set up", value: SettingsPage.keyboard).buttonStyle(CompactButtonStyle())
                    }
                }
                if !coordinator.needsModels, keyboardReady { SettingsCard { ReadyRow(text: "TalkMate is ready") } }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .readableWidth()
        }
        .canvasBackground()
        .navigationTitle("Finish setup")
        .navigationBarTitleDisplayMode(.inline)
        // The keyboard is set up in iOS Settings, so check again on coming back.
        .onAppear { keyboardReady = KeyboardPreferences.keyboardSetUp }
        .onChange(of: scenePhase) { _, phase in if phase == .active { keyboardReady = KeyboardPreferences.keyboardSetUp } }
    }
}

private extension DictationCoordinator {
    func setting<Value: Sendable>(_ path: WritableKeyPath<DictationSettings, Value> & Sendable) -> Binding<Value> {
        Binding(get: { self.settings[keyPath: path] }, set: { value in
            Task {
                do { try await self.saveSettings { $0[keyPath: path] = value } }
                catch { self.settingsSaveFailed = true }
            }
        })
    }
}

/// Settings › Dictation: what listens, what transcribes, how the text goes in, and how long
/// recordings are kept.
private struct DictationSettingsView: View {
    @ObservedObject var coordinator: DictationCoordinator
    @AppStorage(MicrophonePreference.key, store: KeyboardPreferences.store) private var microphone = MicrophonePreference.builtIn
    @AppStorage(RecordingRetention.key, store: KeyboardPreferences.store) private var keepRecordings = RecordingRetention.standard
    @AppStorage(KeyboardPreferences.liveTranscriptionKey, store: KeyboardPreferences.store) private var liveTranscription = false
    @AppStorage(KeyboardPreferences.autoSendKey, store: KeyboardPreferences.store) private var autoSend = false
    @State private var api = PersonalAPI.choice
    @State private var choosingModel = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                SettingsCard {
                    SettingPicker("Microphone", selection: $microphone, options: MicrophonePreference.allCases, title: \.title)
                    Button { choosingModel = true } label: { NavRow(title: "Speech model", value: coordinator.speechTitle(api)) }
                        .buttonStyle(.plain)
                        .disabled(!coordinator.prepared)
                }
                SettingsCard {
                    Toggle("Live transcription", isOn: $liveTranscription)
                    Toggle("End with full stop", isOn: coordinator.setting(\.fullStop))
                    Toggle("Spoken formatting", isOn: coordinator.setting(\.spokenFormatting))
                    Toggle("Auto-send", isOn: $autoSend)
                }
                SettingsSection("Keep recordings") {
                    SegmentedChoice(selection: $keepRecordings, options: RecordingRetention.allCases, title: \.title)
                        // A shorter time takes effect at once, as on the desktop.
                        .onChange(of: keepRecordings) { Task { await coordinator.pruneRecordings() } }
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .readableWidth()
        }
        .canvasBackground()
        .navigationTitle("Dictation")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: APIKeys.changed).receive(on: RunLoop.main)) { _ in api = PersonalAPI.choice }
        .sheet(isPresented: $choosingModel) { ModelPickerSheet(coordinator: coordinator, kind: .speech) }
    }
}

/// An icon on a quiet rounded square, at the start of a row. It stops growing before the largest
/// text sizes, which need the width.
private struct IconTile: View {
    let icon: IconName
    var color = Palette.text
    var fill = Palette.tile

    var body: some View { Face(icon: icon, color: color, fill: fill).dynamicTypeSize(...DynamicTypeSize.xxLarge) }

    private struct Face: View {
        let icon: IconName
        let color: Color
        let fill: Color
        @ScaledMetric private var side: CGFloat = 32

        var body: some View {
            Icon(icon, size: 18)
                .foregroundStyle(color)
                .frame(width: side, height: side)
                .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(fill))
                .accessibilityHidden(true)
        }
    }
}

/// Something TalkMate still needs before it works fully, with the button that does it. Shown only
/// while it is needed.
private struct AttentionCard<Content: View, Action: View>: View {
    let icon: IconName
    @ViewBuilder let content: Content
    @ViewBuilder let action: Action
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // The largest text moves the button under what it does.
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            HStack(spacing: 12) {
                IconTile(icon: icon, color: Palette.warning, fill: Palette.warning.opacity(0.14))
                VStack(alignment: .leading, spacing: 2) { content }
                    .font(.sans(.subheadline, .semibold))
                    .foregroundStyle(Palette.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            action
        }
        .padding(.leading, 14).padding(.trailing, 12).padding(.vertical, 12)
        .card()
    }
}

/// Speech and cleanup models to download, the download's progress, or why it failed.
private struct ModelDownloadCard: View {
    @ObservedObject var coordinator: DictationCoordinator

    var body: some View {
        AttentionCard(icon: .arrowDownload) {
            if let progress = coordinator.progress {
                Text("Downloading models")
                ProgressView(value: progress).tint(Palette.accent).padding(.top, 6)
            } else {
                Text("Download models")
                if !coordinator.downloadSize.isEmpty {
                    Text(coordinator.downloadSize).font(.sans(.footnote)).foregroundStyle(Palette.muted)
                }
            }
            // Download and installation errors.
            if coordinator.progress == nil, ["Check your connection", "Not enough free storage", "Model"].contains(where: coordinator.status.hasPrefix) {
                Text(coordinator.status).font(.sans(.footnote)).foregroundStyle(Palette.muted)
            }
        } action: {
            if coordinator.progress != nil {
                Button("Cancel") { coordinator.cancelDownload() }.buttonStyle(CompactButtonStyle(quiet: true))
            } else {
                Button("Download") { coordinator.downloadModels() }.buttonStyle(CompactButtonStyle())
            }
        }
    }
}

/// A small button for a card's corner or the Undo banner: the accent, or a quiet tile.
struct CompactButtonStyle: ButtonStyle {
    var quiet = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        CompactButtonFace(quiet: quiet) { configuration.label }
            // A finger-sized target that leaves the card's height alone.
            .padding(.vertical, 6).contentShape(Rectangle()).padding(.vertical, -6)
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.5)
            .fixedSize()
    }
}

/// What `CompactButtonStyle` draws, also for a whole card that is one button.
struct CompactButtonFace<Label: View>: View {
    var quiet = false
    @ViewBuilder let label: Label

    var body: some View {
        label
            .font(.sans(.footnote, .medium))
            .foregroundStyle(quiet ? Palette.text : Palette.actionText)
            .padding(.horizontal, 14).frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(quiet ? Palette.tile : Palette.action))
    }
}

/// A small outlined button beside a heading or in a row, as wide as its label.
struct SmallSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.sans(.subheadline, .medium)).foregroundStyle(Palette.text).lineLimit(1)
            .padding(.horizontal, 14).frame(minHeight: 34)
            .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(Palette.canvas))
            .overlay(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).strokeBorder(Palette.borderStrong))
            // A finger-sized target that leaves the row's height alone.
            .padding(.vertical, 5).contentShape(Rectangle()).padding(.vertical, -5)
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.5)
            .fixedSize()
    }
}

/// Settings › AI Text Cleanup: its switch and model, then Format and the writing styles, with a
/// sample of what each style makes of one spoken sentence. Lite is never sent either, so with Lite
/// in use both stay visible but off, under a way to change model.
private struct CleanupSettingsView: View {
    @ObservedObject var coordinator: DictationCoordinator
    @State private var api = PersonalAPI.choice
    @State private var choosingModel = false

    private static let spoken = "um so i'm gonna be late can we move the meeting to thursday"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                SettingsCard {
                    if api.speech == .gemini {
                        GeminiModePicker(mode: Binding(get: { api.geminiMode }, set: { mode in
                            PersonalAPI.change { $0.geminiMode = mode }
                        }))
                    }
                    if api.usesRealtime {
                        OpenAISpeechModelPicker(label: "Speech model", realtime: Binding(get: { api.openaiRealtime }, set: { realtime in
                            PersonalAPI.change { $0.openaiRealtime = realtime }
                        }))
                    }
                    if api.usesCombined {
                        // The chosen speech model decides: a lock, and what set it.
                        LabeledContent("Cleanup model") {
                            HStack(spacing: 6) {
                                Icon(.lockClosed, size: 15)
                                Text("Set by \(api.usesSmart ? "Gemini Smart" : "GPT-Realtime-2.1")").font(.sans(.subheadline))
                            }
                            .foregroundStyle(Palette.muted)
                        }
                        .frame(minHeight: 44)
                        .accessibilityElement(children: .combine)
                    } else {
                        Toggle("AI Text Cleanup", isOn: coordinator.setting(\.cleanup))
                    }
                    if !api.usesCombined, coordinator.settings.cleanup {
                        Button { choosingModel = true } label: {
                            NavRow(title: "Model", value: coordinator.cleanupTitle(api) ?? SettingsSummary.notDownloaded)
                        }
                        .buttonStyle(.plain)
                        .disabled(!coordinator.prepared)
                    }
                }
                if !api.usesSmart, api.usesRealtime || coordinator.settings.cleanup { writingStyle }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .readableWidth()
        }
        .canvasBackground()
        .navigationTitle("AI Text Cleanup")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: APIKeys.changed).receive(on: RunLoop.main)) { _ in api = PersonalAPI.choice }
        .sheet(isPresented: $choosingModel) { ModelPickerSheet(coordinator: coordinator, kind: .cleanup) }
    }

    @ViewBuilder private var writingStyle: some View {
        let lite = !coordinator.cleanupFollowsStyle(api)
        if lite { liteNotice }
        VStack(alignment: .leading, spacing: 22) {
            SettingsSection("Format") {
                SegmentedChoice(selection: coordinator.setting(\.format), options: WritingFormat.allCases, title: \.title)
            }
            SettingsSection("You say") {
                Text("“\(Self.spoken)”")
                    .font(.serifItalic(.title3))
                    .foregroundStyle(Palette.secondary)
                    .padding(.horizontal, 4)
            }
            SettingsSection("You get") {
                VStack(spacing: 10) {
                    ForEach(CleanupStyle.allCases, id: \.self) { style in
                        StyleOption(style: style, selected: style == coordinator.settings.style) {
                            coordinator.setting(\.style).wrappedValue = style
                        }
                    }
                }
            }
        }
        .disabled(lite)
        .opacity(lite ? 0.45 : 1)
    }

    private var liteNotice: some View {
        HStack(alignment: .top, spacing: 12) {
            Icon(.info, size: 20).foregroundStyle(Palette.text).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Lite doesn't use writing styles").font(.sans(.subheadline, .semibold)).foregroundStyle(Palette.text)
                Button("Change model") { choosingModel = true }
                    .buttonStyle(CompactButtonStyle())
                    .disabled(!coordinator.prepared)
                    .padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .card()
    }
}

/// A small heading over a control that stands on the page without a card.
private struct SettingsSection<Content: View>: View {
    private let title: String
    private let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Eyebrow(text: title).padding(.horizontal, 4).accessibilityAddTraits(.isHeader)
            content
        }
    }
}

private extension CleanupStyle {
    /// What S1-mini makes of `CleanupSettingsView.spoken` in this style, to show the difference between styles.
    var sample: String {
        switch self {
        case .semiCasual: "um so I'm gonna be late. can we move the meeting to Thursday?"
        case .semiFormal: "So I'm going to be late. Can we move the meeting to Thursday?"
        case .formal: "So I am going to be late. Can we move the meeting to Thursday?"
        }
    }
}

/// One writing style: a radio, its name, and its sample. Drawn like a model card.
private struct StyleOption: View {
    let style: CleanupStyle
    let selected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Icon(.radioButton, filled: selected, size: 20)
                        .foregroundStyle(selected ? Palette.accent : Palette.accentMuted)
                    Text(style.title).font(.sans(.body, .semibold))
                }
                Text(style.sample)
                    .font(.sans(.subheadline))
                    .foregroundStyle(Palette.secondary)
                    .padding(.leading, 28)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(Palette.text)
            .padding(14)
            .choiceCard(selected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension View {
    /// A card that is one of several choices: its line is heavier while it is the chosen one.
    func choiceCard(selected: Bool) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Corner.card, style: .continuous).fill(Palette.raised))
            .overlay(RoundedRectangle(cornerRadius: Corner.card, style: .continuous)
                .strokeBorder(selected ? Palette.accent : Palette.border, lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: Corner.card, style: .continuous))
    }
}

/// A row of options with the chosen one raised, like iOS's segmented control in TalkMate's colours.
struct SegmentedChoice<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String
    /// What VoiceOver says for an option whose title is an abbreviation, such as "24h".
    var spoken: ((Value) -> String)? = nil
    var onSelect: ((Value) -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // The largest text stacks the options, where each stays whole.
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            ForEach(options, id: \.self) { option in
                let on = option == selection
                Button {
                    withAnimation(.snappy(duration: 0.2)) { selection = option }
                    onSelect?(option)
                } label: {
                    Text(title(option))
                        .font(.sans(.subheadline, .medium))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .foregroundStyle(on ? Palette.text : Palette.muted)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background {
                            if on {
                                RoundedRectangle(cornerRadius: Corner.row, style: .continuous).fill(Palette.segment)
                                    .shadow(color: Palette.shadowThumb, radius: 2, y: 1)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken?(option) ?? title(option))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(Palette.tile))
    }
}

/// Version, licence, support and notices.
struct AboutView: View {
    static let licenceTitle = "Community Licence"
    static let licenceText = Bundle.main.url(forResource: "LICENSE", withExtension: nil)
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 6) {
                    LogoBars()
                        .foregroundStyle(Palette.onInk)
                        .frame(width: 40, height: 32)
                        .frame(width: 84, height: 84)
                        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Palette.ink))
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Palette.border))
                        .padding(.bottom, 8)
                        .accessibilityHidden(true)
                    Text("Talk\(Wordmark.mate(.title2))").font(.sans(.title2, .medium)).foregroundStyle(Palette.text)
                    Text(SettingsView.version).font(.sans(.footnote)).foregroundStyle(Palette.muted)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 16)
                .accessibilityElement(children: .combine)
                Text("Free for personal use and for work in organisations of any size.")
                    .font(.sans(.footnote)).foregroundStyle(Palette.muted).multilineTextAlignment(.center)
                SettingsCard {
                    if let terms = Self.licenceText {
                        NavigationLink {
                            ScrollView {
                                Text(terms).font(.sans(.footnote)).textSelection(.enabled).padding()
                            }
                            .canvasBackground()
                            .navigationTitle(Self.licenceTitle)
                        } label: { LinkRow(title: Self.licenceTitle, icon: .chevronRight) }
                        .buttonStyle(.plain)
                    }
                    if let support = URL(string: "https://gettalkmate.com/support") {
                        Link(destination: support) { LinkRow(title: "Contact support", icon: .open) }
                            .buttonStyle(.plain)
                    }
                    if let policy = URL(string: "https://gettalkmate.com/privacy") {
                        Link(destination: policy) { LinkRow(title: "Privacy policy", icon: .open) }
                            .buttonStyle(.plain)
                    }
                    NavigationLink { NoticesView() } label: { LinkRow(title: "Acknowledgements", icon: .chevronRight) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 24)
            .readableWidth()
        }
        .canvasBackground()
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension CleanupModel {
    var title: String {
        switch self {
        case .miniDictate: "MiniDictate 01"
        case .precise: "Precise"
        case .lite: "Lite"
        case .custom: "Custom cleanup"
        }
    }
}

extension SpeechModel {
    /// The desktop's names, which say what each is good for.
    var title: String {
        switch self {
        case .cohereNano: "Cohere Transcribe 2 Nano"
        case .cohere: "Cohere Transcribe 2"
        case .balanced: "Balanced"
        case .custom: "Custom speech"
        }
    }
}

extension WritingFormat {
    var title: String {
        switch self {
        case .general: "General"
        case .email: "Email"
        }
    }
}

/// A settings card with an optional heading and inset dividers.
struct SettingsCard<Content: View>: View {
    private let title: String?
    private let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Eyebrow(text: title)
                    .padding(.horizontal, 4)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        row.padding(.vertical, 6).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        if row.id != rows.last?.id { Divider().overlay(Palette.border) }
                    }
                }
            }
            .font(.sans(.subheadline))
            .foregroundStyle(Palette.text)
            .toggleStyle(AccentSwitchStyle())
            .padding(.horizontal, 16).padding(.vertical, 4)
            .card()
        }
    }
}

/// The desktop's dropdown: the title, then a compact value that opens a menu of the options.
struct SettingPicker<Value: Hashable>: View {
    private let label: String
    @Binding private var selection: Value
    private let options: [Value]
    private let title: (Value) -> String
    @Environment(\.isEnabled) private var isEnabled

    init(_ label: String, selection: Binding<Value>, options: [Value], title: @escaping (Value) -> String) {
        self.label = label
        _selection = selection
        self.options = options
        self.title = title
    }

    var body: some View {
        // Large text moves the value under its title, where both stay whole.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                // The menu says its own title to VoiceOver.
                Text(label).fixedSize().accessibilityHidden(true)
                Spacer(minLength: 0)
                menu.fixedSize()
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(label).accessibilityHidden(true)
                menu
            }
        }
        .opacity(isEnabled ? 1 : 0.5)
    }

    private var menu: some View {
        Menu {
            Picker(label, selection: $selection) {
                ForEach(options, id: \.self) { Text(title($0)).tag($0) }
            }
        } label: {
            HStack(spacing: 8) {
                Text(title(selection)).font(.sans(.subheadline, .medium)).foregroundStyle(Palette.text).lineLimit(1)
                Icon(.chevronUpDown, size: 14).foregroundStyle(Palette.muted)
            }
            .padding(.leading, 14).padding(.trailing, 10).frame(minHeight: 34)
            .card(radius: Corner.control, fill: Palette.canvas)
            // A finger-sized target that leaves the row's height alone.
            .padding(.vertical, 5).contentShape(Rectangle()).padding(.vertical, -5)
        }
        .accessibilityLabel(label)
        .accessibilityValue(title(selection))
    }
}

/// A row that goes somewhere: its title, then a quiet arrow. Its finger-sized target includes the
/// space its card puts around it, so the row is as tall as the others.
struct LinkRow: View {
    let title: String
    let icon: IconName
    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Icon(icon, size: 15).foregroundStyle(Palette.whisper)
        }
        .padding(.vertical, 6).frame(minHeight: 44)
        .contentShape(Rectangle()).padding(.vertical, -6)
    }
}

/// A row that opens a page or a picker: an optional icon on a tile, the title over what is set there
/// now, then a quiet arrow. A warning puts an amber dot before the arrow.
struct NavRow: View {
    var icon: IconName?
    let title: String
    var value: String?
    var warning = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 12) {
            if let icon { IconTile(icon: icon) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                // A long value, such as a computer's name, is cut short rather than filling the page.
                if let value { Text(value).font(.sans(.footnote)).foregroundStyle(Palette.muted).lineLimit(2) }
            }
            Spacer(minLength: 0)
            if warning { Circle().fill(Palette.warning).frame(width: 8, height: 8).accessibilityHidden(true) }
            Icon(.chevronRight, size: 15).foregroundStyle(Palette.whisper)
        }
        .frame(minHeight: 50)
        // The whole row takes taps, with the space its card puts around it.
        .padding(.vertical, 6).contentShape(Rectangle()).padding(.vertical, -6)
        .opacity(isEnabled ? 1 : 0.5)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

/// The desktop's model picker, as a sheet: one card per model with what it is good at, then one per
/// API provider. One card is chosen among them all. Tapping an installed card switches to it. A
/// card's corner downloads its model, stops that download, or deletes a model that isn't in use.
/// While a provider is chosen, this device's own model stays saved and does the work if it fails.
private struct ModelPickerSheet: View {
    @ObservedObject var coordinator: DictationCoordinator
    let kind: ModelKind
    @State private var addingModel = false
    @State private var saveFailed = false
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var deletes: UndoDelete
    /// The providers with a key saved, and what this device uses them for, read once the sheet shows.
    @State private var keys: Set<APIProvider> = []
    @State private var api = PersonalAPIChoice()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if let computer = ComputerStore.active {
                        Text("Using \(computer.name)")
                            .font(.sans(.footnote)).foregroundStyle(Palette.muted)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4)
                    }
                    section("On this \(UIDevice.current.model)") {
                        ForEach(picker.cards, id: \.model) { card in
                            // A model that waits to be deleted shows as not downloaded.
                            ModelCardView(card: card, selected: card.model == picker.selected,
                                          backs: card.model == picker.own ? api.provider(of: kind) : nil,
                                          installed: picker.installed(card.model),
                                          runsHere: coordinator.runsInKeyboard(card.model),
                                          download: coordinator.modelDownload?.model == card.model ? coordinator.modelDownload : nil,
                                          busy: picker.busy,
                                          size: coordinator.modelSize(card.model),
                                          select: { Task { await select(card.model) } },
                                          start: { picker.download(card.model) },
                                          cancel: { coordinator.cancelModelDownload() },
                                          delete: { picker.delete(card.model, text: "Deleted “\(card.name)”") })
                        }
                    }
                    Button { addingModel = true } label: {
                        HStack(spacing: 6) {
                            Icon(.add, size: 16)
                            Text("Add model")
                        }
                    }
                    .frame(minHeight: 44).disabled(picker.busy)
                    .sheet(isPresented: $addingModel) { AddModelView(coordinator: coordinator, kind: kind) }
                    if kind == .cleanup, ChatGPT.offered {
                        section("With your ChatGPT subscription") {
                            ChatGPTCard(api: api) { edit in
                                PersonalAPI.change(edit)
                                refresh()
                            }
                        }
                    }
                    section("With your API key") {
                        ForEach(APIProvider.offering(kind)) { provider in
                            ProviderCard(provider: provider, kind: kind, hasKey: keys.contains(provider), api: api) { edit in
                                PersonalAPI.change(edit)
                                refresh()
                            }
                        }
                    }
                }
                .padding(16)
                .readableWidth()
            }
            .background(Palette.sheet)
            .navigationTitle(kind == .speech ? "Speech model" : "Cleanup model")
            .alert("Could not save this model choice. Try again.", isPresented: $saveFailed) {
                Button("OK", role: .cancel) {}
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear(perform: refresh)
            .onReceive(NotificationCenter.default.publisher(for: APIKeys.changed).receive(on: RunLoop.main)) { _ in refresh() }
        }
        .undoBanner()
        .presentationDetents([.medium, .large])
        .font(.sans(.body))
        .tint(Palette.accent)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Eyebrow(text: title).padding(.horizontal, 4).accessibilityAddTraits(.isHeader)
            VStack(spacing: 10) { content() }
        }
    }

    private func refresh() {
        keys = APIKeys.saved
        api = PersonalAPI.choice
    }

    private var picker: ModelPickerState {
        ModelPickerState(coordinator: coordinator, deletes: deletes, kind: kind, api: api)
    }

    private func select(_ model: LocalModel) async {
        do { try await picker.select(model, refresh: refresh) }
        catch { saveFailed = true }
    }
}

@MainActor
struct ModelPickerState {
    let coordinator: DictationCoordinator
    let deletes: UndoDelete
    let kind: ModelKind
    let api: PersonalAPIChoice

    /// A download is running, so no model switches and no delete starts until it's done.
    var busy: Bool {
        coordinator.importing || (coordinator.modelDownload != nil && coordinator.modelDownload?.failure == nil) || coordinator.progress != nil
    }

    /// The card in use among this device's own models: none while a provider is chosen, or before
    /// the saved one is downloaded.
    var selected: LocalModel? { api.provider(of: kind) == nil && coordinator.installed.contains(own) ? own : nil }

    /// This device's own saved model, which does the work when no provider does.
    var own: LocalModel {
        switch kind {
        case .speech: .speech(coordinator.availableSettings.speechModel)
        case .cleanup: .cleanup(coordinator.cleanupInUse ?? coordinator.settings.cleanupModel)
        }
    }

    /// Uses this device's own `model`, in place of any provider chosen for this job.
    func select(_ model: LocalModel, refresh: () -> Void = {}) async throws {
        guard coordinator.installed.contains(model), model != selected, coordinator.runsInKeyboard(model) else { return }
        // Going back to the saved model switches no model, so a download does not hold it up.
        if model != own {
            guard !busy else { return }
            // A model that waits to be deleted is still here: choosing it takes the delete back. One
            // whose files go right now cannot be chosen.
            if deletes.hidden.contains(key(model)), !deletes.keep(key(model)) { return }
            try await coordinator.saveModel(model)
        }
        // A ChatGPT plan that waits for a new sign-in is given up too, so signing in later does
        // not take this choice back.
        if api.provider(of: kind) != nil || (kind == .cleanup && PersonalAPI.savedChoice.chatGPT) {
            PersonalAPI.change { $0[kind] = nil }
            refresh()
        }
    }

    func installed(_ model: LocalModel) -> Bool {
        coordinator.installed.contains(model) && !deletes.hidden.contains(key(model))
    }

    func id(_ model: LocalModel) -> String {
        switch model {
        case .speech(let speech): speech.rawValue
        case .cleanup(let cleanup): cleanup.rawValue
        }
    }

    private func key(_ model: LocalModel) -> UndoDelete.Key { .init(.model, id(model)) }

    func delete(_ model: LocalModel, text: String) {
        deletes.delete(key(model), text: text) { [coordinator] in
            await coordinator.deleteModel(model)
            return nil
        }
    }

    /// Downloads `model`. One that waits to be deleted is still here, so its delete is taken back
    /// instead. Another model's delete keeps waiting, with its Undo.
    func download(_ model: LocalModel) {
        if deletes.keep(key(model)) { return }
        coordinator.downloadModel(model)
    }

    /// Accuracy and speed are FluidVoice's ratings. Fluid Speech's memory is measured on an iPhone 15 Pro with
    /// the model loaded: about 665 MB. Cohere has no such ratings, so its cards show its
    /// languages, as the desktop's do, and the memory its Core ML weights take.
    private var importedCards: [ModelCard] {
        return coordinator.imports.compactMap { info in
            guard let model = info.model else { return nil }
            switch (kind, model) {
            case (.speech, .speech), (.cleanup, .cleanup):
                return ModelCard(model: model, name: info.name, recommended: false, stats: [])
            default: return nil
            }
        }
    }

    var cards: [ModelCard] {
        switch kind {
        case .speech: return [
            ModelCard(model: .speech(.cohereNano), name: SpeechModel.cohereNano.title, recommended: true,
                      stats: [("Languages", "14"), ("Memory use", "0.5 GB")]),
            ModelCard(model: .speech(.cohere), name: SpeechModel.cohere.title, recommended: false,
                      stats: [("Languages", "14"), ("Memory use", "4.3 GB")]),
            ModelCard(model: .speech(.balanced), name: SpeechModel.balanced.title, recommended: false,
                      stats: [("Accuracy", "98%"), ("Speed", "99%"), ("Memory use", "0.7 GB")]),
        ] + importedCards
        case .cleanup:
            let recommended = coordinator.runsInKeyboard(.cleanup(.miniDictate)) ? CleanupModel.defaultModel() : .lite
            var options = [CleanupModel.miniDictate, .lite, .precise].map { model in
                let supported = model == .lite ? "No" : "Yes"
                return ModelCard(model: .cleanup(model), name: model.title, recommended: model == recommended,
                                 stats: [("Creates lists", supported), ("Writing style", supported)])
            }
            options += importedCards
            return options.filter(\.recommended) + options.filter { !$0.recommended }
        }
    }
}

struct ModelCard {
    let model: LocalModel
    let name: String
    let recommended: Bool
    let stats: [(String, String)]
}

/// One model: a radio, its name, its size or download state, its figures, and the corner action.
/// Only a model this device cannot run is faded.
private struct ModelCardView: View {
    let card: ModelCard
    let selected: Bool
    /// Whose model this one stands behind, such as "OpenAI": it is the saved one, and runs if
    /// that one fails.
    let backs: String?
    let installed: Bool
    /// False for a model the keyboard cannot run: its card is greyed and cannot be picked.
    let runsHere: Bool
    let download: DictationCoordinator.ModelDownload?
    /// A download or dictation is running, so nothing else can start, switch or be deleted.
    let busy: Bool
    let size: String
    let select: () -> Void
    let start: () -> Void
    let cancel: () -> Void
    let delete: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Icon(.radioButton, filled: selected, size: 20)
                        .foregroundStyle(selected ? Palette.accent : Palette.accentMuted)
                    Text(card.name).font(.sans(.body, .semibold))
                    Spacer(minLength: 36)
                }
                HStack(spacing: 6) {
                    if card.recommended {
                        Text("Recommended").font(.sans(.caption2, .medium)).lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: Corner.small, style: .continuous).fill(Palette.tile))
                            .layoutPriority(1)
                    }
                    Text(state).font(.sans(.footnote)).foregroundStyle(download?.failure == nil ? Palette.muted : Palette.error)
                }
                .foregroundStyle(Palette.muted).padding(.leading, 28)
                VStack(spacing: 4) {
                    ForEach(card.stats, id: \.0) { stat in
                        HStack { Text(stat.0); Spacer(); Text(stat.1).monospacedDigit() }
                    }
                }
                .font(.sans(.footnote)).foregroundStyle(Palette.secondary).padding(.leading, 28)
            }
            .foregroundStyle(Palette.text)
            .opacity(runsHere ? 1 : 0.6)
            .padding(14)
            .choiceCard(selected: selected)
        }
        .buttonStyle(.plain)
        // Not disabled, which would grey out the model in use; `select` ignores what it can't switch to.
        .overlay(alignment: .topTrailing) { corner.padding(8) }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var state: String {
        if !runsHere { return "Not available on this \(UIDevice.current.model)" }
        if let download, download.failure == nil { return "Downloading \(download.progress.formatted(.percent.precision(.fractionLength(0))))" }
        if let failure = download?.failure { return failure }
        if !installed { return "\(size) · Not downloaded" }
        return backs.map { "\(size) · Used if \($0) fails" } ?? size
    }

    @ViewBuilder private var corner: some View {
        if let download, download.failure == nil {
            Button(action: cancel) {
                ZStack {
                    Circle().stroke(Palette.border, lineWidth: 2)
                    Circle().trim(from: 0, to: download.progress).stroke(Palette.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    RoundedRectangle(cornerRadius: 2).fill(Palette.text).frame(width: 8, height: 8)
                }
                .frame(width: 24, height: 24).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.pressIcon)
            .accessibilityLabel("Stop downloading \(card.name)")
        } else if !installed {
            if runsHere {
                Button(action: start) {
                    Icon(.arrowDownload, size: 20)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.pressIcon).foregroundStyle(Palette.text).disabled(busy)
                .accessibilityLabel("Download \(card.name)")
            }
        } else if !selected, backs == nil {
            Button(action: delete) {
                Icon(.delete, size: 20)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.pressIcon).foregroundStyle(Palette.muted).disabled(busy)
            .accessibilityLabel("Delete \(card.name)")
        }
    }
}

/// A row that does something, tappable across its width. Destructive rows pass the error red.
struct ActionRow: View {
    let title: String
    var color = Palette.accent
    @Environment(\.isEnabled) private var isEnabled
    var body: some View {
        Text(title).font(.sans(.subheadline, .medium)).foregroundStyle(color)
            .opacity(isEnabled ? 1 : 0.5)
            .padding(.vertical, 6).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle()).padding(.vertical, -6)
    }
}

/// The keyboard's page: whether it is set up, with the steps when it isn't, then its switches in
/// Apple's order, grouped, and Labs.
struct KeyboardSettingsView: View {
    @State private var showsPasteGuide = false
    @AppStorage(KeyboardSetting.autocorrect.key, store: KeyboardPreferences.store) private var autocorrect = true
    @AppStorage(KeyboardSetting.haptics.key, store: KeyboardPreferences.store) private var haptics = false
    @AppStorage(KeyHapticStrength.key, store: KeyboardPreferences.store) private var hapticStrength = KeyHapticStrength.light
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var ready = KeyboardPreferences.keyboardSetUp
    @State private var hapticDriver = CoreHapticsKeyTickDriver()

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                if ready {
                    SettingsCard {
                        ReadyRow(text: "The TalkMate keyboard is ready")
                        Button { openSettings() } label: { LinkRow(title: "Open Settings", icon: .open) }
                            .buttonStyle(.plain)
                    }
                    SettingsCard {
                        Button { showsPasteGuide = true } label: { NavRow(icon: .clipboard, title: "Paste without asking") }
                            .buttonStyle(.plain)
                    }
                } else {
                    KeyboardSetupSteps()
                }
                ForEach(KeyboardSetting.SettingsGroup.allCases, id: \.self) { group in
                    // Both refinements depend on Autocorrect.
                    let shown = KeyboardSetting.shown(in: group, autocorrect: autocorrect)
                    if !shown.isEmpty {
                        SettingsCard(group.title) {
                            ForEach(shown) { SettingToggle(setting: $0) }
                            if group == .feedback, haptics {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Strength")
                                    SegmentedChoice(
                                        selection: $hapticStrength,
                                        options: KeyHapticStrength.allCases,
                                        title: \.title,
                                        onSelect: { choice in
                                            hapticDriver.tick(strength: choice)
                                        }
                                    )
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
                SettingsCard("Labs") {
                    AdaptiveTouchRows()
                    WholeLineTypingRows()
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .readableWidth()
        }
        .canvasBackground()
        .navigationTitle("Keyboard")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $showsPasteGuide) { PasteSettingsView() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { ready = KeyboardPreferences.keyboardSetUp } }
        .onDisappear { hapticDriver.tearDown() }
    }

    /// TalkMate's own page in Settings, where its keyboard and Full Access are turned on.
    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }
}

extension KeyboardPreferences {
    /// Ready with Full Access, and still in the system's list: removing the keyboard in iOS Settings
    /// leaves the ready flag set.
    static var keyboardSetUp: Bool { keyboardReady && keyboardAdded }
}

extension KeyboardSetting {
    /// iPad keys have no slide to type or character preview, as on Apple's docked iPad keyboard.
    @MainActor static let available = KeyboardSetting.allCases.filter {
        UIDevice.current.userInterfaceIdiom == .phone || ![.slideToType, .characterPreview, .holdForNumbers].contains($0)
    }

    @MainActor static func shown(in group: SettingsGroup, autocorrect: Bool) -> [KeyboardSetting] {
        available.filter { $0.group == group && (autocorrect || ($0 != .spatialAutocorrect && $0 != .lingoboard)) }
    }

    enum SettingsGroup: CaseIterable {
        case typing, gestures, feedback

        var title: String {
            switch self {
            case .typing: "Typing"
            case .gestures: "Gestures"
            case .feedback: "Feedback"
            }
        }
    }

    var group: SettingsGroup {
        switch self {
        case .autoCapitalization, .autocorrect, .lingoboard, .spatialAutocorrect, .learnHowIType, .capsLock, .predictiveText, .shortcuts, .emojiSuggestions, .smartPunctuation,
             .periodShortcut, .leftHanded: .typing
        case .slideToType, .characterPreview, .returnSelection, .holdForNumbers: .gestures
        case .sounds, .haptics: .feedback
        }
    }
}

private struct SettingToggle: View {
    let setting: KeyboardSetting
    @AppStorage private var isOn: Bool

    init(setting: KeyboardSetting) {
        self.setting = setting
        _isOn = AppStorage(wrappedValue: setting.appleDefault, setting.key, store: KeyboardPreferences.store)
    }

    var body: some View { Toggle(setting.title, isOn: $isOn) }
}

/// Adaptive touch's switch, and below it while on, what the keyboard has learned and its reset.
private struct AdaptiveTouchRows: View {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(AdaptiveTouchSettings.enabledKey, store: KeyboardPreferences.store) private var isOn = AdaptiveTouchSettings.enabledByDefault
    @State private var status = AdaptiveTouchSettings.status

    var body: some View {
        Group {
            Toggle("Adaptive touch", isOn: $isOn)
            if isOn {
                LabeledContent("Status") { Text(status).foregroundStyle(Palette.secondary) }
                Button {
                    AdaptiveTouchSettings.requestReset()
                    status = AdaptiveTouchSettings.status
                } label: { ActionRow(title: "Reset touch learning") }
                    .buttonStyle(.plain)
            }
        }
        // The keyboard reports what it learned while TalkMate is in the background.
        .onAppear { status = AdaptiveTouchSettings.status }
        .onChange(of: scenePhase) { _, phase in if phase == .active { status = AdaptiveTouchSettings.status } }
    }
}

/// Whole-line typing model toggle and download status in Settings › Keyboard › Labs.
private struct WholeLineTypingRows: View {
    @AppStorage(KeyboardPreferences.wholeLineTypingEnabledKey, store: KeyboardPreferences.store) private var isOn = false
    @State private var downloader = TypingLMDownloader.shared

    var body: some View {
        let supported = downloader.isSupported
        let installed = supported && downloader.isInstalled
        let bytes = installed ? downloader.installedBytes : 0
        Group {
            if supported {
                Toggle("Smart context autocorrect", isOn: $isOn)
                    .onChange(of: isOn) { _, enabled in
                        if enabled {
                            downloader.switchTurnedOn()
                        } else {
                            downloader.switchTurnedOff()
                        }
                    }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Smart context autocorrect", isOn: .constant(false))
                        .disabled(true)
                    Text("Needs an \(UIDevice.current.model) with 6 GB of memory")
                        .font(.sans(.footnote))
                        .foregroundStyle(Palette.muted)
                }
            }
            if supported, isOn || installed || downloader.state != .idle {
                VStack(alignment: .leading, spacing: 8) {
                    Text(statusLine(installed: installed))
                        .font(.sans(.footnote))
                        .foregroundStyle(Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if case .downloading(let share) = downloader.state {
                        ProgressView(value: share)
                            .tint(Palette.accent)
                    }
                    actionControl(installed: installed, bytes: bytes)
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func statusLine(installed: Bool) -> String {
        switch downloader.state {
        case .downloading:
            "Downloading…"
        case .preparing:
            "Preparing model…"
        case .failed(let message):
            message
        case .idle:
            installed
                ? "Ready"
                : "Not downloaded · \(TypingLMInstaller.wholeMegabytes(TypingLMModelStore.release.bytes))"
        }
    }

    @ViewBuilder
    private func actionControl(installed: Bool, bytes: Int64) -> some View {
        switch downloader.state {
        case .downloading:
            Button("Cancel") { downloader.cancel() }
                .buttonStyle(CompactButtonStyle(quiet: true))
        case .preparing:
            EmptyView()
        case .failed:
            Button("Try again") { downloader.retry() }
                .buttonStyle(CompactButtonStyle())
        case .idle where installed:
            Button {
                downloader.remove()
            } label: {
                ActionRow(
                    title: bytes > 0 ? "Remove model (\(TypingLMInstaller.wholeMegabytes(bytes)))" : "Remove model",
                    color: Palette.error
                )
            }
            .buttonStyle(.plain)
        case .idle:
            Button("Download") { downloader.start() }
                .buttonStyle(CompactButtonStyle())
        }
    }
}

/// How to add the keyboard and allow Full Access, as a sheet from Home.
struct KeyboardSetupView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var ready = KeyboardPreferences.keyboardReady

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if ready { SettingsCard { ReadyRow(text: "The TalkMate keyboard is ready") } }
                KeyboardSetupSteps()
            }
            .padding(16)
            .readableWidth()
        }
        .background(Palette.sheet.ignoresSafeArea())
        .navigationTitle("Set up keyboard")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: scenePhase) { _, phase in if phase == .active { ready = KeyboardPreferences.keyboardReady } }
    }
}

/// Says that something is set up.
private struct ReadyRow: View {
    let text: String
    var body: some View {
        HStack(spacing: 8) {
            Icon(.checkmarkCircle, size: 20)
            Text(text)
        }
        .foregroundStyle(Palette.accent)
    }
}

/// The three steps iOS asks for, only possible in Settings, and the button that opens it there.
private struct KeyboardSetupSteps: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 16) {
            // "Open Settings" goes to TalkMate's own page in Settings, where its keyboard is turned on.
            SettingsCard {
                step(1, "Tap Open Settings")
                step(2, "Tap Keyboards")
                step(3, "Turn on TalkMate and Allow Full Access")
            }
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            } label: {
                Text("Open Settings").frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle())
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)").font(.sans(.footnote, .bold)).monospacedDigit().foregroundStyle(Palette.accent)
            Text(text).foregroundStyle(Palette.text)
        }
    }
}

/// Adds a model of the user's own, from Hugging Face or a file. The sheet closes once it is in.
struct AddModelView: View {
    @ObservedObject var coordinator: DictationCoordinator
    let kind: ModelKind
    @Environment(\.dismiss) private var dismiss
    @State private var local = false
    @State private var choosing = false
    @State private var url: URL?
    @State private var repo = ""
    @State private var token = ""
    @State private var files: [String] = []
    @State private var selected: String?
    @State private var instructions = ""
    @State private var failure: String?
    @State private var task: Task<Void, Never>?
    @State private var detent: PresentationDetent = .large

    var body: some View {
        EditorSheet(title: "Add model", action: "Add model", canSave: canAdd, error: failure,
                    save: { add(); return false }, detent: $detent) {
            Group {
                SegmentedChoice(selection: $local, options: [false, true], title: { $0 ? "Files" : "Hugging Face" })
                if local { fileField } else { repositoryFields }
                if kind == .cleanup { instructionsField }
            }
            .disabled(coordinator.importing)
            if coordinator.importing { progress }
        }
        .tint(Palette.accent)
        .onChange(of: repo) { files = []; selected = nil; failure = nil }
        .onChange(of: local) { token = ""; failure = nil }
        .fileImporter(isPresented: $choosing, allowedContentTypes: kind == .speech ? [.folder] : [UTType(filenameExtension: "gguf") ?? .data]) { result in
            do { url = try result.get() } catch { failure = "Could not open this file." }
        }
        .onDisappear { task?.cancel() }
    }

    private var canAdd: Bool {
        if coordinator.importing { return false }
        if local { return url != nil }
        return !repo.isEmpty && (files.isEmpty || selected != nil)
    }

    /// What TalkMate can use.
    private var hint: String {
        kind == .speech ? "Parakeet v3 with compiled Core ML models and vocabulary" : "A single GGUF file with a chat template"
    }

    private var fileField: some View {
        let empty = kind == .speech ? "Choose folder" : "Choose GGUF file"
        return EditorField(label: kind == .speech ? "Folder" : "File", hint: hint) {
            Button { choosing = true } label: {
                Text(url?.lastPathComponent ?? empty)
                    .foregroundStyle(url == nil ? Palette.muted : Palette.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // The whole box, not only its words.
                    .padding(.vertical, 11).contentShape(Rectangle()).padding(.vertical, -11)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private var repositoryFields: some View {
        EditorField(label: "Repository", hint: hint) {
            TextField("Link or owner/name", text: $repo)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityLabel("Repository")
        }
        if !files.isEmpty {
            SettingPicker("GGUF file", selection: $selected, options: [nil] + files.map(Optional.some),
                          title: { $0 ?? "Choose a file" })
                .font(.sans(.subheadline)).foregroundStyle(Palette.text)
        }
        EditorField(label: "Hugging Face key") {
            SecureField("Only for a private repository", text: $token)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityLabel("Hugging Face key")
        }
    }

    private var instructionsField: some View {
        EditorField(label: "Cleanup instructions") {
            TextField("Optional", text: $instructions, axis: .vertical)
                .lineLimit(2...6)
                .accessibilityLabel("Cleanup instructions")
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 8) {
            if coordinator.importProgress == 0 { ProgressView("Importing…") }
            else if coordinator.importProgress == 1 { ProgressView("Checking model…") }
            else {
                ProgressView(value: coordinator.importProgress) {
                    Text("Importing \(coordinator.importProgress.formatted(.percent.precision(.fractionLength(0))))")
                }
            }
            if !local { Text("Keep TalkMate open until the download finishes.").font(.sans(.footnote)) }
        }
        .font(.sans(.subheadline)).foregroundStyle(Palette.secondary)
    }

    private func add() {
        failure = nil
        task = Task {
            do {
                files = try await coordinator.addModel(kind: kind, source: local ? url : nil, repository: repo,
                                                       token: token.trimmingCharacters(in: .whitespacesAndNewlines),
                                                       file: selected, instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines))
                if files.isEmpty { dismiss() }
            } catch CleanerError.tooLargeForKeyboard {
                failure = "This model is too large for the keyboard. Choose a smaller GGUF file."
            } catch InstallError.insufficientSpace {
                failure = "Not enough storage. Free up space and try again."
            } catch is URLError {
                failure = "Download interrupted. Check your connection and keep TalkMate open while you retry."
            } catch InstallError.response {
                failure = "Check your repository and Hugging Face key."
            } catch InstallError.checksum {
                failure = "The download did not match the original. Try again."
            } catch {
                failure = "Could not import this model. Check its format and available storage."
            }
        }
    }
}

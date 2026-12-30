import SwiftUI
import TalkMateCore

/// Settings › API keys: adds and removes the user's own keys for OpenAI, Gemini and Claude, and
/// says what uses each. The model pickers choose what a key is used for. The keys live in this
/// device's Keychain and are never shown again once saved. A build that offers it also connects
/// and disconnects the user's ChatGPT plan here.
struct APIKeysView: View {
    /// The providers with a key saved, and what this device uses them for, read once the page shows.
    @State private var keys: Set<APIProvider> = []
    @State private var choice = PersonalAPIChoice()
    @State private var failure = PersonalAPI.lastFailure
    @State private var removing: APIProvider?
    @State private var computer = ComputerStore.active

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                footnote("Choose what uses a saved key in Speech model and in AI Text Cleanup.")
                if ChatGPT.offered { ChatGPTAccountCard() }
                SettingsCard("Keys") {
                    ForEach(APIProvider.allCases) { provider in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(provider.name)
                                Text(keys.contains(provider) ? "Key saved · \(use(of: provider))" : provider.transcribes ? "Speech and cleanup" : "Cleanup")
                                    .font(.sans(.footnote)).foregroundStyle(Palette.muted)
                            }
                            Spacer(minLength: 8)
                            if keys.contains(provider) {
                                Button { removing = provider } label: { Text("Remove").foregroundStyle(Palette.error) }
                                    .buttonStyle(CompactButtonStyle(quiet: true))
                                    .accessibilityLabel("Remove \(provider.name) key")
                            } else {
                                NavigationLink("Add") { AddAPIKeyView(provider: provider) }
                                    .buttonStyle(CompactButtonStyle(quiet: true))
                                    .accessibilityLabel("Add \(provider.name) key")
                            }
                        }
                    }
                }
                if let computer {
                    footnote("While Use computer is on and \(computer.name) answers, it chooses the models. Your keys are used only when it does not.")
                }
                if let failure { footnote("Last request: \(failure)") }
                SettingsCard {
                    NavigationLink { CostAndPrivacyView() } label: { LinkRow(title: "Cost and privacy", icon: .chevronRight) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .readableWidth()
        }
        .canvasBackground()
        .navigationTitle("API keys")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: APIKeys.changed).receive(on: RunLoop.main)) { _ in refresh() }
        .confirmationDialog("Remove the \(removing?.name ?? "") key?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button("Remove key", role: .destructive) {
                if let removing { APIKeys.remove(removing) }
                removing = nil
            }
        } message: {
            Text("Anything that used it goes back to this \(device)’s own models.")
        }
    }

    private var device: String { UIDevice.current.model }

    private func use(of provider: APIProvider) -> String {
        if choice.usesSmart { return provider == .gemini ? "Used for speech and cleanup" : "Not in use" }
        if choice.usesRealtime { return provider == .openai ? "Used for speech and cleanup" : "Not in use" }
        let uses = choice.uses(of: provider).map(\.rawValue)
        return uses.isEmpty ? "Not in use" : "Used for \(uses.joined(separator: " and "))"
    }

    private func refresh() {
        keys = APIKeys.saved
        choice = PersonalAPI.choice
        failure = PersonalAPI.lastFailure
        computer = ComputerStore.active
    }

    private func footnote(_ text: String) -> some View {
        Text(text).font(.sans(.footnote)).foregroundStyle(Palette.muted).padding(.horizontal, 4)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Settings › API keys › Cost and privacy: what a key costs, what it sends and where it is kept.
private struct CostAndPrivacyView: View {
    var body: some View {
        let device = UIDevice.current.model
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Speech sends audio (and for OpenAI, your saved vocabulary as spelling hints; GPT-Realtime-2.1 also sends text around the cursor and your writing style to clean up in one step). Cleanup sends text. Each provider bills your API account and applies its own data policy.")
                Text("Retry and Re-transcribe can incur new charges. Automatic recovery of unfinished recordings uses no API credits.")
                Text("TalkMate keeps each key in this \(device)’s Keychain and sends it only to its provider.")
                Text("If a request fails, this \(device) uses its own models. TalkMate never switches to another paid provider.")
                if ChatGPT.offered {
                    Text("A connected ChatGPT plan is used for AI Text Cleanup only. It sends the text of a dictation, the text around the cursor, and your vocabulary, shortcuts and writing style to OpenAI under your ChatGPT account. Recordings are never sent to ChatGPT. Cleanup counts towards your plan’s usage, and OpenAI’s data policy applies.")
                    Text("TalkMate keeps the ChatGPT sign-in in this \(device)’s Keychain and sends it only to OpenAI. Disconnecting removes it from this \(device) and asks OpenAI to end it. TalkMate then keeps only the IDs OpenAI gave this connection, to connect the same account again.")
                }
            }
            .font(.sans(.subheadline)).foregroundStyle(Palette.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 24)
            .readableWidth()
        }
        .canvasBackground()
        .navigationTitle("Cost and privacy")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Adds a provider's key, on the same navigation as the page that asked for it. Opened from a model
/// picker, the new key is used for that picker's `kind` only. Opened from API keys, it is only saved.
struct AddAPIKeyView: View {
    let provider: APIProvider
    var kind: ModelKind?
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    /// Why the key was not saved, shown under it.
    @State private var problem: String?
    /// The check with the provider, while it runs.
    @State private var checking: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Eyebrow(text: "API key").padding(.horizontal, 4).accessibilityHidden(true)
                    HStack(spacing: 10) {
                        SecureField("API key", text: $draft, prompt: Text("Paste your key").foregroundStyle(Palette.muted))
                            .font(.sans(.subheadline)).foregroundStyle(Palette.text)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit(save)
                            .onChange(of: draft) { problem = nil }
                            .disabled(checking != nil)
                        Button("Paste") { paste() }
                            .buttonStyle(CompactButtonStyle(quiet: true))
                            .accessibilityLabel("Paste API key")
                            .disabled(checking != nil)
                    }
                    .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(Palette.field))
                    .overlay(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).strokeBorder(Palette.borderStrong))
                    if checking != nil {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Checking the key with \(provider.name)…")
                        }
                        .font(.sans(.footnote)).foregroundStyle(Palette.muted).padding(.horizontal, 4)
                        .accessibilityElement(children: .combine)
                    } else if let problem {
                        Text(problem)
                            .font(.sans(.footnote)).foregroundStyle(Palette.error).padding(.horizontal, 4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                SettingsCard {
                    Link(destination: provider.keyPage) {
                        // Large text moves the address under the title, where both stay whole.
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                Text("Get a key").fixedSize()
                                Spacer(minLength: 8)
                                address.fixedSize()
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Get a key")
                                address
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Button(action: save) { Text(checking == nil ? "Save" : "Checking…").frame(maxWidth: .infinity) }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(empty || checking != nil)
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .readableWidth()
        }
        // The shade of the page under it: a picker's sheet, or Settings.
        .background((kind == nil ? Palette.canvas : Palette.sheet).ignoresSafeArea())
        .navigationTitle("Add \(provider.name) key")
        .navigationBarTitleDisplayMode(.inline)
        // Leaving the page stops the check, and nothing is saved.
        .onDisappear { checking?.cancel() }
    }

    private var address: some View {
        HStack(spacing: 8) {
            Text(provider.keyPage.host() ?? "").foregroundStyle(Palette.muted)
            Icon(.open, size: 15).foregroundStyle(Palette.whisper)
        }
    }

    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func paste() {
        if let text = UIPasteboard.general.string { draft = text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Saves the key once its provider accepts it. A second tap while it checks does nothing.
    private func save() {
        guard !empty, checking == nil else { return }
        let key = draft
        problem = nil
        AccessibilityNotification.Announcement("Checking the key").post()
        checking = Task {
            defer { checking = nil }
            do {
                try await APIKeys.check(key, for: provider)
            } catch is CancellationError {
                return
            } catch {
                fail((error as? KeyCheckFailure ?? .unchecked).message(provider))
                return
            }
            guard !Task.isCancelled else { return }
            if APIKeys.save(key, for: provider, use: kind) { dismiss() }
            else { fail("Couldn’t save the API key. Try again.") }
        }
    }

    private func fail(_ message: String) {
        problem = message
        AccessibilityNotification.Announcement(message).post()
    }
}

/// One provider in a model picker: a radio, its mark and its name, drawn like a model card. Without
/// a key, the whole card opens Add key. Chosen, it also holds what is set for this job: Live for
/// speech, the model for cleanup.
struct ProviderCard: View {
    let provider: APIProvider
    let kind: ModelKind
    let hasKey: Bool
    let api: PersonalAPIChoice
    /// Changes the saved choice.
    let change: ((inout PersonalAPIChoice) -> Void) -> Void

    var body: some View {
        let selected = api[kind] == provider
        VStack(spacing: 0) {
            if hasKey {
                Button { change { $0[kind] = provider } } label: {
                    name(selected: selected).row()
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            } else {
                NavigationLink { AddAPIKeyView(provider: provider, kind: kind) } label: {
                    // Large text moves the button under the name, where both stay whole.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            name(selected: false).fixedSize()
                            Spacer(minLength: 8)
                            addKey
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            name(selected: false)
                            addKey
                        }
                    }
                    .row()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add \(provider.name) key")
            }
            if selected {
                VStack(spacing: 0) {
                    Divider().overlay(Palette.border)
                    settings.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(.vertical, 6)
                }
                .font(.sans(.subheadline, .medium))
                .padding(.leading, 42).padding(.trailing, 14)
            }
        }
        .foregroundStyle(Palette.text)
        .choiceCard(selected: selected)
    }

    private func name(selected: Bool) -> some View {
        HStack(spacing: 8) {
            Icon(.radioButton, filled: selected, size: 20)
                .foregroundStyle(selected ? Palette.accent : Palette.accentMuted)
            Icon(provider.icon, size: 20)
            Text(provider.name).font(.sans(.body, .semibold))
        }
    }

    private var addKey: some View { CompactButtonFace(quiet: true) { Text("Add key") }.fixedSize() }

    @ViewBuilder private var settings: some View {
        switch kind {
        case .speech:
            VStack(alignment: .leading, spacing: 8) {
                if provider == .openai {
                    OpenAISpeechModelPicker(realtime: Binding(get: { api.openaiRealtime }, set: { realtime in change { $0.openaiRealtime = realtime } }))
                    if api.openaiRealtime {
                        Text("GPT-Realtime-2.1 streams speech and cleans it up in one step using your writing style and vocabulary.")
                            .font(.sans(.footnote)).foregroundStyle(Palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Divider().overlay(Palette.border)
                        Toggle("Live", isOn: Binding(get: { api.live }, set: { live in change { $0.live = live } }))
                            .toggleStyle(AccentSwitchStyle())
                    }
                } else {
                    Toggle("Live", isOn: Binding(get: { api.live }, set: { live in change { $0.live = live } }))
                        .toggleStyle(AccentSwitchStyle())
                    if provider == .gemini {
                        Divider().overlay(Palette.border)
                        GeminiModePicker(mode: Binding(get: { api.geminiMode }, set: { mode in change { $0.geminiMode = mode } }))
                        Text("Smart lets Gemini clean up speech and follow spoken edits. Verbatim keeps your wording and lets you choose AI Text Cleanup.")
                            .font(.sans(.footnote)).foregroundStyle(Palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        case .cleanup:
            SettingPicker("Model", selection: Binding(get: { api.cleanupModel(for: provider).id },
                                                      set: { id in change { $0.cleanupModels[provider.rawValue] = id } }),
                          options: provider.cleanupModels.map(\.id),
                          title: { id in provider.cleanupModels.first { $0.id == id }?.name ?? id })
        }
    }
}

struct GeminiModePicker: View {
    @Binding var mode: GeminiTranscription

    var body: some View {
        SettingPicker("Transcription", selection: $mode, options: GeminiTranscription.allCases,
                      title: { $0 == .smart ? "Smart" : "Verbatim" })
    }
}

struct OpenAISpeechModelPicker: View {
    @Binding var realtime: Bool

    var body: some View {
        SettingPicker("Model", selection: $realtime, options: [false, true],
                      title: { $0 ? "GPT-Realtime-2.1" : "GPT-Transcribe" })
    }
}

private extension View {
    /// A provider card's tappable row, as tall with Add key as without.
    func row() -> some View {
        frame(maxWidth: .infinity, minHeight: 32, alignment: .leading).padding(14).contentShape(Rectangle())
    }
}

private extension APIProvider {
    /// Its own mark, in the color of the text around it.
    var icon: IconName {
        switch self {
        case .openai: .openai
        case .gemini: .gemini
        case .claude: .claude
        }
    }
}

import SwiftUI
import TalkMateCore

/// Settings › Your AI: adds and removes the user's own keys for OpenAI, Gemini and Claude, and
/// says what uses each. The model pickers choose what a key is used for. The keys live in this
/// device's Keychain and are never shown again once saved. A build that offers it also connects
/// and disconnects the user's ChatGPT plan here.
struct APIKeysView: View {
    /// The providers with a key saved, and what this device uses them for, read once the page shows.
    @State private var keys: Set<APIProvider> = []
    @State private var choice = PersonalAPIChoice()
    @State private var writing: CloudCleanup?
    @State private var failure = PersonalAPI.lastFailure
    @State private var removing: APIProvider?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if ChatGPT.offered { ChatGPTAccountCard() }
                SettingsCard("API keys") {
                    ForEach(APIProvider.allCases) { provider in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(provider.name)
                                if keys.contains(provider) {
                                    Text(use(of: provider)).font(.sans(.footnote)).foregroundStyle(Palette.muted)
                                }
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
                        .padding(.vertical, 6).frame(minHeight: 50)
                    }
                }
                if let failure {
                    Text("Last request: \(failure)").font(.sans(.footnote)).foregroundStyle(Palette.error).padding(.horizontal, 4)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .readableWidth()
        }
        .canvasBackground()
        .navigationTitle("Your AI")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: APIKeys.changed).receive(on: RunLoop.main)) { _ in refresh() }
        .confirmationDialog("Remove the \(removing?.name ?? "") key?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button("Remove key", role: .destructive) {
                if let removing { APIKeys.remove(removing) }
                removing = nil
            }
        }
    }

    private func use(of provider: APIProvider) -> String {
        if writing == .api(provider) {
            let speech = choice.speech == provider
            let cleanup = choice.usesCombined ? speech : choice.cleanup == provider
            if speech && cleanup { return "Speech, cleanup and writing" }
            if speech { return "Speech and writing" }
            return cleanup ? "Cleanup and writing" : "Writing"
        }
        if choice.usesSmart { return provider == .gemini ? "Used for speech and cleanup" : "Not in use" }
        if choice.usesRealtime { return provider == .openai ? "Used for speech and cleanup" : "Not in use" }
        let uses = choice.uses(of: provider).map(\.rawValue)
        return uses.isEmpty ? "Not in use" : "Used for \(uses.joined(separator: " and "))"
    }

    private func refresh() {
        keys = APIKeys.saved
        choice = PersonalAPI.choice
        writing = PersonalAPI.writingProvider
        failure = PersonalAPI.lastFailure
    }
}

/// Adds a provider's key, on the same navigation as the page that asked for it. Opened from a model
/// picker, the new key is used for that picker's `kind` only. Opened from API keys, it is only saved.
struct AddAPIKeyView: View {
    let provider: APIProvider
    var kind: ModelKind?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            APIKeyForm(provider: provider, title: "API key") {
                APIKeys.save($0, for: provider, use: kind)
            } saved: {
                dismiss()
            } extra: {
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
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .readableWidth()
        }
        // The shade of the page under it: a picker's sheet, or Settings.
        .background((kind == nil ? Palette.canvas : Palette.sheet).ignoresSafeArea())
        .navigationTitle("Add \(provider.name) key")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var address: some View {
        HStack(spacing: 8) {
            Text(provider.keyPage.host() ?? "").foregroundStyle(Palette.muted)
            Icon(.open, size: 15).foregroundStyle(Palette.whisper)
        }
    }
}

/// The field a key is pasted in, and Save, on Add key and in setup. The key is saved once its
/// provider accepts it. Leaving stops the check, and nothing is saved.
struct APIKeyForm<Extra: View>: View {
    let provider: APIProvider
    /// Said above the field, where the page's own title doesn't.
    var title: String?
    /// Keeps a key the provider accepted. False when it could not be kept.
    let save: (String) -> Bool
    let saved: () -> Void
    /// Between the field and Save.
    @ViewBuilder let extra: Extra
    @State private var draft = ""
    /// Why the key was not saved, shown under it.
    @State private var problem: String?
    /// The check with the provider, while it runs.
    @State private var checking: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                if let title { Eyebrow(text: title).padding(.horizontal, 4).accessibilityHidden(true) }
                HStack(spacing: 10) {
                    SecureField("\(provider.name) API key", text: $draft, prompt: Text("Paste your key").foregroundStyle(Palette.muted))
                        .font(.sans(.subheadline)).foregroundStyle(Palette.text)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(check)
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
            extra
            Button(action: check) { Text(checking == nil ? "Save" : "Checking…").frame(maxWidth: .infinity) }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(empty || checking != nil)
        }
        .onDisappear { checking?.cancel() }
    }

    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func paste() {
        if let text = KeyboardPreferences.clipboard.readString() { draft = text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Saves the key once its provider accepts it. A second tap while it checks does nothing.
    private func check() {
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
            if save(key) { saved() } else { fail("Couldn’t save the API key. Try again.") }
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
                    if !api.openaiRealtime {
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
    var label = "Model"
    @Binding var realtime: Bool

    var body: some View {
        SettingPicker(label, selection: $realtime, options: [false, true],
                      title: { $0 ? "GPT-Realtime-2.1" : "GPT-Transcribe" })
    }
}

private extension View {
    /// A provider card's tappable row, as tall with Add key as without.
    func row() -> some View {
        frame(maxWidth: .infinity, minHeight: 32, alignment: .leading).padding(14).contentShape(Rectangle())
    }
}

extension APIProvider {
    /// Its own mark, in the color of the text around it.
    var icon: IconName {
        switch self {
        case .openai: .openai
        case .gemini: .gemini
        case .claude: .claude
        }
    }
}

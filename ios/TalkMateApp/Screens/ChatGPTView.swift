import SwiftUI
import TalkMateCore

/// Connect ChatGPT: says what AI Text Cleanup with a ChatGPT plan sends, and where, before
/// anything is sent. Only Continue with ChatGPT opens OpenAI's sign-in. Once the user is signed
/// in, the plan cleans up and the sheet says so. A sign-in that is closed, declined or fails
/// changes nothing.
struct ChatGPTConnectView: View {
    let close: () -> Void
    @State private var step = Step.asking
    @State private var problem: String?
    /// The address the plan belongs to, once signed in.
    @State private var email: String?

    private enum Step { case asking, signingIn, connected }

    private var device: String { UIDevice.current.model }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if step == .connected { connected } else { asking }
                }
                .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 24)
                .readableWidth()
            }
            .background(Palette.sheet.ignoresSafeArea())
            .navigationTitle("Connect ChatGPT")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if step != .connected {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close).disabled(step == .signingIn) }
                }
            }
        }
        .interactiveDismissDisabled(step == .signingIn)
    }

    @ViewBuilder private var asking: some View {
        heading("Use your ChatGPT plan for AI Text Cleanup",
                "TalkMate can clean up what you dictate with the ChatGPT plan you already have. No API key is needed.")
        VStack(alignment: .leading, spacing: 14) {
            fact("What is sent", "The text of each dictation, the text around the cursor, and your vocabulary, shortcuts and writing style. It goes from this \(device) straight to OpenAI, under your ChatGPT account.")
            fact("What is not sent", "Your voice. Recordings never go to ChatGPT, and nothing goes through TalkMate’s servers.")
            fact("Your plan", "Cleanup counts towards your ChatGPT plan’s usage. If ChatGPT can’t clean up, this \(device) does it instead. TalkMate never switches to paid API credits.")
            fact("Your sign-in", "You sign in on OpenAI’s page. TalkMate keeps the sign-in in this \(device)’s Keychain and never syncs it. You can disconnect at any time in Settings.")
        }
        VStack(alignment: .leading, spacing: 10) {
            Button(action: connect) {
                Text(step == .signingIn ? "Waiting for ChatGPT…" : "Continue with ChatGPT").frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(step == .signingIn)
            if let problem {
                Text(problem).font(.sans(.footnote)).foregroundStyle(Palette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var connected: some View {
        let plan = email.map { "the plan of " + $0 } ?? "your ChatGPT plan"
        heading("You’re using your ChatGPT plan",
                "AI Text Cleanup now uses \(plan). You can see what TalkMate uses, or set a limit, in ChatGPT’s settings.")
        VStack(spacing: 6) {
            Button(action: close) { Text("Got it").frame(maxWidth: .infinity) }
                .buttonStyle(PrimaryButtonStyle())
            Link(destination: ChatGPTPlan.usagePage) {
                Text("Manage usage").font(.sans(.subheadline, .medium)).frame(maxWidth: .infinity, minHeight: 44)
            }
        }
    }

    private func heading(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Icon(.openai, size: 28).foregroundStyle(Palette.text).accessibilityHidden(true)
            Text(title).font(.sans(.title3, .semibold)).foregroundStyle(Palette.text).accessibilityAddTraits(.isHeader)
            Text(text).font(.sans(.subheadline)).foregroundStyle(Palette.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func fact(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.sans(.subheadline, .semibold)).foregroundStyle(Palette.text)
            Text(text).font(.sans(.subheadline)).foregroundStyle(Palette.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func connect() {
        guard step == .asking else { return }
        (step, problem) = (.signingIn, nil)
        Task {
            do {
                try await ChatGPTConnector.shared.connect()
                // Only now, signed in, does anything about cleanup change.
                PersonalAPI.change { $0.chatGPT = true }
                email = ChatGPT.account?.identity.email
                step = .connected
                AccessibilityNotification.Announcement("You’re using your ChatGPT plan").post()
            } catch {
                step = .asking
                problem = (error as? ChatGPTSignInFailure ?? .failed).message
                if let problem { AccessibilityNotification.Announcement(problem).post() }
            }
        }
    }
}

/// ChatGPT in the cleanup Model Picker, drawn like a Provider Card. Not connected, the whole
/// card opens Connect ChatGPT. Chosen, it holds the plan's model and the way to its usage.
struct ChatGPTCard: View {
    let api: PersonalAPIChoice
    /// Changes the saved choice.
    let change: ((inout PersonalAPIChoice) -> Void) -> Void
    @State private var connecting = false
    @State private var status = ChatGPT.status

    var body: some View {
        let selected = api.chatGPT
        VStack(spacing: 0) {
            Button {
                if status == .connected { change { $0.chatGPT = true } } else { connecting = true }
            } label: {
                // Large text moves the button under the name, where both stay whole.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        name(selected: selected).fixedSize()
                        Spacer(minLength: 8)
                        connect
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        name(selected: selected)
                        connect
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading).padding(14).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(status == .connected ? "ChatGPT" : status == .signInAgain ? "Sign in to ChatGPT again" : "Connect ChatGPT")
            .accessibilityAddTraits(selected ? .isSelected : [])
            if selected {
                VStack(alignment: .leading, spacing: 0) {
                    Divider().overlay(Palette.border)
                    if let models = ChatGPT.models {
                        SettingPicker("Model", selection: Binding(get: { models.model(api.chatGPTModel).id },
                                                                  set: { id in change { $0.chatGPTModel = id } }),
                                      options: models.models.map(\.id),
                                      title: { id in models.models.first { $0.id == id }?.name ?? id })
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(.vertical, 6)
                        Divider().overlay(Palette.border)
                    }
                    ChatGPTUsageRow().padding(.vertical, 6)
                }
                .font(.sans(.subheadline, .medium))
                .padding(.leading, 42).padding(.trailing, 14)
            }
        }
        .foregroundStyle(Palette.text)
        .choiceCard(selected: selected)
        .onReceive(NotificationCenter.default.publisher(for: APIKeys.changed).receive(on: RunLoop.main)) { _ in status = ChatGPT.status }
        .sheet(isPresented: $connecting) { ChatGPTConnectView { connecting = false } }
        .task { await ChatGPT.readModels() }
    }

    private func name(selected: Bool) -> some View {
        HStack(spacing: 8) {
            Icon(.radioButton, filled: selected, size: 20)
                .foregroundStyle(selected ? Palette.accent : Palette.accentMuted)
            Icon(.openai, size: 20)
            Text("ChatGPT").font(.sans(.body, .semibold))
        }
    }

    @ViewBuilder private var connect: some View {
        if status != .connected {
            CompactButtonFace(quiet: true) { Text(status == .signInAgain ? "Sign in again" : "Connect") }.fixedSize()
        }
    }
}

/// Says whose usage a cleanup counts towards, with the way to see and limit it at OpenAI.
struct ChatGPTUsageRow: View {
    var body: some View {
        // Large text moves the link under the words, where both stay whole.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                Text("Using ChatGPT plan").foregroundStyle(Palette.muted).fixedSize()
                Spacer(minLength: 0)
                link.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Using ChatGPT plan").foregroundStyle(Palette.muted)
                link
            }
        }
        .font(.sans(.subheadline))
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }

    private var link: some View {
        Link(destination: ChatGPTPlan.usagePage) {
            HStack(spacing: 6) {
                Text("Manage usage").font(.sans(.subheadline, .medium))
                Icon(.open, size: 15)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
    }
}

/// ChatGPT on Settings › API keys: whose plan is connected, and the way to connect, sign in
/// again or disconnect. Shown only in a build that offers the connection.
struct ChatGPTAccountCard: View {
    @State private var status = ChatGPT.status
    @State private var email = ChatGPT.account?.identity.email
    @State private var inUse = PersonalAPI.choice.chatGPT
    @State private var failure = ChatGPT.lastFailure
    @State private var connecting = false
    @State private var disconnecting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsCard("ChatGPT plan") {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ChatGPT")
                        Text(summary).font(.sans(.footnote)).foregroundStyle(Palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    switch status {
                    case .notConnected:
                        Button("Connect") { connecting = true }.buttonStyle(CompactButtonStyle(quiet: true))
                            .accessibilityLabel("Connect ChatGPT")
                    case .signInAgain:
                        Button("Sign in again") { connecting = true }.buttonStyle(CompactButtonStyle(quiet: true))
                            .accessibilityLabel("Sign in to ChatGPT again")
                    case .connected:
                        Button { disconnecting = true } label: { Text("Disconnect").foregroundStyle(Palette.error) }
                            .buttonStyle(CompactButtonStyle(quiet: true))
                            .accessibilityLabel("Disconnect ChatGPT")
                    }
                }
                if status != .notConnected { ChatGPTUsageRow() }
            }
            if status == .signInAgain {
                Button("Disconnect ChatGPT") { disconnecting = true }
                    .font(.sans(.footnote, .medium)).foregroundStyle(Palette.error)
                    .frame(minHeight: 44).padding(.horizontal, 4)
            }
            if status == .connected, let failure {
                Text("Last request: \(failure.message)").font(.sans(.footnote)).foregroundStyle(Palette.muted).padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: APIKeys.changed).receive(on: RunLoop.main)) { _ in refresh() }
        .sheet(isPresented: $connecting) { ChatGPTConnectView { connecting = false } }
        .confirmationDialog("Disconnect ChatGPT?", isPresented: $disconnecting, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await ChatGPT.disconnect() } }
        } message: {
            Text("AI Text Cleanup goes back to this \(UIDevice.current.model)’s own model. Your dictations, notes, keys and sync stay as they are.")
        }
    }

    private var summary: String {
        switch status {
        case .notConnected: "AI Text Cleanup with the plan you already have"
        case .signInAgain: "Sign in again to keep using your plan"
        case .connected: (email.map { "Connected as " + $0 } ?? "Connected") + (inUse ? " · Used for cleanup" : " · Not in use")
        }
    }

    private func refresh() {
        status = ChatGPT.status
        email = ChatGPT.account?.identity.email
        inUse = PersonalAPI.choice.chatGPT
        failure = ChatGPT.lastFailure
    }
}

import SwiftUI
import TalkMateCore

/// Connect ChatGPT: says what AI Text Cleanup with a ChatGPT plan sends, and where, before
/// anything is sent. Only Continue with ChatGPT opens OpenAI's sign-in, to the account this
/// device was connected to before when there is one, and Use a different account leaves that
/// one aside. Once the user is signed in, the plan cleans up. The first time, the sheet says
/// so; after that it closes. A sign-in that is closed, declined or fails changes nothing.
struct ChatGPTConnectView: View {
    let close: () -> Void
    @State private var step = Step.asking
    @State private var problem: String?
    /// The address the plan belongs to, once signed in.
    @State private var email: String?
    /// The account this device was connected to before, which Continue signs in to again.
    @State private var known = ChatGPT.registration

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
            fact("Your sign-in", "You sign in on OpenAI’s page. TalkMate keeps the sign-in in this \(device)’s Keychain and never syncs it. You can disconnect at any time in Settings, which removes it.")
        }
        VStack(alignment: .leading, spacing: 10) {
            Button { connect() } label: {
                Text(step == .signingIn ? "Waiting for ChatGPT…" : "Continue with ChatGPT").frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(step == .signingIn)
            if let problem {
                Text(problem).font(.sans(.footnote)).foregroundStyle(Palette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let known {
                Text(known.identity.email.map { "Continue signs in to \($0) again." }
                     ?? "Continue signs in to the ChatGPT account you connected before.")
                    .font(.sans(.footnote)).foregroundStyle(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Button { connect(differentAccount: true) } label: {
                    Text("Use a different account").font(.sans(.subheadline, .medium)).frame(maxWidth: .infinity, minHeight: 44)
                }
                .disabled(step == .signingIn)
                .accessibilityLabel("Use a different ChatGPT account")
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

    private func connect(differentAccount: Bool = false) {
        guard step == .asking else { return }
        (step, problem) = (.signingIn, nil)
        Task {
            do {
                try await ChatGPTConnector.shared.connect(differentAccount: differentAccount)
                // Only now, signed in, does anything about cleanup change.
                PersonalAPI.change { $0.chatGPT = true }
                // OpenAI asks that the plan's use is confirmed the first time only.
                guard !ChatGPT.welcomed else {
                    AccessibilityNotification.Announcement("ChatGPT connected").post()
                    return close()
                }
                ChatGPT.welcomed = true
                email = ChatGPT.account?.identity.email
                step = .connected
                AccessibilityNotification.Announcement("You’re using your ChatGPT plan").post()
            } catch {
                step = .asking
                problem = words(for: error as? ChatGPTSignInFailure ?? .failed, differentAccount: differentAccount)
                if let problem { AccessibilityNotification.Announcement(problem).post() }
            }
        }
    }

    /// What a failed sign-in says. One to the account this device knows also names the other
    /// way in, which starts afresh at OpenAI.
    private func words(for failure: ChatGPTSignInFailure, differentAccount: Bool) -> String? {
        guard failure == .failed, known != nil, !differentAccount else { return failure.message }
        return "Couldn’t connect ChatGPT. Try again, or choose Use a different account."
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
                if status == .connected { change { $0.chatGPT = true } } else if ChatGPT.signOut != .ending { connecting = true }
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
/// again or disconnect. A disconnect OpenAI did not confirm says so, with the way to ChatGPT's
/// own settings. Shown only in a build that offers the connection.
struct ChatGPTAccountCard: View {
    @State private var status = ChatGPT.status
    @State private var email = ChatGPT.account?.identity.email
    @State private var inUse = PersonalAPI.choice.chatGPT && !PersonalAPI.choice.usesCombined
    @State private var failure = ChatGPT.lastFailure
    @State private var signOut = ChatGPT.signOut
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
                        // No sign-in starts while a disconnect is finishing.
                        if signOut != .ending {
                            Button("Connect") { connecting = true }.buttonStyle(CompactButtonStyle(quiet: true))
                                .accessibilityLabel("Connect ChatGPT")
                        }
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
            if signOut == .unconfirmed { unconfirmed }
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

    /// Said when this device signed out but OpenAI did not confirm it, with the way to end the
    /// connection at OpenAI.
    private var unconfirmed: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("TalkMate signed out on this \(UIDevice.current.model), but couldn’t confirm it with OpenAI. To be sure, disconnect TalkMate in ChatGPT’s settings.")
                .font(.sans(.footnote)).foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 20) {
                Link(destination: ChatGPTPlan.usagePage) {
                    HStack(spacing: 6) {
                        Text("Open ChatGPT settings")
                        Icon(.open, size: 13)
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                Button("Dismiss") { ChatGPT.dismissSignOut() }
                    .foregroundStyle(Palette.muted).frame(minHeight: 44)
            }
            .font(.sans(.footnote, .medium))
        }
        .padding(.horizontal, 4)
    }

    private var summary: String {
        switch status {
        case .notConnected: signOut == .ending ? "Disconnecting…" : "AI Text Cleanup with the plan you already have"
        case .signInAgain: "Sign in again to keep using your plan"
        case .connected: (email.map { "Connected as " + $0 } ?? "Connected") + (inUse ? " · Used for cleanup" : " · Not in use")
        }
    }

    private func refresh() {
        status = ChatGPT.status
        email = ChatGPT.account?.identity.email
        let choice = PersonalAPI.choice
        inUse = choice.chatGPT && !choice.usesCombined
        failure = ChatGPT.lastFailure
        signOut = ChatGPT.signOut
    }
}

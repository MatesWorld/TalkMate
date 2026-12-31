import AVFoundation
import SwiftUI
import TalkMateCore

/// Settings › Devices and the confirmation for a QR code opened by Camera.
struct DevicesView: View {
    @ObservedObject var network: NetworkSync
    @State var offer: OfferedComputer? = nil
    @Environment(\.scenePhase) private var scenePhase
    @State private var scanning = false
    @State private var busy = false
    @State private var problem: String?

    private static let kinds: [(kind: SyncKind, title: String)] = [
        (.shortcut, "Shortcuts"), (.vocabulary, "Vocabulary"), (.note, "Notes"), (.dictation, "Recent dictations"),
        (.clipboard, "Clipboard")
    ]

    @State private var adding = false
    @State private var digits = ""
    @State private var models = ComputerStore.savedComputers
    private var legacy: [ConnectedComputer] {
        models.filter { model in !network.computers.contains { $0.modelDevice == model.device } }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !network.computers.isEmpty {
                    SettingsCard {
                        ForEach(network.computers) { computer in
                            NavigationLink {
                                details(computer.id).navigationTitle(computer.name).navigationBarTitleDisplayMode(.inline)
                            } label: {
                                NavRow(icon: .laptop, title: computer.name, value: status(computer))
                            }.buttonStyle(.plain)
                        }
                    }
                }
                ForEach(legacy, id: \.device) { model in
                    SettingsCard {
                        NavigationLink { ComputerView(network: network, legacy: model) } label: {
                            NavRow(icon: .laptop, title: model.name, value: "Not syncing")
                        }.buttonStyle(.plain)
                    }
                }
                if case .link(let link) = offer {
                    footnote("Only connect to your own computer. This shares your shortcuts, vocabulary, notes, recent dictations and clipboard.")
                    Button { pair(link) } label: { Text("Connect to \(link.name)").frame(maxWidth: .infinity) }
                        .buttonStyle(PrimaryButtonStyle())
                } else if adding || (network.computers.isEmpty && legacy.isEmpty) || offer != nil {
                    if case .outdated = offer {
                        footnote("Use a new code from Settings › Devices on your computer.")
                    } else {
                        footnote("On your computer, open Settings › Devices. Turn on Network access and select Add device.")
                    }
                    if CodeScanner.canScan {
                        Button { scan() } label: { Text("Scan QR code").frame(maxWidth: .infinity) }
                            .buttonStyle(PrimaryButtonStyle())
                    }
                    SettingsCard {
                        HStack {
                            TextField("Enter code", text: $digits).keyboardType(.numberPad)
                                .onChange(of: digits) { _, value in digits = String(value.filter { $0.isASCII && $0.isNumber }.prefix(6)) }
                            Button(digits.count == 6 ? "Connect" : "Paste code") {
                                if digits.count == 6 { pair(nil) }
                                else {
                                    digits = NetworkSync.pastedDigits()
                                    problem = digits.isEmpty ? "Copy the six digits on your computer first." : nil
                                }
                            }.buttonStyle(SmallSecondaryButtonStyle())
                        }
                    }
                }
                if busy { ProgressView() }
                if let problem { footnote(problem, color: Palette.error) }
                if (!network.computers.isEmpty || !legacy.isEmpty) && offer == nil {
                    SettingsCard {
                        Button { adding.toggle(); problem = nil; digits = "" } label: {
                            ActionRow(title: adding ? "Cancel" : "Add device")
                        }.buttonStyle(.plain)
                    }
                }
            }
            .disabled(busy)
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24).readableWidth()
        }
        .canvasBackground()
        .navigationTitle("Devices")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase) { if scenePhase == .active { network.syncNow() } }
        .onReceive(NotificationCenter.default.publisher(for: ComputerStore.changed).receive(on: RunLoop.main)) { _ in
            models = ComputerStore.savedComputers
        }
        .sheet(isPresented: $scanning) {
            CodeScanner(accepts: CodeScanner.acceptsDevice) { text in
                scanning = false
                if let link = SyncPairingLink(text) { pair(link) }
                else { fail("Use a new code from Settings › Devices on your computer.") }
            }.ignoresSafeArea()
        }
    }

    private func details(_ id: String) -> some View {
        DeviceSettings(network: network, id: id, kinds: Self.kinds)
    }

    private func status(_ computer: SyncedComputer) -> String {
        let synced = computer.lastSynced.map { "Synced \($0.formatted(.relative(presentation: .named)))" }
        switch network.states[computer.id] ?? .waiting {
        case .waiting: return synced ?? "Waiting to sync"
        case .failed: return "Couldn’t sync. Try again."
        case .syncing: return "Syncing…"
        case .upToDate: return synced ?? "Up to date"
        case .offline: return ["Not reachable", synced].compactMap { $0 }.joined(separator: " · ")
        case .offThere: return "Sync is off on that computer"
        case .removed: return "Removed on that computer"
        }
    }

    private func footnote(_ text: String, color: Color = Palette.muted) -> some View {
        Text(text).font(.sans(.footnote)).foregroundStyle(color).padding(.horizontal, 4)
    }

    private func scan() {
        problem = nil
        Task {
            if await AVCaptureDevice.requestAccess(for: .video) { scanning = true }
            else { fail("Allow TalkMate to use the camera in Settings.") }
        }
    }

    private func fail(_ message: String) {
        problem = message
        AccessibilityNotification.Announcement(message).post()
    }

    private func pair(_ link: SyncPairingLink?) {
        problem = nil
        busy = true
        Task {
            defer { busy = false; digits = "" }
            let result: Result<SyncedComputer, NetworkSync.PairFailure>
            if let link { result = await network.pair(link) }
            else { result = await network.pair(digits: digits) }
            if offer != nil { offer = nil; adding = true }
            switch result {
            case .success: adding = false
            case .failure(.unreachable): fail("Check that both devices are on the same network.")
            case .failure(.code): fail("Check the code on your computer and try again.")
            case .failure(.multiple): fail("Close the pairing code on other computers and try again.")
            case .failure(.modelsOnly): fail("Sync didn’t connect. Try a new code from Devices.")
            case .failure(.syncOnly): adding = false; fail("Sync is connected. Pair again to set up transcription.")
            case .failure(.failed): fail("Pairing didn’t finish. Try a new code.")
            }
        }
    }
}

private struct DeviceSettings: View {
    @ObservedObject var network: NetworkSync
    let id: String
    let kinds: [(kind: SyncKind, title: String)]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var removing = false

    private func enabled(_ field: String) -> Binding<Bool> {
        Binding(get: { network.computers.first { $0.id == id }?.choices?[field]?.on == true },
                set: { network.setKind(field, for: id, on: $0) })
    }

    var body: some View {
        ScrollView {
            if let computer = network.computers.first(where: { $0.id == id }) {
                VStack(alignment: .leading, spacing: 16) {
                    if network.usesModels(of: computer) {
                        SettingsCard {
                            Toggle("Use for transcription", isOn: enabled("transcription"))
                                .disabled(network.states[id] == .removed)
                            if enabled("transcription").wrappedValue && network.states[id] != .removed {
                                NavigationLink { ComputerView(network: network) } label: {
                                    NavRow(icon: .laptop, title: "Computer settings", value: computer.name)
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    SettingsCard {
                        ForEach(kinds, id: \.kind) { entry in
                            Toggle(entry.title, isOn: enabled(entry.kind.rawValue))
                                .disabled(network.states[id] == .removed)
                        }
                    }
                    SettingsCard {
                        Button { removing = true } label: { ActionRow(title: "Remove device", color: Palette.error) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16).padding(.top, 8).readableWidth()
                .confirmationDialog("Remove \(computer.name)?", isPresented: $removing, titleVisibility: .visible) {
                    Button("Remove", role: .destructive) { dismiss(); Task { await network.remove(id) } }
                } message: { Text("Both devices keep their data.") }
            }
        }.canvasBackground()
        .task(id: phase) {
            guard phase == .active else { return }
            network.syncNow()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await network.refreshChoices(for: id)
            }
        }
    }
}

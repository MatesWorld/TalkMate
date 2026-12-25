import AVFoundation
import SwiftUI
import TalkMateCore
import VisionKit

/// Settings › Devices: the computers this iPhone syncs with directly, with no account and no cloud,
/// and what it shares with them. A computer is paired by scanning the QR code its Settings › Devices
/// shows. Only a scan made here can start pairing.
struct DevicesView: View {
    @ObservedObject var network: NetworkSync
    @Environment(\.scenePhase) private var scenePhase
    @State private var scanning = false
    @State private var busy = false
    @State private var problem: String?
    @State private var removing: SyncedComputer?

    private static let kinds: [(kind: SyncKind, title: String)] = [
        (.shortcut, "Shortcuts"), (.vocabulary, "Vocabulary"), (.note, "Notes"), (.dictation, "Recent dictations"),
        (.clipboard, "Clipboard")
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if network.computers.isEmpty { firstComputer } else { computers }
                SettingsCard("What to sync") {
                    ForEach(Self.kinds, id: \.kind) { entry in
                        Toggle(entry.title, isOn: Binding(get: { network.kinds.contains(entry.kind) },
                                                          set: { network.setKind(entry.kind, on: $0) }))
                    }
                }
            }
            .disabled(busy)
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .readableWidth()
        }
        .canvasBackground()
        .navigationTitle("Devices")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase) { if scenePhase == .active { network.syncNow() } }
        .sheet(isPresented: $scanning) {
            CodeScanner(accepts: { SyncPairingLink($0) != nil }) { text in
                scanning = false
                read(text)
            }
            .ignoresSafeArea()
        }
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                guard let computer = removing else { return }
                removing = nil
                Task { await network.remove(computer.id) }
            }
        } message: {
            Text("Everything stays on both devices. To sync again, pair them with a new code.")
        }
    }

    /// With no computer paired: how to show a code there, then the button that scans it.
    @ViewBuilder private var firstComputer: some View {
        footnote("On your computer, open TalkMate Settings › Devices, turn on Network access, click Add device, then Show a code.")
        VStack(alignment: .leading, spacing: 8) {
            if DataScannerViewController.isSupported {
                Button { scan() } label: { Text("Scan QR code").frame(maxWidth: .infinity) }
                    .buttonStyle(PrimaryButtonStyle())
            } else {
                footnote("This device does not support QR scanning.")
            }
            pairing
        }
    }

    private var computers: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Large text puts the button under the heading, where both stay whole.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    heading.fixedSize()
                    Spacer(minLength: 0)
                    addComputer
                }
                VStack(alignment: .leading, spacing: 8) {
                    heading
                    addComputer
                }
            }
            pairing
            SettingsCard {
                ForEach(network.computers) { computer in
                    ComputerRow(name: computer.name, status: status(computer)) { removing = computer }
                }
            }
        }
    }

    private var heading: some View {
        Eyebrow(text: "Synced computers").padding(.leading, 4).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var addComputer: some View {
        if DataScannerViewController.isSupported {
            Button { scan() } label: {
                HStack(spacing: 6) {
                    Icon(.add, size: 16)
                    Text("Add computer")
                }
            }
            .buttonStyle(SmallSecondaryButtonStyle())
        }
    }

    /// How a pairing goes, under the button that started it.
    @ViewBuilder private var pairing: some View {
        if busy { ProgressView().frame(maxWidth: .infinity) }
        if let problem {
            HStack(alignment: .top, spacing: 6) {
                Icon(.warning, size: 16).padding(.top, 1)
                Text(problem).font(.sans(.footnote))
            }
            .foregroundStyle(Palette.error)
            .padding(.horizontal, 4)
        }
    }

    /// How the computer stands, and when the two last synced.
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

    private func footnote(_ text: String) -> some View {
        Text(text).font(.sans(.footnote)).foregroundStyle(Palette.muted).padding(.horizontal, 4)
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

    private func read(_ text: String) {
        if let link = SyncPairingLink(text) { pair(link) }
        else { fail("This is not a code from TalkMate Settings › Devices on your computer.") }
    }

    private func pair(_ link: SyncPairingLink) {
        problem = nil
        busy = true
        Task {
            defer { busy = false }
            switch await network.pair(link) {
            case .success: break
            case .failure(.unreachable):
                fail("\(link.name) didn’t answer. Check that this \(UIDevice.current.model) can reach it, such as on the same Wi‑Fi or VPN.")
            case .failure(.code): fail("This code no longer works. Show a new code on your computer and scan it.")
            case .failure(.failed): fail("Pairing didn’t finish. Show a new code on your computer and try again.")
            }
        }
    }
}

/// A paired computer: its name and status, then Remove. Accessibility text sizes stack the two.
private struct ComputerRow: View {
    let name: String
    let status: String
    let remove: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.sans(.body, .medium)).lineLimit(1)
                Text(status).font(.sans(.footnote)).foregroundStyle(Palette.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button("Remove", action: remove)
                .buttonStyle(SmallSecondaryButtonStyle())
                .accessibilityLabel("Remove \(name)")
        }
        .padding(.vertical, 3)
    }
}

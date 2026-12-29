import AVFoundation
import SwiftUI
import TalkMateCore
import VisionKit

/// Settings › Computer: connects this device to a computer of the user's by scanning the code the
/// computer shows, then names the Connected Computer, says whether it is reachable now, turns
/// **Use computer** on or off, and forgets it. While it answers, the page also shows and changes
/// the computer's own Speech, Cleanup and models, which every device that uses it shares. `offered` is a code opened from outside TalkMate,
/// such as with the Camera app, which the user confirms here before anything is sent.
struct ComputerView: View {
    var offered: PairingLink?
    /// A code that was opened from outside TalkMate but cannot be used, such as an older one.
    var offeredOutdated = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var computer = ComputerStore.computer
    @AppStorage(ComputerUse.key, store: KeyboardPreferences.store) private var inUse = true
    @State private var reachable: Bool?
    @State private var scanning = false
    @State private var busy = false
    @State private var problem: String?
    @StateObject private var shared = ComputerSettings()
    private static let outdated = "This code is out of date. Show a new code on your computer and scan it."

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let computer {
                    SettingsCard {
                        LabeledContent(computer.name) {
                            if let status { Text(status).foregroundStyle(Palette.muted) }
                        }
                        Toggle("Use computer", isOn: $inUse)
                    }
                    footnote(inUse
                        ? "If your computer is unavailable, TalkMate uses this \(device)’s settings, including any API providers you chose."
                        : "Your computer stays paired. TalkMate uses this \(device)’s settings, including any API providers you chose.")
                    if inUse, reachable == true, let status = shared.status {
                        SharedComputerSettings(computer: computer, status: status, shared: shared)
                    }
                    SettingsCard {
                        Button { forget() } label: { ActionRow(title: "Forget computer", color: Palette.error) }
                            .buttonStyle(.plain)
                    }
                    footnote("If you forget this computer, you’ll need a new code to pair it again.")
                } else {
                    if let offered {
                        Button { pair(offered) } label: { Text("Connect to \(offered.name)").frame(maxWidth: .infinity) }
                            .buttonStyle(PrimaryButtonStyle())
                    } else {
                        if DataScannerViewController.isSupported {
                            Button { scan() } label: { Text("Scan QR code").frame(maxWidth: .infinity) }
                                .buttonStyle(PrimaryButtonStyle())
                        }
                        SettingsCard {
                            Button { paste() } label: { ActionRow(title: "Paste code") }
                                .buttonStyle(.plain)
                        }
                    }
                }
                if busy { ProgressView().frame(maxWidth: .infinity) }
                if let problem { footnote(problem) }
            }
            .disabled(busy)
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .readableWidth()
        }
        .canvasBackground()
        .navigationTitle("Computer")
        .navigationBarTitleDisplayMode(.inline)
        // The computer can disconnect this device, and come and go, while TalkMate is in the background.
        .task(id: scenePhase) { if scenePhase == .active { await check() } }
        .onAppear { if offeredOutdated, computer == nil { problem = Self.outdated } }
        // Only the user turns it off or on. Back on, the computer is asked at once.
        .onChange(of: inUse) { _, on in
            reachable = nil
            if on { Task { await check() } }
        }
        // Connected or forgotten elsewhere, such as from a code opened with the Camera app.
        .onReceive(NotificationCenter.default.publisher(for: ComputerStore.changed).receive(on: RunLoop.main)) { _ in
            guard ComputerStore.computer != computer else { return }
            computer = ComputerStore.computer
            reachable = nil
            if computer != nil { problem = nil; Task { await check() } }
        }
        .sheet(isPresented: $scanning) {
            CodeScanner { text in
                scanning = false
                read(text)
            }
            .ignoresSafeArea()
            .undoBanner()
        }
    }

    /// What the row beside the computer's name says. Off, the computer is not asked.
    private var status: String? {
        guard inUse else { return "Off" }
        return reachable.map { $0 ? "Connected" : "Not reachable now" }
    }

    private var device: String { UIDevice.current.model }

    private func footnote(_ text: String) -> some View {
        Text(text).font(.sans(.footnote)).foregroundStyle(Palette.muted).padding(.horizontal, 4)
    }

    /// Asks the computer now, and shows a computer that has disconnected this device as gone. With
    /// Use computer off, it is not asked.
    private func check() async {
        let reached = await ComputerLink.shared.check()
        computer = ComputerStore.computer
        reachable = computer == nil ? nil : reached != nil
        shared.status = reached?.status
    }

    private func scan() {
        problem = nil
        Task {
            if await AVCaptureDevice.requestAccess(for: .video) { scanning = true }
            else { problem = "Allow TalkMate to use the camera in Settings, or paste the code." }
        }
    }

    private func paste() { read(UIPasteboard.general.string ?? "") }

    private func read(_ text: String) {
        if let link = PairingLink(text) { pair(link) }
        else { problem = PairingLink.isOutdated(text) ? Self.outdated : "This is not a code from TalkMate on your computer." }
    }

    private func pair(_ link: PairingLink) {
        problem = nil
        busy = true
        Task {
            defer { busy = false }
            let device = UIDevice.current
            switch await ComputerLink.shared.pair(link, name: device.name, system: device.model) {
            case .success(let connected):
                computer = connected
                await check()
            case .failure(.noAnswer):
                problem = "\(link.name) did not answer. Check that TalkMate is open on it, and that it is on the same Wi-Fi as this \(device.model)."
            case .failure(.wrongCode):
                problem = "This code no longer works. Show a new one on your computer."
            case .failure(.failed):
                problem = "TalkMate could not connect to \(link.name)."
            }
        }
    }

    private func forget() {
        busy = true
        Task {
            await ComputerLink.shared.disconnect()
            computer = nil
            reachable = nil
            busy = false
        }
    }
}

/// What Settings › Computer changes on the computer itself, for every device that uses it.
@MainActor final class ComputerSettings: ObservableObject {
    @Published var status: ComputerStatus?
    @Published var problem: String?
    @Published var busy = false

    func refresh() async {
        if let status = await ComputerLink.shared.overview() { self.status = status }
    }

    func choose(speech choice: ComputerChoice) async {
        await apply("/v1/settings", method: "PUT", body: ComputerRequest.choose(speech: choice))
    }

    func choose(cleanup choice: ComputerChoice) async {
        await apply("/v1/settings", method: "PUT", body: ComputerRequest.choose(cleanup: choice))
    }

    func download(_ id: String) async {
        await apply("/v1/models/\(id)", method: "POST")
    }

    /// Removes a model from the computer, or stops its download.
    func remove(_ id: String) async {
        await apply("/v1/models/\(id)/unused", method: "DELETE")
    }

    /// Asks again each second while a model downloads, so its progress moves.
    var downloading: Bool { status?.models.contains { $0.downloading != nil } == true }

    func followDownloads() async {
        while downloading {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard !busy else { continue }
            let previous = status
            guard let updated = await ComputerLink.shared.overview() else {
                if !Task.isCancelled { problem = "Could not check the download. Reopen Computer to try again." }
                return
            }
            if !busy, status == previous { status = updated }
        }
    }

    private func apply(_ path: String, method: String, body: Data? = nil) async {
        busy = true
        defer { busy = false }
        switch await ComputerLink.shared.change(path, method: method, body: body) {
        case .success(let status):
            self.status = status
            problem = nil
        case .failure(.ownerOnly):
            problem = "Only the computer’s owner can change its API models."
            await refresh()
        case .failure(.modelInUse):
            problem = "This model is in use on your computer. Choose another model before removing it."
            await refresh()
        case .failure:
            problem = "Your computer did not make the change. Check that TalkMate is open on it."
            await refresh()
        }
    }
}

/// The computer's Speech and Cleanup, as pickers, and a link to its models. Each change is the
/// computer's own, so it changes for every device that uses it. An API model shows only while it is
/// in use there: its owner alone chooses one.
private struct SharedComputerSettings: View {
    let computer: ConnectedComputer
    let status: ComputerStatus
    @ObservedObject var shared: ComputerSettings

    var body: some View {
        SettingsCard("On \(computer.name)") {
            SettingPicker("Speech", selection: selection(status.speechChosen ?? "", choices: status.speechChoices) { choice in
                await shared.choose(speech: choice)
            }, options: options(status.speechChoices, chosen: status.speechChosen ?? ""), title: name(status.speechChoices))
            // Smart cleans up the words too.
            if status.geminiMode != .smart {
                SettingPicker("Cleanup", selection: selection(status.cleanupChosen, choices: status.cleanupChoices) { choice in
                    await shared.choose(cleanup: choice)
                }, options: options(status.cleanupChoices, chosen: status.cleanupChosen), title: name(status.cleanupChoices))
            }
            NavigationLink { ComputerModelsView(computer: computer, shared: shared) } label: {
                LinkRow(title: "Models", icon: .chevronRight)
            }
            .buttonStyle(.plain)
        }
        .disabled(shared.busy)
        footnote("These are \(computer.name)’s own settings. A change here changes them for every device that uses it, and for the computer itself.")
        if let problem = shared.problem {
            Text(problem).font(.sans(.footnote)).foregroundStyle(Palette.error).padding(.horizontal, 4)
        }
    }

    /// What can be chosen now: what needs no download, and what is chosen.
    private func options(_ choices: [ComputerChoice], chosen: String) -> [String] {
        let ids = choices.filter(\.usable).map(\.id)
        return ids.contains(chosen) ? ids : [chosen] + ids
    }

    private func name(_ choices: [ComputerChoice]) -> (String) -> String {
        { id in
            if id == ComputerStatus.ownerAPIModel { return "API model" }
            return choices.first { $0.id == id }?.name ?? (id.isEmpty ? "None" : id)
        }
    }

    private func selection(_ chosen: String, choices: [ComputerChoice], choose: @escaping (ComputerChoice) async -> Void) -> Binding<String> {
        Binding(get: { chosen }, set: { id in
            guard id != chosen, let choice = choices.first(where: { $0.id == id }) else { return }
            Task { await choose(choice) }
        })
    }

    private func footnote(_ text: String) -> some View {
        Text(text).font(.sans(.footnote)).foregroundStyle(Palette.muted).padding(.horizontal, 4)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The computer's speech and cleanup models that TalkMate lists: download one, stop a download, or
/// remove one not in use, after a confirmation, since every device that uses the computer loses it.
private struct ComputerModelsView: View {
    let computer: ConnectedComputer
    @ObservedObject var shared: ComputerSettings
    @State private var removing: ComputerChoice?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let status = shared.status {
                    section("Speech", status.speechChoices.filter { $0.kind == .model }, inUse: status.selectedLocalSpeech)
                    section("Cleanup", status.cleanupChoices.filter { $0.kind == .model }, inUse: status.cleanupChosen)
                }
                Text("Models download to \(computer.name) and run there, for every device that uses it.")
                    .font(.sans(.footnote)).foregroundStyle(Palette.muted).padding(.horizontal, 4)
                if let problem = shared.problem {
                    Text(problem).font(.sans(.footnote)).foregroundStyle(Palette.error).padding(.horizontal, 4)
                }
            }
            .disabled(shared.busy)
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .readableWidth()
        }
        .canvasBackground()
        .navigationTitle("Models")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: shared.downloading) { await shared.followDownloads() }
        .confirmationDialog(removing.map { "Remove \($0.name) from \(computer.name)?" } ?? "",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button(removing?.downloading != nil ? "Stop download" : "Remove", role: .destructive) {
                if let removing { Task { await shared.remove(removing.id) } }
                removing = nil
            }
        } message: {
            Text("Every device that uses \(computer.name) loses this model. You can download it again later.")
        }
    }

    @ViewBuilder private func section(_ title: String, _ models: [ComputerChoice], inUse: String?) -> some View {
        if !models.isEmpty {
            SettingsCard(title) {
                ForEach(models) { model in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.name)
                            Text(state(model, inUse: model.id == inUse)).font(.sans(.footnote)).foregroundStyle(Palette.muted)
                        }
                        Spacer(minLength: 8)
                        if model.downloading != nil {
                            Button("Stop") { removing = model }.buttonStyle(CompactButtonStyle())
                                .accessibilityLabel("Stop downloading \(model.name)")
                        } else if !model.installed {
                            Button("Download") { Task { await shared.download(model.id) } }.buttonStyle(CompactButtonStyle())
                                .accessibilityLabel("Download \(model.name) to \(computer.name)")
                        } else if model.id != inUse {
                            Button("Remove") { removing = model }.buttonStyle(CompactButtonStyle()).tint(Palette.error)
                                .accessibilityLabel("Remove \(model.name) from \(computer.name)")
                        }
                    }
                }
            }
        }
    }

    private func state(_ model: ComputerChoice, inUse: Bool) -> String {
        if let progress = model.downloading { return "Downloading \(progress.formatted(.percent.precision(.fractionLength(0))))" }
        let size = model.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        if inUse { return ["In use", size].compactMap { $0 }.joined(separator: " · ") }
        return model.installed ? size ?? "Downloaded" : [size, "Not downloaded"].compactMap { $0 }.joined(separator: " · ")
    }
}

/// The camera, reporting the first code from a computer's TalkMate that it sees, as its text.
/// `accepts` says which codes count: by default, a Connected Computer's, outdated ones included, so
/// the user is told to show a new one.
struct CodeScanner: View {
    var accepts: (String) -> Bool = { PairingLink($0) != nil || PairingLink.isOutdated($0) }
    let found: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var failed = false

    // Availability may be false before the first camera permission prompt.
    static var canScan: Bool {
        DataScannerViewController.isSupported &&
            (AVCaptureDevice.authorizationStatus(for: .video) != .authorized || DataScannerViewController.isAvailable)
    }

    var body: some View {
        if failed || !DataScannerViewController.isAvailable {
            ContentUnavailableView {
                Label("Camera unavailable", systemImage: "camera")
            } description: {
                Text("Close the scanner and try again.")
            } actions: {
                Button("Close") { dismiss() }
            }
        } else {
            ScannerCamera(accepts: accepts, found: found, failed: { failed = true })
        }
    }
}

private struct ScannerCamera: UIViewControllerRepresentable {
    let accepts: (String) -> Bool
    let found: (String) -> Void
    let failed: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(accepts: accepts, found: found, failed: failed) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        do { try scanner.startScanning() }
        catch { Task { @MainActor [coordinator = context.coordinator] in coordinator.unavailable() } }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    @MainActor final class Coordinator: DataScannerViewControllerDelegate {
        private let accepts: (String) -> Bool
        private let found: (String) -> Void
        private let failed: () -> Void
        private var done = false
        init(accepts: @escaping (String) -> Bool, found: @escaping (String) -> Void, failed: @escaping () -> Void) {
            self.accepts = accepts
            self.found = found
            self.failed = failed
        }

        func unavailable() {
            guard !done else { return }
            done = true
            failed()
        }

        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            unavailable()
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let barcode) in addedItems where !done {
                guard let text = barcode.payloadStringValue, accepts(text) else { continue }
                done = true
                dataScanner.stopScanning()
                found(text)
            }
        }
    }
}

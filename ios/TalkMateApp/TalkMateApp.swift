import SwiftUI
import TalkMateCore

@main
struct TalkMateApp: App {
    /// Held without observing it: observing would redraw the scene on every change, and SwiftUI can
    /// run that redraw off the main thread during an animation, which crashes TalkMate at launch.
    /// The screens observe what they show.
    @State private var coordinator = DictationCoordinator()

    init() { BarFonts.apply() }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-keyboardPreview") {
                KeyboardLayoutPreview()
            } else if ProcessInfo.processInfo.arguments.contains("-keyboardTest") {
                KeyboardTestScreen()
            } else if ProcessInfo.processInfo.arguments.contains("-benchmarkModels") {
                ModelBenchmarkView()
            } else if ProcessInfo.processInfo.arguments.contains("-benchmarkWebGPU") {
                WebGPUBenchmarkView()
            } else if ScreenProof.isRequested {
                ScreenProofView()
            } else {
                RootView(coordinator: coordinator)
                    .task {
                        ScreenProof.note("shown")
                        ScreenProof.watchField()
                        Self.letScreensStart()
                        await coordinator.prepare()
                        ScreenProof.note("prepared")
                    }
            }
            #else
            RootView(coordinator: coordinator)
                .task {
                    Self.letScreensStart()
                    await coordinator.prepare()
                }
            #endif
        }
    }

    /// The React Native screens wait for this, called right before dictation prepares: they
    /// start in the first pause of that work, never ahead of it.
    private static func letScreensStart() {
        if ScreenHost.replacesTabs { ScreenHost.shared.dictationIsPreparing() }
    }
}

struct NoticesView: View {
    var body: some View {
        List {
            Text("TalkMate uses MiniDictate 01 by MiniDictate contributors (a fine-tune of S1-mini by Superwhisper), S1-mini by Superwhisper, Emberon-2 by Promethic Labs (a fine-tune of LFM2.5-350M by Liquid AI), Fluid Speech Pro by FluidVoice (built on NVIDIA Parakeet TDT 0.6B v3 and Moondream Parakeet Ultra), Cohere Transcribe 2 and Cohere Transcribe 2 Nano by Cohere Labs, FluidAudio, and llama.cpp.")
                .listRowBackground(Palette.raised)
            ForEach(Bundle.main.urls(forResourcesWithExtension: nil, subdirectory: "Notices") ?? [], id: \.self) { url in
                if let text = try? String(contentsOf: url, encoding: .utf8) {
                    NavigationLink(url.lastPathComponent) {
                        ScrollView { Text(text).font(.sans(.footnote)).textSelection(.enabled).padding() }
                            .canvasBackground()
                            .navigationTitle(url.lastPathComponent)
                    }
                    .listRowBackground(Palette.raised)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .canvasBackground()
        .navigationTitle("Acknowledgements")
    }
}

#if DEBUG
/// A bare text field at the top of the screen for driving the installed keyboard in the simulator.
/// `-testKeyboardType numbers|email|url|search`, `-testSubmit search|send|go|done|next`, and
/// `-testNoAutocap` raise Apple's keyboard variants; `-testLandscape` turns the screen sideways.
struct KeyboardTestScreen: View {
    @State private var text = ""
    @FocusState private var focused: Bool
    var body: some View {
        TextField("Type here", text: $text, axis: .vertical)
            .keyboardType(Self.keyboardType)
            .textInputAutocapitalization(Self.arguments.contains("-testNoAutocap") ? .never : nil)
            .submitLabel(Self.submitLabel)
            .focused($focused)
            .padding()
            .frame(maxHeight: .infinity, alignment: .top)
            .onAppear {
                focused = true
                if Self.arguments.contains("-testLandscape") {
                    let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
                    scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
                }
            }
    }

    private static let arguments = ProcessInfo.processInfo.arguments
    private static func value(_ name: String) -> String? {
        arguments.firstIndex(of: name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }
    private static var keyboardType: UIKeyboardType {
        switch value("-testKeyboardType") {
        case "numbers": .numbersAndPunctuation
        case "email": .emailAddress
        case "url": .URL
        case "search": .webSearch
        default: .default
        }
    }
    private static var submitLabel: SubmitLabel {
        switch value("-testSubmit") {
        case "search": .search
        case "send": .send
        case "go": .go
        case "done": .done
        case "next": .next
        default: .return
        }
    }
}

/// Renders the keyboard's bar and keys where iOS places a keyboard, in the layout the keyboard
/// picks for this screen, for pixel comparison with Apple's. `-keyboardPreview` opens it at launch; `-previewPage numbers|symbols`,
/// `-previewShift`, and `-previewVariant email|url|search|twitter` choose what it shows, and
/// `-previewSurface recording|working` shows dictation in the bar, and
/// `history|clipboard|shortcuts|search|form|locked` an Options Screen over the keys, or the Full Access message.
struct KeyboardLayoutPreview: View {
    @State private var text = ""
    var body: some View {
        VStack(spacing: 0) {
            Text(text.isEmpty ? "Tap the keys to try the layout" : text)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
            Spacer()
            KeyboardPanel(text: $text).frame(height: KeyboardPanel.keysHeight + KeyboardPanel.topHeight)
            // Apple's iPhone keyboard leaves this strip for the globe and dictation keys.
            if KeyboardPanel.layout.family == .phone {
                Color(uiColor: TypingKeyboardView.background).frame(height: 65.5)
            }
        }
        .ignoresSafeArea(edges: .bottom)
        .background(Color(uiColor: .systemGroupedBackground))
    }
}

private struct KeyboardPanel: UIViewRepresentable {
    @Binding var text: String
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator {
        var configuration = TypingKeyboardView.Configuration()
        var hosts: [UIViewController] = []
    }

    /// The keyboard family for this screen at launch, picked as the keyboard picks it.
    static let layout: (family: KeyboardFamily, landscape: Bool, phoneRows: PhoneKeyboardRows) = {
        let screen = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.bounds.size ?? .zero
        let family = KeyboardFamily.current(idiom: UIDevice.current.userInterfaceIdiom, shortSide: min(screen.width, screen.height))
        let landscape = screen.width > screen.height
        let longSide = max(screen.width, screen.height)
        return (family, landscape, KeyboardAppearance.phoneRows(longSide: longSide > 0 ? longSide : nil, landscape: landscape))
    }()

    /// The Keyboard Bar, or an open Options Screen with its search row, over the keys.
    static var topHeight: CGFloat {
        let arguments = ProcessInfo.processInfo.arguments
        let surface = arguments.firstIndex(of: "-previewSurface").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        return surface == "form" ? OptionsScreenView.listHeight + OptionsScreenView.navHeight + KeyboardBarView.topSpace
            : KeyboardBarView.height
    }

    static var keysHeight: CGFloat {
        layout.family.keysHeight(landscape: layout.landscape, phoneRows: layout.phoneRows)
    }
    func makeUIView(context: Context) -> UIView {
        let arguments = ProcessInfo.processInfo.arguments
        func value(_ name: String) -> String? {
            arguments.firstIndex(of: name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        var configuration = TypingKeyboardView.Configuration()
        configuration.family = Self.layout.family
        // iPads show the globe key, as the system asks there.
        configuration.needsGlobe = Self.layout.family != .phone
        configuration.page = value("-previewPage") == "numbers" ? .numbers : (value("-previewPage") == "symbols" ? .symbols : .letters)
        configuration.shifted = arguments.contains("-previewShift")
        configuration.symbolShift = configuration.shifted
        switch value("-previewVariant") {
        case "email": configuration.variant = .email
        case "url": configuration.variant = .url
        case "search": configuration.variant = .webSearch
        case "twitter": configuration.variant = .twitter
        default: break
        }
        let surfaceName = value("-previewSurface")
        context.coordinator.configuration = configuration
        let container = UIView()
        container.backgroundColor = TypingKeyboardView.background
        let state = DictationButtonState()
        state.mode = .ready
        let bar = KeyboardBarView(state: state)
        bar.isPhone = Self.layout.family == .phone
        bar.show([.init(title: "I", kind: .normal), .init(title: "The", kind: .normal)])
        // `-previewBar message` shows the longest message in place of the suggestions; `idle` leaves
        // the middle empty.
        if value("-previewBar") == "message" { bar.flash(DictationBlocker.storage.message, seconds: 60) }
        if value("-previewBar") == "idle" { bar.show([]) }
        // `-previewSurface starting`, `recording`, `working`, `takeover`, `memory` or `setup` shows the
        // Dictation Screen in that state over the bar and keys.
        let screen = Self.dictationScreen(surfaceName)
        if let screen {
            screen.globe.isHidden = !configuration.needsGlobe
            // A made-up voice, at about the rate the keyboard polls.
            Task { @MainActor [weak screen] in
                while let screen {
                    screen.push(level: Float.random(in: 0...0.5) * (Bool.random() ? 1 : 0.2))
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
        }
        let keys = TypingKeyboardView()
        keys.metrics = Self.layout.family.metrics(landscape: Self.layout.landscape)
        keys.phoneRows = Self.layout.phoneRows
        keys.configure(configuration)
        keys.popupHeadroom = KeyboardBarView.height
        // `-previewPopup e` or `-previewAlternates e` draws that key's popup without a touch.
        if let key = value("-previewPopup") ?? value("-previewAlternates") {
            DispatchQueue.main.async { keys.debugShowPopup(for: key, alternates: arguments.contains("-previewAlternates")) }
        }
        keys.onAction = { action in
            var next = context.coordinator.configuration
            switch action {
            case .text(let value), .literal(let value): text += value; next.shifted = false; next.symbolShift = false
            case .space: text += " "
            case .enter: text += "\n"
            case .emoji, .shiftReleased, .dismiss: break
            case .shift: next.shifted.toggle(); next.symbolShift = next.shifted
            case .capsLock: next.capsLock.toggle(); next.shifted = next.capsLock
            case .page(let page): next.page = page
            }
            context.coordinator.configuration = next
            keys.configure(next)
        }
        keys.onDeleteBegan = { if !text.isEmpty { text.removeLast() } }
        // Like the keyboard: the Keyboard Bar over the keys, or an open Options Screen in the bar's place.
        let stack = UIStackView()
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        if let surface = Self.surface(surfaceName) {
            surface.view.backgroundColor = .clear
            surface.safeAreaRegions = []
            context.coordinator.hosts.append(surface)
            stack.addArrangedSubview(surface.view)
            let model = surface.rootView.model
            let top = model.searching ? OptionsScreenView.searchHeight : Self.topHeight
            if model.searching || model.shortcutScreen != nil {
                surface.view.heightAnchor.constraint(equalToConstant: top).isActive = true
                var search = configuration
                search.variant = .emojiSearch
                search.returnTitle = model.searching ? "go" : "next"
                keys.configure(search)
                stack.addArrangedSubview(keys)
            }
        } else {
            stack.addArrangedSubview(bar)
            stack.addArrangedSubview(keys)
            bar.heightAnchor.constraint(equalToConstant: KeyboardBarView.height).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])
        if let screen {
            stack.alpha = 0
            screen.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(screen)
            NSLayoutConstraint.activate([
                screen.topAnchor.constraint(equalTo: container.topAnchor),
                screen.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                screen.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                screen.trailingAnchor.constraint(equalTo: container.trailingAnchor)
            ])
        }
        return container
    }

    /// The Dictation Screen in the state `name` names, as the keyboard shows it.
    @MainActor static func dictationScreen(_ name: String?) -> DictationScreenView? {
        let content: DictationScreenView.Content
        switch name {
        case "starting": content = .init(action: .spinner, waveform: .idle, title: "Starting…", detail: nil, dim: true)
        case "recording": content = .init(action: .done, waveform: .listening, title: "Listening", detail: MicrophonePreference.builtIn.title)
        case "working": content = .init(action: .spinner, waveform: .processing, title: "Processing…", detail: nil, dim: true)
        case "takeover": content = .init(action: .spinner, waveform: .processing, message: ComputerTakeover.Reason.away.message)
        case "memory": content = .init(action: .retry, message: DictationBlocker.memory.message)
        case "setup": content = .init(action: .open, message: DictationBlocker.microphone.message)
        default: return nil
        }
        let screen = DictationScreenView()
        screen.content = content
        return screen
    }
    func updateUIView(_ view: UIView, context: Context) {}

    /// Sample content for an Options Screen: `history`, `clipboard`, `shortcuts`, `search` (Recent, searched),
    /// `form` (the Shortcut Screen) or `locked` (no Full Access).
    private static func surface(_ name: String?) -> UIHostingController<OptionsScreenView>? {
        switch name {
        case "history", "clipboard", "shortcuts", "search", "form", "locked":
            let model = OptionsScreenModel()
            model.open(name == "shortcuts" || name == "form" ? .shortcuts : .recents)
            if name == "clipboard" { model.selectFilter(.clipboard) }
            model.available = name != "locked"
            model.loaded = true
            model.history = [
                HistoryEntry(id: UUID(), createdAt: Date().addingTimeInterval(-60),
                             rawText: "so um the update already works I just haven't shipped it yet",
                             finalText: "The update already works. I just haven't shipped it to the App Store yet, because I want to test the keyboard on a real phone first.",
                             outcome: .cleaned),
                HistoryEntry(id: UUID(), createdAt: Date().addingTimeInterval(-300),
                             rawText: "um so I think we should uh move the meeting to thursday",
                             finalText: "I think we should move the meeting to Thursday.", outcome: .cleaned),
                HistoryEntry(id: UUID(), createdAt: Date().addingTimeInterval(-90_000),
                             rawText: "Pick up groceries on the way home", finalText: "Pick up groceries on the way home", outcome: .raw)
            ]
            model.recorded = Set(model.history.prefix(2).map(\.id))
            model.shortcuts = [VoiceShortcut(phrase: "my email", replacement: "hello@example.com"),
                               VoiceShortcut(phrase: "sign off", replacement: "Thanks,\nAnshy")]
            model.clipboard = [ClipboardEntry(text: "https://gettalkmate.com/download"),
                               ClipboardEntry(text: "Flight QF 401, seat 14C")]
            if name == "search" { model.beginSearch(); model.query = "meeting" }
            if name == "form" { model.openShortcutScreen(editing: model.shortcuts[1]) }
            return UIHostingController(rootView: OptionsScreenView(model: model))
        default: return nil
        }
    }
}
#endif

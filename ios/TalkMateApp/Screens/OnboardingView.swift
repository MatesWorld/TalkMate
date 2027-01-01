import SwiftUI
import TalkMateCore

/// First-run setup over Home. Adding the keyboard is required. Paste access is optional,
/// so Skip continues to the next step without leaving TalkMate.
///
/// All of it is dark and on TalkMate's backdrop, in light mode too, so it reads as one continuous
/// place from the welcome to the last screen.
struct OnboardingView: View {
    @ObservedObject var coordinator: DictationCoordinator
    let finish: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    /// Kept across launches, because iOS ends TalkMate when Full Access is turned on in Settings.
    @AppStorage("onboardingStep") private var step = OnboardingStep.welcome
    @State private var microphoneDenied = false
    /// The person did the Airplane Mode try, so the last screen can say how to undo it.
    @State private var triedOffline = false
    #if DEBUG
    /// Keeps a screen up for screenshots even though what it asks for is already done.
    @State private var held = false
    @State private var previewDownload: Double?
    #endif

    var body: some View {
        ZStack {
            switch step {
            case .welcome: Welcome(start: start)
            case .keyboard: keyboard
            case .paste: PasteSetupPage { advance(from: .paste) }
            case .microphone: microphone
            case .ai:
                ChooseAI(next: {
                    advance(from: .ai)
                    // Another choice may have stopped a download this one needs.
                    startDownload()
                })
            case .firstDictation:
                FirstDictation(coordinator: coordinator, first: firstSample, openSettings: openSettings, skip: finish) {
                    triedOffline = $0
                    advance(from: .firstDictation)
                }
            case .done: done
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SetupBackdrop(dimmed: step != .welcome).animation(.easeInOut(duration: 0.5), value: step))
        .tint(TalkMateBrand.accentDark)
        .environment(\.setupDownload, download)
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.3), value: step)
        .sensoryFeedback(.success, trigger: step) { _, new in new == .done }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { resume() }
        }
        .onAppear {
            #if DEBUG
            applyPreview()
            #endif
            resume()
        }
        // iOS ends TalkMate when Full Access turns on, taking a running download with it.
        .task(id: coordinator.prepared) { startDownload() }
    }

    private var firstSample: Int {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.firstIndex(of: "-onboardingSample").flatMap { Int(arguments[$0 + 1]) } ?? 0
        #else
        return 0
        #endif
    }

    /// On setup's scale, so the header and Getting ready never disagree.
    private var download: Double? {
        #if DEBUG
        if let previewDownload { return SetupProgress.downloading(previewDownload) }
        #endif
        return coordinator.progress.map(SetupProgress.downloading)
    }

    /// Runs behind every step after the welcome, so the wait is mostly over by the first dictation.
    private func startDownload() {
        if step != .welcome, coordinator.prepared, !coordinator.ready, coordinator.progress == nil { coordinator.downloadModels() }
    }

    /// Moves past whatever was finished in Settings.
    private func resume() {
        #if DEBUG
        if held { return }
        #endif
        microphoneDenied = coordinator.microphoneDenied
        if KeyboardPreferences.keyboardAdded { advance(from: .keyboard) }
        if step == .paste, !pasteSettingAvailable { advance(from: .paste) }
        if step == .microphone, coordinator.microphoneAllowed { advance(from: .microphone) }
    }

    /// Moves on only from `current`, because iOS can report the same thing twice, such as the
    /// microphone alert's answer and TalkMate coming back from behind that alert.
    private func advance(from current: OnboardingStep) {
        guard step == current else { return }
        let offerPaste = (current == .welcome || current == .keyboard) && pasteSettingAvailable
        step = current.next(keyboardAdded: KeyboardPreferences.keyboardAdded, pasteSettingAvailable: offerPaste,
                            microphoneAllowed: coordinator.microphoneAllowed)
    }

    private func start() {
        advance(from: .welcome)
        startDownload()
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }

    private var pasteSettingAvailable: Bool {
        // iOS can hide the clipboard until TalkMate is active. resume() checks again then.
        scenePhase != .active || PasteSetupPage.action != .copyFirst
    }

    // MARK: Screens

    private var keyboard: some View {
        SetupPage(step: step, title: SetupHeading("Add the", "keyboard"), detail: nil) {
            KeyboardSteps()
        } actions: {
            Button("Open Settings", action: openSettings).buttonStyle(SetupButtonStyle())
        }
    }

    private var microphone: some View {
        SetupPage(step: step, title: microphoneDenied ? SetupHeading("Microphone is", "off") : SetupHeading("Allow the", "microphone"),
                  detail: microphoneDenied ? Text("Turn on Microphone in Settings.") : nil,
                  skip: microphoneDenied ? finish : nil) {
            if !microphoneDenied {
                MicrophoneArt().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } actions: {
            if microphoneDenied {
                Button("Open Settings", action: openSettings).buttonStyle(SetupButtonStyle())
            } else {
                Button("Allow microphone") {
                    Task {
                        if await coordinator.requestMicrophone() { advance(from: .microphone) }
                        else { microphoneDenied = true }
                    }
                }
                .buttonStyle(SetupButtonStyle())
            }
        }
    }

    /// The one ending, however many sentences the person tried.
    private var done: some View {
        SetupPage(step: step, title: SetupHeading("You’re all", "set"), detail: nil) {
            VStack(alignment: .leading, spacing: 14) {
                if triedOffline { OfflineReminder() }
                DictateSteps()
            }
        } actions: {
            Button("Done", action: finish).buttonStyle(SetupButtonStyle())
        }
    }

    #if DEBUG
    /// `-onboardingPreview welcome|keyboard|paste|microphone|ai|firstDictation|done` opens a screen directly for
    /// screenshots, `-onboardingDenied` shows the microphone turned off, and `-onboardingSpoken` and
    /// `-onboardingWritten` fill in a dictation's result. `-onboardingPhase` picks that screen's phase:
    /// `switch|downloading|failed|speak`, `-onboardingSample` which sentence
    /// it asks for, and `-onboardingRecording` and `-onboardingConfirming` pick its note on the keyboard.
    /// `-onboardingDownload` sets the download shown, and `-onboardingOffline` acts as if Airplane Mode is on.
    private func applyPreview() {
        let arguments = ProcessInfo.processInfo.arguments
        func value(_ name: String) -> String? {
            arguments.firstIndex(of: name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        held = value("-onboardingPreview") != nil
        switch value("-onboardingPreview") {
        case "welcome": step = .welcome
        case "keyboard": step = .keyboard
        case "paste": step = .paste
        case "microphone": step = .microphone
        case "ai": step = .ai
        case "firstDictation": step = .firstDictation
        case "done": step = .done
        default: break
        }
        microphoneDenied = arguments.contains("-onboardingDenied")
        previewDownload = value("-onboardingDownload").flatMap(Double.init)
    }
    #endif
}

// MARK: Welcome

private struct Welcome: View {
    let start: () -> Void
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 54
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    LogoBars().frame(width: 22, height: 18)
                    Text("Talk\(Wordmark.mate(.title3))").font(.sans(.title3, .semibold))
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("TalkMate")
                Spacer(minLength: 16)
                // Large type and small phones need the room for the words themselves.
                if typeSize <= .large, geometry.size.height >= 700 {
                    CleanupDemo()
                    Spacer(minLength: 16)
                }
                headline
                    .font(.sans(size: size, .semibold))
                    .tracking(-1.2)
                    .textRenderer(HandDrawnUnderline())
                    .accessibilityAddTraits(.isHeader)
                Button("Get started", action: start)
                    .buttonStyle(SetupButtonStyle())
                    .padding(.top, 32)
            }
            .foregroundStyle(Palette.onInk)
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .frame(maxWidth: 480, maxHeight: .infinity, alignment: .leading)
            .frame(width: geometry.size.width)
        }
    }

    /// The marketing site's hero title, with a comma in place of its first full stop.
    private var headline: Text {
        let talking = Text("talking")
            .font(.serifItalic(size: size))
            .customAttribute(Underlined())
        return Text("Stop typing,\n\(Text("Start \(talking).").foregroundStyle(TalkMateBrand.accentDark))")
    }
}

/// Setup's wait for the models, laid out like the welcome on the same open backdrop, with the
/// welcome's demo. Loading the models reads as the end of the download (see `SetupProgress`).
/// `ModelUpdateView` shows it too, with its own `detail` and a `retry` once a download stops.
private struct GettingReady: View {
    let progress: Double
    let status: (left: String, right: String)
    let skip: (() -> Void)?
    var detail: String?
    var retry: (() -> Void)?
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 48
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        LogoBars().frame(width: 22, height: 18)
                        Text("Talk\(Wordmark.mate(.title3))").font(.sans(.title3, .semibold))
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("TalkMate")
                    Spacer(minLength: 0)
                    if let skip {
                        Button("Set up later", action: skip)
                            .font(.sans(.subheadline, .medium))
                            .foregroundStyle(SetupInk.secondary)
                    }
                }
                .frame(minHeight: 44)
                Spacer(minLength: 16)
                if typeSize <= .large, geometry.size.height >= 700 {
                    CleanupDemo()
                    Spacer(minLength: 16)
                }
                Text("Getting \(Text("ready").font(.serifItalic(size: size)).customAttribute(Underlined())).")
                    .font(.sans(size: size, .semibold))
                    .tracking(-1.2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .textRenderer(HandDrawnUnderline())
                    .accessibilityAddTraits(.isHeader)
                if let detail {
                    Text(detail)
                        .font(.sans(.title3))
                        .foregroundStyle(SetupInk.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 16)
                }
                ProgressView(value: progress)
                    .tint(TalkMateBrand.accentDark)
                    .padding(.top, 32)
                HStack {
                    Text(status.left)
                    Spacer(minLength: 8)
                    Text(status.right)
                }
                .font(.sans(.footnote))
                .foregroundStyle(SetupInk.quiet)
                .padding(.top, 10)
                .accessibilityElement(children: .combine)
                if let retry {
                    Button("Try again", action: retry)
                        .buttonStyle(SetupButtonStyle())
                        .padding(.top, 24)
                }
            }
            .foregroundStyle(Palette.onInk)
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .frame(maxWidth: 480, maxHeight: .infinity, alignment: .leading)
            .frame(width: geometry.size.width)
        }
        .background(SetupBackdrop(dimmed: false))
    }
}

/// Blocks TalkMate after an update that replaced the speech model, until the new one has downloaded,
/// on setup's Getting ready screen. The download starts on its own and keeps going if the person
/// leaves; one that stops offers to try again. `done` runs after a moment at 100%.
struct ModelUpdateView: View {
    @ObservedObject var coordinator: DictationCoordinator
    let done: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            GettingReady(progress: coordinator.ready ? 1 : coordinator.progress ?? 0, status: status(at: context.date), skip: nil,
                         detail: coordinator.progress == nil && !coordinator.ready ? coordinator.status
                             : "Downloading newer AI models.",
                         retry: coordinator.progress == nil && !coordinator.ready ? { coordinator.downloadModels() } : nil)
        }
        .onAppear { if coordinator.progress == nil, !coordinator.ready { coordinator.downloadModels() } }
        .task(id: coordinator.ready) {
            guard coordinator.ready else { return }
            try? await Task.sleep(for: .seconds(0.8))
            done()
        }
    }

    private func status(at date: Date) -> (left: String, right: String) {
        if coordinator.ready { return ("Download complete", "100%") }
        guard let progress = coordinator.progress else { return ("Download stopped", "") }
        let elapsed = coordinator.downloadStarted.map { date.timeIntervalSince($0) } ?? 0
        let minutes = DownloadEstimate.minutesLeft(progress: progress, from: coordinator.downloadBaseline, elapsed: elapsed)
        return ("Downloading \(progress.formatted(.percent.precision(.fractionLength(0))))", minutes.map { "About \($0) min left" } ?? "")
    }
}

/// TalkMate's backdrop behind all of setup: open on the welcome, then sunk into the dark, so the
/// colour stays at the top and the words below stay easy to read.
private struct SetupBackdrop: View {
    let dimmed: Bool

    var body: some View {
        ZStack {
            Palette.ink
            if let image = UIImage(named: "backdrop-home.jpg") {
                Image(uiImage: image).resizable().scaledToFill()
            }
            // Dark enough behind the status bar and wordmark, then clear, then dark again for the words.
            LinearGradient(stops: [.init(color: .black.opacity(0.5), location: 0), .init(color: .black.opacity(0.1), location: 0.24),
                                   .init(color: .black.opacity(0.35), location: 0.5), .init(color: .black.opacity(0.9), location: 0.85)],
                           startPoint: .top, endPoint: .bottom)
            LinearGradient(stops: [.init(color: .black.opacity(0.46), location: 0), .init(color: .black.opacity(0.66), location: 0.45),
                                   .init(color: .black.opacity(0.76), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .opacity(dimmed ? 1 : 0)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// Marks the words `HandDrawnUnderline` draws under.
private struct Underlined: TextAttribute {}

/// The marketing site's double underline, drawn with the text so it follows the word when large
/// type wraps the headline.
private struct HandDrawnUnderline: TextRenderer {
    var displayPadding: EdgeInsets { EdgeInsets(top: 0, leading: 0, bottom: 16, trailing: 0) }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for run in layout.flatMap({ $0 }) {
            context.draw(run)
            guard run[Underlined.self] != nil else { continue }
            let bounds = run.typographicBounds
            let height = bounds.ascent + bounds.descent
            // The site's drawing is 340 by 19, stretched to fit under the word.
            var lines = Path()
            lines.move(to: CGPoint(x: 4, y: 13))
            lines.addCurve(to: CGPoint(x: 335, y: 9), control1: CGPoint(x: 75, y: 3), control2: CGPoint(x: 230, y: 0))
            lines.move(to: CGPoint(x: 35, y: 17))
            lines.addCurve(to: CGPoint(x: 314, y: 13), control1: CGPoint(x: 141, y: 10), control2: CGPoint(x: 247, y: 7))
            let placed = lines
                .applying(CGAffineTransform(scaleX: bounds.width / 340, y: height * 0.16 / 19))
                .offsetBy(dx: bounds.rect.minX, dy: bounds.origin.y + bounds.descent * 0.9)
            context.stroke(placed, with: .color(TalkMateBrand.accentMutedDark), style: StrokeStyle(lineWidth: height * 0.034, lineCap: .round))
        }
    }
}

// MARK: Keyboard

/// A setup step's number, filled while a demonstration is on that step.
private struct StepNumber: View {
    let number: Int
    var lit = false

    var body: some View {
        Text("\(number)")
            .font(.sans(.footnote, .bold))
            .foregroundStyle(lit ? TalkMateBrand.onAccentDark : TalkMateBrand.accentDark)
            .frame(width: 26, height: 26)
            .background(Circle().fill(TalkMateBrand.accentDark.opacity(lit ? 1 : 0.14)))
    }
}

/// A numbered step, beside a picture of what it means.
private struct SetupStepRow<Control: View>: View {
    let number: Int
    let title: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 14) {
            StepNumber(number: number)
            Text(title)
                .font(.sans(.body))
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            control.accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 54)
        .accessibilityElement(children: .combine)
    }
}

/// A reminder after the offline try, while there's no network.
private struct OfflineReminder: View {
    @State private var offline = false

    var body: some View {
        // A stack rather than a group: its task must run while there's nothing to show.
        VStack {
            if offline {
                HStack(spacing: 6) {
                    Icon(.airplane, size: 20)
                    Text("You can turn off Airplane Mode now.")
                }
                .font(.sans(.body))
                .foregroundStyle(SetupInk.secondary)
            }
        }
        .task {
            for await update in NetworkWatch.offline() { offline = update }
        }
    }
}

/// How to dictate from here on, the last thing setup says.
private struct DictateSteps: View {
    var body: some View {
        VStack(spacing: 0) {
            SetupStepRow(number: 1, title: "Open any app and tap to type") {
                Icon(.rename, size: 20).foregroundStyle(SetupInk.secondary)
            }
            Divider().padding(.leading, 56)
            SetupStepRow(number: 2, title: "Hold the globe, choose TalkMate") {
                Image(systemName: "globe").foregroundStyle(SetupInk.secondary)
            }
            Divider().padding(.leading, 56)
            SetupStepRow(number: 3, title: "Tap Talk") {
                // The Talk Button as the keyboard draws it.
                Image(uiImage: KeyboardBarView.talkIcon)
                    .renderingMode(.template).resizable().scaledToFit()
                    .frame(width: KeyboardBarView.iconSize, height: KeyboardBarView.iconSize)
                    .foregroundStyle(.white)
                    .frame(width: KeyboardBarView.buttonSize, height: KeyboardBarView.buttonSize)
                    .background(Circle().fill(Color(uiColor: KeyboardAppearance.color(.key, dark: true))))
            }
        }
        .setupCard()
    }
}

/// One row as iOS draws it in Settings, so the person recognises it when they get there.
private struct SettingsRow<Accessory: View>: View {
    let title: String
    var showsKeyboardIcon = false
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(spacing: 12) {
            if showsKeyboardIcon {
                Image(systemName: "keyboard")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .frame(width: 29, height: 29)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(uiColor: .systemGray)))
            }
            Text(title).font(.body).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            accessory
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
    }
}

/// A switch as iOS draws it. Its thumb stretches while held.
private struct SettingsSwitch: View {
    let on: Bool
    var held = false

    var body: some View {
        Capsule()
            .fill(on ? Color(uiColor: .systemGreen) : Color.white.opacity(0.18))
            .frame(width: 52, height: 30)
            .overlay(alignment: on ? .trailing : .leading) { Capsule().fill(.white).frame(width: held ? 40 : 34).padding(2) }
    }
}

/// A group of Settings rows, on the colour Settings uses in dark mode.
private struct SettingsGroup<Rows: View>: View {
    @ViewBuilder let rows: Rows

    var body: some View {
        VStack(spacing: 0) { rows }
            .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Color(uiColor: UIColor(hex: 0x1C1C1E))))
    }
}

/// A fingertip on the screen, with the ring a tap sends out.
private struct TouchDot: View {
    let pressed: Bool
    let rippling: Bool

    var body: some View {
        ZStack {
            if rippling {
                Circle().strokeBorder(TalkMateBrand.accentDark, lineWidth: 2)
                    .transition(.asymmetric(insertion: .identity, removal: .scale(scale: 2.5).combined(with: .opacity)))
            }
            Circle().fill(.white.opacity(0.34))
                .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 2))
                .shadow(color: .black.opacity(0.45), radius: 7, y: 4)
                .scaleEffect(pressed ? 0.76 : 1)
        }
        .frame(width: 44, height: 44)
    }
}

/// How far a `SettingsSteps` demonstration is, for the rows of its second step.
private struct SettingsDemo {
    /// How many of the second step's targets have been tapped, all of them with Reduce Motion.
    let tapped: Int
    /// The target under the fingertip while it presses, from 1.
    let pressed: Int?
    /// Where the fingertip finds each target, by its number.
    let spots: Namespace.ID
}

/// Two steps in Settings, starting from TalkMate's own page, which is as far as an app can send
/// someone: a row to tap, then what to choose behind it. Each shows the rows it means, in Settings'
/// own words, and a fingertip plays through them in order. With Reduce Motion nothing moves: the row
/// stays marked and the choices stay made.
private struct SettingsSteps<Row: View, Choices: View>: View {
    let first: String
    let second: String
    /// The second step as VoiceOver says it, since its rows are only a picture.
    let secondSpoken: String
    /// How many targets the second step has.
    let targets: Int
    @ViewBuilder let row: Row
    @ViewBuilder let choices: (SettingsDemo) -> Choices

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var spots
    /// The step being played, from 0.
    @State private var stage = 0
    /// The row is marked as the one to tap, until the fingertip taps it.
    @State private var marked = true
    @State private var pulsed = false
    @State private var flashed = false
    /// Where the fingertip is, while it's on screen: 0 on the row, then the second step's targets.
    @State private var spot: Int?
    @State private var pressed = false
    @State private var rippling = false
    @State private var tapped = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            caption(0, first)
            SettingsGroup { markedRow }
                .accessibilityHidden(true)
            caption(1, second)
                .accessibilityLabel("2. \(secondSpoken)")
                .padding(.top, 6)
            SettingsGroup {
                choices(SettingsDemo(tapped: reduceMotion ? targets : tapped, pressed: pressed ? spot : nil, spots: spots))
            }
            .accessibilityHidden(true)
        }
        .overlay {
            if let spot {
                TouchDot(pressed: pressed, rippling: rippling)
                    .matchedGeometryEffect(id: spot, in: spots, properties: .position, isSource: false)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        // Started again if Reduce Motion changes, which this screen's trip to Settings makes possible.
        .task(id: reduceMotion) {
            start()
            guard !reduceMotion else { return }
            while (try? await play()) != nil {}
        }
    }

    private var markedRow: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        return row
            .background(shape.fill(TalkMateBrand.accentDark.opacity(flashed ? 0.34 : marked ? 0.1 : 0)))
            .overlay(shape.strokeBorder(TalkMateBrand.accentDark, lineWidth: 2).opacity(marked ? 1 : 0))
            .overlay(shape.strokeBorder(TalkMateBrand.accentDark.opacity(marked && !pulsed && !reduceMotion ? 0.35 : 0), lineWidth: pulsed ? 12 : 2))
            .matchedGeometryEffect(id: 0, in: spots)
    }

    private func caption(_ index: Int, _ title: String) -> some View {
        HStack(spacing: 10) {
            StepNumber(number: index + 1, lit: !reduceMotion && stage == index)
            Text(title).font(.sans(.body)).foregroundStyle(Palette.text).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    /// The opening state, which is also the still picture for Reduce Motion.
    private func start() {
        stage = 0
        marked = true
        pulsed = false
        flashed = false
        spot = nil
        pressed = false
        rippling = false
        tapped = 0
    }

    /// One pass: point at the row, tap it, tap each target behind it, then rest.
    /// Throws when cancelled, so nothing plays on after the screen has gone.
    private func play() async throws {
        withAnimation(.easeInOut(duration: 0.3)) { start() }
        withAnimation(.easeOut(duration: 0.55).repeatCount(3, autoreverses: false)) { pulsed = true }
        try await wait(1.4)
        withAnimation(.easeInOut(duration: 0.3)) { spot = 0 }
        try await wait(0.4)
        rippling = true
        try await press {
            rippling = false
            marked = false
            pulsed = false
            flashed = true
        }
        withAnimation(.easeOut(duration: 0.3)) { flashed = false }
        for target in 1...targets {
            withAnimation(.easeInOut(duration: 0.4)) {
                stage = 1
                spot = target
            }
            try await wait(0.5)
            try await press { tapped = target }
        }
        withAnimation(.easeOut(duration: 0.3)) { spot = nil }
        try await wait(2.4)
    }

    /// The fingertip presses, `change` happens under it, and it lifts.
    private func press(_ change: () -> Void) async throws {
        withAnimation(.easeOut(duration: 0.1)) { pressed = true }
        try await wait(0.14)
        withAnimation(.easeOut(duration: 0.3)) {
            pressed = false
            change()
        }
        try await wait(0.4)
    }

    private func wait(_ seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds))
    }
}

/// The arrow at the end of a Settings row that opens a page.
private struct SettingsChevron: View {
    var body: some View {
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Color(uiColor: .tertiaryLabel))
    }
}

private struct KeyboardSteps: View {
    var body: some View {
        SettingsSteps(first: "Tap Keyboards", second: "Turn on both switches",
                      secondSpoken: "Turn on TalkMate, then Allow Full Access.", targets: 2) {
            SettingsRow(title: "Keyboards", showsKeyboardIcon: true) { SettingsChevron() }
        } choices: { demo in
            SettingsRow(title: "TalkMate") { toggle(1, demo) }
            Divider().padding(.leading, 16)
            SettingsRow(title: "Allow Full Access", showsKeyboardIcon: true) { toggle(2, demo) }
        }
    }

    private func toggle(_ target: Int, _ demo: SettingsDemo) -> some View {
        SettingsSwitch(on: demo.tapped >= target, held: demo.pressed == target)
            .matchedGeometryEffect(id: target, in: demo.spots)
    }
}

// MARK: Pasting

/// Opened from Settings without changing the saved onboarding step.
struct PasteSettingsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PasteSetupPage(fromSettings: true) { dismiss() }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(SetupBackdrop(dimmed: true))
            .tint(TalkMateBrand.accentDark)
            .preferredColorScheme(.dark)
    }
}

private struct PasteSetupPage: View {
    var fromSettings = false
    let finish: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var copyFirst = false
    @State private var openingSettings = false

    private static let requestedKey = "onboardingRequestedPasteAccess"

    static var action: PasteSetupAction {
        KeyboardPreferences.clipboard.pasteSetupAction(
            requested: UserDefaults.standard.bool(forKey: requestedKey),
            snapshot: KeyboardClipboardTracker.snapshot(bypassCache: true)
        )
    }

    var body: some View {
        SetupPage(step: .paste, title: SetupHeading("Let TalkMate", "type for you"),
                  detail: Text("With Clipboard sync on, the keyboard shares new copies with your paired computers."),
                  skip: finish, skipTitle: "Skip") {
            PasteSteps()
        } actions: {
            if copyFirst {
                VStack(spacing: 18) {
                    Text("Copy some text in another app, then come back here.")
                        .font(.sans(.body)).foregroundStyle(SetupInk.secondary)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    Button("Got it", action: finish).buttonStyle(SetupButtonStyle())
                }
            } else {
                Button("Open Settings", action: openSettings).buttonStyle(SetupButtonStyle())
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // Save the next step before iOS has a chance to end TalkMate in the background.
            if phase == .background, openingSettings { openingSettings = false; finish() }
            if phase == .active, fromSettings { copyFirst = Self.action == .copyFirst }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
            if fromSettings, scenePhase == .active { copyFirst = Self.action == .copyFirst }
        }
    }

    private func openSettings() {
        // Recheck on tap. A copy can expire while the instructions are on screen.
        switch Self.action {
        case .copyFirst:
            if fromSettings { copyFirst = true } else { finish() }
            return
        case .request:
            // Only an explicit tap can trigger iOS's paste alert. Discard the text.
            _ = UIPasteboard.general.string
            UserDefaults.standard.set(true, forKey: Self.requestedKey)
        case .openSettings:
            break
        }
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        let change = UIPasteboard.general.changeCount
        openingSettings = true
        openURL(url) { accepted in
            if accepted { KeyboardPreferences.clipboard.beganPasteSetup(changeCount: change) }
            // On iPad, Settings can open alongside TalkMate without backgrounding it.
            if accepted, openingSettings { finish() }
            openingSettings = false
        }
    }
}

private struct PasteSteps: View {
    var body: some View {
        SettingsSteps(first: "Tap Paste from Other Apps", second: "Choose Allow", secondSpoken: "Choose Allow.", targets: 1) {
            SettingsRow(title: "Paste from Other Apps") {
                Text("Ask").font(.body).foregroundStyle(Color(uiColor: .secondaryLabel))
                SettingsChevron()
            }
        } choices: { demo in
            SettingsRow(title: "Ask") { checkmark(demo.tapped == 0) }
            Divider().padding(.leading, 16)
            SettingsRow(title: "Deny") { EmptyView() }
            Divider().padding(.leading, 16)
            SettingsRow(title: "Allow") { checkmark(demo.tapped == 1) }
                .matchedGeometryEffect(id: 1, in: demo.spots)
        }
    }

    private func checkmark(_ shown: Bool) -> some View {
        Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(.white).opacity(shown ? 1 : 0)
    }
}

// MARK: Your AI

/// Offers the user's own AI in place of this device's models. Each row opens a sheet that connects
/// it. What it is then used for is never asked (`PersonalAPIChoice.setUp`).
private struct ChooseAI: View {
    let next: () -> Void
    @State private var connected: APIProvider?
    @State private var connecting: APIProvider?

    private static let providers: [APIProvider] = [.openai, .claude, .gemini]

    var body: some View {
        SetupPage(step: .ai, title: SetupHeading("Bring your", "own\u{00A0}AI"), detail: nil) {
            VStack(spacing: 0) {
                ForEach(Self.providers) { provider in
                    if provider != Self.providers.first { Divider().padding(.horizontal, 16) }
                    row(provider)
                }
            }
            .setupCard()
            .frame(maxHeight: .infinity, alignment: .bottom)
        } actions: {
            if connected == nil {
                Button("Not now", action: next).buttonStyle(SetupLinkStyle())
                    .frame(maxWidth: .infinity, minHeight: 54)
            } else {
                Button("Continue", action: next).buttonStyle(SetupButtonStyle())
            }
        }
        .onAppear { connected = PersonalAPI.choice.connected }
        .onReceive(NotificationCenter.default.publisher(for: APIKeys.changed).receive(on: RunLoop.main)) { _ in
            connected = PersonalAPI.choice.connected
        }
        .sheet(item: $connecting) { provider in
            ConnectAI(provider: provider) { connecting = nil }.preferredColorScheme(.dark)
        }
    }

    private func row(_ provider: APIProvider) -> some View {
        Button { connecting = provider } label: {
            HStack(spacing: 14) {
                Icon(provider.icon, size: 24)
                Text(provider == .openai ? "ChatGPT" : provider.name).font(.sans(.body, .semibold))
                Spacer(minLength: 0)
                if provider == connected {
                    Icon(.checkmarkCircle, size: 22).foregroundStyle(SetupInk.added)
                } else {
                    Icon(.chevronRight, size: 18).foregroundStyle(SetupInk.quiet)
                }
            }
            .foregroundStyle(Palette.onInk)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 62)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(provider == connected ? "Connected" : "")
    }
}

/// Connects one AI in setup: with a key, or for ChatGPT with the user's subscription where this
/// build offers it.
private struct ConnectAI: View {
    let provider: APIProvider
    let close: () -> Void
    @State private var subscription: Bool
    @State private var step = ChatGPTSignInStep.asking
    /// Enough for the buttons at any text size. The rest scrolls, or the sheet is pulled up.
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 300

    init(provider: APIProvider, close: @escaping () -> Void) {
        (self.provider, self.close) = (provider, close)
        _subscription = State(initialValue: provider == .openai && ChatGPT.offered)
    }

    private var choosesMethod: Bool { provider == .openai && ChatGPT.offered }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if step == .connected { ChatGPTConnected(close: close) } else {
                        if choosesMethod {
                            SegmentedChoice(selection: $subscription, options: [true, false], title: { $0 ? "Subscription" : "API key" })
                                .disabled(step == .signingIn)
                        }
                        if subscription {
                            ChatGPTSignInForm(step: $step, use: { $0 = $0.setUp(with: .openai, subscription: true) }, close: close)
                        } else {
                            APIKeyForm(provider: provider) { key in
                                guard APIKeys.save(key, for: provider) else { return false }
                                PersonalAPI.change { $0 = $0.setUp(with: provider) }
                                return true
                            } saved: {
                                close()
                            } extra: {
                                EmptyView()
                            }
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 24)
                .readableWidth()
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(Palette.sheet.ignoresSafeArea())
            .navigationTitle(provider == .openai ? "ChatGPT" : "\(provider.name) API key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if step != .connected {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close).disabled(step == .signingIn) }
                }
            }
        }
        .tint(Palette.accent)
        .interactiveDismissDisabled(step == .signingIn)
        .presentationDetents([.height(height), .large])
    }
}

// MARK: First dictation

/// A sentence to say, shown in the kind of app it belongs in. Each one is something cleanup does.
private struct Sample {
    let place: PracticePlace
    /// Offers this sentence as an optional extra, after the first.
    let invitation: String?
    let icon: IconName
    let sentence: String
    /// The heading once the result is in.
    let finished: SetupHeading

    /// One skill each, in order, ending on what a cloud service can't do. Each is checked against
    /// the cleanup model: it only makes a list of what is clearly one, so the list has five items.
    /// The list, email and offline tries are set aside for now; uncomment them to offer them again
    /// after the first. Everything they need below is still in place.
    static let all = [
        Sample(place: .messages, invitation: nil, icon: .chat, sentence: "“Let’s meet at 3, actually 4.”", finished: SetupHeading("Cleaned", "up")),
        // Sample(place: .notes, invitation: "Try a list", icon: .note, sentence: "“Things I need from the store: eggs, milk, bread, coffee and dish soap.”", finished: SetupHeading("Now it’s a", "list")),
        // Sample(place: .mail, invitation: "Try an email", icon: .mail, sentence: "“Hi Sarah, can you send me the numbers by Friday, actually Thursday? Thanks, Alex.”", finished: SetupHeading("Ready to", "send")),
        // Sample(place: .offline, invitation: "Try it offline", icon: .airplane, sentence: "“This never left my phone.”", finished: SetupHeading("No internet", "needed")),
    ]
}

/// One screen for all the practice: switch to TalkMate, wait for anything still loading, say the
/// sentence, see the result, then try the next. The text field stays in place throughout, hidden
/// until needed, since keeping focus is what keeps the keyboard up between steps.
private struct FirstDictation: View {
    @ObservedObject var coordinator: DictationCoordinator
    let openSettings: () -> Void
    let skip: () -> Void
    /// Moves on to the last screen, saying whether the person did the Airplane Mode try.
    let finished: (Bool) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var text = ""
    @State private var keyboardShown: Bool
    @State private var entered = Date()
    @State private var previousInsertion: UUID?
    @State private var attempting = false
    /// Which sentence is being tried; those after the first are optional.
    @State private var index: Int
    /// What the person said, once the dictation is in. Its result is the text field's own text.
    @State private var spoken: String?
    /// How cleanup changed what was said, when that is worth playing back, and how far it has played.
    @State private var reveal: CleanupReveal?
    @State private var revealStage = RevealStage.done
    @State private var finishing = false
    /// Where the keyboard's dictation is, as it reports it.
    @State private var stage: KeyboardPreferences.DictationStage?
    /// There's no network, so the offline try can drop its Airplane Mode instruction.
    @State private var offline = false
    /// The person tapped Not working?, so the switch step can offer a way out.
    @State private var askedForHelp = false
    /// The download hasn't moved for a while. iOS keeps waiting for a lost network, so it never fails.
    @State private var stalled = false
    /// A dictation ended with nothing to show, so the first sentence offers a way past it.
    @State private var attemptFailed = false
    /// Briefly true on first arriving here after switching keyboards, the step most likely to go wrong.
    @State private var confirming: Bool?
    /// Set once a download shows, and kept for a moment at 100%, so Getting ready covers the whole wait.
    @State private var held = false
    @State private var sideBySide = false

    /// `first`: the sentence to start on, past the first only for screenshots.
    init(coordinator: DictationCoordinator, first: Int, openSettings: @escaping () -> Void,
         skip: @escaping () -> Void, finished: @escaping (Bool) -> Void) {
        self.coordinator = coordinator
        self.openSettings = openSettings
        self.skip = skip
        self.finished = finished
        _index = State(initialValue: min(first, Sample.all.count - 1))
        _keyboardShown = State(initialValue: first > 0)
        _confirming = State(initialValue: first > 0 ? false : nil)
    }

    private var sample: Sample { Sample.all[index] }
    private var next: Sample? { index + 1 < Sample.all.count ? Sample.all[index + 1] : nil }

    /// A result stays up whatever happens meanwhile; the next sentence shows any problem.
    private var phase: FirstDictationPhase { spoken != nil ? .speak : livePhase }

    private var livePhase: FirstDictationPhase {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        switch arguments.firstIndex(of: "-onboardingPhase").map({ arguments[$0 + 1] }) {
        case "switch": return .switchKeyboard
        case "downloading": return .downloading(0.64)
        case "failed": return .downloadFailed
        case "speak": return .speak
        default: break
        }
        #endif
        return FirstDictationPhase(keyboardShown: keyboardShown, modelsReady: coordinator.ready, progress: coordinator.progress)
    }

    /// The keyboard's Talk can't do anything during a download, so it steps aside until it can,
    /// and it gives a result the room to be read, coming back for the next sentence.
    private var keyboardUp: Bool {
        switch phase {
        case .switchKeyboard: true
        case .speak: spoken == nil && !held
        case .downloading, .downloadFailed: false
        }
    }

    /// The sentences after the first are extras, so their screens leave the download out of the header.
    private var showsDownload: Bool { sample.invitation == nil && phase.showsDownload }

    /// Said beside the keyboard's Talk button, right where the person's thumb goes.
    private var coach: (text: LocalizedStringKey, pointing: Bool)? {
        guard phase == .speak, spoken == nil, !held else { return nil }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-onboardingRecording") { return ("Tap when you’re done", true) }
        if ProcessInfo.processInfo.arguments.contains("-onboardingConfirming") { return ("You got it. Tap Talk", true) }
        #endif
        switch stage {
        case .recording: return ("Tap when you’re done", true)
        case .processing: return ("Processing…", false)
        case nil:
            if confirming == true { return ("You got it. Tap Talk", true) }
            return finishing ? nil : ("Tap Talk", true)
        }
    }

    /// Downloading and then loading share one screen, laid out like the welcome. The download itself
    /// shows it from its first frame, before `held` can be set.
    private var gettingReady: Bool { held || Self.downloads(phase) }

    /// The moment at 100% after loading, before the sentence.
    private var completing: Bool { held && phase == .speak }

    private static func downloads(_ phase: FirstDictationPhase) -> Bool {
        if case .downloading = phase { true } else { false }
    }

    var body: some View {
        ZStack {
            practice
                .opacity(gettingReady ? 0 : 1)
                .accessibilityHidden(gettingReady)
            if gettingReady {
                TimelineView(.periodic(from: .now, by: 0.25)) { context in
                    GettingReady(progress: shownProgress(at: context.date), status: readyStatus(at: context.date),
                                 skip: exit)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: gettingReady)
        .onAppear { if Self.downloads(phase) { held = true } }
        .onChange(of: phase) { _, new in
            if Self.downloads(new) { held = true }
            // A failure shows straight away; dictation being ready shows 100% first, for a moment.
            if held, !Self.downloads(new), new != .speak { held = false }
        }
        .task(id: completing) {
            guard completing else { return }
            try? await Task.sleep(for: .seconds(0.8))
            if !Task.isCancelled { held = false }
        }
    }

    /// Getting ready's bar: the files to 90%, then 100% once ready.
    private func shownProgress(at date: Date) -> Double {
        if completing { return 1 }
        if case .downloading(let value) = phase { return SetupProgress.downloading(value) }
        return SetupProgress.filesShare
    }

    /// What the line under Getting ready's bar says: how far, and how long is left.
    private func readyStatus(at date: Date) -> (left: String, right: String) {
        if completing { return ("Download complete", "100%") }
        let shown = "Downloading \(shownProgress(at: date).formatted(.percent.precision(.fractionLength(0))))"
        guard case .downloading(let value) = phase else { return (shown, "Almost done") }
        #if DEBUG
        let elapsed = ProcessInfo.processInfo.arguments.contains("-onboardingPhase") ? 100 : coordinator.downloadStarted.map { date.timeIntervalSince($0) } ?? 0
        #else
        let elapsed = coordinator.downloadStarted.map { date.timeIntervalSince($0) } ?? 0
        #endif
        let minutes = DownloadEstimate.minutesLeft(progress: value, from: coordinator.downloadBaseline, elapsed: elapsed)
        return (shown, minutes.map { "About \($0) min left" } ?? "")
    }

    /// Only the screens with a card beside the words go side by side; the rest keep setup's narrow column.
    private var besideCard: Bool { sideBySide && (phase == .speak || phase == .switchKeyboard) }

    /// A wide screen held sideways, such as an iPad in landscape, has too little height left above the
    /// keyboard to stack the words over the card, so they sit side by side. A switching layout, rather
    /// than two views, keeps the text field and with it the keyboard.
    private var practiceLayout: AnyLayout {
        besideCard ? AnyLayout(HStackLayout(alignment: .top, spacing: 40)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
    }

    private var practice: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                SetupHeader(showsDownload: showsDownload, skip: exit, skipTitle: phase == .speak ? "Skip" : "Set up later")
                GeometryReader { geometry in
                    ScrollView {
                        practiceLayout {
                            Group {
                                if phase == .speak, spoken == nil {
                                    SayPrompt(instruction: sample.place == .offline && !offline ? "Turn on Airplane Mode and say" : "Say",
                                              sentence: sample.sentence)
                                } else {
                                    SetupTitle(title: title, detail: detail)
                                }
                            }
                            .frame(maxWidth: besideCard ? .infinity : nil, alignment: .leading)
                            ZStack(alignment: .topLeading) {
                                field
                                switch phase {
                                case .switchKeyboard:
                                    ViewThatFits(in: .vertical) {
                                        HStack(alignment: .bottom) {
                                            GlobeDemo()
                                            Spacer(minLength: 0)
                                            notWorking
                                        }
                                        .frame(maxHeight: .infinity, alignment: .bottom)
                                        notWorking
                                    }
                                case .downloading, .downloadFailed, .speak: EmptyView()
                                }
                            }
                            // Side by side, the card lines up with the prompt's first line.
                            .padding(.top, besideCard ? 12 : 24)
                            .frame(maxWidth: besideCard ? .infinity : nil, maxHeight: .infinity, alignment: .top)
                        }
                        .frame(minHeight: geometry.size.height, alignment: .top)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollDismissesKeyboard(.never)
                }
            }
            .setupColumn(width: besideCard ? 960 : 480)
            // Talk sits at the keyboard's right edge, which on a wide screen is past the column.
            if let coach { KeyCoach(text: coach.text, pointing: coach.pointing, moving: stage == nil).padding(.horizontal, 24) }
            VStack(spacing: 0) {
                if spoken != nil { nextStep }
                if phase == .downloadFailed {
                    Button("Try again") { coordinator.downloadModels() }.buttonStyle(SetupButtonStyle())
                }
            }
            .setupColumn(width: 480)
        }
        .padding(.bottom, keyboardUp ? 6 : 16)
        .frame(maxHeight: .infinity)
        // Height counts the keyboard back in, so the layout holds still as the keyboard comes and goes.
        .onGeometryChange(for: Bool.self) { proxy in
            let height = proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom
            return proxy.size.width >= 760 && proxy.size.width > height
        } action: { sideBySide = $0 }
        .animation(.easeInOut(duration: 0.25), value: phase)
        .animation(.easeInOut(duration: 0.2), value: stage)
        .sensoryFeedback(.success, trigger: spoken != nil) { _, new in new }
        .onAppear {
            entered = Date()
            previousInsertion = KeyboardPreferences.insertedDictation
            attempting = false
            #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            if let said = arguments.firstIndex(of: "-onboardingSpoken"), let wrote = arguments.firstIndex(of: "-onboardingWritten") {
                text = arguments[wrote + 1]
                show(said: arguments[said + 1])
                return
            }
            #endif
            focused = keyboardUp
            applyFormat()
        }
        .onDisappear { coordinator.formatOverride = nil }
        .task(id: sample.place == .offline) {
            guard sample.place == .offline else { return }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-onboardingOffline") { offline = true; return }
            #endif
            for await update in NetworkWatch.offline() { withAnimation(.easeInOut(duration: 0.25)) { offline = update } }
        }
        .task(id: coordinator.progress) {
            stalled = false
            guard coordinator.progress != nil else { return }
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { stalled = true }
        }
        #if DEBUG
        .task(id: coordinator.ready) {
            guard phase == .downloadFailed else { return }
            try? await Task.sleep(for: .seconds(1))
            coordinator.status = "Check your connection, then try again."
        }
        #endif
        // The keyboard reports itself, and its dictation, through shared storage, which has no way to notify.
        .task {
            while !Task.isCancelled {
                if !keyboardShown, let shown = KeyboardPreferences.keyboardShown, shown > entered { keyboardShown = true }
                // A Talk that came to nothing, even one that never started recording, such as when
                // the speech model would not load, offers the way past the first sentence.
                if !attemptFailed, let failed = KeyboardPreferences.talkFailedAt, failed > entered { attemptFailed = true }
                // A keyboard that went away, or that iOS ended, mid-attempt leaves no live stage.
                let now = KeyboardPreferences.liveDictationStage
                if now != stage {
                    // A dictation in another app, while setup is away, is not this attempt.
                    if now == .recording, scenePhase == .active {
                        previousInsertion = KeyboardPreferences.insertedDictation
                        attempting = true
                    }
                    let ended = stage != nil && now == nil
                    stage = now
                    if ended { await dictationEnded() }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        .onChange(of: keyboardUp) { _, up in focused = up }
        .onChange(of: phase == .speak) { _, speaking in
            if speaking, confirming == nil { confirming = true }
        }
        .task(id: confirming) {
            guard confirming == true else { return }
            try? await Task.sleep(for: .seconds(1.8))
            confirming = false
        }
        .task(id: spoken) { await playReveal() }
        .onChange(of: text) { Task { await finishIfDictated() } }
        .onChange(of: scenePhase) { _, phase in
            // The email format is for this exercise only, not a dictation in another app meanwhile.
            if phase == .background { attempting = false }
            guard phase == .active else { coordinator.formatOverride = nil; return }
            applyFormat()
            focused = keyboardUp
        }
    }

    /// A dictation that worked has gone in by the time the keyboard's dictation ends. One that
    /// did not, such as when the keyboard went away first, offers the way past.
    private func dictationEnded() async {
        await finishIfDictated()
        // The text can reach the field a moment after the keyboard's dictation ends.
        if !finishing { try? await Task.sleep(for: .milliseconds(600)); await finishIfDictated() }
        if !finishing { attemptFailed = true }
    }

    /// Typing alone does not count. The keyboard must have delivered a new recording here.
    private func finishIfDictated() async {
        guard !finishing, attempting, !text.isEmpty, let id = KeyboardPreferences.insertedDictation,
              id != previousInsertion else { return }
        guard let entry = await coordinator.history().first(where: { $0.id == id }),
              !finishing, attempting, !text.isEmpty,
              entry.delivered(insertion: KeyboardPreferences.insertedDictation, previous: previousInsertion, entered: entered) else { return }
        finishing = true
        // Lowering the keyboard ends its delivery, so it gets a moment to finish typing.
        try? await Task.sleep(for: .milliseconds(300))
        withAnimation(.easeInOut(duration: 0.25)) { show(said: entry.rawText) }
    }

    /// Shows the result: what was said first, for cleanup to work on, when there is something to
    /// play back and motion isn't reduced; otherwise the clean text straight away.
    private func show(said: String) {
        reveal = CleanupReveal(said: said, written: text)
        revealStage = reveal == nil || reduceMotion ? .done : .said
        spoken = said
    }

    /// Plays the reveal once per dictation, as on the desktop: what was said, the words cleanup
    /// removes struck, those words falling away as the ones it adds come in, then the clean text.
    private func playReveal() async {
        guard let reveal, revealStage == .said else { return }
        do {
            try await Task.sleep(for: .seconds(0.9))
            // With nothing removed, there is nothing to strike.
            if !reveal.phrases.isEmpty {
                withAnimation(.easeOut(duration: 0.2)) { revealStage = .struck }
                try await Task.sleep(for: .seconds(0.65))
            }
            withAnimation(.easeInOut(duration: 0.42)) { revealStage = .gone }
            try await Task.sleep(for: .seconds(0.9 + Double(min(reveal.phrases.count, RemovedPile.most)) * RemovedPile.stagger))
        } catch {}
        withAnimation(.easeInOut(duration: 0.25)) { revealStage = .done }
    }

    /// The next sentence, in the same place.
    private func tryNext() {
        withAnimation(.easeInOut(duration: 0.25)) {
            index += 1
            text = ""
            spoken = nil
            reveal = nil
            revealStage = .done
        }
        finishing = false
        attempting = false
        entered = Date()
        applyFormat()
    }

    /// The email try uses cleanup's email format, for this sentence only and without changing the
    /// person's own setting.
    private func applyFormat() { coordinator.formatOverride = sample.place == .mail ? .email : nil }

    private func finish() {
        finished(sample.place == .offline && spoken != nil)
    }

    /// The first sentence is the point of setup, so it has no way past it until a try has failed,
    /// such as with a dead microphone. The extra sentences can be skipped, and so can a step that has
    /// gone wrong: a switch that still fails after asking for help, or a download that has stopped
    /// moving. A result has Finish instead.
    private var exit: (() -> Void)? {
        guard spoken == nil else { return nil }
        switch phase {
        case .speak: return sample.invitation == nil && !attemptFailed ? nil : { leave() }
        case .downloadFailed: return { leave() }
        case .switchKeyboard: return askedForHelp ? { leave() } : nil
        case .downloading: return stalled ? { leave() } : nil
        }
    }

    private func leave() {
        if index > 0 { finish() } else { skip() }
    }

    /// After a result: the next sentence, or the way out to the last screen.
    private var nextStep: some View {
        VStack(spacing: 10) {
            if let next, let invitation = next.invitation {
                Button(action: tryNext) {
                    HStack(spacing: 6) {
                        Icon(next.icon, size: 18)
                        Text(invitation)
                    }
                }
                .buttonStyle(SetupButtonStyle())
                Button("Finish", action: finish).buttonStyle(SetupGlassButtonStyle())
            } else {
                Button("Finish", action: finish).buttonStyle(SetupButtonStyle())
            }
        }
    }

    private var notWorking: some View {
        Button("Not working?") {
            askedForHelp = true
            openSettings()
        }
        .buttonStyle(SetupLinkStyle())
    }

    private var title: SetupHeading {
        switch phase {
        case .switchKeyboard: SetupHeading("Switch to", "TalkMate")
        case .downloading: SetupHeading("Getting", "ready")
        case .downloadFailed: SetupHeading("Download", "stopped")
        case .speak: sample.finished
        }
    }

    private var detail: Text? {
        switch phase {
        case .switchKeyboard: Text("Hold \(Image(systemName: "globe")) at the bottom left, then choose TalkMate.")
        case .downloadFailed: Text(coordinator.status)
        // Getting ready covers a download, so the screen underneath says nothing that could show through.
        case .downloading, .speak: nil
        }
    }

    private var field: some View {
        PracticeCard(place: sample.place) {
            VStack(alignment: .leading, spacing: 8) {
                // What was said plays over the field, which keeps its place and shows the clean text after.
                ZStack(alignment: .topLeading) {
                    TextField("", text: $text, prompt: Text(""), axis: .vertical)
                        .font(.body.weight(.medium))
                        .lineLimit(2...8)
                        .focused($focused)
                        .accessibilityLabel("Your words")
                        .opacity(revealStage == .done ? 1 : 0)
                        .accessibilityHidden(revealStage != .done)
                    if let reveal, revealStage != .done {
                        SaidText(reveal: reveal, stage: revealStage)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("You said: \(spoken ?? "")")
                    }
                }
                if let reveal, !reveal.phrases.isEmpty, revealStage >= .gone {
                    RemovedPile(phrases: reveal.phrases, falls: !reduceMotion)
                }
            }
        }
        .opacity(phase == .speak ? 1 : 0)
        .allowsHitTesting(phase == .speak && spoken == nil)
        .accessibilityHidden(phase != .speak)
    }
}

private extension View {
    /// A setup screen's readable column, centred on a wide screen.
    func setupColumn(width: CGFloat) -> some View {
        padding(.horizontal, 24).frame(maxWidth: width, alignment: .leading).frame(maxWidth: .infinity)
    }
}

/// What to say: a short instruction, then the sentence, in the same type on every try.
private struct SayPrompt: View {
    let instruction: String
    let sentence: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(instruction)
                .font(.sans(.title3, .semibold))
                .tracking(-0.3)
                .foregroundStyle(Palette.text)
                .accessibilityAddTraits(.isHeader)
            Text(sentence)
                .font(.serifItalic(.title, scale: 30 / 28))
                .foregroundStyle(TalkMateBrand.accentDark)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 12)
    }
}

/// A note just above the keyboard, with an arrow down at Talk, which sits at the keyboard's top
/// right. The arrow moves while Talk is waiting to be tapped, unless Reduce Motion is on.
private struct KeyCoach: View {
    let text: LocalizedStringKey
    let pointing: Bool
    let moving: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropped = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(text)
                .font(.sans(.headline, .semibold))
                .foregroundStyle(Palette.onInk)
            Icon(.arrowDown, size: 28)
                .foregroundStyle(TalkMateBrand.accentDark)
                .offset(y: dropped ? 6 : -3)
                .padding(.trailing, 14)
                .opacity(pointing ? 1 : 0)
        }
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .task(id: moving && !reduceMotion) {
            if moving, !reduceMotion {
                withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) { dropped = true }
            } else {
                // A plain assignment would leave the repeating animation running.
                withAnimation(.easeOut(duration: 0.15)) { dropped = false }
            }
        }
    }
}

// MARK: Layout

/// Words over the photograph, bright enough to read without effort.
enum SetupInk {
    static let secondary = Palette.onInk.opacity(0.86)
    static let quiet = Palette.onInk.opacity(0.74)
    /// Words cleanup took out, and words it put in.
    static let removed = Color(uiColor: UIColor(hex: 0xF17471))
    static let added = Color(uiColor: UIColor(hex: 0x62D3A2))
}

/// A setup screen's heading, ending on the one word set in the accent's serif, as on the welcome.
private struct SetupHeading {
    let lead: String
    let accent: String

    init(_ lead: String, _ accent: String) {
        self.lead = lead
        self.accent = accent
    }
}

/// A setup screen's heading, in the same place, with a short line under it.
private struct SetupTitle: View {
    let title: SetupHeading
    let detail: Text?
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 38

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("\(title.lead) \(Text(title.accent).font(.serifItalic(size: size)).foregroundStyle(TalkMateBrand.accentDark).customAttribute(Underlined()))")
                .font(.sans(size: size, .semibold))
                .tracking(-0.8)
                .foregroundStyle(Palette.text)
                .textRenderer(HandDrawnUnderline())
                .accessibilityAddTraits(.isHeader)
            if let detail {
                detail
                    .font(.sans(.title3))
                    .foregroundStyle(SetupInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 20)
    }
}

/// The shared layout: the heading at the top, then the art, and the action at the bottom. Scrolls
/// if large text or a sideways phone needs it.
private struct SetupPage<Art: View, Actions: View>: View {
    let step: OnboardingStep
    let title: SetupHeading
    let detail: Text?
    var skip: (() -> Void)?
    var skipTitle: LocalizedStringKey = "Set up later"
    @ViewBuilder let art: Art
    @ViewBuilder let actions: Actions

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    SetupTitle(title: title, detail: detail)
                    art
                        .padding(.top, 24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .frame(minHeight: geometry.size.height, alignment: .top)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .top, spacing: 0) { SetupHeader(showsDownload: step.showsDownload, skip: skip, skipTitle: skipTitle) }
        .safeAreaInset(edge: .bottom, spacing: 0) { actions.padding(.top, 16) }
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity)
    }
}

extension EnvironmentValues {
    /// How far the models have downloaded, shown beside the steps so the wait is never a surprise.
    @Entry var setupDownload: Double?
}

/// How far the models have downloaded, and the way out.
private struct SetupHeader: View {
    let showsDownload: Bool
    var skip: (() -> Void)?
    /// Says what leaving means: what's still needed can wait, and practice can just be skipped.
    var skipTitle: LocalizedStringKey = "Set up later"
    @Environment(\.setupDownload) private var download
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 6) {
            if showsDownload, let download, !typeSize.isAccessibilitySize {
                Text("Downloading \(download.formatted(.percent.precision(.fractionLength(0))))")
                    .font(.sans(.caption))
                    .foregroundStyle(SetupInk.secondary)
                    .fixedSize()
            }
            Spacer(minLength: 0)
            if let skip {
                Button(action: skip) {
                    Text(skipTitle)
                        .font(.sans(.subheadline, .medium))
                        .foregroundStyle(SetupInk.secondary)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .layoutPriority(1)
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .contain)
    }
}

/// The one full-width button each screen leads with.
private struct SetupButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.sans(.body, .medium))
            .foregroundStyle(TalkMateBrand.onAccentDark)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(TalkMateBrand.accentDark))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(RoundedRectangle(cornerRadius: Corner.control, style: .continuous))
            .pressFeedback(configuration.isPressed)
    }
}

/// The quieter of two full buttons, on glass.
private struct SetupGlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.sans(.body, .medium))
            .foregroundStyle(Palette.onInk)
            .frame(maxWidth: .infinity, minHeight: 54)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: Corner.control, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(RoundedRectangle(cornerRadius: Corner.control, style: .continuous))
            .pressFeedback(configuration.isPressed)
    }
}

/// A quiet alternative to the main button.
private struct SetupLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.sans(.subheadline, .medium))
            .foregroundStyle(TalkMateBrand.accentDark)
            .frame(minHeight: 44)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
            .pressFeedback(configuration.isPressed)
    }
}

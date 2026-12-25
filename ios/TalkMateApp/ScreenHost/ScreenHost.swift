import SwiftUI
import UIKit
import os
import TalkMateCore
// The screens framework is built by Expo's tooling in Swift 5 mode, without concurrency notes.
// It is imported in this file only; the rest of the app never sees React Native.
// `prove-screens.sh` also builds the app without the framework, to weigh and time it.
#if !SCREENS_BASELINE
@preconcurrency import TalkMateScreens
#endif

/// Runs the screens written in React Native (`ios/AppScreens`) inside the app, and carries their
/// messages. Nothing starts until the first surface is shown, so launch and a dictation started
/// from the keyboard never wait on it.
///
/// Everything JavaScript can reach natively lives in this folder: the folder is part of the
/// screens' runtime version, so a change here means new JavaScript only reaches new builds.
@MainActor
final class ScreenHost {
    static let shared = ScreenHost()
    let router = BridgeRouter()
    let presenter = NativePresenter()
    /// The deletes that wait for Undo's time, shared by the Swift pages and the screens. UIKit
    /// knows that TalkMate left the foreground before `scenePhase` says so.
    let deletes = UndoDelete(active: { UIApplication.shared.applicationState == .active })
    private var isStarted = false

    /// The one switch: whether the five tabs show the React Native screens. When it is off,
    /// every tab shows its Swift screen and nothing of React Native is loaded.
    /// DEBUG builds take `-swiftScreens` to see the Swift ones.
    static let replacesTabs: Bool = {
        #if SCREENS_BASELINE
        return false
        #else
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-swiftScreens") { return false }
        #endif
        return true
        #endif
    }()

    /// DEBUG's `-openScreen <route>`: the tab to start on, such as `settings`, and with a page
    /// below it, such as `settings/dictation`, where that tab's surface opens.
    static let openScreen: String? = {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.firstIndex(of: "-openScreen").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        #else
        return nil
        #endif
    }()

    /// Dictation goes first at launch: `TalkMateApp` says when it has begun preparing, and no
    /// surface starts React Native before that, so opening TalkMate from the keyboard's Talk
    /// Button is not held up by the screens.
    private var dictationBegan = false
    private var waitingForDictation: [CheckedContinuation<Void, Never>] = []

    func dictationIsPreparing() {
        dictationBegan = true
        waitingForDictation.forEach { $0.resume() }
        waitingForDictation = []
    }

    private func afterDictationBegan() async {
        if !dictationBegan { await withCheckedContinuation { waitingForDictation.append($0) } }
    }

    /// Gives the pages and the handlers what they work on. `RootView` calls it before it shows
    /// a surface.
    func attach(_ coordinator: DictationCoordinator) {
        presenter.attach(coordinator: coordinator, deletes: deletes)
        router.attach(coordinator: coordinator, deletes: deletes, presenter: presenter)
    }

    /// Starts React Native on the first call, and gives the router that answers the screens.
    @discardableResult
    func started() -> BridgeRouter {
        guard !isStarted else { return router }
        isStarted = true
        #if !SCREENS_BASELINE
        // The app links the frameworks delayed (SCREENS_LDFLAGS), so their start-up code does not
        // run at launch. Loading this one runs it, for itself and everything it needs.
        Bundle.main.privateFrameworksURL
            .flatMap { Bundle(url: $0.appending(path: "TalkMateScreens.framework")) }?.load()
        ReactNativeHostManager.shared.initialize()
        router.send = { json in BrownfieldMessaging.sendMessage(["talkmate": json]) }
        Self.listen { json in
            Task { @MainActor in
                let router = ScreenHost.shared.router
                #if DEBUG
                // `-screenFixtures` answers from the contract's examples in place of the app.
                if let answer = ScreenFixtures.answer(to: json) { router.send(answer); return }
                #endif
                router.receive(json)
            }
        }
        #endif
        return router
    }

    /// Starts React Native if this is the first surface, then gives what the surface starts
    /// with, so it draws without asking first: `first` is one JSON text of
    /// the answers to the requests it would begin with, by method, and `route` is the page to
    /// open below the tab's first, if any.
    func firstProps(for surface: String, route: String?) async -> [String: String] {
        await afterDictationBegan()
        started()
        var answers: [String: String] = [:]
        for method in Self.firstRequests[surface] ?? [] {
            #if DEBUG
            if let example = ScreenFixtures.result(of: method) { answers[method] = example; continue }
            #endif
            if let answer = await router.answer(to: method, params: Self.firstParams[method]) { answers[method] = answer }
        }
        // Each answer is JSON already, so the whole is put together as text.
        let first = "{" + answers.sorted { $0.key < $1.key }.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",") + "}"
        var props = ["first": first]
        if let route, !route.isEmpty { props["route"] = route }
        return props
    }

    /// The requests that each tab's first page begins with.
    private static let firstRequests: [String: [String]] = [
        "home": ["dictation.get", "history.list"],
        "notes": ["notes.list", "prefs.get"],
        "vocabulary": ["vocabulary.list", "prefs.get"],
        "shortcuts": ["shortcuts.list", "prefs.get"],
        "settings": ["settings.get", "dictation.get", "about.get"]
    ]

    /// What those requests take. Each collection page asks whether its promo was closed.
    private static let firstParams = [
        "prefs.get": #"{"keys":["notes.promoHidden","vocabulary.promoHidden","shortcuts.promoHidden"]}"#
    ]

    #if !SCREENS_BASELINE
    /// The framework calls its listener on the JavaScript thread. This is `nonisolated` so the
    /// listener is not taken for main-actor code, which would stop the app when it is called there.
    private nonisolated static func listen(_ deliver: @escaping @Sendable (String) -> Void) {
        BrownfieldMessaging.addListener { message in
            guard let json = message["talkmate"] as? String else { return }
            deliver(json)
        }
    }
    #endif
}

extension EnvironmentValues {
    /// A surface calls this when it has not drawn. `RootView` then offers a newer TalkMate, if
    /// one is live.
    @Entry var screenFailed: () -> Void = {}
}

/// One React Native surface, by the name it is registered under in `ios/AppScreens/index.js`.
/// The canvas shows until it draws. If it has not drawn in eight seconds, a plain message with
/// Try again takes its place; the rest of the app carries on either way.
struct ScreenSurface: View {
    let name: String
    /// The page to open below the surface's first, if any.
    var route: String?
    @Environment(\.screenFailed) private var screenFailed
    @State private var attempt = 0
    @State private var failed = false
    /// What the surface starts with. It is made once this is known.
    @State private var props: [String: String]?

    init(_ name: String, route: String? = nil) {
        self.name = name
        self.route = route
    }

    var body: some View {
        // Nothing of React Native is touched until the task below has run: SwiftUI makes a
        // tab's view long before it shows it, and the surface is made only once it has its props.
        let router = ScreenHost.shared.router
        ZStack {
            Palette.canvas.ignoresSafeArea()
            if failed {
                ScreenFailureView {
                    router.forget(name)
                    props = nil
                    failed = false
                    attempt += 1
                }
            } else if let props {
                SurfaceView(name: name, props: props).id(attempt).ignoresSafeArea()
            }
        }
        .task(id: attempt) { props = await ScreenHost.shared.firstProps(for: name, route: route) }
        // On its own, so a first answer that never comes also ends in the message.
        .task(id: attempt) {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled, !router.ready.contains(name) {
                failed = true
                screenFailed()
            }
        }
    }
}

/// Puts a surface's view controller in SwiftUI.
private struct SurfaceView: UIViewControllerRepresentable {
    let name: String
    let props: [String: String]
    func makeUIViewController(context: Context) -> SurfaceController { SurfaceController(name: name, props: props) }
    func updateUIViewController(_ controller: SurfaceController, context: Context) {}
}

/// Holds the framework's view controller and keeps whatever view it currently has on screen.
///
/// When updates are on, the first surface of a launch starts with a placeholder view while
/// expo-updates picks the JavaScript to run, and the framework then gives its view controller
/// the real view. UIKit does not put that new view on screen by itself, so this does.
private final class SurfaceController: UIViewController {
    private let name: String
    // Not `ReactNativeViewController`: a property of a framework's own type makes the app need
    // that framework at launch, and these are linked delayed.
    private let surface: UIViewController
    private weak var shown: UIView?

    init(name: String, props: [String: String]) {
        self.name = name
        #if SCREENS_BASELINE
        surface = UIViewController()
        #else
        surface = ReactNativeViewController(moduleName: name, initialProps: props)
        #endif
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        addChild(surface)
        show(surface.view)
        surface.didMove(toParent: self)
        #if DEBUG
        ScreenProof.note("surface name=\(name) firstView=\(type(of: surface.view!))")
        #endif
        // The swap happens once, within moments. Looking for ten seconds covers a slow start.
        Task { [weak self] in
            for _ in 0..<400 {
                try? await Task.sleep(for: .milliseconds(25))
                guard let self else { return }
                if self.surface.view !== self.shown {
                    self.shown?.removeFromSuperview()
                    self.show(self.surface.view)
                    #if DEBUG
                    ScreenProof.note("surface name=\(self.name) replacedBy=\(type(of: self.surface.view!))")
                    #endif
                    return
                }
            }
        }
    }

    private func show(_ surfaceView: UIView) {
        surfaceView.frame = view.bounds
        surfaceView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(surfaceView)
        shown = surfaceView
    }
}

extension Logger {
    /// What the screens report: when they have drawn and when they fail. Device log only.
    static let screens = Logger(subsystem: Bundle.main.bundleIdentifier ?? "TalkMate", category: "screens")
}

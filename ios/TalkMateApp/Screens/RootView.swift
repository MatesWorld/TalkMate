import StoreKit
import SwiftUI
import TalkMateCore

/// A tab's raw value is the name of its React Native surface (`ios/AppScreens/index.js`).
enum AppTab: String, Hashable, CaseIterable {
    case home, notes, vocabulary, shortcuts, settings

    var title: String {
        switch self {
        case .home: "Home"
        case .notes: "Notes"
        case .vocabulary: "Vocabulary"
        case .shortcuts: "Shortcuts"
        case .settings: "Settings"
        }
    }

    var icon: IconName {
        switch self {
        case .home: .home
        case .notes: .noteEdit
        case .vocabulary: .book
        case .shortcuts: .bolt
        case .settings: .settings
        }
    }
}

/// TalkMate's five tabs, mirroring the desktop sidebar: Home, Notes, Vocabulary,
/// Shortcuts, and Settings. Also opens what the keyboard's Talk Button asks for when dictation
/// still needs setting up.
///
/// A wide screen, such as an iPad or an unfolded iPhone Duo, shows the desktop's sidebar in place of the tab
/// bar. The tabs stay underneath, so folding or unfolding keeps each screen as it was.
struct RootView: View {
    @ObservedObject var coordinator: DictationCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.requestReview) private var requestReview
    @State private var tab = ScreenHost.openScreen.flatMap { AppTab(rawValue: String($0.prefix { $0 != "/" })) } ?? .home
    /// Whether the tabs show the React Native screens in place of the Swift ones.
    private let showsScreens = ScreenHost.replacesTabs
    @AppStorage("onboardingComplete") private var onboardingComplete = false
    /// Decided once at launch: setup itself makes the keyboard ready partway through.
    @State private var showsOnboarding = false
    @State private var checkedOnboarding = false
    /// Shown once storage reports the speech model needs replacing, and kept until its download is done.
    @State private var showsModelUpdate = false
    /// The delete dialog on screen, if any.
    @State private var deletion: DeleteRequest?
    /// The deletes that wait for Undo's time, shared by every screen. UIKit knows that TalkMate
    /// left the foreground before `scenePhase` says so.
    /// The screens' handlers delete through the same one, so they share `ScreenHost`'s.
    @StateObject private var deletes = ScreenHost.replacesTabs ? ScreenHost.shared.deletes
        : UndoDelete(active: { UIApplication.shared.applicationState == .active })
    /// A code from a computer's TalkMate that was opened from outside the app.
    @State private var offeredComputer: OfferedComputer?
    /// A link opened TalkMate since it last went to the background.
    @State private var openedByLink = false
    /// The update the "Update available" prompt is asking about, while it shows.
    @State private var offeredUpdate: AppUpdate?
    /// The version whose App Store page was opened from the prompt, which is not asked about again
    /// until TalkMate next starts.
    @State private var openedStoreFor: String?
    /// The App Store rating prompt was asked for since TalkMate last went to the background. iOS
    /// decides whether it shows, so no other prompt follows it.
    @State private var askedForReview = false

    init(coordinator: DictationCoordinator) {
        self.coordinator = coordinator
        // Before any surface is made: a surface starts with answers from the handlers.
        if ScreenHost.replacesTabs { ScreenHost.shared.attach(coordinator) }
    }

    var body: some View {
        HStack(spacing: 0) {
            if widthClass == .regular { Sidebar(selection: $tab) }
            TabView(selection: $tab) {
                screen(.home) { HomeView(coordinator: coordinator) }
                screen(.notes) { NotesView(coordinator: coordinator) }
                screen(.vocabulary) { VocabularyView(coordinator: coordinator) }
                screen(.shortcuts) { ShortcutsView(coordinator: coordinator) }
                screen(.settings) { SettingsView(coordinator: coordinator) }
            }
        }
        .canvasBackground()
        .tint(Palette.accent)
        .font(.sans(.body))
        .environment(\.askToDelete) { request in
            // The search keyboard would keep typing behind the dialog.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            withAnimation(Self.dialogFade) { deletion = request }
        }
        .accessibilityHidden(covered)
        .keepsDeletes(when: covered)
        .overlay {
            if let deletion {
                DeleteDialog(request: deletion) { withAnimation(Self.dialogFade) { self.deletion = nil } }
                    .transition(.opacity)
            }
        }
        .overlay {
            if showsOnboarding {
                OnboardingView(coordinator: coordinator) {
                    onboardingComplete = true
                    withAnimation(.easeInOut(duration: 0.35)) { showsOnboarding = false }
                    // Leaving setup before its download finished still waits for an updated model.
                    if coordinator.needsModelUpdate { showsModelUpdate = true }
                }
                .transition(.opacity)
            }
        }
        .overlay {
            if showsModelUpdate {
                ModelUpdateView(coordinator: coordinator) {
                    withAnimation(.easeInOut(duration: 0.35)) { showsModelUpdate = false }
                }
                .transition(.opacity)
            }
        }
        .overlay {
            if let offeredUpdate {
                UpdatePromptView(wide: widthClass == .regular) {
                    openedStoreFor = offeredUpdate.version
                    withAnimation(Self.dialogFade) { self.offeredUpdate = nil }
                    UIApplication.shared.open(UpdatePrompt.appStorePage)
                } later: {
                    UpdatePrompt.hide(offeredUpdate)
                    withAnimation(Self.dialogFade) { self.offeredUpdate = nil }
                }
                .transition(.opacity)
            }
        }
        .onChange(of: coordinator.needsModelUpdate, initial: true) { _, needed in
            if needed, !showsOnboarding { showsModelUpdate = true }
        }
        // Whatever else comes up takes the screen: the prompt asks again another time.
        .onChange(of: showsOnboarding || showsModelUpdate || offeredComputer != nil || coordinator.progress != nil) { _, taken in
            if taken { offeredUpdate = nil }
        }
        .onAppear {
            guard !checkedOnboarding else { return }
            checkedOnboarding = true
            #if DEBUG
            // `-onboardingReset` starts setup over on a phone that has been through it, keeping everything else.
            if ProcessInfo.processInfo.arguments.contains("-onboardingReset") {
                onboardingComplete = false
                UserDefaults.standard.removeObject(forKey: "onboardingStep")
                KeyboardPreferences.forgetKeyboard()
            }
            #endif
            showsOnboarding = OnboardingStep.needed(completed: onboardingComplete, keyboardReady: KeyboardPreferences.keyboardReady)
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-onboardingPreview") { showsOnboarding = true }
            #endif
        }
        .onOpenURL { url in
            openedByLink = true
            offeredUpdate = nil
            // A code from a computer's TalkMate, scanned with the Camera app.
            if CodeScanner.acceptsDevice(url.absoluteString) {
                offeredComputer = SyncPairingLink(url.absoluteString).map(OfferedComputer.link) ?? .outdated
                return
            }
            if let step = SetupLink(url: url) { openSetup(step) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                coordinator.network.syncNow()
                Task { await coordinator.refresh() }
            } else {
                if phase == .background {
                    openedByLink = false
                    askedForReview = false
                    coordinator.interruptRetranscription()
                }
                // Undo is out of reach, so nothing is deleted behind it: the items stay.
                deletes.keepAll()
            }
        }
        // A screen asked for the note editor, which is on the Notes tab.
        .onChange(of: showsScreens ? ScreenHost.shared.presenter.notePath : []) { _, path in
            if !path.isEmpty { tab = .notes }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            coordinator.interruptRetranscription()
            coordinator.network.freeMemory()
        }
        .task(id: reviewCheckTrigger) {
            guard scenePhase == .active, tab == .home else { return }
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            let version = ReviewPrompt.currentAppVersion()
            guard ReviewPrompt.shouldPrompt(
                dictationCount: KeyboardPreferences.completedDictations,
                currentVersion: version,
                at: reviewPromptMoment
            ) else { return }
            ReviewPrompt.recordPrompted(version: version)
            askedForReview = true
            requestReview()
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await RemoteLists.refreshModelList() }
        }
        .task(id: updateCheckTrigger) {
            guard scenePhase == .active else { return }
            let began = Date()
            // Apple is asked meanwhile. The prompt does not wait for it.
            let check = Task { await RemoteLists.checkForUpdate() }
            // Whatever opens with TalkMate, such as a link's sheet, is on screen by then.
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, !offerUpdate() else { return }
            await check.value
            // A late answer would come up in the middle of something. It counts next time.
            guard !Task.isCancelled, Date().timeIntervalSince(began) <= UpdatePrompt.freshAnswerWithin else { return }
            offerUpdate()
        }
        .alert("Could not save settings. Try again.", isPresented: $coordinator.settingsSaveFailed) {
            Button("OK", role: .cancel) {}
        }
        .alert(deletes.failure ?? "", isPresented: Binding(get: { deletes.failure != nil }, set: { if !$0 { deletes.failure = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .sheet(item: $offeredComputer) { link in
            NavigationStack {
                DevicesView(network: coordinator.network, offer: link)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { offeredComputer = nil } } }
            }
            .undoBanner()
            .font(.sans(.body))
            .tint(Palette.accent)
        }
        .environmentObject(deletes)
    }

    private struct ReviewCheckTrigger: Equatable {
        let scenePhase: ScenePhase
        let tab: AppTab
        let showsOnboarding: Bool
        let showsModelUpdate: Bool
        let ready: Bool
    }

    private var reviewCheckTrigger: ReviewCheckTrigger {
        ReviewCheckTrigger(
            scenePhase: scenePhase,
            tab: tab,
            showsOnboarding: showsOnboarding,
            showsModelUpdate: showsModelUpdate,
            ready: coordinator.ready
        )
    }

    /// Setup, the model update, the delete dialog or the update prompt covers the tabs.
    private var covered: Bool { showsOnboarding || showsModelUpdate || deletion != nil || offeredUpdate != nil }

    /// When the update prompt is looked at: as TalkMate becomes active, and once setup or a
    /// dictation is over. Closing a dialog or sheet never brings it up.
    private struct UpdateCheckTrigger: Equatable {
        let scenePhase: ScenePhase
        let inSetup: Bool
        let dictating: Bool
    }

    private var updateCheckTrigger: UpdateCheckTrigger {
        UpdateCheckTrigger(scenePhase: scenePhase, inSetup: showsOnboarding || showsModelUpdate,
                           dictating: coordinator.progress != nil)
    }

    /// Shows the update prompt when the saved answer calls for it and nothing else has the
    /// screen. Whether it did.
    @discardableResult private func offerUpdate() -> Bool {
        guard offeredUpdate == nil, updatePromptMoment.isCalm,
              let update = UpdatePrompt.due(current: UpdatePrompt.currentAppVersion(), system: UpdatePrompt.systemVersion()),
              update.version != openedStoreFor else { return false }
        withAnimation(Self.dialogFade) { offeredUpdate = update }
        return true
    }

    /// A screen did not draw, and a newer TalkMate may be the way out: the prompt comes up when
    /// one is live for this iPhone, even while "Not now" hides it from the ordinary check.
    private func offerUpdate(afterFailureOn failed: AppTab) {
        // Far ahead, every "Not now" has run out.
        guard failed == tab, offeredUpdate == nil, scenePhase == .active, !showsOnboarding, !showsModelUpdate,
              let update = UpdatePrompt.due(current: UpdatePrompt.currentAppVersion(), system: UpdatePrompt.systemVersion(),
                                            now: .distantFuture) else { return }
        withAnimation(Self.dialogFade) { offeredUpdate = update }
    }

    private var updatePromptMoment: UpdatePromptMoment {
        UpdatePromptMoment(
            active: scenePhase == .active,
            inSetup: showsOnboarding || showsModelUpdate,
            covered: deletion != nil || offeredComputer != nil || deletes.failure != nil || askedForReview || Self.modalPresented,
            openedByLink: openedByLink,
            dictationBusy: coordinator.progress != nil || KeyboardPreferences.liveDictationStage != nil,
            typing: Self.typing
        )
    }

    private var reviewPromptMoment: ReviewPromptMoment {
        let keyboardReady = KeyboardPreferences.keyboardReady
        let setupComplete = !showsOnboarding
            && !showsModelUpdate
            && !OnboardingStep.needed(completed: onboardingComplete, keyboardReady: keyboardReady)
            && keyboardReady
            && coordinator.prepared
            && coordinator.ready
        let blockingSheetVisible = showsOnboarding
            || showsModelUpdate
            || deletion != nil
            || offeredComputer != nil
            || deletes.failure != nil
            || offeredUpdate != nil
            || Self.modalPresented
        let dictationBusy = coordinator.progress != nil
            || coordinator.modelDownload != nil
            || KeyboardPreferences.liveDictationStage != nil
        return ReviewPromptMoment(
            active: scenePhase == .active,
            setupComplete: setupComplete,
            onHomeTab: tab == .home,
            openedByLink: openedByLink,
            blockingSheetVisible: blockingSheetVisible,
            dictationBusy: dictationBusy
        )
    }

    private static var modalPresented: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .contains { $0.rootViewController?.presentedViewController != nil }
    }

    /// A text field in TalkMate has the keyboard, on screen or a hardware one.
    private static var typing: Bool {
        func holdsFocus(_ view: UIView) -> Bool { view.isFirstResponder || view.subviews.contains(where: holdsFocus) }
        return UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .contains(where: holdsFocus)
    }

    private static let dialogFade = Animation.easeOut(duration: 0.15)

    /// The step the keyboard's Talk Button named: the download on Home, the microphone question
    /// (or, once declined, TalkMate's page in iOS Settings), or Full Access, which is on that page too.
    private func openSetup(_ step: SetupLink) {
        deletion = nil
        switch step {
        case .speechModel:
            tab = .home
        case .microphone where !coordinator.microphoneDenied:
            tab = .home
            Task { _ = await coordinator.requestMicrophone() }
        case .pasteSettings:
            guard let settings = URL(string: UIApplication.openSettingsURLString) else { return }
            let change = UIPasteboard.general.changeCount
            UIApplication.shared.open(settings) { accepted in
                step.settingsOpened(accepted, changeCount: change)
            }
        case .microphone, .fullAccess:
            if let settings = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(settings) }
        }
    }

    /// One tab, whose bar hides while the sidebar stands in for it. The open tab's icon is filled.
    /// It shows the tab's React Native surface, or the Swift screen given here while those are
    /// off. The Undo banner sits over a Swift screen's bottom, above the tab bar; a surface
    /// draws its own.
    private func screen(_ value: AppTab, @ViewBuilder swift: () -> some View) -> some TabContent<AppTab> {
        Tab(value: value) {
            Group {
                if showsScreens { surface(value) } else { swift().undoBanner(sheet: false) }
            }
            .toolbarVisibility(widthClass == .regular ? .hidden : .automatic, for: .tabBar)
        } label: {
            Label(value.title, icon: value.icon, filled: tab == value, size: 24)
        }
    }

    @ViewBuilder private func surface(_ value: AppTab) -> some View {
        // `-openScreen settings/dictation` opens Dictation on the Settings tab's surface.
        let route = ScreenHost.openScreen.flatMap { $0.hasPrefix(value.rawValue + "/") ? String($0.dropFirst(value.rawValue.count + 1)) : nil }
        Group {
            if value == .notes {
                NotesSurface(coordinator: coordinator, presenter: ScreenHost.shared.presenter, route: route)
            } else if value == .settings {
                @Bindable var presenter = ScreenHost.shared.presenter
                ScreenSurface(value.rawValue, route: route)
                    .fullScreenCover(isPresented: $presenter.showsPasteGuide) { PasteSettingsView() }
            } else {
                ScreenSurface(value.rawValue, route: route)
            }
        }
        .environment(\.screenFailed) { offerUpdate(afterFailureOn: value) }
    }
}

/// The Notes tab with the screens on: the list is a React Native surface, and the Swift note
/// editor is pushed over it when the list asks (`notes.open`).
private struct NotesSurface: View {
    @ObservedObject var coordinator: DictationCoordinator
    @Bindable var presenter: NativePresenter
    let route: String?

    var body: some View {
        NavigationStack(path: $presenter.notePath) {
            ScreenSurface(AppTab.notes.rawValue, route: route)
                // The list draws its own title. The name stays for the editor's back button.
                .navigationTitle("Notes")
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: NoteRoute.self) { $0.editor(coordinator) }
        }
    }
}

/// The desktop's sidebar: the wordmark, then the five screens, the open one on a neutral grey tile
/// with a filled icon and primary text. The others have a muted icon and title. An icon has less space
/// around it than the text does.
/// Like the tab bar it stands in for, it stops growing with text size, a step above the default
/// size, where "Vocabulary" still fits; larger sizes show a label on touch and hold instead.
private struct Sidebar: View {
    @Binding var selection: AppTab

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                LogoBars().foregroundStyle(Palette.accent).frame(width: 20, height: 18)
                Text("Talk\(Wordmark.mate(.title3))").font(.sans(.title3, .medium)).foregroundStyle(Palette.text)
            }
            .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 22)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ForEach(AppTab.allCases, id: \.self) { tab in
                let selected = tab == selection
                Button { selection = tab } label: {
                    HStack(spacing: 10) {
                        Icon(tab.icon, filled: selected, size: 20)
                        Text(tab.title)
                    }
                    .font(.sans(.subheadline, .medium))
                    .foregroundStyle(selected ? Palette.navSelectionText : Palette.muted)
                    .padding(.leading, 10).padding(.trailing, 12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: Corner.row, style: .continuous).fill(selected ? Palette.navSelection : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.press)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityShowsLargeContentViewer { Label { Text(tab.title) } icon: { Icon(tab.icon, size: 24) } }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .frame(width: 200)
    }
}

/// A computer's code opened from outside TalkMate, such as with the Camera app.
enum OfferedComputer: Identifiable {
    case link(SyncPairingLink)
    case outdated

    var id: String {
        if case .link(let link) = self { return link.id }
        return "outdated"
    }
}

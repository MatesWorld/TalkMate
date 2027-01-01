import UIKit
import Synchronization
import TalkMateCore
import TalkMateStorage
import notify

@MainActor
final class KeyboardViewController: UIInputViewController, UIGestureRecognizerDelegate {
    private var store: TransportStore?
    private var storeOpening: Task<Void, Never>?
    private var keyboardSync: Task<Void, Never>?
    /// TalkMate's shared storage did not open, so Talk cannot dictate; a tap opens it again.
    private var storeFailed = false
    /// Why the last dictation could not go on, kept in the bar until the next Talk attempt, so a
    /// later check, such as the speech guard's, does not replace the real reason.
    private var lastReason: DictationBlocker?
    /// When the dictation stage was last renewed for setup (`KeyboardPreferences.dictationStageSeen`).
    private var stageRenewed = Date.distantPast
    /// Staggered post-first-frame launch tasks, cancelled when the keyboard disappears.
    private var launchWork: [Task<Void, Never>] = []
    private var touchLearningTask: Task<Void, Never>?
    private var didRequestLexicon = false
    private var mayPrepareDictation = false
    private var poll: Task<Void, Never>?
    private var backspaceRepeat: Task<Void, Never>?
    private var isDeleting = false
    private var isVisible = false
    private var shifted = false
    /// Shift is on because the person chose it, not automatic capitalization.
    private var shiftChosen = false
    private var capsLock = false
    /// Which of Apple's keyboards the keys follow, and whether the screen is sideways.
    private var family = KeyboardFamily.phone
    private var landscape = false
    private var typedWhileShiftHeld = false
    private var lastShift = Date.distantPast
    private var lastSpace = Date.distantPast
    private var keyboardPage = KeyboardPage.letters
    private var fieldKind = KeyboardFieldKind.text
    private var lastKeyboardType: UIKeyboardType?
    private var finishedWord: RetroactiveWordRepair.FinishedWord?
    private var retroactiveState = RetroactiveWordRepair.State()
    private var returnSelection: ReturnSelection?
    private var selectionTask: Task<Void, Never>?
    private var returnMark: TypingAnchor? {
        didSet { bar.showsDeselect = returnMark != nil }
    }
    private var deleteSwipe: DeleteWordSwipe?
    private var initialDeletedText: String?
    private var keyboardHeight: NSLayoutConstraint?
    private var keysHeight: NSLayoutConstraint!
    private var stackTop: NSLayoutConstraint!
    // iOS reuses the previous height for its placeholder, even for a new controller.
    // Start with the same inset and correct it only if the host's glass has changed.
    private static var lastPhoneTopSpace: CGFloat?
    private var systemTopSpace: CGFloat = 0
    private var frameReader: KeyboardFrameReader?
    private var frameCheck: Task<Void, Never>?
    /// The settings switched on in TalkMate, read each time the keyboard appears.
    private var settings = Set(KeyboardSetting.allCases.filter(\.appleDefault))
    var readSettings = { Set(KeyboardSetting.allCases.filter(\.isOn)) }
    /// `hasFullAccess` is an IPC to the privacy daemon, so read it once per appearance rather than per poll.
    /// iOS restarts the keyboard when the user changes Full Access.
    var fullAccess = false
    private let stack = UIStackView()
    private let keys = TypingKeyboardView()
    private let assistant = TypingAssistant()
    /// Tests replace it with one that saves nothing.
    var dictionary = TypingDictionary()
    private let neuralLM = KeyboardNeuralLM.shared
    private let lingoboard = Lingoboard(directory: Bundle(for: KeyboardViewController.self).url(forResource: "Lingoboard", withExtension: nil))
    private var lingoboardTask: Task<Void, Never>?
    private(set) var requestedWord: Lingoboard.Request?
    private var lingoboardWarnedAt: Date?
    private var wholeLineTypingEnabled = false
    private var neuralPrefetchDebounce: Task<Void, Never>?
    private let dictationState = DictationButtonState()
    /// All dictation, which runs in the keyboard itself.
    private let local = KeyboardDictation.shared
    /// Whether this field may receive the dictation. After changing fields while hidden,
    /// only Done or Send permits insertion again.
    private var localInsertion = false
    /// The keyboard's own finished dictation, waiting for a finger to leave the keys.
    private var localText: (text: String, spoken: String, id: UUID, isRetry: Bool, saved: Bool)?
    /// A Talk tap waiting for storage or the Connected Computer before it starts recording.
    private var pendingStart: Task<Void, Never>?
    private var pendingResume: DictationRecordings.Hidden?
    /// Covers the keys and the bar while a dictation is active (`DictationScreenView`), created
    /// lazily on first dictation or error message and released on memory warning while hidden.
    private var screen: DictationScreenView?
    /// Why the last Talk could not dictate, on the Dictation Screen until the next tap or Cancel.
    private var screenMessage: DictationBlocker?
    /// Counts the keyboard's appearances, so a dictation that ends after the keyboard went away
    /// and came back does not cover the keys with its message.
    private var appearances = 0
    private var dictationAppearance = 0
    /// The field the last dictation began in, so Retry never puts its recording in another field.
    private var dictationDocument: UUID?
    /// Documents where `setMarkedText` was observed acting as plain insertion
    /// rather than replacing a marked range; stay final-only there.
    private var nonMarkingDocuments: Set<UUID> = []
    private var draft: DictationDraft?
    private var pendingCancelDraft = false
    private struct FinalOnlyField: Equatable {
        let document: UUID?
        let proxy: ObjectIdentifier
        let hasText: Bool
        let contentType: UITextContentType?
        let keyboardType: UIKeyboardType?
        let returnKeyType: UIReturnKeyType?
        let secure: Bool
    }
    private var finalOnly: FinalOnlyField?
    private var draftStarted = ProcessInfo.processInfo.systemUptime
    private var firstDraftConfirmed = false
    private var markDeadline = ContinuousClock.now
    private var settling: Task<Void, Never>?
    private var bar: KeyboardBarView!
    /// When dictation last became active. The Done Button takes the Talk Button's place, so it ignores taps for a moment:
    /// a quick second tap on the Talk Button must not stop the dictation it began.
    private var activeSince = Date.distantPast
    /// The Done Button was tapped while the microphone was still starting; it is sent once recording begins.
    private var stopWhenRecording = false
    /// The Send Button ended the dictation in progress: Return follows its text.
    private var sendsDictation = false
    /// The page a bar button opens takes the keys' place under the bar.
    private let optionsScreenModel = OptionsScreenModel()
    /// Built the first time a page opens, so the keys show sooner and SwiftUI stays unloaded at launch.
    private var optionsScreenHost: UIViewController?
    private weak var filterMenu: KeyboardDropdown?
    private var optionsScreenHeight: NSLayoutConstraint?
    private var optionsScreenOpen: Bool { optionsScreenModel.page != nil }
    private var optionsScreenGeneration = UUID()
    /// Built the first time the emoji keyboard opens, so the keys show sooner.
    private var emojiPicker: EmojiKeyboardView?
    private var emojiHeight: NSLayoutConstraint?
    private enum EmojiMode: Equatable { case closed, browse, search }
    private var emojiMode = EmojiMode.closed
    private var emojiOpen: Bool { emojiMode != .closed }
    private var emojiSearchOpen: Bool { emojiMode == .search }
    /// The recent emoji shown in the keys' place while the emoji key is held, created lazily.
    private var emojiRecents: EmojiRecentsView?
    private var emojiQuery = ""
    private var emojiTask: Task<Void, Never>?
    private var swipeTask: Task<Void, Never>?
    private var suggestionTask: Task<Void, Never>?
    private var swipeGeneration = UUID()
    private var pendingSwipeAnchor: TypingAnchor?
    private var deferredInputs: [DeferredInput] = []
    private enum DeferredInput {
        case key(TypingKeyboardView.Action), delete, swipe([CGPoint])
    }
    private var emojiGeneration = UUID()
    private var replacement: SuggestedReplacement?
    private var revert: AutocorrectionRevert?
    var typedShortcuts = TypedShortcuts([])
    /// A shortcut explicitly kept or restored must bypass Apple's replacements and autocorrect too.
    private var keptShortcutAt: TypingAnchor?
    /// The taps that typed the word at the cursor, for Spatial autocorrect. Used only while they
    /// still spell that word (`KeyTap.taps(_:typing:)`).
    private var wordTaps: [KeyTap] = []
    /// Whether the keys may learn from this field: plain text that allows autocorrect, never
    /// addresses, codes, or anything credential-shaped.
    private var fieldLearns: Bool {
        guard supportsSuggestions else { return false }
        if let type = textDocumentProxy.textContentType, let type { return type != .telephoneNumber }
        return true
    }
    /// Adaptive touch while it is on and this field lets it learn.
    private var touchLearning: TouchLearning? { fieldLearns ? dictionary.touch : nil }
    /// Learn how I type follows a dictation the keyboard inserted, to learn from the user's edits to it.
    private var dictationWatch = DictationEditWatch()
    /// The dictation "Undo dictation" can take back for 12 seconds after insertion.
    private var lastDictation: DictationUndo?
    var generateWriting: @MainActor (String, String) async throws -> String = PersonalAPI.rewrite
    private var writingTask: Task<Void, Never>?
    private var writingOriginal: String?
    private var undoHideTask: Task<Void, Never>?
    /// Tracks fresh copies and Allow Paste prompt hints for the Keyboard Bar's Paste / Code buttons.
    private let clipboardTracker = KeyboardPreferences.clipboard
    private var allowPasteHideTask: Task<Void, Never>?
    /// The tap behind the key action about to arrive.
    private var pendingTap: KeyTap?
    private var pendingSpace: CGPoint?
    private var swipeAnchor: TypingAnchor?
    /// The word a swipe just typed, until anything else changes the text: a space stays pending
    /// after it, Delete takes it back whole, and the bar offers its other readings.
    private var swipedWord: SwipedWord?
    private var hasSwipeAlternatives: Bool { swipedWord?.alternatives.isEmpty == false }
    private struct SwipedWord {
        /// What the swipe put in: a space when one was needed, then the word.
        var inserted: String
        var word: String
        /// Its other readings, as cased as the word, best first.
        var alternatives: [String]
    }
    /// The swipe's live reading for the bar, decoded off the main thread at most every 70 ms.
    private var previewTask: Task<Void, Never>?
    private var previewID = UUID()
    private var lastPreview = Date.distantPast
    private var deferredGesture = false
    private var swipeUppercase = false
    private var swipeCapitalize = false

    private struct TypingAnchor: Equatable {
        let document: UUID?
        let before: String?
        let after: String?
        let selection: String?
    }
    /// The bar's current choices for one word. Slot zero may be the typed word itself.
    private struct SuggestedReplacement {
        /// `swiped` puts another of a swipe's readings in its word's place.
        enum Choice { case keep, replace(String, learn: Bool), insertNextWord(String), swiped(String), undoCorrection, undoRetroactive, reapplyRetroactive, emoji(String) }
        let anchor: TypingAnchor
        let word: TypingWord?
        let slots: [(suggestion: KeyboardBarView.Suggestion, choice: Choice)]
        var shortcut: TypedShortcuts.Match? = nil
        var emojiSearch: InlineEmojiSearch? = nil
    }
    /// After Delete removes a correction's separator, the bar offers the original word.
    private struct AutocorrectionRevert {
        let anchor: TypingAnchor
        let original: String
        /// The correction, then the separator typed after it.
        let correction: String
        let inserted: String
        var learns: Bool = true
        var shortcut = false
        /// Two words were joined into one. Undoing it says nothing about either word.
        var joins = false
        var offered = false

        var canUndo: Bool {
            guard let before = anchor.before, !before.isEmpty, anchor.selection?.isEmpty != false else { return false }
            // Some hosts expose only the current line or a short suffix of a long expansion.
            return before.hasSuffix(inserted) || (shortcut && inserted.hasSuffix(before) && before.contains { !$0.isWhitespace })
        }
    }

    #if DEBUG
    /// Development only: the keyboards alive in this process. iOS makes a new one each time the
    /// keyboard comes up; more than one or two alive means something keeps the old ones.
    nonisolated private static let alive = Mutex(0)
    #endif

    // UIKit can keep the input view after releasing its controller. Leave it without our
    // Keyboard Bar, keys and Dictation Screen. A controller that reappears keeps all three.
    isolated deinit {
        #if DEBUG
        if isViewLoaded { Self.alive.withLock { $0 -= 1 } }
        #endif
        poll?.cancel()
        keyboardSync?.cancel()
        frameCheck?.cancel()
        optionsScreenModel.cancelRetranscription()
        screen?.removeFromSuperview()
        stack.removeFromSuperview()
    }

    override func loadView() {
        // Give iOS the typing height before it measures the extension for the opening animation.
        let input = UIInputView(frame: .zero, inputViewStyle: .keyboard)
        input.allowsSelfSizing = true
        if #available(iOS 27, *), UIDevice.current.userInterfaceIdiom == .phone {
            systemTopSpace = Self.lastPhoneTopSpace ?? (extensionContext == nil ? 0 : KeyboardBarView.buttonInset)
        }
        let height = input.heightAnchor.constraint(equalToConstant: keys.phoneRows.height + KeyboardBarView.height - systemTopSpace)
        height.priority = .init(999)
        height.isActive = true
        keyboardHeight = height
        view = input
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        #if DEBUG
        Self.alive.withLock { $0 += 1 }
        #endif
        // Transparent, so the glass panel iOS draws behind every keyboard shows through, exactly as
        // behind Apple's: its color follows the app underneath in light and dark appearance.
        // Not fully clear: iOS drops taps on fully transparent areas of a keyboard, such as the gaps
        // between keys.
        view.backgroundColor = UIColor(white: 0, alpha: 0.001)
        // The keys and the bar take the light or dark appearance of the keyboard's own window, as the
        // panel behind them does. Measured on iOS 27 (not on iOS 26): that appearance follows the
        // host's keyboard appearance and stays current when the system switches while the keyboard is
        // open. `textDocumentProxy.keyboardAppearance` is not read for it: a host reports that when a
        // field gains focus and not after a switch, so it can say light while the panel is dark.
        stack.axis = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        // All keyboard screens share this view, including the Dictation Screen above the stack.
        let hideSwipe = UISwipeGestureRecognizer(target: self, action: #selector(dismissKeyboard))
        hideSwipe.direction = .down
        hideSwipe.delegate = self
        hideSwipe.delaysTouchesEnded = false
        view.addGestureRecognizer(hideSwipe)
        // The first 17 points of the bar are empty. Count them only once if iOS supplies them.
        stackTop = stack.topAnchor.constraint(equalTo: view.topAnchor)
        // iOS can draw the extension at full-screen and default keyboard heights before
        // accepting ours. Anchor the rows to the bottom even when the top is clipped.
        stackTop.priority = .init(998)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stackTop,
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        bar = KeyboardBarView(state: dictationState)
        bar.onTalkDown = { [weak self] in self?.talkDown() }
        bar.onTalkUp = { [weak self] inside in self?.talkUp(inside: inside) }
        bar.onPress = { [weak self] in
            self?.cancelReturnSelection()
            self?.keys.feedback()
        }
        bar.onSuggestion = { [weak self] index in self?.acceptSuggestion(index) }
        bar.onPage = { [weak self] page in self?.openOptionsScreen(page) }
        bar.onCancelWriting = { [weak self] in self?.cancelWriting() }
        bar.canWrite = { [weak self] in
            guard self?.fullAccess == true else { return false }
            return await PersonalAPI.writingRoute() != nil
        }
        bar.onWrite = { [weak self] action in self?.write(action) }
        bar.onHide = { [weak self] in self?.dismissKeyboard() }
        bar.onDeselect = { [weak self] in
            self?.finishReturnMark()
            self?.refreshAfterTrackpad()
        }
        bar.onUndoDictation = { [weak self] in self?.undoDictation() }
        bar.onPaste = { [weak self] in self?.pasteFromClipboard() }
        bar.onNextKeyboard = { [weak self] in self?.advanceToNextInputMode() }
        bar.onKeyboardListTouch = { [weak self] sender, event in self?.handleInputModeList(from: sender, with: event) }
        bar.onNoticeAction = { [weak self] in self?.openPasteSettings() }
        // Let spare space fall below the bar's buttons instead of stretching every key.
        let barHeight = bar.heightAnchor.constraint(greaterThanOrEqualToConstant: KeyboardBarView.height)
        barHeight.priority = .init(999); barHeight.isActive = true
        keysHeight = keys.heightAnchor.constraint(equalToConstant: keys.phoneRows.height)
        keysHeight.priority = .init(999)
        keysHeight.isActive = true
        stack.addArrangedSubview(bar)
        stack.addArrangedSubview(keys)
        keys.popupHeadroom = KeyboardBarView.height
        configureSurfaces()
        keys.onSwipeBegan = { [weak self] in self?.beginSwipe() }
        keys.onSwipeMoved = { [weak self] points in self?.previewSwipe(points) }
        keys.onSwipe = { [weak self] points in
            self?.finishSwipe(points)
            self?.rebuildKeys()
        }
        keys.onLetterTap = { [weak self] tap in self?.pendingTap = tap }
        keys.onSpaceTap = { [weak self] point in self?.pendingSpace = point }
        keys.letterTarget = { [weak self] point, under, layout in
            self?.letterTarget(at: point, under: under, layout: layout) ?? under
        }
        keys.onAction = { [weak self] action in self?.handleKey(action) }
        keys.onNextKeyboard = { [weak self] in self?.advanceToNextInputMode() }
        keys.onCursorDragBegan = { [weak self] selecting in
            self?.beginTrackpad(selecting: selecting) ?? false
        }
        keys.onCursorMove = { [weak self] characters, lines in self?.moveCursor(characters: characters, lines: lines) }
        keys.onCursorDragEnded = { [weak self] cancelled in
            guard let self else { return }
            trackpadText = nil
            if let selection = returnSelection {
                if cancelled { selection.target = selection.origin }
                selection.released = true
                updateReturnSelection(selection)
            } else {
                refreshAfterTrackpad()
            }
        }
        keys.onDeleteBegan = { [weak self] in self?.beginDeleting() }
        keys.onDeleteEnded = { [weak self] in self?.endDeleting() }
        keys.onDeleteSwipeBegan = { [weak self] startX, step in self?.beginDeleteSwipe(startX: startX, step: step) }
        keys.onDeleteSwipeMoved = { [weak self] x in self?.moveDeleteSwipe(to: x) }
        keys.onEmojiHold = { [weak self] hold in self?.holdEmoji(hold) }
        keys.configureKeyboardSwitch = { [weak self] button in
            guard let self else { return }
            button.addTarget(self, action: #selector(self.handleInputModeList(from:with:)), for: .allTouchEvents)
        }
        // The keys are built in viewWillAppear, once the text field's details are known.
        if local.phase != nil { updateDictation() }
    }

    /// Only a swipe starting in the top row hides the keyboard. The keys, lists and
    /// search results below it keep their own gestures.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let hit = touch.view, hit !== keys else { return false }
        if let screen, !screen.isHidden {
            return hit === screen && touch.location(in: screen).y < KeyboardBarView.height
        }
        if optionsScreenOpen, let host = optionsScreenHost {
            if let filterMenu, hit !== filterMenu, hit.isDescendant(of: filterMenu) { return false }
            return OptionsScreenView.allowsDismissalSwipe(touch, in: host.view, model: optionsScreenModel)
        }
        if emojiOpen, let emojiPicker {
            return emojiPicker.allowsDismissalSwipe(at: touch.location(in: emojiPicker))
        }
        return bar.allowsDismissalSwipe(from: hit, at: touch.location(in: bar))
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Hides iOS's own dictation microphone below the keys, since Talk is the dictation key. iOS
        // ignores this when set in viewDidLoad, as tested on iOS 27.
        hasDictationKey = true
        if needsInputModeSwitchKey { systemTopSpace = 0 }
        isVisible = true
        checkedClipboardChange = nil
        appearances += 1
        #if DEBUG
        KeyboardDictationLog.write("keyboard appeared: \(Self.alive.withLock { $0 }) alive")
        #endif
        fullAccess = hasFullAccess
        settings = readSettings()
        bar.leftHanded = settings.contains(.leftHanded)
        screen?.leftHanded = bar.leftHanded
        if !settings.contains(.lingoboard) || !settings.contains(.autocorrect) { suspendLingoboard() }
        if !settings.contains(.capsLock) { capsLock = false }
        keys.hapticsEnabled = fullAccess && settings.contains(.haptics)
        keys.hapticStrength = KeyHapticStrength.current
        if keys.hapticsEnabled { keys.prepareHaptics() }
        keys.soundsEnabled = settings.contains(.sounds)
        keys.previewEnabled = settings.contains(.characterPreview)
        // Spatial autocorrect refines Autocorrect: with Autocorrect off, its readings stay out of the bar.
        dictionary.spatialEnabled = settings.contains(.autocorrect) && settings.contains(.spatialAutocorrect)
        dictionary.addsCapitals = settings.contains(.autoCapitalization)
        dictionary.learnEnabled = settings.contains(.learnHowIType)
        wholeLineTypingEnabled = fullAccess && TypingLMHardwareGate.isSupported && KeyboardPreferences.wholeLineTypingEnabled
        if wholeLineTypingEnabled {
            neuralLM.unloadIfRemoved()
            dictionary.neuralLM = neuralLM
            neuralLM.setBoundaryObserver { [weak self] key in
                Task { @MainActor [weak self] in
                    self?.neuralBoundaryReady(key)
                }
            }
        } else {
            dictionary.neuralLM = nil
            dictionary.neuralLMReadsField = false
            neuralLM.setBoundaryObserver(nil)
            neuralLM.unload()
        }
        mayPrepareDictation = false
        touchLearningTask?.cancel()
        touchLearningTask = nil
        if !AdaptiveTouchSettings.isEnabled {
            TouchLearning.disable()
            dictionary.touch = nil
        } else if let cached = TouchLearning.cached(persistent: fullAccess) {
            dictionary.touch = cached
            cached.learner.beginSession()
        } else {
            let persistent = fullAccess
            touchLearningTask = Task { [weak self] in
                let loaded = await TouchLearning.loadCurrent(persistent: persistent)
                guard let self, !Task.isCancelled, self.isVisible else { return }
                self.dictionary.touch = loaded
                loaded.learner.beginSession()
            }
        }
        deleteSwipe = nil
        syncFieldType(force: true)
        syncNeuralTypingLM(debounced: true)
        updateShift()
        rebuildKeys()
        updateSurfaces()
        // iOS can reuse an older controller after showing a different one. Only the visible
        // keyboard owns the waveform, preview and final insertion.
        local.onChange = { [weak self] in self?.updateDictation() }
        local.onLevel = { [weak self] level in self?.screen?.push(level: level) }
        local.onEnd = { [weak self] ending in self?.finishLocal(ending) }
        local.documentContext = { [weak self] in
            guard let self, self.localInsertion, let draft = self.draft else { return DocumentContext(before: nil, after: nil) }
            return draft.context
        }
        local.canPreview = { [weak self] in self?.canPreviewField == true }
        local.onPreview = { [weak self] text, beforeCleanup in self?.showDraft(text, beforeCleanup: beforeCleanup) }
        local.keyboardAppeared(in: view) { [weak self] in self?.typingRecently == true }
        let allowed = fullAccess && !secureField && SharedModels.microphoneAllowed
        let hidden = local.returnToRecording(in: view, allowed: allowed)
        if allowed, local.phase == .recording || local.phase == .starting {
            resumeDraft(from: hidden?.document)
        }
        refreshFieldOffers()
        pendingResume = allowed && !local.isActive ? hidden : nil
        openStore()
        // What dictation still needs set up shows as the keyboard appears, before a tap on Talk
        // leaves for TalkMate.
        if let setup = blocker, setup.setup != nil { bar.flash(setup.message, seconds: 5, setupHint: true) }
        poll?.cancel()
        poll = Task { [weak self] in
            // The first poll needs the store, which dictation reads the settings from.
            await self?.storeOpening?.value
            while !Task.isCancelled {
                await self?.reconcile()
                let active = self?.dictationActive == true || self?.local.phase != nil
                    || self?.localText != nil || self?.pendingResume != nil
                let interval: Duration = active ? .milliseconds(150) : .seconds(1)
                do { try await Task.sleep(for: interval) } catch { break }
            }
        }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Eliminate edge-key touch delay caused by system gesture recognizers on the keyboard window.
        view.window?.gestureRecognizers?.forEach { $0.delaysTouchesBegan = false }
        scheduleLaunchWork()
        if fullAccess {
            KeyboardPreferences.markKeyboardReady()
            local.keyboardDidAppear(in: view)
        }
        if #available(iOS 27, *), traitCollection.userInterfaceIdiom == .phone, !needsInputModeSwitchKey {
            frameReader = KeyboardFrameReader()
            if frameReader == nil, systemTopSpace != 0 {
                systemTopSpace = 0
                view.setNeedsLayout()
            }
            checkKeyboardFrame()
        }
    }

    /// A pause long enough to distinguish an idle keyboard from two consecutive taps.
    private var typingRecently: Bool {
        isDeleting || swipeTask != nil || !keys.idle(for: .milliseconds(400))
    }

    private var canWarmUp: Bool {
        isVisible && !typingRecently && pendingStart == nil && pendingResume == nil && !dictationActive && !local.isActive
    }

    private func scheduleLaunchWork() {
        launchWork.forEach { $0.cancel() }
        // Ask early for names and text replacements, which even the first Space may need.
        requestLexiconIfNeeded()
        let dictionaryWork = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            while self?.canWarmUp == false {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            if self.settings.contains(.predictiveText) || self.settings.contains(.autocorrect) {
                self.dictionary.warmUp()
            }
            if self.family == .phone, self.settings.contains(.slideToType) {
                await self.assistant.prepareSwipe()
            }
        }
        let optionalPrewarm = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            await self?.storeOpening?.value
            guard let self, !Task.isCancelled, self.isVisible else { return }
            self.mayPrepareDictation = true
            self.prepareIfIdle()
        }
        launchWork = [dictionaryWork, optionalPrewarm]
        if traitCollection.userInterfaceIdiom == .phone, !needsInputModeSwitchKey {
            launchWork.append(Task { [weak self] in
                // Refreshing the keyboard list also prepares Apple's cursor glide
                // in the system strip. This side effect is undocumented.
                // https://patina.waszabi.com/blog/native-cursor-glide/
                for index in 0..<3 {
                    // The first signal can be ignored. Space the rest to avoid coalescing.
                    if index > 0 {
                        do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                    }
                    guard !Task.isCancelled, self?.isVisible == true,
                          notify_post("AppleKeyboardsPreferencesChangedNotification") == NOTIFY_STATUS_OK else { return }
                }
            })
        }
    }

    /// Both the launch timer and later polls must respect typing that began in the meantime.
    private func prepareIfIdle() {
        guard mayPrepareDictation, canWarmUp else { return }
        if fullAccess, let store, local.available {
            local.prepare(host: view, store: store)
        }
        if usesLingoboard { Task { [lingoboard] in await lingoboard.warmUp() } }
        reconcileNeuralLM()
    }

    private func requestLexiconIfNeeded() {
        guard !didRequestLexicon else { return }
        didRequestLexicon = true
        // UIKit replies on a background queue, so the closure must not inherit main-actor isolation.
        // UILexicon's properties are main-actor isolated, so read them there.
        requestSupplementaryLexicon { @Sendable [dictionary] lexicon in
            Task { @MainActor in
                dictionary.setLexicon(lexicon.entries.map { (input: $0.userInput, text: $0.documentText) })
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        cancelWriting()
        filterMenu?.removeFromSuperview()
        bar.closeOptions()
        cancelReturnSelection()
        stopReturnSelection()
        finishReturnMark()
        cancelDraft(deferIfAwaitingSelection: false)
        isVisible = false
        frameCheck?.cancel()
        frameReader = nil
        mayPrepareDictation = false
        launchWork.forEach { $0.cancel() }
        launchWork = []
        neuralPrefetchDebounce?.cancel()
        neuralPrefetchDebounce = nil
        neuralLM.setBoundaryObserver(nil)
        neuralLM.clearPrefetch()
        suspendLingoboard()
        touchLearningTask?.cancel()
        touchLearningTask = nil
        storeOpening?.cancel()
        keyboardSync?.cancel()
        // A finished dictation cannot insert after dismissal. An ongoing hands-free one
        // gets a new insertion point only when the keyboard returns.
        let originalDocument = localInsertion ? dictationDocument : nil
        localInsertion = false
        if localText != nil { KeyboardDictationLog.write("not inserted: the keyboard went away") }
        localText = nil
        pendingResume = nil
        local.keyboardWillHide(in: view, document: originalDocument)
        // A Done Button tap held for the microphone to start would otherwise fire, and insert, when the keyboard returns.
        stopWhenRecording = false
        pendingStart?.cancel(); pendingStart = nil
        // A message from the previous field doesn't follow the keyboard.
        screenMessage = nil
        poll?.cancel(); poll = nil
        optionsScreenModel.close()
        talkPressedAt = nil; talkStartedOnPress = false
        cancelPendingSwipe()
        clearSuggestions()
        hideUndo()
        hideAllowPasteNotice()
        bar.showsAutoFillHint = false
        bar.clipboardOffer = nil
        keptShortcutAt = nil
        revert = nil
        retroactiveState = .init()
        finishedWord = nil
        deleteSwipe = nil
        swipedWord = nil
        observeDictation()
        learn(from: dictationWatch.finish())
        dictionary.endSession()
        dictionary.touch?.save()
        emojiTask?.cancel()
        keys.cancelTouches()
        keys.tearDownHaptics()
        closeEmoji()
        endDeleting()
    }
    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        // Turning the screen moves every key, so a key held through it could no longer be released.
        // The keyboard's own height changes leave the keys in place.
        guard size.width != view.bounds.width else { return }
        checkKeyboardFrame()
        keys.cancelTouches()
        wordTaps = []
    }
    override func textWillChange(_ textInput: (any UITextInput)?) {
        super.textWillChange(textInput)
        draft?.noteHostWillChange(isSelection: false)
    }
    override func selectionWillChange(_ textInput: (any UITextInput)?) {
        super.selectionWillChange(textInput)
        draft?.noteHostWillChange(isSelection: true)
    }
    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        finalOnly = nil
        handleDraftHostChange(isSelection: false)
        observeDictation()
        // Changes before the keyboard appears, or during a trackpad drag, need no handling here.
        guard isVisible, !keys.isDraggingCursor, returnSelection == nil else { return }
        clearDismissedReturnMark()
        syncFieldType()
        dictionary.checkPendingEdits(in: retroactiveProxySnapshot())
        updateShift()
        if !isDeleting { rebuildKeys() }
        if let pendingSwipeAnchor, pendingSwipeAnchor != typingAnchor() { cancelPendingSwipe() }
        dictionary.touch?.learner.hostChanged(before: textDocumentProxy.documentContextBeforeInput)
        if let swipedWord, textDocumentProxy.documentContextBeforeInput?.hasSuffix(swipedWord.word) != true { self.swipedWord = nil }
        reconcileUndo()
        refreshFieldOffers()
        syncNeuralTypingLM(debounced: true)
        if replacement?.anchor != typingAnchor() { refreshSuggestions() }
        dismissRetryIfFieldChanged()
    }
    override func selectionDidChange(_ textInput: (any UITextInput)?) {
        super.selectionDidChange(textInput)
        finalOnly = nil
        handleDraftHostChange(isSelection: true)
        lastDictation?.noteCursorMovement()
        observeDictation()
        // While the trackpad moves the cursor, the end of the drag updates everything once.
        guard isVisible, !keys.isDraggingCursor, returnSelection == nil else { return }
        clearDismissedReturnMark()
        dismissRetryIfFieldChanged()
        syncFieldType()
        cancelPendingSwipe()
        if revert?.anchor != typingAnchor() { revert = nil }
        reconcileRetroactiveSelection()
        reconcileUndo()
        if let swipedWord, textDocumentProxy.documentContextBeforeInput?.hasSuffix(swipedWord.word) != true { self.swipedWord = nil }
        dictionary.touch?.learner.hostChanged(before: textDocumentProxy.documentContextBeforeInput)
        refreshFieldOffers()
        syncNeuralTypingLM(debounced: true)
        refreshSuggestions()
    }

    // MARK: Dictation

    private func context() -> DocumentContext {
        .init(before: textDocumentProxy.documentContextBeforeInput,
              after: textDocumentProxy.documentContextAfterInput,
              selection: textDocumentProxy.selectedText)
    }
    /// A press on Talk at least this long is hold-to-talk: lifting the finger stops the dictation.
    private static let holdToTalk: TimeInterval = 0.4
    /// When the finger landed on Talk, and whether that press tried to start a dictation.
    private var talkPressedAt: Date?
    private var talkStartedOnPress = false

    /// A press on a ready Talk starts dictating at once, so holding it loses none of the first words.
    private func talkDown() {
        cancelWriting()
        cancelReturnSelection()
        bar.closeOptions()
        talkPressedAt = Date()
        talkStartedOnPress = false
        guard dictationState.mode == .ready, dictationState.talkActs, !dictationActive else { return }
        // Set even if the start is dropped, so lifting the finger never starts one hands-free.
        talkStartedOnPress = true
        tapDictation()
    }

    /// A quick tap leaves the dictation it started running hands-free, until the next tap; a hold
    /// stops it as the finger lifts. Otherwise the tap does what Talk shows: say why it cannot
    /// dictate, or stop.
    private func talkUp(inside: Bool) {
        let held = talkPressedAt.map { Date().timeIntervalSince($0) >= Self.holdToTalk } ?? false
        talkPressedAt = nil
        if talkStartedOnPress {
            talkStartedOnPress = false
            // A hold that ends before the computer answered never starts recording.
            if held || !inside {
                if let pendingStart { pendingStart.cancel(); self.pendingStart = nil; updateDictation() }
                else { stopDictation() }
            } else {
                local.setHandsFree(true, in: view)
            }
            return
        }
        guard inside else { return }
        if dictationState.talkActs { tapDictation() }
    }

    /// Stops the dictation in progress, or as soon as the microphone is recording.
    private func stopDictation() {
        guard dictationActive else { return }
        if dictationState.phase == .recording { local.stop() }
        else if dictationState.phase == .starting {
            local.setHandsFree(false, in: view)
            stopWhenRecording = true
        }
    }

    /// The Dictation Screen's Cancel: back to the keys, throwing away a dictation in progress.
    private func cancelDictation() {
        cancelDraft()
        screenMessage = nil
        sendsDictation = false
        if let pendingStart { pendingStart.cancel(); self.pendingStart = nil }
        if let pending = localText {
            KeyboardDictationLog.write("cancelled before it went in")
            if let store {
                Task { await KeyboardDictation.discardIfNew(pending.id, isRetry: pending.isRetry, store: store, recordings: .shared) }
            }
            localText = nil
            updateDictation()
        }
        else if local.phase != nil { localInsertion = false; local.cancel() }
        local.discardKept()
        updateDictation()
    }

    /// The Dictation Screen's button over Talk: Done, Retry with the same recording, Talk to try
    /// again, or Open at a setup step.
    private func screenAction() {
        if dictationActive { return tapDictation() }
        guard let message = screenMessage else { return }
        screenMessage = nil
        if let setup = message.setup {
            ContainingAppOpener.open(setup.url, from: self)
            updateDictation()
        } else if screen?.content?.action == .replay {
            // The field can change between showing Retry and the tap. Never
            // start the microphone in response to a tap on Retry.
            guard retriesRecording else { cancelDictation(); return }
            lastReason = nil
            neuralLM.yieldForDictation()
            suspendLingoboard()
            beginDraft()
            local.retry()
            updateDictation()
        } else {
            local.discardKept()
            tapDictation()
        }
    }

    /// Whether the Dictation Screen's Retry transcribes the last recording again: kept after the
    /// speech model failed on it, and still in the field it was made in.
    private var retriesRecording: Bool {
        guard localInsertion, local.canRetry, let document = documentID else { return false }
        return document == dictationDocument
    }

    private func dismissRetryIfFieldChanged() {
        if local.canRetry, !retriesRecording { cancelDictation() }
    }

    /// Why Talk cannot dictate now, or nil when it can.
    private var blocker: DictationBlocker? {
        guard fullAccess else { return .fullAccess }
        return storeFailed ? .failed : local.blocker
    }

    /// The dictation ended. Its text goes in at the cursor once no key is held.
    private func finishLocal(_ ending: KeyboardDictation.Ending) {
        switch ending {
        case .text(let text, let spoken, let id, let isRetry, let saved):
            if localInsertion, isVisible { localText = (text, spoken, id, isRetry, saved); deliverLocal() }
            else {
                cancelDraft()
                KeyboardDictationLog.write("not inserted: no confirmed field")
                UIAccessibility.post(notification: .announcement, argument: Self.historyMessage(saved))
            }
        case .message(let text):
            cancelDraft()
            flash(text)
            KeyboardPreferences.talkFailedAt = Date()
        case .blocked(let reason):
            cancelDraft()
            // The Dictation Screen says so until the next tap, while the keyboard is still where the
            // dictation began; the bar says so too once the keys are back, or instead.
            if isVisible, dictationAppearance == appearances {
                if local.canRetry, !retriesRecording { local.discardKept() }
                screenMessage = reason
            }
            // A recording kept for Retry lives only while the Dictation Screen offers it.
            else { local.discardKept() }
            KeyboardPreferences.talkFailedAt = Date()
            if reason.setup == nil { lastReason = reason }
        case .cancelled:
            if draft != nil { cancelDraft() }
        }
        updateDictation()
    }

    // Keep sensitive and structured fields on final-only delivery. Do not
    // read their text, learn from them, or send an unconfirmed insertion.
    private var finalOnlyField: FinalOnlyField {
        let proxy = textDocumentProxy
        return FinalOnlyField(document: documentID, proxy: ObjectIdentifier(proxy), hasText: proxy.hasText,
                              contentType: proxy.textContentType ?? nil, keyboardType: proxy.keyboardType,
                              returnKeyType: proxy.returnKeyType, secure: secureField)
    }

    // Read the current proxy traits, even before syncFieldType runs. Only
    // ordinary prose fields qualify. New autofill types stay final-only.
    static func allowsDraft(keyboard: UIKeyboardType?, returnKey: UIReturnKeyType?,
                            content: UITextContentType?, secure: Bool) -> Bool {
        guard !secure, content?.rawValue.isEmpty != false else { return false }
        switch keyboard {
        case .default, .asciiCapable, .twitter: break
        default: return false
        }
        switch returnKey {
        case .search, .google, .yahoo: return false
        default: return true
        }
    }

    private var allowsDraft: Bool {
        let proxy = textDocumentProxy
        return Self.allowsDraft(keyboard: proxy.keyboardType, returnKey: proxy.returnKeyType,
                                content: proxy.textContentType ?? nil, secure: secureField)
    }

    private var draftField: DictationDraft.Field? {
        guard isVisible, allowsDraft, let documentID, !nonMarkingDocuments.contains(documentID) else { return nil }
        return .init(document: documentID, before: textDocumentProxy.documentContextBeforeInput,
                     selection: textDocumentProxy.selectedText, after: textDocumentProxy.documentContextAfterInput)
    }

    /// Whether live preview is on and allowed for this dictation, even while a recent
    /// `setMarkedText` call is still settling through UIKit.
    private var canPreviewField: Bool {
        guard KeyboardPreferences.liveTranscription, localInsertion, allowsDraft, !pendingCancelDraft, let draft, draft.active else { return false }
        let field = draft.original
        return draft.marked || !textDocumentProxy.hasText || !field.before.isEmpty || !field.after.isEmpty || !field.selection.isEmpty
    }

    private var canPreview: Bool {
        canPreviewField && draft?.pending == false
    }

    private func beginDraft() {
        settling?.cancel()
        settling = nil
        pendingCancelDraft = false
        localInsertion = true
        dictationDocument = documentID
        learn(from: dictationWatch.finish())
        draft = draftField.map(DictationDraft.init)
        finalOnly = draft == nil ? finalOnlyField : nil
        draftStarted = ProcessInfo.processInfo.systemUptime
        firstDraftConfirmed = false
    }

    private func resumeDraft(from document: UUID?) {
        sendsDictation = false
        screenMessage = nil
        beginDraft()
        // A different field must not receive live words or an automatic insertion on timeout.
        // Done or Send explicitly confirms this new destination.
        localInsertion = document != nil && document == documentID
        dictationAppearance = appearances
        updateDictation()
    }

    private var elapsedMilliseconds: UInt64 {
        UInt64((ProcessInfo.processInfo.systemUptime - draftStarted) * 1000)
    }

    private func recordNonMarkingIfNeeded(_ draft: DictationDraft) {
        if draft.hostRejectedMarking {
            if nonMarkingDocuments.count >= 32 { nonMarkingDocuments.removeAll() }
            nonMarkingDocuments.insert(draft.original.document)
        }
    }

    private func advanceDraftCaretIfNeeded(_ draft: DictationDraft, in field: DictationDraft.Field?) {
        guard !keysHeld, let write = draft.advanceCaret(in: field) else { return }
        markDeadline = .now + .milliseconds(300)
        textDocumentProxy.setMarkedText(write.text, selectedRange: write.selectedRange)
    }

    private func handleDraftHostChange(isSelection: Bool) {
        guard let draft else { return }
        let field = draftField
        let ok = draft.noteHostChange(isSelection: isSelection, in: field)
        recordNonMarkingIfNeeded(draft)
        if pendingCancelDraft {
            if !draft.awaitingSelectionClose() { cancelDraft(deferIfAwaitingSelection: false) }
            return
        }
        guard ok, draft.marked else {
            if !draft.active, localText != nil { deliverLocal() }
            return
        }
        if !firstDraftConfirmed {
            firstDraftConfirmed = true
            KeyboardDictationLog.write("first draft confirmed at \(elapsedMilliseconds) ms")
        }
        if localText != nil {
            deliverLocal()
        } else {
            advanceDraftCaretIfNeeded(draft, in: field)
        }
    }

    private func checkDraft() {
        guard let draft else { return }
        if pendingCancelDraft {
            if !draft.awaitingSelectionClose() { cancelDraft(deferIfAwaitingSelection: false) }
            return
        }
        let field = draftField
        let ok = draft.verify(field)
        recordNonMarkingIfNeeded(draft)
        guard ok, draft.marked else { return }
        if !firstDraftConfirmed {
            firstDraftConfirmed = true
            KeyboardDictationLog.write("first draft confirmed at \(elapsedMilliseconds) ms")
        }
        if localText == nil { advanceDraftCaretIfNeeded(draft, in: field) }
    }

    private func showDraft(_ text: String, beforeCleanup: Bool) {
        guard !pendingCancelDraft, let draft else { return }
        let field = draftField
        let verified = draft.verify(field)
        recordNonMarkingIfNeeded(draft)
        if verified, draft.marked, !firstDraftConfirmed {
            firstDraftConfirmed = true
            KeyboardDictationLog.write("first draft confirmed at \(elapsedMilliseconds) ms")
        }
        guard canPreview, !keysHeld else { return }
        if let write = draft.preview(text, milliseconds: beforeCleanup ? nil : elapsedMilliseconds, in: field) {
            markDeadline = .now + .milliseconds(300)
            textDocumentProxy.setMarkedText(write.text, selectedRange: write.selectedRange)
        } else {
            advanceDraftCaretIfNeeded(draft, in: field)
        }
    }

    private func cancelDraft(deferIfAwaitingSelection: Bool = true) {
        settling?.cancel()
        settling = nil
        finalOnly = nil
        guard let draft else {
            pendingCancelDraft = false
            return
        }
        if deferIfAwaitingSelection, isVisible, draft.awaitingSelectionClose() {
            pendingCancelDraft = true
            settling = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled, let self, self.pendingCancelDraft else { return }
                self.cancelDraft(deferIfAwaitingSelection: false)
            }
            return
        }
        pendingCancelDraft = false
        self.draft = nil
        guard let original = draft.cancel(in: draftField) else { return }
        textDocumentProxy.setMarkedText(original, selectedRange: NSRange(location: 0, length: original.utf16.count))
        textDocumentProxy.unmarkText()
    }

    private func deliverLocal() {
        guard let pending = localText, isVisible, !keysHeld, !pendingCancelDraft else { return }
        if let draft {
            let verified = draft.verify(draftField)
            recordNonMarkingIfNeeded(draft)
            if draft.awaitingSelectionClose() {
                settling?.cancel()
                settling = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(30))
                    guard !Task.isCancelled, let self, self.isVisible else { return }
                    self.deliverLocal()
                }
                return
            }
            if !verified, draft.pending {
                // The normal keyboard poll will retry without issuing another mark.
                guard ContinuousClock.now >= markDeadline else { return }
                draft.retirePendingMark(in: draftField)
            }
        }
        settling?.cancel()
        settling = nil
        localText = nil
        let draft = self.draft
        self.draft = nil
        let send = sendsDictation || KeyboardPreferences.autoSend
        sendsDictation = false
        if draft == nil {
            let target = finalOnly
            finalOnly = nil
            guard let target, target == finalOnlyField else { return keepInHistory(pending.saved) }
            let field = KeyboardFieldRouting.route(for: target.keyboardType).field
            guard let text = InsertionFormatter.finalOnly(pending.text, spoken: pending.spoken, field: field) else {
                updateDictation()
                flash("Couldn't read a number. Try again.")
                return
            }
            KeyboardPreferences.insertedDictation = pending.id
            textDocumentProxy.insertText(text)
            if !text.isEmpty { local.fieldVisible(.final, id: pending.id) }
            KeyboardPreferences.recordCompletedDictation()
            updateDictation()
            UIAccessibility.post(notification: .announcement, argument: "Inserted")
            return
        }
        guard let draft else { return keepInHistory(pending.saved) }
        let verified = draft.verify(draftField)
        recordNonMarkingIfNeeded(draft)
        guard verified,
              let formatted = insertDictation(pending.text, id: pending.id, draft: draft) else { return keepInHistory(pending.saved) }
        if let first = draft.firstConfirmedAt {
            local.fieldVisible(.draft, id: pending.id, at: first)
        }
        confirmInsertion(formatted, id: pending.id, draft: draft, send: send, saved: pending.saved, deadline: .now + .milliseconds(300))
    }

    private func confirmInsertion(_ text: String, id: UUID, draft: DictationDraft, send: Bool, saved: Bool, deadline: ContinuousClock.Instant) {
        let field = draftField
        if draft.awaitingCommit(for: text, in: field), ContinuousClock.now < deadline {
            settling = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(20))
                guard !Task.isCancelled, let self, self.isVisible else { return }
                self.confirmInsertion(text, id: id, draft: draft, send: send, saved: saved, deadline: deadline)
            }
            return
        }
        settling = nil
        let confirmed = draft.confirms(text, in: field)
        if confirmed {
            local.fieldVisible(.final, id: id)
            KeyboardDictationLog.write("final insertion confirmed at \(elapsedMilliseconds) ms")
        }
        if draft.marked, !confirmed { return keepInHistory(saved) }
        if confirmed { trackInsertion(text, draft: draft) }
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            KeyboardPreferences.recordCompletedDictation()
            if send, returnSends, confirmed, !keysHeld, draft.confirms(text, in: draftField, requireWholeText: true) {
                hideUndo()
                textDocumentProxy.insertText("\n")
            }
        }
        updateDictation()
        UIAccessibility.post(notification: .announcement, argument: "Inserted")
    }

    static func historyMessage(_ saved: Bool) -> String {
        saved ? "Saved in History" : "Couldn't save to History"
    }

    private func keepInHistory(_ saved: Bool) {
        sendsDictation = false
        updateDictation()
        flash(Self.historyMessage(saved))
    }

    /// Puts a finished dictation in at the cursor, watches it for Learn how I type, and offers
    /// one-tap Undo dictation in the Keyboard Bar for 12 seconds.
    private func insertDictation(_ text: String, id: UUID, draft: DictationDraft) -> String? {
        cancelPendingSwipe()
        dictionary.interruptTyping()
        wordTaps = []
        hideUndo()
        hideAllowPasteNotice()
        revert = nil
        retroactiveState.cursorMoved()
        finishedWord = nil
        let formatted = InsertionFormatter.format(text, context: draft.context)
        guard draft.finish(in: draftField) else { return nil }
        // Setup needs the id immediately before the field changes.
        KeyboardPreferences.insertedDictation = id
        if draft.marked {
            if !draft.matchesFinalMarked(formatted) {
                textDocumentProxy.setMarkedText(formatted, selectedRange: NSRange(location: formatted.utf16.count, length: 0))
            }
            textDocumentProxy.unmarkText()
        } else {
            textDocumentProxy.insertText(formatted)
        }
        return formatted
    }

    func trackInsertion(_ formatted: String, draft: DictationDraft) {
        let before = draft.original.before
        let after = draft.original.after
        if dictionary.learnEnabled, fieldLearns {
            learn(from: dictationWatch.willInsert(
                formatted, document: draft.original.document, before: before, after: after, now: ProcessInfo.processInfo.systemUptime
            ))
        }
        if !formatted.isEmpty {
            lastDictation = DictationUndo(
                text: formatted,
                before: before,
                after: after,
                documentID: draft.original.document
            )
            bar.undoState = .dictation
            undoHideTask?.cancel()
            undoHideTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled else { return }
                self?.clearUndo()
            }
        }
        refreshFieldOffers()
        syncNeuralTypingLM()
        refreshSuggestions()
    }

    private func cancelWriting() {
        guard let writingTask else { return }
        writingTask.cancel()
        finishWriting()
    }

    private func finishWriting() {
        writingTask = nil
        reconcileUndo()
        bar.undoState = lastDictation.map { _ in writingOriginal == nil ? .dictation : .writing }
    }

    private func write(_ action: WritingAction) {
        cancelWriting()
        guard fullAccess else { bar.flash("Turn on Full Access for writing tools"); return }
        guard isVisible, !secureField, !dictationActive, let documentID else {
            bar.flash("Can’t edit this field")
            return
        }
        let anchor = typingAnchor()
        let target: WritingTarget
        do {
            target = try WritingTarget(document: documentID, before: anchor.before ?? "",
                                       selection: anchor.selection ?? "", after: anchor.after ?? "")
        } catch {
            bar.flash((error as? WritingTarget.Failure)?.rawValue ?? "Can’t edit this field")
            return
        }
        bar.undoState = .processing(action.label)
        writingTask = Task { [weak self, generateWriting] in
            do {
                let reply = try await generateWriting(target.text, action.instructions)
                guard let self, !Task.isCancelled else { return }
                finishWriting()
                guard isVisible, fullAccess, !secureField, !dictationActive, !optionsScreenOpen, !emojiOpen,
                      typingAnchor() == anchor else {
                    bar.flash("Text changed. Try again.")
                    return
                }
                guard let output = target.replacement(reply) else {
                    bar.flash("Couldn’t edit the text. Try again.")
                    return
                }
                guard output != target.text else { bar.flash("No changes needed"); return }
                applyWriting(output, to: target, action: action)
            } catch {
                guard let self, !Task.isCancelled else { return }
                finishWriting()
                bar.flash("Couldn’t edit the text. Try again.")
            }
        }
    }

    private func applyWriting(_ output: String, to target: WritingTarget, action: WritingAction) {
        clearUndo()
        cancelPendingSwipe()
        clearSuggestions()
        dictationWatch.cancel()
        revert = nil
        retroactiveState.cursorMoved()
        finishedWord = nil
        wordTaps = []
        swipedWord = nil
        dictionary.touch?.learner.forget()
        returnMark = nil
        for _ in 0..<target.deleteCount { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(output)
        lastDictation = DictationUndo(text: output, before: target.before, after: target.after, documentID: target.document)
        writingOriginal = target.text
        bar.undoState = .writing
        if case .translate(let language) = action {
            bar.lastTranslation = language
            let store = KeyboardPreferences.store
            let key = "keyboard.translationRecents"
            let previous = store?.stringArray(forKey: key) ?? []
            store?.set(Array(([language] + previous.filter { $0 != language }).prefix(3)), forKey: key)
        }
        updateShift()
        rebuildKeys()
        refreshSuggestions()
        UIAccessibility.post(notification: .announcement, argument: "Text updated. Undo available.")
    }

    private func undoDictation() {
        guard let undo = lastDictation else { return }
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        let after = textDocumentProxy.documentContextAfterInput ?? ""
        if let plan = undo.resolvePlan(
            before: before,
            after: after,
            selected: textDocumentProxy.selectedText,
            documentID: documentID
        ) {
            if plan.toEnd != 0 { textDocumentProxy.adjustTextPosition(byCharacterOffset: plan.toEnd) }
            for _ in 0..<plan.delete { textDocumentProxy.deleteBackward() }
            if let writingOriginal { textDocumentProxy.insertText(writingOriginal) }
            if plan.back != 0 { textDocumentProxy.adjustTextPosition(byCharacterOffset: plan.back) }
            dictationWatch.cancel()
            UIAccessibility.post(notification: .announcement, argument: "Undone")
        }
        hideUndo()
        revert = nil
        retroactiveState.cursorMoved()
        finishedWord = nil
        wordTaps = []
        swipedWord = nil
        dictionary.touch?.learner.forget()
        updateShift()
        rebuildKeys()
        refreshFieldOffers()
        refreshSuggestions()
    }

    private func hideUndo() {
        writingTask?.cancel()
        writingTask = nil
        clearUndo()
    }

    private func clearUndo() {
        if writingOriginal != nil {
            writingOriginal = nil
            bar.lastTranslation = nil
        }
        undoHideTask?.cancel()
        undoHideTask = nil
        lastDictation = nil
        if writingTask == nil { bar.undoState = nil }
    }

    private func reconcileUndo() {
        guard let undo = lastDictation else { return }
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        let after = textDocumentProxy.documentContextAfterInput ?? ""
        if undo.resolvePlan(
            before: before,
            after: after,
            selected: textDocumentProxy.selectedText,
            documentID: documentID
        ) == nil {
            clearUndo()
        }
    }

    /// The Talk Button starts dictation, and the Dictation Screen's Done Button stops it. When Talk
    /// cannot dictate, the Dictation Screen says why, and its button over Talk opens TalkMate at the
    /// setup step or tries again.
    private func tapDictation(computerAsked: Bool = false) {
        if dictationActive {
            guard settled else { return }
            if dictationState.phase == .recording || dictationState.phase == .starting {
                localInsertion = true
            }
            stopDictation()
            return
        }
        abandonResume()
        lastReason = nil
        screenMessage = nil
        // Room this device lacks matters only with the Connected Computer, which may be back, or
        // gone since it last answered: it is asked now, before the microphone starts.
        guard pendingStart == nil else { return }
        guard !local.retranscribing else { flash("Still transcribing. Try again in a moment."); return }
        // A cold first press can beat storage opening. Keep it cancellable, just like
        // a press waiting on the Connected Computer, without waiting for idle preparation.
        let canStart = fullAccess && blocker?.setup == nil
        let opening = canStart && store == nil && !storeFailed ? storeOpening : nil
        let askComputer = canStart && !computerAsked && local.needsComputer
        if opening != nil || askComputer {
            pendingStart = Task { [weak self, local] in
                if askComputer { await local.refreshComputer(fresh: true) }
                await opening?.value
                guard let self, !Task.isCancelled else { return }
                self.pendingStart = nil
                if self.isVisible { self.tapDictation(computerAsked: true) } else { self.updateDictation() }
            }
            updateDictation()
            return
        }
        // The bar already says what stopped Talk; this tap tries again.
        if let blocker, blocker.setup == nil {
            local.tryAgain()
            if storeFailed { openStore() }
        }
        if let blocker {
            screenMessage = blocker
            KeyboardPreferences.talkFailedAt = Date()
            updateDictation()
            return
        }
        guard let store, localText == nil else { return }
        neuralLM.yieldForDictation()
        suspendLingoboard()
        sendsDictation = false
        beginDraft()
        dictationAppearance = appearances
        local.start(host: view, store: store, handsFree: !talkStartedOnPress)
    }

    /// A message in place of the suggestions, which VoiceOver reads out too. A long one, or one
    /// shown as the keyboard appears, stays longer.
    private func flash(_ text: String, long: Bool = false) {
        bar.flash(text, seconds: long || text.count > 40 ? 5 : 2.5)
    }

    private func abandonResume() {
        guard let pendingResume else { return }
        DictationRecordings.shared?.discardHidden(pendingResume)
        self.pendingResume = nil
    }

    /// The old process can hold the file briefly after the new keyboard appears. Retry
    /// on the existing poll until the user starts another action or the window closes.
    private func resumeIfReady() {
        guard let hidden = pendingResume else { return }
        guard hidden.canResume(at: Date()), fullAccess, !secureField, SharedModels.microphoneAllowed,
              !typingRecently, !optionsScreenOpen, !emojiOpen, pendingStart == nil, localText == nil,
              !local.isActive else { abandonResume(); return }
        guard let store else { return }
        local.start(host: view, store: store, handsFree: true, continuing: hidden)
        if local.phase == .starting {
            pendingResume = nil
            resumeDraft(from: hidden.document)
        }
    }

    private func reconcile() async {
        guard isVisible else { return }
        resumeIfReady()
        // Fields can change without another appearance. Also catch a measurement deferred
        // during typing, dictation or search on the existing idle poll.
        refreshKeyboardFrame()
        local.restoreActivePage(in: view)
        checkDraft()
        observeDictation()
        deliverLocal()
        if fieldIsEmpty || bar.showsAutoFillHint { refreshFieldOffers() }
        if !dictationActive { captureSharedClipboard() }
        prepareIfIdle()
        updateDictation()
    }

    /// Renders the dictation into the bar and its Talk button.
    private func updateDictation() {
        let localPhase = local.phase
        let blocker = blocker
        let mode: DictationButtonState.Mode
        if let localPhase { mode = localPhase == .recording ? .recording : .working }
        else if localText != nil { mode = .working }
        else { mode = blocker == nil ? .ready : .blocked }
        let wasActive = dictationActive
        // Publishing an unchanged value would redraw the Talk button on every poll.
        if dictationState.mode != mode { dictationState.mode = mode }
        let blockedLabel = blocker?.message
        if dictationState.blockedLabel != blockedLabel { dictationState.blockedLabel = blockedLabel }
        // What stopped Talk in the keyboard (memory, storage, a failed or stopped speech model) stays
        // in the bar until a dictation starts, so the next tap is a known retry. Setup steps show as
        // the keyboard appears instead: they would hide the suggestions until set up.
        // The poll after memory or storage frees up keeps it, as the next tap still tries again.
        if localPhase == nil, let lastReason { bar.notice = lastReason.message }
        else if mode == .blocked, let blocker { bar.notice = blocker.setup == nil ? blocker.message : nil }
        else if localPhase != nil { bar.notice = nil }
        // The keyboard's text waiting to go in has finished processing.
        let phase: DictationButtonState.Phase? = localPhase ?? (localText != nil ? .cleaning : nil)
        if dictationState.phase != phase { dictationState.phase = phase }
        // Setup's coaching beside the keyboard follows the dictation.
        KeyboardPreferences.dictationStage = switch phase {
        case .starting?, .recording?: .recording
        case .transcribing?, .cleaning?: .processing
        case nil: nil
        }
        // Setup takes a stage no longer renewed as left by a keyboard that is gone.
        if phase != nil, isVisible, Date().timeIntervalSince(stageRenewed) >= 1 {
            stageRenewed = Date()
            KeyboardPreferences.dictationStageSeen = stageRenewed
        }
        updateScreen(phase)
        if !wasActive, dictationActive {
            cancelReturnSelection()
            activeSince = Date()
            neuralLM.yieldForDictation()
            suspendLingoboard()
            hideUndo()
            hideAllowPasteNotice()
            bar.showsAutoFillHint = false
            bar.clipboardOffer = nil
            bar.dictationStarted()
            // An open Options Screen or emoji keyboard hides the Talk and Cancel Buttons, so a dictation closes it.
            if optionsScreenOpen { closeOptionsScreen() }
            if emojiOpen { closeEmoji() }
            clearSuggestions()
            if family != .phone { rebuildKeys() }
        } else if wasActive, !dictationActive {
            stopWhenRecording = false
            reconcileNeuralLM()
            refreshFieldOffers()
            syncNeuralTypingLM(debounced: true)
            refreshSuggestions()
            // A field change during dictation may have rebuilt the hidden
            // keyboard, including the iPhone's Return key.
            rebuildKeys()
        } else if !dictationActive {
            reconcileNeuralLM()
        }
        if stopWhenRecording, phase == .recording {
            stopWhenRecording = false
            local.stop()
        }
    }

    private func ensureScreen() -> DictationScreenView {
        if let screen { return screen }
        let created = DictationScreenView()
        created.leftHanded = bar.leftHanded
        created.onCancel = { [weak self] in self?.cancelDictation() }
        created.onAction = { [weak self] in self?.screenAction() }
        created.onSend = { [weak self] in
            // As the Done Button: a tap in the first moment is ignored, and must not mark a later Done as a send.
            guard let self, self.dictationState.phase == .recording, self.settled else { return }
            self.sendsDictation = true
            self.tapDictation()
        }
        created.onPress = { [weak self] in self?.keys.feedback() }
        created.globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        created.translatesAutoresizingMaskIntoConstraints = false
        created.isHidden = true
        view.addSubview(created)
        NSLayoutConstraint.activate([
            created.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            created.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            created.topAnchor.constraint(equalTo: stack.topAnchor),
            created.bottomAnchor.constraint(equalTo: stack.bottomAnchor)
        ])
        created.globe.isHidden = !needsInputModeSwitchKey
        screen = created
        return created
    }

    /// Shows the Dictation Screen over the keys and the bar while a dictation is active, Talk waits
    /// on the computer, or a message from the last Talk stands. The keys and bar stay under it,
    /// unseen rather than hidden, so a finger holding Talk keeps its touch.
    private func updateScreen(_ phase: DictationButtonState.Phase?) {
        guard phase != nil || pendingStart != nil || screenMessage != nil || screen?.isHidden == false else { return }
        let takeover = local.takeover?.message
        let starting = DictationScreenView.Content(action: .spinner, waveform: .idle, title: "Starting…", detail: nil, dim: true)
        var listening = DictationScreenView.Content(action: .done, waveform: .listening, title: "Listening", detail: local.microphoneName)
        listening.send = returnSends && draft?.active == true
        let content: DictationScreenView.Content? = switch phase {
        case .starting?: takeover.map { .init(action: .spinner, message: $0) } ?? starting
        case .recording?: listening
        case .transcribing?, .cleaning?:
            takeover.map { .init(action: .spinner, waveform: .processing, message: $0) }
                ?? .init(action: .spinner, waveform: .processing, title: "Processing…", detail: nil, dim: true)
        case nil:
            if pendingStart != nil { starting }
            else if let message = screenMessage, message.setup == nil, retriesRecording {
                .init(action: .replay, waveform: .idle, title: message.message, detail: "Retry uses the same recording")
            } else { screenMessage.map { .init(action: $0.setup == nil ? .retry : .open, message: $0.message) } }
        }
        guard let content else {
            guard let screen, !screen.isHidden else { return }
            screen.content = nil
            screen.isHidden = true
            for covered in [bar, keys] as [UIView] {
                covered.alpha = 1
                covered.accessibilityElementsHidden = false
            }
            UIAccessibility.post(notification: .screenChanged, argument: nil)
            return
        }
        let screen = ensureScreen()
        screen.content = content
        guard screen.isHidden else { return }
        screen.isHidden = false
        for covered in [bar, keys] as [UIView] {
            covered.alpha = 0
            covered.accessibilityElementsHidden = true
        }
        UIAccessibility.post(notification: .screenChanged, argument: screen)
    }

    private var dictationActive: Bool { dictationState.mode == .recording || dictationState.mode == .working }
    private var settled: Bool { Date().timeIntervalSince(activeSince) > 0.4 }
    /// A finger on the keys, or a repeating Delete.
    private var keysHeld: Bool { keys.isTouching || isDeleting || returnSelection != nil }

    // MARK: Learning from dictation edits

    /// Follows the dictation being watched to where it is now.
    private func observeDictation() {
        guard dictationWatch.isWatching else { return }
        learn(from: dictationWatch.observe(
            document: documentID, eligible: dictionary.learnEnabled && fieldLearns, now: ProcessInfo.processInfo.systemUptime,
            selecting: returnSelection != nil || textDocumentProxy.selectedText?.isEmpty == false,
            before: textDocumentProxy.documentContextBeforeInput, after: textDocumentProxy.documentContextAfterInput
        ))
    }

    /// The policy's saved state: corrections seen, as word pairs and times. The keyboard's own, never synced.
    private static let vocabularyLearningFile = "vocabulary-suggestions.json"

    /// A dictation the user edited: a word they corrected the same way twice within 30 days joins
    /// Vocabulary, marked learned, and the bar says so.
    private func learn(from edit: DictationEditWatch.Edit?) {
        guard let edit, let store, dictionary.learnEnabled else { return }
        Task { [weak self] in
            guard let settings = try? await store.settings(now: Date()),
                  let correction = VocabularyLearning.correction(in: edit, vocabulary: settings.vocabulary, shortcuts: settings.shortcuts),
                  let url = try? TypingDictionary.learningURL(Self.vocabularyLearningFile) else { return }
            let state = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let due = VocabularyLearning.due(state: state, heard: correction.heard, term: correction.term, now: Date())
            // The pair retires only once the word is saved, so a failed save is tried again next time.
            if due.learn {
                do {
                    try await store.updateSettings { $0.vocabulary = VocabularyLearning.adding(heard: correction.heard, term: correction.term, to: $0.vocabulary) }
                } catch { return }
                self?.flash(correction.newTerm ? "Added “\(correction.term)” to Vocabulary"
                    : "Added “\(correction.heard)” as a misspelling of “\(correction.term)”", long: !correction.newTerm)
            }
            try? due.state.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        neuralLM.handleMemoryWarning()
        lingoboardWarnedAt = Date()
        suspendLingoboard()
        if optionsScreenModel.retranscribing != nil {
            optionsScreenModel.cancelRetranscription()
            optionsScreenModel.notify("Transcription interrupted. Try again.")
        }
        local.handleMemoryWarning()
        dictionary.evictCaches()
        EmojiLibrary.evictShared()
        Task { [assistant] in await assistant.evictCaches() }
        keys.tearDownHaptics()
        if !emojiOpen {
            emojiSectionsTask?.cancel()
            emojiSectionsTask = nil
            emojiSections = nil
            if let picker = emojiPicker {
                stack.removeArrangedSubview(picker)
                picker.removeFromSuperview()
                emojiPicker = nil
                emojiHeight = nil
            }
        }
        if let recents = emojiRecents, recents.isHidden {
            recents.removeFromSuperview()
            emojiRecents = nil
        }
        if !optionsScreenOpen, let host = optionsScreenHost {
            host.willMove(toParent: nil)
            stack.removeArrangedSubview(host.view)
            host.view.removeFromSuperview()
            host.removeFromParent()
            optionsScreenHost = nil
            optionsScreenHeight = nil
        }
        if let screen, screen.isHidden {
            screen.removeFromSuperview()
            self.screen = nil
        }
    }

    // On iOS 27 the host can add glass above our window, even when returning to the same field.
    // Neither our bounds nor our safe area includes it. Sample as the keyboard settles.
    private func checkKeyboardFrame() {
        frameCheck?.cancel()
        guard isVisible, frameReader != nil else { return }
        frameCheck = Task { [weak self] in
            for delay in [30, 90, 240, 400] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                self?.refreshKeyboardFrame()
            }
        }
    }

    private func refreshKeyboardFrame() {
        guard isVisible, let frameReader, !emojiOpen, !optionsScreenOpen, !dictationActive,
              !keysHeld, talkPressedAt == nil, let screen = view.window?.windowScene?.screen.bounds,
              let frame = frameReader.visibleFrame else { return }
        applyKeyboardFrame(frame, screen: screen)
    }

    func applyKeyboardFrame(_ frame: CGRect, screen: CGRect) {
        let input = view.bounds
        guard let expected = keyboardHeight?.constant, abs(input.height - expected) < 1,
              screen.height > screen.width, screen.width == input.width, frame.width == input.width,
              abs(frame.maxY - screen.maxY) < 1 else { return }
        // The docked portrait iPhone frame includes 58 pt below the extension for the globe.
        // Only accept the two measured layouts. A toolbar or stale frame can be much taller.
        let extra = frame.height - input.height - 58
        let space: CGFloat
        if abs(extra) < 1 { space = 0 }
        else if abs(extra - KeyboardBarView.buttonInset) < 1 { space = KeyboardBarView.buttonInset }
        else { return }
        if frameReader != nil { Self.lastPhoneTopSpace = space }
        guard space != systemTopSpace else { return }
        systemTopSpace = space
        view.setNeedsLayout()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        updateFamily()
        let pad = family != .phone
        let compactLandscape = !pad && view.bounds.width > 500
        if !pad {
            let longSide = (view.window?.windowScene?.screen.bounds.size).map { max($0.width, $0.height) }
            keys.phoneRows = KeyboardAppearance.phoneRows(longSide: longSide, landscape: compactLandscape)
        }
        let height = family.keysHeight(landscape: landscape, phoneRows: keys.phoneRows)
        keysHeight.constant = height
        // In browse mode the emoji keyboard replaces the bar and keys; in search mode it sits above QWERTY.
        let browseRows = compactLandscape ? 3 : 5
        emojiPicker?.isCompactLandscape = compactLandscape
        emojiPicker?.browseRows = browseRows
        emojiPicker?.needsGlobe = needsInputModeSwitchKey
        emojiPicker?.showsHideKeyboard = pad
        let emoji: CGFloat = if emojiMode == .browse {
            pad ? max(EmojiKeyboardView.browseHeight(rows: browseRows, compactLandscape: false), KeyboardBarView.height + height)
                : EmojiKeyboardView.browseHeight(rows: browseRows, compactLandscape: compactLandscape)
        } else {
            EmojiKeyboardView.searchHeight(compactLandscape: compactLandscape)
        }
        if emojiSearchOpen { emojiHeight?.constant = emoji }
        let topSpace = pad || compactLandscape ? 0 : systemTopSpace
        let barHeight = KeyboardBarView.height - topSpace
        bar.coveredTop = topSpace
        keys.popupHeadroom = barHeight
        // Only empty padding may extend above the input view. Keep the complete toolbar tap area.
        let toolbarSpace = min(topSpace, KeyboardBarView.topSpace + (OptionsScreenView.navHeight - 44) / 2)
        stackTop.constant = emojiOpen ? 0 : optionsScreenOpen ? -toolbarSpace : -topSpace
        let typing = barHeight + height
        let total: CGFloat = switch emojiMode {
        case .browse: emoji
        case .search: emoji + height
        case .closed: typing
        }
        // The self-sizing input view is the only height request sent to the host.
        guard keyboardHeight?.constant != total else { return }
        keyboardHeight?.constant = total
    }

    /// Follows the screen: an iPad's size picks Apple's layout for it, and sideways rows are taller.
    private func updateFamily() {
        // Until the keyboard is in its window, the screen is unknown; the next layout follows.
        guard let screen = view.window?.windowScene?.screen.bounds.size else { return }
        let next = KeyboardFamily.current(idiom: traitCollection.userInterfaceIdiom, shortSide: min(screen.width, screen.height))
        let sideways = next != .phone && screen.width > screen.height
        guard next != family || sideways != landscape else { return }
        family = next
        landscape = sideways
        keys.metrics = family.metrics(landscape: landscape)
        applyEdgeInset()
        bar.isPhone = family == .phone
        rebuildKeys()
    }

    /// The emoji keyboard and Options Screens align with the outer keys.
    private func applyEdgeInset() {
        let edge = keys.metrics.edgeInset
        emojiPicker?.edgeInset = edge
        optionsScreenModel.edgeInset = edge
    }

    // MARK: Typing

    private func syncFieldType(force: Bool = false) {
        let current = textDocumentProxy.keyboardType
        guard force || current != lastKeyboardType else { return }
        let route = KeyboardFieldRouting.route(for: current)
        let fieldChanged = force || route.field != fieldKind
        lastKeyboardType = current
        fieldKind = route.field
        if fieldChanged, !emojiOpen, !optionsScreenOpen {
            keyboardPage = route.initialPage == .numbers ? .numbers : .letters
        }
        if fieldChanged {
            if !force { dictionary.interruptTyping() }
            retroactiveState.resetForField()
            finishedWord = nil
            wordTaps = []
            swipedWord = nil
            revert = nil
            keptShortcutAt = nil
            if !force { rebuildKeys() }
        }
    }

    private func rebuildKeys() {
        keys.cursorDraggingEnabled = !emojiOpen && !optionsScreenOpen
        keys.deleteSwipeEnabled = !emojiOpen && !optionsScreenOpen
        keys.swipeEnabled = swipeAllowed
        // The Dictation Screen and emoji browse bar show the globe where the keys would.
        screen?.globe.isHidden = !needsInputModeSwitchKey
        emojiPicker?.needsGlobe = needsInputModeSwitchKey
        let proxy = textDocumentProxy
        keys.configure(.init(family: family, page: keyboardPage, shifted: shifted, capsLock: capsLock,
                             symbolShift: shifted && shiftChosen && !capsLock,
                             returnTitle: optionsScreenOpen ? "go" : emojiSearchOpen ? "done" : returnLabel,
                             returnEnabled: optionsScreenOpen ? optionsScreenModel.returnEnabled
                                : emojiSearchOpen || proxy.enablesReturnKeyAutomatically != true || proxy.hasText,
                             returnSelectionEnabled: settings.contains(.returnSelection),
                             needsGlobe: needsInputModeSwitchKey,
                             variant: emojiSearchOpen || optionsScreenOpen ? .emojiSearch : variant,
                             fieldKind: emojiOpen || optionsScreenOpen ? .text : fieldKind,
                             dictating: dictationActive,
                             holdForNumbers: settings.contains(.holdForNumbers)))
    }
    private var variant: KeyboardVariant {
        switch textDocumentProxy.keyboardType {
        case .emailAddress: return .email
        case .URL: return .url
        case .webSearch: return .webSearch
        case .twitter: return .twitter
        default: return .standard
        }
    }
    private func handleKey(_ action: TypingKeyboardView.Action) {
        stopReturnSelection()
        clearDismissedReturnMark()
        bar.closeOptions()
        // A deferred key loses its tap, so its word is corrected without taps.
        let tap = pendingTap
        pendingTap = nil
        let spaceTap = pendingSpace
        pendingSpace = nil
        if swipeTask != nil { deferredInputs.append(.key(action)); return }
        hideUndo()
        hideAllowPasteNotice()
        if isDeleting { endDeleting() }
        // While an Options Screen is open, the keys type into its Search Field.
        if optionsScreenOpen {
            switch action {
            case .text("\t"), .emoji: return
            case .text(let text), .literal(let text): optionsScreenModel.type(text); return
            case .space: optionsScreenModel.type(" "); return
            case .enter: optionsScreenModel.pressReturn(); return
            default: break
            }
        }
        // Typing while emoji search is open filters emoji; Done returns to normal typing and Emoji returns to browse.
        if emojiSearchOpen {
            switch action {
            case .text("\t"): return
            case .text(let text), .literal(let text):
                emojiQuery = String((emojiQuery + text).prefix(80)); updateEmojiSearch()
                if shifted, !capsLock, !keys.isShiftHeld { shifted = false; rebuildKeys() }
                return
            case .space: emojiQuery = String((emojiQuery + " ").prefix(80)); updateEmojiSearch(); return
            case .enter: closeEmoji(); return
            case .emoji: enterEmojiBrowse(); return
            default: break
            }
        }
        // Check synchronously, even when the next Space beats a deferred spelling suggestion.
        if case .space = action, allowsShortcuts {
            let anchor = typingAnchor()
            if keptShortcutAt == anchor {
                resetShortcutTyping()
                insertSpace()
                return
            }
            if let match = shortcutMatch(at: anchor) {
                if EmojiText.isOnlyEmoji(match.replacement) {
                    // Only a tap puts an emoji in place of what was typed.
                    resetShortcutTyping()
                    insertSpace()
                } else {
                    commitShortcut(match)
                }
                return
            }
        }
        // Right after a swipe a space is pending: a mark that closes a word goes against it, anything
        // else goes after a space, and space and return never autocorrect the swiped word.
        // Shift and the 123 page keep it pending.
        var action = action, afterSwipe = false
        if let swiped = swipedWord {
            let ends = textDocumentProxy.documentContextBeforeInput?.hasSuffix(swiped.word) == true
            switch action {
            case .text(let text), .literal(let text):
                swipedWord = nil
                afterSwipe = ends
                if ends, spacesSwipedWords, !SwipeSpacing.joins(text) {
                    textDocumentProxy.insertText(" ")
                    // The space may bring a capital (a field that capitalizes every word).
                    if !shiftChosen, !capsLock {
                        updateShift()
                        if shifted, case .text(let letter) = action, letter.count == 1, letter.first?.isLetter == true {
                            action = .text(letter.uppercased())
                        }
                    }
                }
            case .space:
                swipedWord = nil
                if ends { insertSpace(); return }
            case .enter:
                swipedWord = nil
                if ends { type("\n"); return }
            case .emoji, .dismiss: swipedWord = nil
            default: break
            }
        }
        switch action {
        case .emoji: emojiOpen ? closeEmoji() : openEmoji()
        case .text(let text), .literal(let text):
            // A mark against a swiped word never autocorrects it: it is a reading, not a typo.
            if ".,!?;:".contains(text), !afterSwipe, autocorrect(separator: text) { break }
            if text.first?.isLetter == true, let selected = textDocumentProxy.selectedText, !selected.isEmpty, fieldLearns {
                dictionary.willReplaceSelection(in: retroactiveProxySnapshot())
            }
            let letterTap = tap.flatMap { tap -> KeyTap? in
                guard case .text = action, String(tap.letter) == text.lowercased() else { return nil }
                return tap
            }
            // Any mark ends the word for Adaptive touch; ".,!?;:" did in `autocorrect` above.
            if text.first?.isLetter != true, !".,!?;:".contains(text) {
                let before = textDocumentProxy.documentContextBeforeInput
                touchLearning?.finish(token: TypingWord.currentToken(in: before), before: before)
                // Retyping "its" as "it's" is one edit. Don't record a partial word at the quote.
                if fieldLearns, text != "'", text != "’" { dictionary.didFinish(TypingWord.currentToken(in: before)) }
            }
            if case .literal = action { type(text) } else { typeSmart(text) }
            KeyTap.update(&wordTaps, inserting: text, tap: letterTap)
            if let letterTap {
                touchLearning?.typed(letterTap, layout: keys.letterLayout)
                if fieldLearns { dictionary.recordTap(letterTap, layout: keys.letterLayout) }
            }
            // Apple returns to letters after an apostrophe, for contractions.
            if text == "'", keyboardPage != .letters { keyboardPage = .letters; rebuildKeys() }
        case .space:
            let spaceWord = TypingWord.currentToken(in: textDocumentProxy.documentContextBeforeInput)
            let spaceTaps = wordTaps
            if !autocorrect(separator: " ") {
                if insertSpace(), let spaceWord {
                    snapshotFinishedWord(typed: spaceWord, taps: spaceTaps)
                } else {
                    finishedWord = nil
                }
            }
            finishedWord?.space = spaceTap
        case .enter:
            finishedWord = nil
            if !autocorrect(separator: "\n") { type("\n") }
        case .page(let page): keyboardPage = page; rebuildKeys()
        case .shift:
            let now = Date()
            if capsLock { capsLock = false; shifted = false }
            else if settings.contains(.capsLock), now.timeIntervalSince(lastShift) < 0.35 { capsLock = true; shifted = true }
            else { shifted.toggle() }
            lastShift = now
            shiftChosen = shifted
            typedWhileShiftHeld = false
            rebuildKeys()
        case .shiftReleased:
            // Holding Shift while typing capitalizes those letters only.
            if typedWhileShiftHeld, !capsLock { shifted = false; updateShift(); rebuildKeys() }
        case .capsLock where !settings.contains(.capsLock):
            // Without Caps Lock, the iPad's Caps Lock key works as Shift.
            shifted.toggle(); shiftChosen = shifted; rebuildKeys()
        case .capsLock:
            capsLock.toggle()
            shifted = capsLock
            if !capsLock { updateShift() }
            rebuildKeys()
        case .dismiss: dismissKeyboard()
        }
    }
    // MARK: Trackpad

    /// Space and Return share the same cursor movement. Return also tracks
    /// the starting position so the selection can grow in either direction.
    private func beginTrackpad(selecting: Bool) -> Bool {
        guard isVisible, returnSelection == nil, !dictationActive else { return false }
        finishReturnMark()
        trackpadText = nil
        if selecting {
            guard settings.contains(.returnSelection), !isDeleting, !secureField, !emojiOpen, !optionsScreenOpen,
                  swipeTask == nil, draft == nil else { return false }
            let field = typingAnchor()
            guard let document = field.document, field.selection?.isEmpty != false else { return false }
            let before = Array(field.before ?? "")
            let after = Array(field.after ?? "")
            guard !before.isEmpty || !after.isEmpty else { return false }
            trackpadText = (before, after)
            returnSelection = ReturnSelection(document: document, before: before, after: after)
        }
        keptShortcutAt = nil
        cancelPendingSwipe()
        clearSuggestions()
        revert = nil
        retroactiveState.cursorMoved()
        dictionary.interruptTyping()
        finishedWord = nil
        wordTaps = []
        swipedWord = nil
        dictionary.touch?.learner.forget()
        lastSpace = .distantPast
        if isDeleting { endDeleting() }
        return true
    }

    private func refreshAfterTrackpad() {
        reconcileUndo()
        updateShift()
        rebuildKeys()
        refreshFieldOffers()
        syncNeuralTypingLM(debounced: true)
        refreshSuggestions()
    }

    /// A keyboard can specify a selection inside its own marked text only.
    /// Verify the expected cursor and selected text before each resize.
    @MainActor
    private final class ReturnSelection {
        let document: UUID
        let text: [Character]
        let origin: Int
        var target: Int
        var range: Range<Int>
        var released = false
        var deadline = ContinuousClock.now
        private var verifiedLeft: String?
        private var verifiedRight: String?

        init(document: UUID, before: [Character], after: [Character]) {
            self.document = document
            text = before + after
            origin = before.count
            target = origin
            range = origin..<origin
        }

        var wanted: Range<Int> { min(origin, target)..<max(origin, target) }
        var selected: String { String(text[range]) }

        func matches(_ field: TypingAnchor) -> Bool {
            let before = String(text[..<range.lowerBound])
            let after = String(text[range.upperBound...])
            let left = field.before ?? "", right = field.after ?? ""
            let matchesLeft: Bool
            if before.isEmpty {
                // Selecting the whole window reveals the earlier text seen during the probe.
                matchesLeft = left.utf16.elementsEqual((verifiedLeft ?? "").utf16)
            } else if range.lowerBound > origin, left.count < range.lowerBound {
                // Moving forward can push the oldest characters out of view.
                // Require at least the original window and the entire move.
                matchesLeft = left.count >= max(origin, range.lowerBound - origin)
                    && before.utf16.suffix(left.utf16.count).elementsEqual(left.utf16)
            } else {
                matchesLeft = left.utf16.suffix(before.utf16.count).elementsEqual(before.utf16)
            }
            guard document == field.document, matchesLeft,
                  (field.selection ?? "").utf16.elementsEqual(selected.utf16) else { return false }
            if !after.isEmpty { return right.utf16.prefix(after.utf16.count).elementsEqual(after.utf16) }
            // At the far edge of a forward drag, the caret can reveal a new
            // window. Verify it against the original cursor before marking.
            if let verifiedRight { return right.utf16.elementsEqual(verifiedRight.utf16) }
            return right.isEmpty || (range.isEmpty && origin < text.count)
        }

        /// An editor may expose a sliding window of text. If the unedited
        /// window could also describe the gap (repeated text or no prefix),
        /// look at the left boundary before changing any text.
        func canMark(_ field: TypingAnchor, proxy: UITextDocumentProxy) -> Bool {
            guard let before = field.before else { return false }
            let candidate = String(text[wanted])
            guard before.utf16.suffix(candidate.utf16.count).elementsEqual(candidate.utf16) else { return false }
            let prefix = before.dropLast(candidate.count)
            verifiedLeft = nil
            let atRightEdge = wanted.upperBound == text.count && origin < text.count
            if prefix.isEmpty || before.hasSuffix(prefix) || (atRightEdge && field.after?.isEmpty == false) {
                let length = candidate.utf16.count
                proxy.adjustTextPosition(byCharacterOffset: -length)
                let left = proxy.documentContextBeforeInput ?? ""
                let right = proxy.documentContextAfterInput ?? ""
                proxy.adjustTextPosition(byCharacterOffset: length)
                guard left != before, right.utf16.prefix(length).elementsEqual(candidate.utf16),
                      (proxy.documentContextBeforeInput ?? "").utf16.elementsEqual(before.utf16),
                      (proxy.documentContextAfterInput ?? "") == (field.after ?? ""),
                      proxy.selectedText?.isEmpty != false else { return false }
                if atRightEdge {
                    guard left.utf16.elementsEqual(String(text[..<origin]).utf16) else { return false }
                }
                verifiedLeft = left
            }
            if atRightEdge { verifiedRight = field.after ?? "" }
            return true
        }

        /// A rejected mark leaves a gap. Older text can come into view on
        /// the left, but a host that inserted the text plainly needs no repair.
        func missingText(from beforeMark: TypingAnchor, in field: TypingAnchor) -> Bool {
            guard !range.isEmpty, let before = beforeMark.before,
                  document == field.document, field.selection?.isEmpty != false,
                  (field.after ?? "").utf16.elementsEqual((beforeMark.after ?? "").utf16) else { return false }
            let left = field.before ?? ""
            let prefix = before.dropLast(range.count)
            guard !left.utf16.elementsEqual(before.utf16) else { return false }
            if let verifiedLeft { return left.utf16.elementsEqual(verifiedLeft.utf16) }
            return !prefix.isEmpty && left.utf16.suffix(prefix.utf16.count).elementsEqual(prefix.utf16)
        }
    }

    /// Unmark alone can leave the host editing a composition after its
    /// handles disappear. Commit the unchanged text only if this is still
    /// the exact selection we made in the same document.
    private func finishReturnMark() {
        guard let mark = returnMark else { return }
        returnMark = nil
        guard !secureField, mark.document == documentID, draft == nil else { return }
        let current = typingAnchor()
        if current == mark, let selected = mark.selection, !selected.isEmpty {
            textDocumentProxy.insertText(selected)
        } else if current.selection?.isEmpty != false {
            textDocumentProxy.unmarkText()
        }
    }

    private func clearDismissedReturnMark() {
        guard let mark = returnMark else { return }
        if secureField || mark.document != documentID || draft != nil {
            returnMark = nil
        } else if typingAnchor() != mark {
            finishReturnMark()
        }
    }

    private func cancelReturnSelection() {
        guard let selection = returnSelection else { return }
        selection.target = selection.origin
        selection.released = true
        keys.cancelTouches()
        if returnSelection != nil { updateReturnSelection(selection) }
    }

    private func stopReturnSelection() {
        guard returnSelection != nil else { return }
        selectionTask?.cancel()
        selectionTask = nil
        returnSelection = nil
        trackpadText = nil
        if isVisible { refreshAfterTrackpad() }
    }

    private func updateReturnSelection(_ selection: ReturnSelection) {
        selectionTask?.cancel()
        guard !applyReturnSelection(selection) else { return }
        selectionTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(12))
                guard !Task.isCancelled, let self, self.returnSelection === selection else { return }
                if self.applyReturnSelection(selection) { return }
            }
        }
    }

    /// Allow UIKit to finish a composition before starting another. No
    /// deferred operation intentionally leaves a gap in the host's text.
    private func applyReturnSelection(_ selection: ReturnSelection) -> Bool {
        guard isVisible, !secureField, !dictationActive, documentID == selection.document else {
            stopReturnSelection()
            return true
        }
        let field = typingAnchor()
        guard selection.matches(field) else {
            if ContinuousClock.now < selection.deadline { return false }
            stopReturnSelection()
            flash("Selection unavailable here")
            return true
        }
        if selection.range == selection.wanted {
            if selection.released {
                // Keep the selection usable for replacement and offer Deselect
                // even if iOS hides the handles without notifying the keyboard.
                if !selection.range.isEmpty {
                    returnMark = field
                }
                stopReturnSelection()
            }
            return true
        }

        selection.deadline = .now + .milliseconds(250)
        let caret = selection.range.upperBound
        let end = selection.wanted.upperBound
        if !selection.range.isEmpty {
            // Returning the original selection closes the composition. Wait
            // for the caret before marking a wider or narrower range.
            let previous = selection.selected
            selection.range = caret..<caret
            textDocumentProxy.insertText(previous)
        } else if end != caret {
            let distance = String(selection.text[min(caret, end)..<max(caret, end)]).utf16.count
            selection.range = end..<end
            textDocumentProxy.adjustTextPosition(byCharacterOffset: end < caret ? -distance : distance)
        } else {
            guard selection.canMark(field, proxy: textDocumentProxy), selection.document == documentID else {
                stopReturnSelection()
                flash("Selection unavailable here")
                return true
            }
            selection.range = selection.wanted
            let text = selection.selected
            for _ in text { textDocumentProxy.deleteBackward() }
            textDocumentProxy.setMarkedText(text, selectedRange: NSRange(location: 0, length: text.utf16.count))
            // Only repair in this edit. A later caret move in repeated text
            // can look identical to a gap in the host's sliding window.
            if !secureField, selection.missingText(from: field, in: typingAnchor()) {
                textDocumentProxy.insertText(text)
                stopReturnSelection()
                flash("Selection unavailable here")
                return true
            }
        }
        return false
    }

    /// The text around the cursor during a trackpad drag, kept here because the host updates its
    /// context only after each move arrives, which would misplace fast line moves.
    private var trackpadText: (before: [Character], after: [Character])?

    /// Moves the cursor for either trackpad gesture. A keyboard can only move by characters, so a
    /// line follows the text's line breaks; within a wrapped paragraph, whose breaks the keyboard
    /// cannot see, a row is estimated from the screen width.
    private func moveCursor(characters: Int, lines: Int) {
        guard isVisible, !keys.isSelectingText || returnSelection != nil else { return }
        // The context the host shares is a window; at its edge, read the host's latest.
        let back = lines < 0 || characters < 0
        if returnSelection == nil, let text = trackpadText, back ? text.before.isEmpty : text.after.isEmpty { trackpadText = nil }
        let start = trackpadText ?? (Array(textDocumentProxy.documentContextBeforeInput ?? ""),
                                     Array(textDocumentProxy.documentContextAfterInput ?? ""))
        var text = start
        let rowLength = max(20, Int(view.bounds.width / 9))
        for _ in 0..<abs(lines) {
            let step = lines < 0 ? -Self.lineUp(text.before, rowLength: rowLength)
                                 : Self.lineDown(before: text.before, after: text.after, rowLength: rowLength)
            guard step != 0 else { break }
            Self.move(&text, by: step)
        }
        Self.move(&text, by: max(-text.before.count, min(text.after.count, characters)))
        if let selection = returnSelection {
            let target = text.before.count
            let crossed = min(selection.origin, target)..<max(selection.origin, target)
            // Never turn an attachment into text or replay a newline in a
            // field where Return runs an action, such as Send or Go.
            let actionKey = returnLabel != "return"
            guard !selection.text[crossed].contains(where: { $0 == "\u{FFFC}" || ($0.isNewline && actionKey) }) else { return }
            trackpadText = text
            guard selection.target != target else { return }
            lastDictation?.noteCursorMovement()
            selection.target = target
            updateReturnSelection(selection)
            return
        }
        trackpadText = text
        // The host counts positions in UTF-16 units, so an emoji is more than one.
        let units = String(text.before).utf16.count - String(start.before).utf16.count
        guard units != 0 else { return }
        lastDictation?.noteCursorMovement()
        textDocumentProxy.adjustTextPosition(byCharacterOffset: units)
    }

    private static func move(_ text: inout (before: [Character], after: [Character]), by steps: Int) {
        if steps < 0 { text.after.insert(contentsOf: text.before.suffix(-steps), at: 0); text.before.removeLast(-steps) }
        else if steps > 0 { text.before.append(contentsOf: text.after.prefix(steps)); text.after.removeFirst(steps) }
    }

    /// Characters back to the same column on the row above.
    private static func lineUp(_ before: [Character], rowLength: Int) -> Int {
        let lineStart = (before.lastIndex(of: "\n") ?? -1) + 1
        let column = before.count - lineStart
        // On a wrapped row below the first, or with no line break in view, move one estimated row.
        guard column < rowLength, lineStart > 0 else { return min(rowLength, before.count) }
        let previousStart = (before[..<(lineStart - 1)].lastIndex(of: "\n") ?? -1) + 1
        let previousLength = lineStart - 1 - previousStart
        // The previous paragraph's last row.
        let target = previousStart + min(previousLength / rowLength * rowLength + column, previousLength)
        return before.count - target
    }

    /// Characters forward to the same column on the row below.
    private static func lineDown(before: [Character], after: [Character], rowLength: Int) -> Int {
        let column = (before.count - ((before.lastIndex(of: "\n") ?? -1) + 1)) % rowLength
        // Unless this paragraph ends on the current row, the next row is a wrapped one.
        guard let lineEnd = after.firstIndex(of: "\n"), column + lineEnd < rowLength else {
            return min(rowLength, after.count)
        }
        let nextStart = lineEnd + 1
        let nextEnd = after[nextStart...].firstIndex(of: "\n") ?? after.count
        return nextStart + min(column, nextEnd - nextStart)
    }

    private func updateShift() {
        guard !capsLock, !emojiOpen else { return }
        if keys.isShiftHeld { typedWhileShiftHeld = true; return }
        shiftChosen = false
        if optionsScreenOpen { shifted = false; return }
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        let mode = settings.contains(.autoCapitalization) ? textDocumentProxy.autocapitalizationType ?? .sentences : .none
        switch mode {
        case .none: shifted = false
        case .allCharacters: shifted = true
        case .words: shifted = before.isEmpty || before.last?.isWhitespace == true
        case .sentences:
            let trimmed = before.trimmingCharacters(in: .whitespaces)
            shifted = before.isEmpty || before.hasSuffix("\n")
                || (before.last?.isWhitespace == true && trimmed.last.map { ".!?".contains($0) } == true)
        @unknown default: shifted = false
        }
    }
    /// Whether Return sends what is in the field, not adds a line: its key says send, go or search.
    private var returnSends: Bool {
        switch textDocumentProxy.returnKeyType {
        case .send, .go, .search, .google, .yahoo: true
        default: false
        }
    }
    /// Apple's return key labels for each host return key type.
    private var returnLabel: String {
        switch textDocumentProxy.returnKeyType {
        case .go: return "go"
        case .google, .yahoo, .search: return "search"
        case .join: return "join"
        case .next: return "next"
        case .route: return "route"
        case .send: return "send"
        case .done: return "done"
        case .emergencyCall: return "SOS"
        case .continue: return "continue"
        default: return "return"
        }
    }
    private func type(_ text: String) {
        returnMark = nil
        invalidateSuggestions()
        revert = nil
        retroactiveState.clearTransient()
        if text != " ", !text.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "’" }) {
            finishedWord = nil
        }
        textDocumentProxy.insertText(text)
        if text == " " || text == "\n" || text == ". " {
            if !fieldKind.isNumberPad { keyboardPage = .letters }
        }
        updateShift()
        rebuildKeys()
        refreshFieldOffers()
        syncNeuralTypingLM()
        refreshSuggestions()
    }
    /// Whether Smart Punctuation is on and the field allows it.
    private var smartPunctuation: Bool {
        settings.contains(.smartPunctuation) && textDocumentProxy.keyboardType != .emailAddress
            && textDocumentProxy.keyboardType != .URL
    }
    /// A suggested word with a curly apostrophe, to match typed ones under Smart Punctuation.
    private func smartened(_ word: String) -> String {
        smartPunctuation && textDocumentProxy.smartQuotesType != .no ? word.replacingOccurrences(of: "'", with: "’") : word
    }
    /// Types `text`, with Smart Punctuation where it is on and the field allows it. Two hyphens join
    /// only with nothing selected, since Delete would otherwise remove the selection.
    private func typeSmart(_ text: String) {
        let proxy = textDocumentProxy
        guard smartPunctuation, text == "-" ? proxy.smartDashesType != .no && proxy.selectedText?.isEmpty != false
                                            : proxy.smartQuotesType != .no else { type(text); return }
        let smart = SmartPunctuation.replacement(for: text, before: proxy.documentContextBeforeInput ?? "")
        for _ in 0..<smart.delete { proxy.deleteBackward() }
        type(smart.insert)
    }
    private func erase() {
        if swipeTask != nil { deferredInputs.append(.delete); return }
        hideUndo()
        hideAllowPasteNotice()
        if optionsScreenOpen { optionsScreenModel.deleteBackward(); return }
        if emojiSearchOpen {
            if !emojiQuery.isEmpty { emojiQuery.removeLast() }
            updateEmojiSearch()
            return
        }
        invalidateSuggestions()
        // Right after a swipe, Delete takes back its whole word and the space it added.
        if let swiped = swipedWord {
            swipedWord = nil
            if textDocumentProxy.selectedText?.isEmpty != false,
               textDocumentProxy.documentContextBeforeInput?.hasSuffix(swiped.inserted) == true {
                if isDeleting { initialDeletedText = swiped.inserted }
                revert = nil; wordTaps = []
                for _ in swiped.inserted { textDocumentProxy.deleteBackward() }
                updateShift()
                refreshSuggestions()
                return
            }
        }
        if undoRetroactiveRepair() {
            return
        }
        if let revert, !revert.offered, !secureField, revert.anchor == typingAnchor(), revert.canUndo {
            retroactiveState.clearTransient()
            finishedWord = nil
            wordTaps = []
            if revert.learns && !revert.joins && !revert.shortcut {
                textDocumentProxy.deleteBackward()
                lastSpace = .distantPast
                let corrected = String(revert.inserted.dropLast())
                let anchor = typingAnchor()
                self.revert = anchor.before?.hasSuffix(corrected) == true
                    ? .init(anchor: anchor, original: revert.original, correction: revert.correction, inserted: corrected, offered: true)
                    : nil
            } else {
                restoreOriginal(revert)
            }
        } else {
            revert = nil
            retroactiveState.clearTransient()
            if !wordTaps.isEmpty { wordTaps.removeLast() }
            touchLearning?.learner.willDelete(before: textDocumentProxy.documentContextBeforeInput)
            if fieldLearns {
                if let selected = textDocumentProxy.selectedText, !selected.isEmpty {
                    dictionary.willReplaceSelection(in: retroactiveProxySnapshot())
                } else {
                    dictionary.willErase(in: retroactiveProxySnapshot())
                }
            }
            textDocumentProxy.deleteBackward()
            if let finished = finishedWord,
               let rawBefore = textDocumentProxy.documentContextBeforeInput,
               !rawBefore.hasPrefix(finished.rawBefore) {
                finishedWord = nil
            }
        }
        updateShift()
        refreshFieldOffers()
        syncNeuralTypingLM()
        refreshSuggestions()
    }
    private func restoreOriginal(_ edit: AutocorrectionRevert) {
        revert = nil
        if edit.learns { touchLearning?.learner.undone(original: edit.original) }
        for _ in edit.inserted { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(edit.original)
        if edit.shortcut { keptShortcutAt = typingAnchor() }
        if edit.learns { dictionary.recordKept(edit.original, undone: fieldLearns && !edit.joins ? edit.correction : nil) }
    }
    /// Applies an autocorrection (and retroactive `t-1` repair) ahead of `separator`.
    /// Returns false when neither applies. Computed now, so fast typing never outruns it.
    /// Either way the word ends for Adaptive touch, which learns only from words that stood.
    private func autocorrect(separator: String) -> Bool {
        let taps = wordTaps
        wordTaps = []
        let anchor = typingAnchor()
        let touch = emojiOpen || optionsScreenOpen || dictationActive ? nil : touchLearning
        if allowsShortcuts, keptShortcutAt == anchor || shortcutMatch(at: anchor) != nil {
            // Punctuation and Return keep the typed phrase unchanged.
            resetShortcutTyping()
            return false
        }
        if fieldLearns, !emojiOpen, !optionsScreenOpen { dictionary.didFinish(TypingWord.currentToken(in: anchor.before)) }
        guard settings.contains(.autocorrect), supportsSuggestions, !emojiOpen, !optionsScreenOpen, !dictationActive else {
            dictionary.interruptTyping()
            touch?.finish(token: TypingWord.currentToken(in: anchor.before), before: anchor.before)
            return false
        }
        let proxy = retroactiveProxySnapshot(anchor)
        let reading = tapReading(taps, anchor: anchor)
        // "approx." is an abbreviation, and "i." may begin "i.e.".
        let abbreviated = separator == "." && TypingWord.currentToken(in: anchor.before).map {
            $0 == "i" || AutocorrectRules.abbreviations.contains($0.lowercased())
        } == true
        guard let word = TypingWord(before: anchor.before, after: anchor.after, selection: anchor.selection, singleLetter: true),
              word.trailingSpace.isEmpty, !abbreviated else {
            dictionary.confirmPreviousWord(in: proxy)
            touch?.finish(token: TypingWord.currentToken(in: anchor.before), before: anchor.before)
            return false
        }
        if separator != "\n", let reading,
           joinWords(ending: word.word, separator: separator, reading: reading, proxy: proxy) { return true }
        // A single letter can settle the previous word ("Its a"), even when it needs no fix itself.
        let correctable = word.word.count > 1 || word.word == "i"
        let suggested = correctable ? dictionary.suggestions(
            for: word.word, completing: true, before: anchor.before, reading: reading, beforePeriod: separator == ".", includeCandidates: false
        ).autocorrection : nil

        // Retroactive `t-1` repair runs on space and clause-closing punctuation once `w_t` commits
        // without a simultaneous forward autocorrection (preserving single-tap undo of `w_t`).
        if suggested == nil,
           separator == " " || (separator.count == 1 && SmartPunctuation.clauseClosing.contains(separator.first!)),
           let finished = finishedWord,
           let ctx = dictionary.retroactiveContext(for: keys.letterLayout),
           let plan = RetroactiveWordRepair.evaluate(
               finished: finished,
               plainToken: word.word,
               nextWord: suggested ?? word.word,
               ending: separator,
               proxy: proxy,
               state: retroactiveState,
               policy: dictionary.retroactiveProtection(),
               model: ctx.model,
               keys: ctx.keys,
               lmWeight: ctx.parameters.lmWeight,
               neverSuggest: ctx.neverSuggest,
               render: { self.smartened($0) }
           ) {
            dictionary.interruptTyping()
            finishedWord = nil
            revert = nil
            retroactiveState.clearTransient()
            touch?.finish(token: word.word, corrected: suggested, before: anchor.before)
            if fieldLearns {
                dictionary.recordRetroactiveCorrection(typed: plan.from, final: plan.to)
            }
            clearSuggestions()
            for _ in 0..<plan.edit.deleteCount { textDocumentProxy.deleteBackward() }
            if !plan.edit.insertText.isEmpty { textDocumentProxy.insertText(plan.edit.insertText) }
            retroactiveState.liveUndo = plan.undo
            lastSpace = separator == " " ? Date() : .distantPast
            if separator == " " { keyboardPage = .letters }
            updateShift(); rebuildKeys()
            syncNeuralTypingLM()
            showRetroactiveBar()
            return true
        }

        dictionary.confirmPreviousWord(in: proxy)
        guard let suggested else {
            if let reading {
                dictionary.considerWord(word.word, separator: separator, reading: reading, in: proxy)
            }
            touch?.finish(token: TypingWord.currentToken(in: anchor.before), before: anchor.before)
            return false
        }
        touch?.finish(token: word.word, corrected: suggested, before: anchor.before)
        let correction = smartened(suggested)
        if fieldLearns { dictionary.recordAutocorrected(typed: word.word, final: correction, separator: separator, in: proxy) }
        clearSuggestions()
        retroactiveState.clearTransient()
        for _ in word.word { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(correction + separator)
        // A host may treat Return as an action rather than text, so only space and punctuation can be undone.
        revert = separator == "\n" ? nil : .init(anchor: typingAnchor(), original: word.word, correction: suggested, inserted: correction + separator)
        if separator == " " {
            snapshotFinishedWord(typed: word.word, taps: taps)
        } else {
            finishedWord = nil
        }
        lastSpace = separator == " " ? Date() : .distantPast
        if separator == " " || separator == "\n" { keyboardPage = .letters }
        updateShift(); rebuildKeys()
        syncNeuralTypingLM()
        return true
    }

    /// Joins the word being finished to the one before when the space between them was tapped for a
    /// letter ("deli ate" → "delicate"). Delete puts both words back.
    private func joinWords(ending second: String, separator: String, reading: TapReading, proxy: RetroactiveWordRepair.ProxySnapshot) -> Bool {
        guard let finished = finishedWord, proxy.rawBefore == finished.rawBefore + second,
              RetroactiveWordRepair.canRewriteFinishedWord(finished, plainToken: second, ending: separator, proxy: proxy,
                                                           state: retroactiveState, policy: dictionary.retroactiveProtection()) != nil,
              let joined = dictionary.merge(finished, with: second, reading: reading) else { return false }
        dictionary.interruptTyping()
        touchLearning?.learner.forget()
        clearSuggestions()
        retroactiveState.clearTransient()
        finishedWord = nil
        let original = finished.rawWord + " " + second, inserted = smartened(joined) + separator
        for _ in original { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(inserted)
        revert = .init(anchor: typingAnchor(), original: original, correction: joined, inserted: inserted, joins: true)
        lastSpace = separator == " " ? Date() : .distantPast
        if separator == " " { keyboardPage = .letters }
        updateShift(); rebuildKeys()
        syncNeuralTypingLM()
        return true
    }

    // MARK: Retroactive word repair

    private func retroactiveFieldTraits() -> RetroactiveWordRepair.FieldTraits {
        let proxy = textDocumentProxy
        let blockedKeyboardTypes: Set<UIKeyboardType> = [
            .URL, .emailAddress, .webSearch, .asciiCapableNumberPad, .numberPad,
            .decimalPad, .numbersAndPunctuation, .phonePad, .namePhonePad
        ]
        let blockedContentTypes: Set<UITextContentType> = [
            .password, .newPassword, .oneTimeCode, .username, .nickname,
            .emailAddress, .URL, .creditCardNumber, .telephoneNumber
        ]
        let isPrivate = proxy.keyboardType.map { blockedKeyboardTypes.contains($0) } == true
            || proxy.textContentType.flatMap({ $0 }).map { blockedContentTypes.contains($0) } == true
        return RetroactiveWordRepair.FieldTraits(
            fieldKind: fieldKind,
            isSecure: proxy.isSecureTextEntry == true,
            autocorrectionDisabled: proxy.autocorrectionType == .no || proxy.spellCheckingType == .no,
            isPrivateOrIdentifier: isPrivate
        )
    }

    private func retroactiveProxySnapshot(_ anchor: TypingAnchor? = nil) -> RetroactiveWordRepair.ProxySnapshot {
        let anchor = anchor ?? typingAnchor()
        return RetroactiveWordRepair.ProxySnapshot(
            document: anchor.document,
            rawBefore: anchor.before,
            after: anchor.after,
            selectedText: anchor.selection,
            now: ProcessInfo.processInfo.systemUptime,
            traits: retroactiveFieldTraits()
        )
    }

    private func snapshotFinishedWord(typed: String, taps: [KeyTap]) {
        guard settings.contains(.autocorrect), supportsSuggestions, !emojiOpen, !optionsScreenOpen, !dictationActive else {
            finishedWord = nil
            return
        }
        let ctx = dictionary.retroactiveContext(for: keys.letterLayout)
        let tapPoints = KeyTap.taps(taps, typing: typed).isEmpty ? nil : taps.map(\.point)
        finishedWord = RetroactiveWordRepair.makeFinishedWord(
            typed: typed,
            taps: tapPoints,
            rawBefore: textDocumentProxy.documentContextBeforeInput,
            after: textDocumentProxy.documentContextAfterInput,
            document: documentID,
            selectionEpoch: retroactiveState.selectionEpoch,
            now: ProcessInfo.processInfo.systemUptime,
            autocorrectEnabled: settings.contains(.autocorrect),
            fieldAllowed: fieldKind == .text && supportsSuggestions,
            model: ctx?.model,
            keys: ctx?.keys,
            parameters: ctx?.parameters ?? TypingDecoder.Parameters(),
            neverSuggest: ctx?.neverSuggest ?? TypingDecoder.NeverSuggest()
        )
    }

    private func reconcileRetroactiveSelection() {
        let proxy = retroactiveProxySnapshot()
        dictionary.checkPendingEdits(in: proxy)
        var moved = false
        if let live = retroactiveState.liveUndo, !live.isUndoIntact(in: proxy) {
            retroactiveState.liveUndo = nil
            moved = true
        }
        if let reapply = retroactiveState.reapplyUnit, !reapply.isReapplyIntact(in: proxy) {
            retroactiveState.reapplyUnit = nil
            moved = true
        }
        if let finished = finishedWord {
            let intact = proxy.document == finished.document
                && (proxy.selectedText ?? "").isEmpty
                && proxy.after == finished.after
                && (proxy.rawBefore?.hasPrefix(finished.rawBefore) == true)
            if !intact {
                finishedWord = nil
                moved = true
            }
        }
        if moved {
            retroactiveState.selectionEpoch &+= 1
        }
    }

    @discardableResult
    private func showRetroactiveBar() -> Bool {
        guard isVisible, !emojiOpen, !optionsScreenOpen, !dictationActive, supportsSuggestions else { return false }
        let proxy = retroactiveProxySnapshot()
        if let unit = retroactiveState.liveUndo, unit.isUndoIntact(in: proxy) {
            showSuggestions(.init(
                anchor: typingAnchor(),
                word: nil,
                slots: [(.init(title: unit.wrong, kind: .revert), .undoRetroactive)]
            ))
            return true
        }
        if let unit = retroactiveState.reapplyUnit, unit.isReapplyIntact(in: proxy) {
            showSuggestions(.init(
                anchor: typingAnchor(),
                word: nil,
                slots: [(.init(title: unit.right, kind: .normal), .reapplyRetroactive)]
            ))
            return true
        }
        return false
    }

    @discardableResult
    private func undoRetroactiveRepair() -> Bool {
        let proxy = retroactiveProxySnapshot()
        guard let unit = retroactiveState.liveUndo, unit.isUndoIntact(in: proxy) else { return false }
        retroactiveState.liveUndo = nil
        revert = nil
        finishedWord = nil
        wordTaps = []
        lastSpace = .distantPast
        clearSuggestions()
        let edit = unit.undoEdit()
        for _ in 0..<edit.deleteCount { textDocumentProxy.deleteBackward() }
        if !edit.insertText.isEmpty { textDocumentProxy.insertText(edit.insertText) }
        retroactiveState.suppress(wrong: unit.wrong, right: unit.right)
        if fieldLearns { dictionary.recordRetroactiveUndone(wrong: unit.wrong, right: unit.right) }
        retroactiveState.reapplyUnit = unit
        updateShift(); rebuildKeys(); refreshFieldOffers()
        syncNeuralTypingLM()
        showRetroactiveBar()
        return true
    }

    @discardableResult
    private func reapplyRetroactiveRepair() -> Bool {
        let proxy = retroactiveProxySnapshot()
        guard let unit = retroactiveState.reapplyUnit, unit.isReapplyIntact(in: proxy) else { return false }
        retroactiveState.reapplyUnit = nil
        revert = nil
        finishedWord = nil
        wordTaps = []
        lastSpace = .distantPast
        clearSuggestions()
        let edit = unit.reapplyEdit()
        for _ in 0..<edit.deleteCount { textDocumentProxy.deleteBackward() }
        if !edit.insertText.isEmpty { textDocumentProxy.insertText(edit.insertText) }
        retroactiveState.unsuppress(wrong: unit.wrong, right: unit.right)
        retroactiveState.liveUndo = unit
        updateShift(); rebuildKeys(); refreshFieldOffers()
        syncNeuralTypingLM()
        showRetroactiveBar()
        return true
    }
    /// What Spatial autocorrect reads: the word's taps on the letters page, and the text before.
    private func tapReading(_ taps: [KeyTap], anchor: TypingAnchor) -> TapReading? {
        guard !taps.isEmpty, let layout = keys.letterLayout else { return nil }
        return TapReading(taps: taps, layout: layout)
    }
    /// Dynamic hit targets (`LetterHitTargets`): a tap near the border between two letter keys may
    /// type the neighbour, by the user's own centres (Adaptive touch) and by which letter is
    /// likelier to come next. Only with Autocorrect on, in a field the keys may learn from. Caps
    /// Lock, and a swiped word not yet settled in the text, leave the next letter out.
    private func letterTarget(at point: CGPoint, under: Character, layout: LetterLayout) -> Character {
        guard settings.contains(.autocorrect), fieldLearns, !emojiOpen, !optionsScreenOpen, !dictationActive else { return under }
        return dictionary.letter(at: point, under: under, layout: layout,
                                 readsWord: !capsLock && swipedWord == nil && swipeTask == nil,
                                 before: textDocumentProxy.documentContextBeforeInput)
    }
    /// Like Apple's docked iPad keyboard, an iPad's keys do not take swipe typing.
    private var swipeAllowed: Bool {
        settings.contains(.slideToType) && !emojiOpen && !optionsScreenOpen && swipeField && family == .phone
    }
    /// Like Apple's keyboard, swipe works in any text field, also where suggestions are off (such
    /// as Safari's address bar). There a swiped word is never autocorrected, and the keys never learn.
    private var swipeField: Bool {
        guard !secureField else { return false }
        switch textDocumentProxy.keyboardType {
        case .numberPad, .decimalPad, .phonePad, .namePhonePad, .asciiCapableNumberPad: return false
        default: return true
        }
    }
    private var secureField: Bool {
        if textDocumentProxy.isSecureTextEntry == true { return true }
        guard let type = textDocumentProxy.textContentType, let type else { return false }
        return [UITextContentType.password, .newPassword, .oneTimeCode, .creditCardNumber].contains(type)
    }

    private var supportsSuggestions: Bool {
        guard !secureField, textDocumentProxy.autocorrectionType != .no, textDocumentProxy.spellCheckingType != .no else { return false }
        if let type = textDocumentProxy.textContentType, let type,
           [UITextContentType.username, .nickname, .emailAddress, .URL].contains(type) { return false }
        switch textDocumentProxy.keyboardType {
        case .emailAddress, .URL, .numberPad, .decimalPad, .phonePad, .namePhonePad, .asciiCapableNumberPad: return false
        default: return true
        }
    }
    /// Inline emoji suggestions in the Keyboard Bar: only in prose fields that allow predictive
    /// text, emoji suggestions, and learning, never ASCII-only, secure, URL, email, OTP, or number pads.
    private var allowsInlineEmoji: Bool {
        settings.contains(.emojiSuggestions)
            && settings.contains(.predictiveText)
            && supportsSuggestions
            && fieldLearns
            && fieldKind.takesWords
            && textDocumentProxy.keyboardType != .asciiCapable
    }
    /// The host's document identifier. UIKit declares it non-optional, but hosts leave it empty
    /// while a field changes, and reading it directly then crashes the keyboard; KVC returns nil.
    private var documentID: UUID? {
        (textDocumentProxy as? NSObject)?.value(forKey: "documentIdentifier") as? UUID
    }
    private func typingAnchor() -> TypingAnchor {
        .init(document: documentID, before: textDocumentProxy.documentContextBeforeInput,
              after: textDocumentProxy.documentContextAfterInput, selection: textDocumentProxy.selectedText)
    }
    /// The emoji keyboard, built and placed in the stack on first use; layout then sets its height.
    private func loadEmojiPicker() -> EmojiKeyboardView {
        if let emojiPicker { return emojiPicker }
        let picker = EmojiKeyboardView()
        picker.needsGlobe = needsInputModeSwitchKey
        picker.showsHideKeyboard = family != .phone
        picker.edgeInset = keys.metrics.edgeInset
        emojiHeight = picker.heightAnchor.constraint(equalToConstant: EmojiKeyboardView.searchHeight(compactLandscape: false))
        emojiHeight?.priority = .init(999)
        picker.isHidden = true
        picker.onClose = { [weak self] in self?.closeEmoji() }
        picker.onBeginSearch = { [weak self] in self?.enterEmojiSearch() }
        picker.onClear = { [weak self] in self?.emojiQuery = ""; self?.updateEmojiSearch() }
        picker.onSelect = { [weak self] emoji, base in self?.insertEmoji(emoji, preferredBase: base) }
        picker.onDeleteBegan = { [weak self] in self?.beginDeleting() }
        picker.onDeleteEnded = { [weak self] in self?.endDeleting() }
        picker.onDismissKeyboard = { [weak self] in self?.dismissKeyboard() }
        picker.onPress = { [weak self] in self?.keys.feedback() }
        picker.onSelectionHaptic = { [weak self] in self?.keys.selectionFeedback() }
        picker.configureKeyboardSwitch = { [weak self] button in
            guard let self else { return }
            button.addTarget(self, action: #selector(self.handleInputModeList(from:with:)), for: .allTouchEvents)
        }
        stack.insertArrangedSubview(picker, at: (stack.arrangedSubviews.firstIndex(of: bar) ?? -1) + 1)
        emojiPicker = picker
        return picker
    }
    /// Shortcuts are a separate preference from spelling and predictive text.
    private var allowsShortcuts: Bool {
        fullAccess && settings.contains(.shortcuts) && isVisible && !dictationActive
            && !emojiOpen && !optionsScreenOpen && !secureField
    }

    private func shortcutMatch(at anchor: TypingAnchor) -> TypedShortcuts.Match? {
        typedShortcuts.match(before: anchor.before, after: anchor.after, selection: anchor.selection)
    }

    /// A single pair of choices takes precedence over spelling guesses, including a duplicate
    /// replacement from Apple's lexicon. Don't pass either string to typing history.
    private func showShortcut(at anchor: TypingAnchor) -> Bool {
        guard allowsShortcuts else { return false }
        if keptShortcutAt == anchor {
            clearSuggestions()
            return true
        }
        keptShortcutAt = nil
        guard let match = shortcutMatch(at: anchor) else { return false }
        showSuggestions(.init(anchor: anchor, word: nil, slots: [
            (.init(title: match.typed, kind: .typed), .keep),
            (.init(title: match.replacement, kind: EmojiText.isOnlyEmoji(match.replacement) ? .emoji : .shortcut), .replace(match.replacement, learn: false))
        ], shortcut: match))
        return true
    }

    private func resetShortcutTyping() {
        clearSuggestions()
        swipedWord = nil
        revert = nil
        retroactiveState.clearTransient()
        finishedWord = nil
        wordTaps = []
        lastSpace = .distantPast
        dictionary.interruptTyping()
        dictionary.touch?.learner.forget()
    }

    private func commitShortcut(_ match: TypedShortcuts.Match) {
        resetShortcutTyping()
        for _ in match.typed { textDocumentProxy.deleteBackward() }
        let inserted = match.replacement + " "
        textDocumentProxy.insertText(inserted)
        revert = .init(anchor: typingAnchor(), original: match.typed, correction: match.replacement,
                       inserted: inserted, learns: false, shortcut: true)
        if !fieldKind.isNumberPad { keyboardPage = .letters }
        updateShift(); rebuildKeys(); refreshFieldOffers()
        syncNeuralTypingLM()
        refreshSuggestions()
    }

    private func clearSuggestions() {
        invalidateSuggestions()
        bar.show([])
    }
    /// Makes the shown suggestions inert without blanking the bar, so it does not flash on each key.
    private func invalidateSuggestions() {
        suggestionTask?.cancel(); suggestionTask = nil
        replacement = nil
    }
    private func showSuggestions(_ value: SuggestedReplacement) {
        replacement = value
        bar.show(value.slots.map(\.suggestion), emojiSearch: value.emojiSearch != nil)
    }
    /// Spell checking runs on the main thread, so it waits for the key's touch to finish instead of
    /// holding up the next one, and a burst of keys checks only the last word typed.
    /// Off while dictating.
    private func refreshSuggestions() {
        invalidateSuggestions()
        guard isVisible, !emojiOpen, !optionsScreenOpen, !dictationActive, !secureField else { bar.show([]); return }
        if hasSwipeAlternatives { showSwipeAlternatives(); return }
        let anchor = typingAnchor()
        if showCorrectionUndo() || showShortcut(at: anchor) { return }
        guard supportsSuggestions else { bar.show([]); return }
        if let search = InlineEmojiSearch(before: anchor.before, after: anchor.after, selection: anchor.selection),
           allowsInlineEmoji {
            searchEmojiInBar(search, at: anchor)
            return
        }
        bar.endEmojiSearch()
        scheduleSuggestions()
    }

    /// Don't wait for the spelling delay. Like the picker, search off the typing thread.
    private func searchEmojiInBar(_ search: InlineEmojiSearch, at anchor: TypingAnchor) {
        // The host echoes each edit through textDidChange. Mark this anchor pending so
        // that echo neither restarts the search nor accepts a choice from the previous row.
        replacement = .init(anchor: anchor, word: nil, slots: [], emojiSearch: search)
        let tones = emojiHistory.tones, usage = emojiHistory.usage
        suggestionTask = Task { [weak self, assistant] in
            let matches = await assistant.searchEmoji(search.query, preferredTones: tones, usage: usage, inline: true)
            guard !Task.isCancelled, let self else { return }
            self.suggestionTask = nil
            guard self.typingAnchor() == anchor, self.allowsInlineEmoji else { self.clearSuggestions(); return }
            let slots = matches.map { match in
                (KeyboardBarView.Suggestion(title: match.symbol, kind: .emoji, accessibilityLabel: match.name),
                 SuggestedReplacement.Choice.emoji(match.symbol))
            }
            self.showSuggestions(.init(anchor: anchor, word: nil, slots: slots, emojiSearch: search))
        }
    }

    /// Long misspellings need a more expensive fallback search. Let rapid taps coalesce
    /// before starting it. A late model result joins the pending check for the current text.
    private func scheduleSuggestions() {
        guard suggestionTask == nil, swipeTask == nil, !hasSwipeAlternatives, replacement?.emojiSearch == nil else { return }
        let pause: Duration = if !TypingDictionary.warmed {
            .milliseconds(300)
        } else if wordTaps.count >= 8 {
            .milliseconds(180)
        } else {
            .milliseconds(85)
        }
        suggestionTask = Task { [weak self] in
            do { try await Task.sleep(for: pause) } catch { return }
            while self?.keys.idle(for: pause) == false || self?.isDeleting == true {
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.suggestionTask = nil
            guard self.swipeTask == nil, !self.hasSwipeAlternatives else { return }
            self.updateSuggestions()
        }
    }
    private func showCorrectionUndo() -> Bool {
        guard let edit = revert, edit.offered, edit.canUndo, isVisible, !emojiOpen, !optionsScreenOpen,
              !dictationActive, supportsSuggestions, edit.anchor == typingAnchor() else { return false }
        showSuggestions(.init(anchor: edit.anchor, word: nil,
                              slots: [(.init(title: edit.original, kind: .revert), .undoCorrection)]))
        return true
    }
    private func updateSuggestions() {
        let anchor = typingAnchor()
        if showCorrectionUndo() || showShortcut(at: anchor) { return }
        guard isVisible, !emojiOpen, !optionsScreenOpen, !dictationActive, supportsSuggestions else { bar.show([]); return }
        if showRetroactiveBar() { return }
        guard settings.contains(.predictiveText) else { bar.show([]); return }
        if let word = TypingWord(before: anchor.before, after: anchor.after, selection: anchor.selection) {
            let completing = word.trailingSpace.isEmpty
            let result = dictionary.suggestions(for: word.word, completing: completing, before: anchor.before,
                                                reading: completing ? tapReading(wordTaps, anchor: anchor) : nil)
            let autocorrection = settings.contains(.autocorrect) ? result.autocorrection : nil
            var slots: [(suggestion: KeyboardBarView.Suggestion, choice: SuggestedReplacement.Choice)] = []
            if !result.candidates.isEmpty {
                // Like Apple's bar: the typed word in quotes, then the autocorrection, then alternatives.
                if completing { slots.append((.init(title: word.word, kind: .typed), .keep)) }
                for candidate in result.candidates.prefix(completing ? 2 : 3) {
                    slots.append((.init(title: candidate, kind: candidate == autocorrection ? .correction : .normal),
                                  .replace(candidate, learn: result.learns)))
                }
            }
            var emojiSlot: (KeyboardBarView.Suggestion, SuggestedReplacement.Choice)?
            if let emoji = result.emoji {
                emojiSlot = (.init(title: emoji, kind: .emoji), .replace(emoji, learn: false))
            } else if completing, allowsInlineEmoji, swipedWord == nil,
                      word.word.count >= 2, word.word.allSatisfy(\.isLetter),
                      !(autocorrection.map { $0.caseInsensitiveCompare(word.word) != .orderedSame } ?? false),
                      let library = EmojiLibrary.shared,
                      let entry = EmojiSuggester.forWord(EmojiText.fold(word.word), library: library, limit: 1).first {
                let symbol = library.preferred(library.entries[entry].emoji, tones: emojiHistory.tones)
                emojiSlot = (.init(title: symbol, kind: .emoji, accessibilityLabel: library.name(of: entry)), .emoji(symbol))
            }
            if let emojiSlot {
                if slots.isEmpty {
                    slots = [(.init(title: word.word, kind: .typed), .keep), emojiSlot]
                } else if slots.count < 3 {
                    slots.append(emojiSlot)
                } else if let slot = [2, 1].first(where: { slots[$0].suggestion.kind == .normal }) {
                    slots[slot] = emojiSlot
                }
            }
            if !slots.isEmpty {
                showSuggestions(.init(anchor: anchor, word: word, slots: slots))
                return
            }
        }
        // After a word boundary with no spelling corrections, offer neural next-word predictions
        // and/or inline emoji for the finished word.
        if anchor.selection?.isEmpty != false, let before = anchor.before, !before.isEmpty {
            let atBoundary = before.last.map { !$0.isLetter && !$0.isNumber } ?? false
            var boundarySlots: [(KeyboardBarView.Suggestion, SuggestedReplacement.Choice)] = []
            if atBoundary {
                let nextWords = dictionary.nextWordSuggestions(before: before, capitalize: shifted, limit: 3)
                for nextWord in nextWords {
                    let rendered = smartened(nextWord)
                    boundarySlots.append((.init(title: rendered, kind: .normal), .insertNextWord(nextWord)))
                }
            }
            if allowsInlineEmoji,
               before.hasSuffix(" "),
               !before.hasSuffix("  "),
               let library = EmojiLibrary.shared {
                let entries = EmojiSuggester.forFinishedWord(before, library: library, limit: boundarySlots.isEmpty ? 3 : 1)
                if !entries.isEmpty {
                    let emojiSlots: [(KeyboardBarView.Suggestion, SuggestedReplacement.Choice)] = entries.map { entry in
                        let symbol = library.preferred(library.entries[entry].emoji, tones: emojiHistory.tones)
                        return (.init(title: symbol, kind: .emoji, accessibilityLabel: library.name(of: entry)), .emoji(symbol))
                    }
                    if boundarySlots.isEmpty {
                        boundarySlots = emojiSlots
                    } else if boundarySlots.count < 3 {
                        boundarySlots.append(contentsOf: emojiSlots)
                    } else {
                        boundarySlots[2] = emojiSlots[0]
                    }
                }
            }
            if !boundarySlots.isEmpty {
                showSuggestions(.init(anchor: anchor, word: nil, slots: boundarySlots))
                return
            }
        }
        bar.show([])
    }

    // MARK: Whole-line neural typing model

    private func reconcileNeuralLM() {
        guard mayPrepareDictation, fullAccess, wholeLineTypingEnabled, canWarmUp,
              TypingLMHardwareGate.isSupported,
              !local.isSpeechLoading else { return }
        if neuralLM.status == .yielded {
            neuralLM.resumeAfterDictation()
        } else {
            neuralLM.warmUp()
        }
    }

    private func suspendLingoboard() {
        lingoboardTask?.cancel()
        lingoboardTask = nil
        requestedWord = nil
        dictionary.lingoboardPrediction = nil
        Task { [lingoboard] in await lingoboard.unload() }
    }

    private var usesLingoboard: Bool {
        isVisible && settings.contains(.autocorrect) && settings.contains(.lingoboard)
            && !emojiOpen && !optionsScreenOpen && !dictationActive && fieldKind == .text && fieldLearns
            && !TypingLMBudget.isInCooldown(warnedAt: lingoboardWarnedAt)
    }

    private func prepareLingoboard() {
        let before = usesLingoboard ? textDocumentProxy.documentContextBeforeInput : nil
        let request = before.flatMap { Lingoboard.Request(before: $0) }
        guard requestedWord != request else { return }
        lingoboardTask?.cancel()
        requestedWord = request
        dictionary.lingoboardPrediction = nil
        guard let request else { return }
        lingoboardTask = Task { [weak self, lingoboard] in
            guard !Task.isCancelled, let result = await lingoboard.predict(request),
                  !Task.isCancelled, let self, self.usesLingoboard, self.requestedWord == request,
                  let before = self.textDocumentProxy.documentContextBeforeInput,
                  Lingoboard.Request(before: before) == request else { return }
            self.dictionary.lingoboardPrediction = result
            // A cold model can finish after the bar has already shown the fallback correction.
            if self.settings.contains(.predictiveText) { self.scheduleSuggestions() }
        }
    }

    private func syncNeuralTypingLM(debounced: Bool = false) {
        prepareLingoboard()
        neuralPrefetchDebounce?.cancel()
        neuralPrefetchDebounce = nil
        let reads = wholeLineTypingEnabled && settings.contains(.autocorrect) && fieldLearns
            && !emojiOpen && !optionsScreenOpen && !dictationActive
        if reads != dictionary.neuralLMReadsField {
            dictionary.neuralLMReadsField = reads
            if !reads { neuralLM.clearPrefetch() }
        }
        guard reads else { return }
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        guard let left = TypingLMContext.leftContext(before: before) else { return }
        if debounced {
            neuralPrefetchDebounce = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled, let self, self.dictionary.neuralLMReadsField else { return }
                self.neuralPrefetchDebounce = nil
                self.neuralLM.prefetchBoundary(leftContext: left)
            }
        } else {
            neuralLM.prefetchBoundary(leftContext: left)
        }
    }

    private func neuralBoundaryReady(_ key: String) {
        guard isVisible, dictionary.neuralLMReadsField, settings.contains(.predictiveText),
              !emojiOpen, !optionsScreenOpen, !dictationActive, swipeTask == nil, !hasSwipeAlternatives else { return }
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        guard let left = TypingLMContext.leftContext(before: before),
              TypingLMContext.key(left) == key,
              neuralLM.snapshot(leftContext: left)?.contextKey == key else { return }
        scheduleSuggestions()
    }
    private func insertSuggestion(_ choice: String, emoji: SuggestedReplacement? = nil) {
        clearSuggestions()
        revert = nil
        retroactiveState.clearTransient()
        finishedWord = nil
        wordTaps = []
        swipedWord = nil
        dictionary.didFinish(nil)
        dictionary.touch?.learner.forget()

        let after = emoji == nil ? textDocumentProxy.documentContextAfterInput : emoji?.anchor.after
        let space = emoji?.emojiSearch == nil && after?.first?.isWhitespace != true ? " " : ""
        let original = emoji?.emojiSearch?.typed ?? emoji?.word.flatMap { $0.trailingSpace.isEmpty ? $0.word : nil }
        if let original {
            for _ in original { textDocumentProxy.deleteBackward() }
        }
        let inserted = (emoji == nil ? smartened(choice) : choice) + space
        textDocumentProxy.insertText(inserted)
        if let original {
            revert = .init(anchor: typingAnchor(), original: original, correction: choice, inserted: inserted, learns: false)
        }
        if emoji != nil { emojiHistory.record(choice) }
        lastSpace = .distantPast
        updateShift(); rebuildKeys(); refreshFieldOffers()
        syncNeuralTypingLM()
        refreshSuggestions()
    }

    private func acceptSuggestion(_ index: Int) {
        guard swipeTask == nil, let value = replacement, value.slots.indices.contains(index), isVisible,
              !emojiOpen, value.anchor == typingAnchor() else { clearSuggestions(); return }
        hideUndo()
        hideAllowPasteNotice()
        if let shortcut = value.shortcut {
            guard allowsShortcuts, shortcutMatch(at: value.anchor) == shortcut else { clearSuggestions(); return }
            if case .keep = value.slots[index].choice {
                keptShortcutAt = value.anchor
                resetShortcutTyping()
            } else {
                commitShortcut(shortcut)
            }
            return
        }
        // A swipe's other readings show also where suggestions are off.
        if case .swiped(let reading) = value.slots[index].choice, swipeField {
            clearSuggestions(); revert = nil; wordTaps = []
            replaceSwipedWord(with: reading)
            return
        }
        if case .undoCorrection = value.slots[index].choice {
            guard let edit = revert, edit.offered, edit.canUndo, edit.anchor == value.anchor, supportsSuggestions else {
                clearSuggestions()
                return
            }
            clearSuggestions()
            restoreOriginal(edit)
            updateShift(); rebuildKeys(); refreshFieldOffers()
            syncNeuralTypingLM()
            refreshSuggestions()
            return
        }
        if case .undoRetroactive = value.slots[index].choice {
            undoRetroactiveRepair()
            return
        }
        if case .reapplyRetroactive = value.slots[index].choice {
            reapplyRetroactiveRepair()
            return
        }
        if case .insertNextWord(let chosen) = value.slots[index].choice {
            guard supportsSuggestions else { clearSuggestions(); return }
            dictionary.confirmPreviousWord(in: retroactiveProxySnapshot(value.anchor), insertingNextWord: true)
            insertSuggestion(chosen)
            return
        }
        if case .emoji(let symbol) = value.slots[index].choice {
            guard allowsInlineEmoji else { clearSuggestions(); return }
            insertSuggestion(symbol, emoji: value)
            return
        }
        guard supportsSuggestions, let word = value.word else { clearSuggestions(); return }
        dictionary.confirmPreviousWord(in: retroactiveProxySnapshot(value.anchor))
        clearSuggestions()
        revert = nil
        retroactiveState.clearTransient()
        finishedWord = nil
        wordTaps = []
        swipedWord = nil
        // A word picked from the bar teaches Adaptive touch: as typed (over an autocorrection, the
        // strongest evidence), or a same-length word labelling each tap.
        if word.trailingSpace.isEmpty, let touch = touchLearning {
            var chosen = word.word, overCorrection = false
            switch value.slots[index].choice {
            case .replace(let candidate, _): chosen = candidate
            case .insertNextWord, .swiped, .undoCorrection, .undoRetroactive, .reapplyRetroactive, .emoji: break // Handled above.
            case .keep: overCorrection = value.slots.contains { $0.suggestion.kind == .correction }
            }
            touch.picked(token: word.word, replacement: chosen, overCorrection: overCorrection,
                         before: textDocumentProxy.documentContextBeforeInput)
        }
        // A chosen word ends with a space, as in Apple's bar.
        let space = word.trailingSpace.isEmpty && textDocumentProxy.documentContextAfterInput?.first?.isWhitespace != true ? " " : word.trailingSpace
        switch value.slots[index].choice {
        case .insertNextWord, .swiped, .undoCorrection, .undoRetroactive, .reapplyRetroactive, .emoji: break
        case .keep:
            textDocumentProxy.insertText(space)
            let shown = value.slots.first { $0.suggestion.kind == .correction }?.suggestion.title
            dictionary.recordKept(word.word, overCorrection: fieldLearns ? shown : nil)
            if fieldLearns { dictionary.didFinish(word.word) }
        case .replace(let chosen, let learn):
            for _ in word.replacedText { textDocumentProxy.deleteBackward() }
            textDocumentProxy.insertText(smartened(chosen) + space)
            if learn, fieldLearns { dictionary.recordPicked(typed: word.word, final: chosen) } else { dictionary.didFinish(nil) }
        }
        lastSpace = .distantPast
        updateShift(); rebuildKeys(); refreshFieldOffers()
        syncNeuralTypingLM()
    }

    // MARK: Swipe

    private func beginSwipe() {
        bar.closeOptions()
        if swipeTask != nil { deferredGesture = true; return }
        deferredGesture = false
        clearSuggestions()
        hideUndo()
        hideAllowPasteNotice()
        revert = nil
        retroactiveState.clearTransient()
        finishedWord = nil
        wordTaps = []
        swipedWord = nil
        dictionary.touch?.learner.forget()
        // The word before the swipe ends; the swiped word is not a retyped one.
        dictionary.didFinish(fieldLearns ? TypingWord.currentToken(in: textDocumentProxy.documentContextBeforeInput) : nil)
        swipeAnchor = typingAnchor()
        swipeUppercase = capsLock
        swipeCapitalize = shifted
        lastSpace = .distantPast
        lastPreview = .distantPast
    }
    private func finishSwipe(_ points: [CGPoint]) {
        previewTask?.cancel(); previewTask = nil; previewID = UUID()
        if swipeTask != nil { deferredGesture = false; deferredInputs.append(.swipe(points)); return }
        if deferredGesture { deferredGesture = false; beginSwipe() }
        guard let anchor = swipeAnchor else { return }
        resolveSwipe(points, anchor: anchor, uppercase: swipeUppercase, capitalize: swipeCapitalize)
    }
    /// The letter keys a swipe is read against, and the word before it (with the space it will add).
    private func swipeContext(before: String) -> (keys: TypingDecoder.Keys, previous: String?)? {
        guard let layout = keys.letterLayout else { return nil }
        let spaced = swipeNeedsSpace(before: before) ? before + " " : before
        return (TypingDecoder.Keys(layout: layout), TypingDecoder.previousWord(spaced, word: ""))
    }
    /// Swiped words are spaced apart, except in web addresses, email addresses and usernames.
    private var spacesSwipedWords: Bool {
        let proxy = textDocumentProxy
        if proxy.keyboardType == .URL || proxy.keyboardType == .emailAddress { return false }
        if let type = proxy.textContentType, let type, [.URL, .emailAddress, .username].contains(type) { return false }
        return true
    }
    private func swipeNeedsSpace(before: String) -> Bool {
        spacesSwipedWords && SwipeSpacing.needsSpace(before: before)
    }
    /// Whether a swiped name gets its capital: not in a field without suggestions or capitals,
    /// such as an address.
    private var swipeCapitalizesNames: Bool {
        supportsSuggestions || textDocumentProxy.autocapitalizationType != UITextAutocapitalizationType.none
    }
    /// Whether the swiped word starts with a capital: shift as it was, or the automatic capital the
    /// space the swipe adds brings ("Hi." then a swipe types " There").
    private func swipeCapital(_ shifted: Bool, before: String) -> Bool {
        if shifted { return true }
        guard settings.contains(.autoCapitalization), swipeNeedsSpace(before: before) else { return false }
        switch textDocumentProxy.autocapitalizationType ?? .sentences {
        case .words, .allCharacters: return true
        case .sentences: return before.trimmingCharacters(in: .whitespaces).last.map { ".!?".contains($0) } == true
        default: return false
        }
    }
    /// Shows the swipe's best reading so far in the bar.
    private func previewSwipe(_ points: [CGPoint]) {
        guard previewTask == nil, !deferredGesture, swipeTask == nil, Date().timeIntervalSince(lastPreview) >= 0.07, points.count >= 3,
              let anchor = swipeAnchor, let context = swipeContext(before: anchor.before ?? "") else { return }
        lastPreview = Date()
        let before = anchor.before ?? ""
        let snapshot = dictionary.neuralLMReadsField ? dictionary.neuralLM?.snapshot(leftContext: before) : nil
        let limit = snapshot != nil ? SwipeNeuralBlend.previewCandidateLimit : 3
        let generation = swipeGeneration, capital = swipeCapital(swipeCapitalize, before: before), caps = swipeUppercase
        let id = UUID()
        previewID = id
        previewTask = Task { [weak self] in
            guard let self else { return }
            let candidates = await self.assistant.swipe(points, keys: context.keys, previous: context.previous, limit: limit)
            if self.previewID == id { self.previewTask = nil }
            guard !Task.isCancelled, self.previewID == id, self.swipeGeneration == generation, self.swipeAnchor == anchor, self.swipeTask == nil,
                  let first = self.dictionary.ranked(candidates, snapshot: snapshot).first else { return }
            self.bar.show([.init(title: self.smartened(self.dictionary.swipeCased(first, capital: capital, capsLock: caps, names: self.swipeCapitalizesNames)), kind: .normal)])
        }
    }
    private func resolveSwipe(_ points: [CGPoint], anchor: TypingAnchor, uppercase: Bool, capitalize: Bool) {
        // The bar's preview goes, whatever the swipe types.
        clearSuggestions()
        // Like Apple's keyboard, a swipe replaces selected text (Safari selects the whole address).
        let selecting = anchor.selection?.isEmpty == false
        guard swipeField, !emojiOpen, anchor == typingAnchor(),
              selecting || (anchor.after?.first.map({ !$0.isLetter && !$0.isNumber }) ?? true) else { return }
        let before = anchor.before ?? ""
        guard let context = swipeContext(before: before) else { return }
        let snapshot = dictionary.neuralLMReadsField ? dictionary.neuralLM?.snapshot(leftContext: before) : nil
        let limit = snapshot != nil ? SwipeNeuralBlend.candidateLimit : 8
        let capital = swipeCapital(capitalize, before: before)
        swipeGeneration = UUID()
        pendingSwipeAnchor = anchor
        let generation = swipeGeneration
        let ownWords = dictionary.ownWords
        swipeTask = Task { [weak self] in
            guard let self else { return }
            await self.assistant.setOwnWords(ownWords)
            let results = await self.assistant.swipe(points, keys: context.keys, previous: context.previous, limit: limit)
            guard !Task.isCancelled, self.swipeGeneration == generation else { return }
            guard self.isVisible, self.typingAnchor() == anchor else { self.cancelPendingSwipe(); return }
            self.swipeTask = nil; self.pendingSwipeAnchor = nil
            let candidates = self.dictionary.ranked(results, snapshot: snapshot)
                .map { self.smartened(self.dictionary.swipeCased($0, capital: capital, capsLock: uppercase, names: self.swipeCapitalizesNames)) }
            guard let first = candidates.first else {
                self.flash("No matching word. Try tapping.")
                self.drainDeferredInputs()
                return
            }
            // A space stays pending after the word (see `handleKey`), as on Apple's keyboard.
            self.dictionary.confirmPreviousWord(in: self.retroactiveProxySnapshot(anchor), insertingNextWord: true)
            let inserted = (self.swipeNeedsSpace(before: before) ? " " : "") + first
            self.textDocumentProxy.insertText(inserted)
            // A reading that is a text replacement's shortcut is offered as its replacement, the
            // swiped word's first, as Apple's keyboard does after a swipe.
            var alternatives: [String] = []
            let readings = [self.dictionary.textReplacement(for: first)].compactMap { $0 }
                + candidates.dropFirst().map { self.dictionary.textReplacement(for: $0) ?? $0 }
            for item in readings where item != first && !alternatives.contains(item) { alternatives.append(item) }
            self.swipedWord = SwipedWord(inserted: inserted, word: first, alternatives: Array(alternatives.prefix(3)))
            self.updateShift(); self.rebuildKeys(); self.refreshFieldOffers()
            self.syncNeuralTypingLM()
            self.refreshSuggestions()
            self.drainDeferredInputs()
        }
    }
    /// The swipe's other readings in the bar; picking one puts it in the word's place.
    private func showSwipeAlternatives() {
        let anchor = typingAnchor()
        if showShortcut(at: anchor) { return }
        guard let swiped = swipedWord, !swiped.alternatives.isEmpty else { return }
        guard let word = TypingWord(before: anchor.before, after: anchor.after, selection: anchor.selection) else { return }
        // The likeliest in the centre, as on Apple's bar.
        let ordered = swiped.alternatives.count >= 2 ? [swiped.alternatives[1], swiped.alternatives[0]] + swiped.alternatives.dropFirst(2)
                                                     : swiped.alternatives
        let slots = ordered.map {
            (KeyboardBarView.Suggestion(title: $0, kind: EmojiText.isOnlyEmoji($0) ? .emoji : .normal), SuggestedReplacement.Choice.swiped($0))
        }
        showSuggestions(.init(anchor: anchor, word: word, slots: slots))
    }
    /// Puts another of the swipe's readings in its word's place; the word joins the others.
    private func replaceSwipedWord(with reading: String) {
        guard var swiped = swipedWord, textDocumentProxy.documentContextBeforeInput?.hasSuffix(swiped.word) == true else {
            swipedWord = nil
            return
        }
        for _ in swiped.word { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(reading)
        swiped.inserted = String(swiped.inserted.dropLast(swiped.word.count)) + reading
        swiped.alternatives = Array(([swiped.word] + swiped.alternatives.filter { $0 != reading }).prefix(3))
        swiped.word = reading
        swipedWord = swiped
        lastSpace = .distantPast
        updateShift(); rebuildKeys()
        showSwipeAlternatives()
    }
    private func cancelPendingSwipe() {
        previewTask?.cancel(); previewTask = nil; previewID = UUID()
        swipeGeneration = UUID(); swipeTask?.cancel(); swipeTask = nil
        pendingSwipeAnchor = nil; swipeAnchor = nil; deferredGesture = false; deferredInputs.removeAll()
    }
    /// Completed gestures are input, so later keystrokes wait for them instead of cancelling them.
    private func drainDeferredInputs() {
        while swipeTask == nil, !deferredInputs.isEmpty {
            let input = deferredInputs.removeFirst()
            switch input {
            case .key(let action):
                // A letter tapped while the swipe decoded takes the shift it has now, as if typed after the word.
                if case .text(let letter) = action, letter.count == 1, letter.first?.isLetter == true {
                    handleKey(.text(shifted || capsLock ? letter.uppercased() : letter.lowercased()))
                } else { handleKey(action) }
            case .delete: erase()
            case .swipe(let points):
                // Replaying a finished gesture must not change the state of a finger still on the keys.
                resolveSwipe(points, anchor: typingAnchor(), uppercase: capsLock, capitalize: shifted)
            }
        }
    }

    // MARK: Emoji

    lazy var emojiHistory = KeyboardEmojiHistory.shared

    /// Catalog sections, loaded once per keyboard process; recents show immediately without them.
    private var emojiSections: [(group: EmojiGroup, emoji: [String])]?
    private var emojiSectionsTask: Task<Void, Never>?

    /// Opens Apple-style emoji browse mode, replacing the bar and keys with sections and Search emoji.
    private func openEmoji() {
        clearSuggestions(); hideUndo(); hideAllowPasteNotice(); revert = nil; retroactiveState.cursorMoved(); finishedWord = nil; endDeleting(); keys.cancelTouches()
        emojiTask?.cancel(); emojiGeneration = UUID()
        let picker = loadEmojiPicker()
        emojiMode = .browse; emojiQuery = ""
        updateSurfaces(); rebuildKeys()
        loadEmojiCatalogIfNeeded(into: picker, resetPosition: true)
        UIAccessibility.post(notification: .layoutChanged, argument: picker)
    }

    /// Entered only by tapping Search emoji in browse mode: shows the focused field, single emoji
    /// row (faces first when empty), and full QWERTY below typing into emoji search.
    private func enterEmojiSearch() {
        guard emojiMode == .browse else { return }
        endDeleting()
        emojiTask?.cancel(); emojiGeneration = UUID()
        emojiMode = .search; emojiQuery = ""
        keyboardPage = .letters; shifted = false; capsLock = false
        updateSurfaces(); rebuildKeys()
        emojiPicker?.showResults([])
        UIAccessibility.post(notification: .layoutChanged, argument: emojiPicker)
    }

    /// Returns from emoji search to full emoji browse when the smiley key is tapped.
    private func enterEmojiBrowse() {
        guard emojiMode == .search else { return }
        endDeleting()
        emojiTask?.cancel(); emojiGeneration = UUID()
        emojiMode = .browse; emojiQuery = ""
        emojiPicker?.showResults([])
        updateSurfaces(); rebuildKeys()
        if let picker = emojiPicker {
            loadEmojiCatalogIfNeeded(into: picker, resetPosition: false)
        }
        UIAccessibility.post(notification: .layoutChanged, argument: emojiPicker)
    }

    private func loadEmojiCatalogIfNeeded(into picker: EmojiKeyboardView, resetPosition: Bool) {
        if let sections = emojiSections {
            picker.show(recents: emojiHistory.frequentlyUsed, sections: sections)
            if resetPosition { picker.resetPosition() }
            return
        }
        picker.show(recents: emojiHistory.frequentlyUsed, sections: [])
        if resetPosition { picker.resetPosition() }
        guard emojiSectionsTask == nil else { return }
        // Its own task: starting a search must not discard the catalog load.
        emojiSectionsTask = Task { [weak self] in
            guard let self else { return }
            let tones = self.emojiHistory.tones
            let sections = await self.assistant.emojiSections(preferredTones: tones)
            guard !Task.isCancelled else { return }
            self.emojiSectionsTask = nil
            // A long press in Frequently Used may have changed the tone while the grid loaded.
            guard tones == self.emojiHistory.tones else {
                if self.emojiOpen, let picker = self.emojiPicker {
                    self.loadEmojiCatalogIfNeeded(into: picker, resetPosition: false)
                }
                return
            }
            self.emojiSections = sections
            guard self.emojiOpen else { return }
            self.emojiPicker?.show(recents: self.emojiHistory.frequentlyUsed, sections: sections)
        }
    }

    private func closeEmoji() {
        endDeleting()
        emojiTask?.cancel(); emojiGeneration = UUID()
        emojiMode = .closed; emojiQuery = ""
        let route = KeyboardFieldRouting.route(for: textDocumentProxy.keyboardType)
        keyboardPage = route.initialPage == .numbers ? .numbers : .letters
        emojiPicker?.showResults([])
        updateSurfaces(); updateShift(); rebuildKeys(); refreshFieldOffers(); refreshSuggestions()
    }

    private func insertEmoji(_ emoji: String, preferredBase: String? = nil) {
        guard isVisible else { return }
        clearSuggestions(); hideUndo(); hideAllowPasteNotice(); revert = nil; retroactiveState.cursorMoved(); finishedWord = nil; wordTaps = []; swipedWord = nil
        dictionary.touch?.learner.forget(); textDocumentProxy.insertText(emoji)
        refreshFieldOffers()
        guard !secureField else { return }
        // The emoji keyboard's recent emoji update the next time it opens, as on Apple's keyboard.
        emojiHistory.record(emoji, preferredBase: preferredBase)
        if let base = preferredBase {
            if var sections = emojiSections {
                let library = EmojiLibrary.shared
                for index in sections.indices {
                    sections[index].emoji = sections[index].emoji.map { symbol in
                        (library?.baseEmoji(for: symbol) ?? symbol) == base ? emoji : symbol
                    }
                }
                emojiSections = sections
            }
            emojiPicker?.updatePreferredSkinTone(base: base, variant: emoji)
        }
    }
    private func ensureEmojiRecents() -> EmojiRecentsView {
        if let emojiRecents { return emojiRecents }
        let recents = EmojiRecentsView()
        recents.isHidden = true
        recents.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        keys.addSubview(recents)
        emojiRecents = recents
        return recents
    }

    /// Holding the emoji key shows up to eight recent emoji in the keys' place; the one under the
    /// finger when it lifts is typed.
    private func holdEmoji(_ hold: TypingKeyboardView.EmojiHold) {
        switch hold {
        case .began(let point):
            let recents = ensureEmojiRecents()
            recents.show(Array(emojiHistory.recents.prefix(8)))
            recents.frame = keys.bounds
            recents.isHidden = false
            recents.select(at: point)
        case .moved(let point):
            emojiRecents?.select(at: point)
        case .ended(let point):
            guard let recents = emojiRecents else { return }
            recents.isHidden = true
            guard let point else { return }
            recents.select(at: point)
            if let emoji = recents.selected { insertEmoji(emoji); updateShift(); rebuildKeys() }
        }
    }
    /// Shows the active surface: Options Screen over keys, emoji browse (full keyboard), emoji search
    /// over keys, or the Keyboard Bar over keys.
    private func updateSurfaces() {
        filterMenu?.removeFromSuperview()
        // Only typing pins the key rows. Keep Close and Search visible while iOS
        // resizes the host by letting the grid, list or search keys take the remaining space.
        keysHeight.isActive = !optionsScreenOpen && !emojiOpen
        emojiHeight?.isActive = emojiSearchOpen
        optionsScreenHeight?.isActive = optionsScreenModel.searching
        optionsScreenHost?.view.isHidden = !optionsScreenOpen
        bar.isHidden = emojiOpen || optionsScreenOpen
        emojiPicker?.isHidden = optionsScreenOpen || !emojiOpen
        keys.isHidden = optionsScreenOpen
            ? !optionsScreenModel.searching
            : emojiMode == .browse
        emojiPicker?.mode = emojiSearchOpen ? .search : .browse
        emojiPicker?.configure(query: emojiQuery)
        view.setNeedsLayout()
    }

    // MARK: Panel and style

    private func configureSurfaces() {
        optionsScreenModel.onInsert = { [weak self] insertion in
            guard let self, self.isVisible else { return }
            self.hideUndo()
            self.hideAllowPasteNotice()
            // Clipboard text goes in exactly as copied; dictations and shortcuts fit the text around them.
            let text = insertion.text
            self.dictionary.interruptTyping()
            self.wordTaps = []
            self.textDocumentProxy.insertText(insertion.verbatim ? text : InsertionFormatter.format(text, context: self.context()))
            self.closeOptionsScreen()
        }
        optionsScreenModel.onRetranscribe = { [weak self] entry in
            guard self?.isVisible == true, self?.fullAccess == true, let store = self?.store,
                  let host = self?.view, let local = self?.local else { throw CancellationError() }
            self?.neuralLM.yieldForDictation()
            self?.suspendLingoboard()
            return try await local.retranscribe(entry, host: host, store: store)
        }
        optionsScreenModel.onCopy = { [weak self] text in self?.copy(text) }
        optionsScreenModel.onSaveToNotes = { [weak self] text in self?.saveToNotes(text) }
        optionsScreenModel.onDeleteHistory = { [weak self] id in self?.deleteHistory(id) }
        optionsScreenModel.onClose = { [weak self] in self?.closeOptionsScreen() }
        optionsScreenModel.onShowFilter = { [weak self] frame in self?.showFilter(below: frame) }
        optionsScreenModel.onLayoutChange = { [weak self] in
            guard let self else { return }
            keyboardPage = .letters
            capsLock = false
            updateSurfaces()
            updateShift()
            rebuildKeys()
        }
        optionsScreenModel.onKeysChange = { [weak self] in self?.updateShift(); self?.rebuildKeys() }
        optionsScreenModel.onDeleteClipboard = { [weak self] item in self?.deleteClipboardEntry(item) }
    }

    /// Search only owns the strip above the keys. Present on the stack so the menu
    /// can cover the keys and dismiss without typing into the search field.
    private func showFilter(below frame: CGRect) {
        guard let host = optionsScreenHost, optionsScreenModel.page == .recents else { return }
        filterMenu?.removeFromSuperview()
        keys.feedback()
        let menu = KeyboardDropdown()
        menu.onPress = { [weak self] in self?.keys.feedback() }
        menu.onDismiss = { [weak menu] in menu?.removeFromSuperview() }
        for filter in OptionsScreenModel.Filter.allCases {
            menu.addItem(filter.rawValue, icon: filter.icon, selected: filter == optionsScreenModel.filter) { [weak self, weak menu] in
                menu?.removeFromSuperview()
                self?.optionsScreenModel.selectFilter(filter)
            }
        }
        filterMenu = menu
        menu.present(in: stack, below: host.view.convert(frame, to: stack))
    }

    /// Dictation history and Shortcuts come from TalkMate's shared storage, and the clipboard
    /// from iOS, which a keyboard reaches only with Full Access. The keys search the list.
    private func openOptionsScreen(_ page: OptionsScreenModel.Page) {
        clearSuggestions(); hideUndo(); hideAllowPasteNotice(); revert = nil; retroactiveState.cursorMoved(); finishedWord = nil; endDeleting(); keys.cancelTouches()
        loadOptionsScreen()
        let generation = UUID()
        optionsScreenGeneration = generation
        optionsScreenModel.available = fullAccess && store != nil
        optionsScreenModel.open(page)
        // Search starts lowercase on the letters, as the emoji search does.
        keyboardPage = .letters; capsLock = false
        updateSurfaces(); updateShift(); rebuildKeys()
        guard let store, optionsScreenModel.available else { return }
        if page == .recents { captureClipboard() }
        let pendingClipboard = clipboardWrite
        Task { [weak self] in
            await pendingClipboard?.value
            let clipboard = (try? await store.clipboard()) ?? []
            let history = (try? await store.history(limit: 50, now: Date())) ?? []
            let recorded: Set<UUID> = page == .recents ? await Task.detached {
                guard let recordings = DictationRecordings.shared else { return Set<UUID>() }
                return Set(history.map(\.id).filter(recordings.contains))
            }.value : []
            let shortcuts = (try? await store.settings(now: Date()))?.shortcuts ?? []
            guard let self, self.optionsScreenOpen, self.optionsScreenGeneration == generation else { return }
            self.typedShortcuts = TypedShortcuts(shortcuts)
            self.optionsScreenModel.load(history: history, recorded: recorded, clipboard: clipboard, shortcuts: shortcuts)
            self.rebuildKeys()
        }
    }

    /// The Options Screen, built on first use. It takes the bar's place over the keys while it is open;
    /// layout then sets its height.
    private func loadOptionsScreen() {
        guard optionsScreenHost == nil else { return }
        let host = OptionsScreenHost.make(model: optionsScreenModel)
        addChild(host)
        stack.insertArrangedSubview(host.view, at: stack.arrangedSubviews.firstIndex(of: keys) ?? 0)
        host.didMove(toParent: self)
        optionsScreenHeight = host.view.heightAnchor.constraint(equalToConstant: OptionsScreenView.searchHeight)
        optionsScreenHeight?.priority = .init(999)
        optionsScreenHost = host
    }

    private func closeOptionsScreen() {
        keys.cancelTouches()
        optionsScreenModel.close()
        let route = KeyboardFieldRouting.route(for: textDocumentProxy.keyboardType)
        keyboardPage = route.initialPage == .numbers ? .numbers : .letters
        capsLock = false
        updateSurfaces(); updateShift(); rebuildKeys(); refreshFieldOffers(); refreshSuggestions()
    }

    // MARK: Recent Dictations actions

    /// Saves a dictation transcript as a new note in TalkMate's shared storage.
    private func saveToNotes(_ text: String) {
        guard fullAccess, let store else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let generation = optionsScreenGeneration
        let note = Note(html: NoteText.html(fromPlainText: text))
        Task { [weak self] in
            do {
                try await store.saveNote(note)
            } catch {
                guard let self, self.optionsScreenOpen, self.optionsScreenGeneration == generation else { return }
                self.optionsScreenModel.notify("Couldn't save to Notes. Try again.")
                return
            }
            guard let self, self.optionsScreenOpen, self.optionsScreenGeneration == generation else { return }
            self.optionsScreenModel.confirm("Saved to Notes")
        }
    }

    /// Called only once Undo has ended. A failed delete must leave the recording alone.
    private func deleteHistory(_ id: UUID) {
        guard fullAccess, let store else { return }
        let generation = optionsScreenGeneration
        Task { [weak self] in
            do {
                try await store.deleteHistory(id, recordings: .shared)
            } catch {
                guard let self, self.optionsScreenModel.page == .recents,
                      self.optionsScreenGeneration == generation else { return }
                self.openOptionsScreen(.recents)
                self.optionsScreenModel.notify("Couldn't delete the dictation. Try again.")
            }
        }
    }

    // MARK: Clipboard

    /// The keyboard's list before it moved into shared storage.
    private static let clipboardKey = "clipboard.items"
    private var clipboardWrite: Task<Void, Never>?
    private var checkedClipboardChange: Int?
    /// The clipboard's change count when it was last read, so it is read, and iOS asks to allow
    /// pasting, only when something new was copied.
    private static let clipboardCountKey = "clipboard.changeCount"

    private var fieldIsEmpty: Bool {
        !textDocumentProxy.hasText
            && (textDocumentProxy.documentContextBeforeInput ?? "").isEmpty
            && (textDocumentProxy.documentContextAfterInput ?? "").isEmpty
            && (textDocumentProxy.selectedText ?? "").isEmpty
    }

    /// Empty-field actions and guidance share the same visibility and text checks.
    /// Paste only needs pasteboard metadata until the user taps it.
    private func refreshFieldOffers() {
        guard isVisible, !emojiOpen, !optionsScreenOpen, !dictationActive else {
            bar.showsAutoFillHint = false
            bar.clipboardOffer = nil
            return
        }
        let proxy = textDocumentProxy
        let contentType: UITextContentType? = proxy.textContentType ?? nil
        let empty = fieldIsEmpty
        let loginField = contentType == .username || contentType == .emailAddress
            || (contentType?.rawValue.isEmpty != false && proxy.keyboardType == .emailAddress)
        bar.showsAutoFillHint = empty && loginField && proxy.isSecureTextEntry != true
        bar.clipboardOffer = clipboardTracker.offer(
            textContentType: contentType,
            keyboardType: proxy.keyboardType,
            autocorrectionType: proxy.autocorrectionType,
            fieldIsEmpty: empty,
            hasFullAccess: fullAccess
        )
    }

    /// Reads the pasteboard once on an explicit Paste tap, inserts the text, records history, and
    /// points to iOS Settings › TalkMate › Paste from Other Apps if iOS prompted or refused.
    private func pasteFromClipboard() {
        guard isVisible, fullAccess else { return }
        hideUndo()
        hideAllowPasteNotice()
        let pasteboard = UIPasteboard.general
        let snap = KeyboardClipboardTracker.snapshot(of: pasteboard, bypassCache: true)
        guard snap.holdsPasteableText else {
            refreshFieldOffers()
            return
        }
        let start = ProcessInfo.processInfo.systemUptime
        let read = clipboardTracker.read(pasteboard)
        let readDuration = ProcessInfo.processInfo.systemUptime - start
        let text = read.flatMap { $0.isEmpty ? nil : $0 }
        guard pasteboard.changeCount == snap.changeCount else {
            refreshFieldOffers()
            return
        }
        let refused = read == nil
        let pointsToSetting = clipboardTracker.shouldPointToAllowPaste(readDuration: readDuration, refused: refused)
        guard let text else {
            if refused { showAllowPasteNotice(.refused) }
            refreshFieldOffers()
            return
        }
        let changeCount = snap.changeCount
        clipboardTracker.markPasted(changeCount: changeCount)
        UserDefaults.standard.set(changeCount, forKey: Self.clipboardCountKey)
        rememberCopy(text)
        if !pointsToSetting, readDuration < KeyboardClipboardTracker.askedReadDuration {
            clipboardTracker.recordSilentPaste(changeCount: changeCount)
        }
        clearSuggestions()
        revert = nil
        retroactiveState.clearTransient()
        finishedWord = nil
        wordTaps = []
        swipedWord = nil
        dictionary.touch?.learner.forget()
        dictionary.interruptTyping()
        textDocumentProxy.insertText(text)
        updateShift()
        rebuildKeys()
        if pointsToSetting { showAllowPasteNotice(.prompted) }
        refreshFieldOffers()
        syncNeuralTypingLM()
        refreshSuggestions()
    }

    private func showAllowPasteNotice(_ notice: KeyboardClipboardNotice) {
        allowPasteHideTask?.cancel()
        bar.actionNotice = notice
        UIAccessibility.post(notification: .announcement, argument: notice.announcement)
        allowPasteHideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.hideAllowPasteNotice()
        }
    }

    private func hideAllowPasteNotice() {
        allowPasteHideTask?.cancel()
        allowPasteHideTask = nil
        bar.actionNotice = nil
    }

    private func openPasteSettings() {
        hideAllowPasteNotice()
        ContainingAppOpener.open(SetupLink.pasteSettings.url, from: self)
    }

    private func rememberCopy(_ text: String) {
        guard ClipboardHistory.keeps(text) else { return }
        let previous = clipboardWrite
        let opening = storeOpening
        clipboardWrite = Task { [weak self] in
            await previous?.value
            await opening?.value
            guard let self, self.fullAccess, let store = self.store else { return }
            guard let items = try? await store.editClipboard({ ClipboardHistory.adding(text, to: $0) }) else { return }
            if self.optionsScreenModel.page == .recents { self.optionsScreenModel.clipboard = items }
            self.clipboardChanged(store)
        }
    }

    /// Check once per copy while visible. Only Recents and Paste may initiate paste access.
    private func captureSharedClipboard() {
        guard fullAccess, store != nil, clipboardTracker.pastesWithoutAsking, !secureField else { return }
        let change = UIPasteboard.general.changeCount
        guard checkedClipboardChange != change else { return }
        checkedClipboardChange = change
        guard NetworkSync.keyboardSharesClipboard else { return }
        captureClipboard(automatic: true)
    }

    private func captureClipboard(automatic: Bool = false) {
        let board = UIPasteboard.general
        if let text = Self.newClipboardText(changeCount: board.changeCount, defaults: .standard,
                                            automatic: automatic, read: clipboardTracker.read(board, forHistory: true)) {
            rememberCopy(text)
        }
    }

    /// A refused read must leave the same copy eligible on the next visit to Recents.
    static func newClipboardText(changeCount: Int, defaults: UserDefaults, automatic: Bool = false,
                                 read: @autoclosure () -> String?) -> String? {
        guard defaults.object(forKey: clipboardCountKey) as? Int != changeCount,
              let text = read() else { return nil }
        if automatic, !ClipboardHistory.canCaptureAutomatically(text) { return nil }
        defaults.set(changeCount, forKey: clipboardCountKey)
        return ClipboardHistory.keeps(text) ? text : nil
    }

    /// The Copy buttons copy here, and the copy joins the Clipboard list without reading it back.
    private func copy(_ text: String) {
        UIPasteboard.general.string = text
        let changeCount = UIPasteboard.general.changeCount
        UserDefaults.standard.set(changeCount, forKey: Self.clipboardCountKey)
        clipboardTracker.markOwnedCopy(changeCount: changeCount)
        rememberCopy(text)
    }

    private func deleteClipboardEntry(_ item: ClipboardEntry) {
        guard let store, let index = optionsScreenModel.clipboard.firstIndex(where: { $0.id == item.id }) else { return }
        let generation = optionsScreenGeneration
        let previous = clipboardWrite
        clipboardWrite = Task { [weak self] in
            await previous?.value
            let items = try? await store.editClipboard { $0.filter { $0.id != item.id } }
            guard let self, let items else { return }
            self.clipboardChanged(store)
            guard self.optionsScreenGeneration == generation else { return }
            self.optionsScreenModel.clipboard = items
            self.rebuildKeys()
            self.optionsScreenModel.notify("Deleted from Clipboard", undo: { [weak self] in
                Task { [weak self] in
                    let restored = try? await store.editClipboard { current in
                        guard !current.contains(where: { $0.id == item.id || $0.text == item.text }) else { return current }
                        var entries = current
                        entries.insert(item, at: min(index, entries.count))
                        return entries
                    }
                    guard let self, let restored else { return }
                    self.clipboardChanged(store)
                    guard self.optionsScreenGeneration == generation else { return }
                    self.optionsScreenModel.clipboard = restored
                    self.rebuildKeys()
                }
            })
        }
    }

    private func clipboardChanged(_ store: TransportStore) {
        KeyboardPreferences.store?.keyboardClipboardRevision = UUID().uuidString
        if NetworkSync.keyboardSharesClipboard { syncKeyboard(store) }
    }

    /// A copy can arrive after the appearance sync has already read the list.
    /// Finish the cancelled pass before the next one uses the same store and ledger.
    private func syncKeyboard(_ store: TransportStore) {
        guard isVisible, fullAccess, self.store === store else { return }
        let previous = keyboardSync
        previous?.cancel()
        keyboardSync = Task(priority: .utility) { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await NetworkSync.syncKeyboard(store: store) { [weak self] in
                KeyboardPreferences.store?.keyboardClipboardRevision = UUID().uuidString
                let settings = try? await store.settings(now: Date())
                guard let self, self.isVisible, self.fullAccess, self.store === store, !Task.isCancelled else { return }
                if let settings {
                    self.dictionary.setVocabulary(settings)
                    self.typedShortcuts = TypedShortcuts(settings.shortcuts)
                    if self.optionsScreenOpen { self.optionsScreenModel.shortcuts = settings.shortcuts }
                    self.refreshSuggestions()
                }
                if self.optionsScreenModel.page == .recents, let items = try? await store.clipboard(),
                   self.optionsScreenModel.page == .recents, !Task.isCancelled {
                    self.optionsScreenModel.clipboard = items
                }
            }
        }
    }

    /// Opens TalkMate's shared storage off the main thread, so the keys never wait for it. The store
    /// from the last appearance, if any, serves until the new one is open.
    private func openStore() {
        storeOpening?.cancel()
        keyboardSync?.cancel()
        guard fullAccess else {
            store = nil
            storeFailed = false
            dictionary.setVocabulary(nil)
            typedShortcuts = TypedShortcuts([])
            return
        }
        storeOpening = Task { [weak self] in
            let opened = await Task.detached(priority: .userInitiated) { try? SharedContainer.open() }.value
            if let opened, let data = UserDefaults.standard.data(forKey: Self.clipboardKey),
               let legacy = try? JSONDecoder().decode([ClipboardEntry].self, from: data) {
                do {
                    try await opened.migrateClipboard(legacy)
                    UserDefaults.standard.removeObject(forKey: Self.clipboardKey)
                } catch { /* Keep the original list for the next opening. */ }
            }
            guard let self, !Task.isCancelled, self.isVisible else { return }
            self.store = opened ?? self.store
            self.storeFailed = self.store == nil
            self.resumeIfReady()
            self.updateDictation()
            // A page opened before the store was ready showed as unavailable.
            if let page = self.optionsScreenModel.page, !self.optionsScreenModel.available { self.openOptionsScreen(page) }
            // Dictation waits for storeOpening. Never put network work on that path.
            if let opened { self.syncKeyboard(opened) }
            if let store = self.store, self.settings.contains(.shortcuts) || self.settings.contains(.autocorrect) {
                do {
                    let settings = try await store.settings(now: Date())
                    guard !Task.isCancelled, self.isVisible else { return }
                    self.dictionary.setVocabulary(settings)
                    self.typedShortcuts = TypedShortcuts(settings?.shortcuts ?? [])
                    self.refreshSuggestions()
                } catch {
                    self.typedShortcuts = TypedShortcuts([])
                    self.dictionary.setVocabulary(nil)
                }
            }
        }
    }

    private func updateEmojiSearch() {
        emojiTask?.cancel(); emojiGeneration = UUID()
        let generation = emojiGeneration, query = emojiQuery
        emojiPicker?.configure(query: query)
        // Without a query the search strip starts with faces, so there is nothing to search.
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let tones = emojiHistory.tones, usage = emojiHistory.usage
        emojiTask = Task { [weak self] in
            guard let self else { return }
            let entries = await self.assistant.searchEmoji(query, preferredTones: tones, usage: usage)
            guard !Task.isCancelled, self.emojiSearchOpen, self.emojiGeneration == generation else { return }
            self.emojiPicker?.showResults(entries)
        }
    }

    // MARK: Space and Delete

    /// Inserts a space (or double-space period). Returns `true` when a plain space was inserted.
    @discardableResult
    private func insertSpace() -> Bool {
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        let sentenceMode = textDocumentProxy.keyboardType != .emailAddress && textDocumentProxy.keyboardType != .URL
        if sentenceMode, settings.contains(.periodShortcut), Date().timeIntervalSince(lastSpace) < 0.35, before.hasSuffix(" "),
           let previous = before.dropLast().last, previous.isLetter || previous.isNumber {
            revert = nil
            retroactiveState.clearTransient()
            finishedWord = nil
            textDocumentProxy.deleteBackward(); type(". "); lastSpace = .distantPast
            return false
        } else {
            type(" "); lastSpace = Date()
            return true
        }
    }
    private func beginDeleting() {
        stopReturnSelection()
        clearDismissedReturnMark()
        returnMark = nil
        bar.closeOptions()
        guard !keys.isDraggingCursor else { return }
        backspaceRepeat?.cancel()
        isDeleting = true
        if !emojiOpen, !optionsScreenOpen, revert == nil, retroactiveState.liveUndo == nil {
            if let selected = textDocumentProxy.selectedText, !selected.isEmpty {
                initialDeletedText = selected
            } else if let last = textDocumentProxy.documentContextBeforeInput?.last {
                initialDeletedText = String(last)
            } else {
                initialDeletedText = nil
            }
        } else {
            initialDeletedText = nil
        }
        erase()
        guard isDeleting, isVisible else { return }
        backspaceRepeat = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(450))
                let started = Date()
                while !Task.isCancelled, self?.isDeleting == true, self?.isVisible == true {
                    // Like Apple's, a long hold speeds up to whole words.
                    if Date().timeIntervalSince(started) > 1.8 {
                        self?.eraseWord()
                        try await Task.sleep(for: .milliseconds(220))
                    } else {
                        self?.erase()
                        try await Task.sleep(for: .milliseconds(85))
                    }
                }
            } catch { }
        }
    }
    private func beginDeleteSwipe(startX: CGFloat, step: CGFloat) {
        backspaceRepeat?.cancel(); backspaceRepeat = nil
        guard swipeTask == nil, !emojiOpen, !optionsScreenOpen else { return }
        clearSuggestions()
        hideUndo()
        hideAllowPasteNotice()
        revert = nil
        retroactiveState.cursorMoved()
        finishedWord = nil
        wordTaps = []
        swipedWord = nil
        dictionary.touch?.learner.forget()
        let initial = initialDeletedText
        initialDeletedText = nil
        deleteSwipe = DeleteWordSwipe(startX: startX, step: step, initialDeleted: initial)
    }
    private func moveDeleteSwipe(to x: CGFloat) {
        guard var swipe = deleteSwipe else { return }
        let (_, changed) = swipe.move(
            to: x,
            readBefore: { textDocumentProxy.documentContextBeforeInput },
            deleteBackward: { count in
                for _ in 0..<count { textDocumentProxy.deleteBackward() }
            },
            insertText: { textDocumentProxy.insertText($0) },
            onStep: { keys.selectionFeedback() }
        )
        deleteSwipe = swipe
        if changed { updateShift() }
    }
    /// Deletes back to the previous word boundary, including trailing spaces.
    private func eraseWord() {
        guard swipeTask == nil, !emojiSearchOpen, !optionsScreenOpen else { erase(); return }
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        guard !before.isEmpty else { erase(); return }
        let count = DeleteWordSwipe.wordLength(before: before) ?? 1
        if fieldLearns { dictionary.willErase(in: retroactiveProxySnapshot()) }
        clearSuggestions(); hideUndo(); hideAllowPasteNotice(); revert = nil; retroactiveState.cursorMoved(); finishedWord = nil; wordTaps = []; swipedWord = nil; dictionary.touch?.learner.forget()
        for _ in 0..<max(1, count) { textDocumentProxy.deleteBackward() }
        updateShift()
    }
    private func endDeleting() {
        backspaceRepeat?.cancel(); backspaceRepeat = nil
        deleteSwipe?.finish(); deleteSwipe = nil
        initialDeletedText = nil
        isDeleting = false
        rebuildKeys()
        refreshFieldOffers()
        refreshSuggestions()
    }
}

/// Shared across keyboard presentations, kept in the extension so it works without Full Access.
@MainActor
final class KeyboardEmojiHistory {
    static let shared = KeyboardEmojiHistory(defaults: .standard)
    private let defaults: UserDefaults?
    private(set) var recents: [String]
    private(set) var tones: [String: String]
    private(set) var usage: EmojiUsage

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        let saved = defaults?.stringArray(forKey: "emoji.recents") ?? EmojiGroup.defaultRecents
        let preferred = defaults?.dictionary(forKey: "emoji.skinTones") as? [String: String] ?? [:]
        tones = preferred
        recents = Self.display(saved, tones: preferred)
        usage = defaults?.data(forKey: "emoji.usage").flatMap { try? JSONDecoder().decode(EmojiUsage.self, from: $0) } ?? EmojiUsage()
    }

    /// Holding the emoji key still offers the last eight picks in order. The grid starts
    /// with favourites, then fills any spare spaces with recent picks and familiar defaults.
    var frequentlyUsed: [String] {
        let favourites = usage.scores().sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        return Self.display(favourites.map(\.key) + recents + EmojiGroup.defaultRecents, tones: tones)
    }

    private static func display(_ symbols: [String], tones: [String: String]) -> [String] {
        var seen: Set<String> = []
        return Array(symbols.map(EmojiText.withoutSkinTone)
            .filter { seen.insert($0).inserted }.map { tones[$0] ?? $0 }.prefix(30))
    }

    func record(_ symbol: String, preferredBase: String? = nil) {
        if let base = preferredBase {
            tones[base] = base == symbol ? nil : symbol
            defaults?.set(tones, forKey: "emoji.skinTones")
        }
        let base = EmojiText.withoutSkinTone(symbol)
        recents = EmojiGroup.recording(tones[base] ?? base, in: recents)
        defaults?.set(recents, forKey: "emoji.recents")
        usage.record(base)
        defaults?.set(try? JSONEncoder().encode(usage), forKey: "emoji.usage")
    }
}

/// UIKit has no public extension API for the outer keyboard frame. Limit this undocumented
/// lookup to geometry and leave the usual spacing alone if any part is unavailable.
@MainActor
private struct KeyboardFrameReader {
    private let client: NSObject

    init?() {
        guard let type = NSClassFromString("_UIKeyboardArbiterClientInputDestination") as? NSObject.Type,
              type.instancesRespond(to: NSSelectorFromString("currentClientState")) else { return nil }
        client = type.init()
    }

    var visibleFrame: CGRect? {
        guard let state = client.value(forKey: "currentClientState") as? NSObject,
              state.responds(to: NSSelectorFromString("keyboardOnScreen")),
              (state.value(forKey: "keyboardOnScreen") as? NSNumber)?.boolValue == true,
              state.responds(to: NSSelectorFromString("keyboardPosition")),
              let position = state.value(forKey: "keyboardPosition") as? NSValue,
              strcmp(position.objCType, NSValue(cgRect: .zero).objCType) == 0 else { return nil }
        return position.cgRectValue
    }
}

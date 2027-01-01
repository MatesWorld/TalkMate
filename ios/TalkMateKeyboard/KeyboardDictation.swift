import AVFAudio
import os
import UIKit
import TalkMateCore
import TalkMateStorage

/// All dictation runs here, in the keyboard: it records through `KeyboardMicrophone`, and runs
/// TalkMate's speech model, text rules and AI Text Cleanup from the models in the App Group. While
/// the Connected Computer answers, its models run in place of the keyboard's (see `ComputerLink`).
///
/// Each model runs on the keyboard's GPU page (`KeyboardGPUEngine`) where it can, outside the
/// keyboard's memory, and otherwise in the keyboard's own process, as the native path. Each falls
/// back on its own: speech the page cannot run, such as a model other than Cohere Transcribe 2
/// Nano, runs natively beside cleanup on the page, and the other way round. When the page itself
/// fails, both run natively for that dictation, and the page opens again for the next one.
///
/// iOS ends a keyboard that passes its memory limit, which is far below an app's. So a model loads
/// only while there is room for it (`KeyboardMemory`), and one that ended the keyboard is left
/// alone (`ModelGuard`). When Talk cannot dictate, `blocker` says why, and the Keyboard Bar says so;
/// without the cleanup model the text is delivered as transcribed.
@MainActor
final class KeyboardDictation {
    /// One for the keyboard's whole process, so a keyboard iOS makes again in the same process
    /// finds the models already loaded.
    static let shared = KeyboardDictation()

    private init() {
        // What an older TalkMate left in its temporary folder. Recordings are kept in
        // `DictationRecordings` now.
        Task.detached(priority: .utility) { KeyboardPCMFile.purgeAbandonedFiles() }
        gpu.log = { KeyboardDictationLog.write($0) }
        gpu.onChange = { [weak self] in self?.onChange?() }
    }

    /// How a dictation ended.
    enum Ending {
        /// Text can still go into the field while History is unavailable.
        case text(String, spoken: String, id: UUID, isRetry: Bool, saved: Bool)
        /// Nothing to deliver, and why.
        case message(String)
        /// Nothing to deliver, as Talk cannot dictate now, for this reason.
        case blocked(DictationBlocker)
        case cancelled
    }

    /// The dictation in progress, or nil.
    private(set) var phase: DictationButtonState.Phase?
    /// True while a dictation session is active.
    var isActive: Bool { phase != nil || retranscribing }
    private(set) var retranscribing = false
    /// True while TalkMate's local speech model is loading in the background.
    var isSpeechLoading: Bool { speechLoad != nil }
    /// The microphone in use, as the Dictation Screen names it while listening.
    private(set) var microphoneName: String?
    /// This dictation says that this device took over from the paired Connected Computer, and why,
    /// while the spinner turns (`ComputerTakeover`).
    private(set) var takeover: ComputerTakeover.Reason?
    /// Called when `phase` or `available` may have changed.
    var onChange: (() -> Void)?
    /// The level of the audio just heard, from 0 to 1, for the waveform.
    var onLevel: ((Float) -> Void)?
    var onEnd: ((Ending) -> Void)?
    var onPreview: ((_ text: String, _ beforeCleanup: Bool) -> Void)?
    var canPreview: (() -> Bool)?

    private func partial(_ text: String, id: UUID) {
        guard recording?.id == id, phase == .recording else { return }
        onPreview?(text, false)
    }
    /// The text around the original insertion point, excluding any preview.
    var documentContext: (() -> DocumentContext)?

    private lazy var speech = SpeechRecognizer(parallelChunkConcurrency: 1) { [weak self] directory in
        try await self?.speechMayLoad(directory)
    }
    /// Read now, while the keyboard has just started and loaded no model.
    private let startFootprint = KeyboardMemory.startFootprint
    private let cleaner = TextCleaner()
    private let gpu = KeyboardGPUEngine.shared
    /// The GPU page's models loading ahead of a dictation.
    private var pagePreparation: Task<Void, Never>?
    /// Which page preparation `pagePreparation` is, so only that one clears it.
    private var pagePreparationID: UUID?
    /// Every dictation's recording (`DictationRecordings`), in the App Group, where TalkMate can
    /// re-transcribe it. Nil without the App Group, where the keyboard cannot dictate either.
    private let recordings = DictationRecordings.shared
    /// The recordings this process is transcribing now, or resuming.
    private var inFlight: Set<UUID> = []
    private var resuming: Task<Void, Never>?
    /// Recordings waiting for their text tried since the keyboard last appeared: each is tried
    /// once per appearance.
    private var triedSinceAppearing: Set<UUID> = []
    private var microphone: KeyboardMicrophone?
    /// Enforces headroom checks and the 5-minute cooldown after an iOS memory warning.
    private var memoryPolicy = KeyboardMemoryPolicy()
    /// A memory warning arrived during an active dictation: unload models as soon as it ends.
    private var releaseAfterDictation = false
    /// Cached free-storage check (refreshed at most every 5 s or on keyboard appear).
    private var cachedStorageLow: (value: Bool, updatedAt: Date)?
    /// Watches the speech model while it loads and while a dictation runs it, and clears its count
    /// only once a transcription comes through. It is not rested after ending the keyboard: Talk
    /// says so, and its next tap tries again.
    private var speechGuard = ModelGuard(name: "speech", rests: false)
    /// One for each cleanup model, made at launch, when each notes whether it ended the keyboard.
    private var cleanupGuards = Dictionary(uniqueKeysWithValues: CleanupModel.allCases.map {
        ($0, ModelGuard(name: $0 == .lite ? "cleanup.lite" : "cleanup.\($0.rawValue)", rests: true))
    })
    /// The cleanup model last loaded or run, whose guard watches it.
    private var cleanupInUse = CleanupModel.lite
    private var cleanupGuard: ModelGuard { guardFor(cleanupInUse) }
    /// The cleanup model loaded in this keyboard, which then needs no more room. Its guard still
    /// watches each cleanup: a longer dictation needs more memory.
    private var cleanupLoaded: CleanupModel?
    /// The speech model did not load or run. Talk says so until it is tapped again.
    private var failed = false
    /// A tap on Talk lets the next dictation try a speech model that ended the keyboard twice. Its
    /// count clears only once a transcription comes through, so a retry that ends the keyboard
    /// again leaves the model alone, and the keyboard does not load it by itself.
    private var retrying = false
    /// Whether the Connected Computer answered last as `ComputerState.ready`. It then does all the
    /// work, and this device's speech and cleanup models need no room in this keyboard.
    private var computerSpeech = false
    /// Whether the Connected Computer's API model transcribes for this device: the whole recording
    /// goes there at Stop, so nothing is transcribed ahead.
    private var computerPaidSpeech = false
    /// Only speech availability affects the Talk Button. Read the full choice at Talk.
    private var hasPersonalSpeech = false
    private var connections = CleanupConnections()
    /// Whether the Connected Computer has been asked since the keyboard started. Until then,
    /// nothing loads this device's speech model ahead, as the computer may transcribe instead.
    private var computerKnown = false
    /// Counts releases of the models, so a load that finishes after one does not count as loaded.
    private var releases = 0
    /// The speech model's folder once it has loaded, and its load in progress.
    private var speechLoaded: URL?
    private var speechLoad: Task<Void, Never>?
    /// True only while TalkMate's own Core ML speech model is actively decoding in `transcript`.
    private var localTranscribing = false
    private var cleanupPreparation: Task<Void, Never>?
    nonisolated private static let audioSessionQueue = DispatchQueue(label: "talkmate.keyboard.audioSession")
    private var recording: Recording?
    /// The last dictation, while the Dictation Screen offers Retry because no speech model could
    /// hear it (`SpeechNotHeard`). Its recording is the one in `recordings`, still waiting for its
    /// text: letting go of Retry leaves it there, to be transcribed when the keyboard next appears.
    private var kept: Recording?
    /// iOS may show the next keyboard before dismissing the previous one.
    private weak var keyboardHost: UIView?
    private var work: Task<Void, Never>?
    private var fieldTiming: (id: UUID, timing: DictationTiming)?

    private var hidden: DictationRecordings.Hidden?
    private var hiddenTimeout: Task<Void, Never>?
    private var resumeCheck: Task<Void, Never>?
    private var startTimeout: Task<Void, Never>?
    private var restoreTask: Task<Void, Never>?
    private var restoreGeneration: UInt64 = 0
    private var awaitingStopGeneration: UInt64?
    private var pendingOtherAudioRestore = false

    private struct AudioSessionSetup: Sendable {
        let preferredName: String?
        let playingAtStart: Bool
    }

    /// One dictation, from Talk until its text is delivered.
    private struct Recording {
        let id: UUID
        let store: TransportStore
        let root: URL
        let speechDirectory: URL
        let pcmFile: KeyboardPCMFile
        var access: DictationRecordings.Access?
        var settings = DictationSettings()
        /// Setup's email try asks for its format without saving it; read at Talk, in setup's screen.
        let format = KeyboardPreferences.formatOverride
        /// Only a completed tap may follow the user into another keyboard controller.
        var handsFree = false
        var resampler: SpeechResampler?
        var level = SpeechLevel()
        /// The loudest the waveform showed, from 0 to 1, for the log: near 0 means no speech reached it.
        var loudest: Float = 0
        /// Samples already handed to recognition, which transcribes them while the person keeps talking.
        var aheadOffset = 0
        var ahead: Task<Void, Never>?
        /// Whether other audio, such as music, was playing when the microphone took over.
        var otherAudio = false
        /// When the dictation was made, as History dates it.
        var createdAt = Date()
        /// A recording with a History entry must never reinsert it after deletion.
        var inHistory = false
        /// Only a live dictation drives the Dictation Screen.
        enum Purpose { case live, waiting, retranscription }
        var purpose = Purpose.live
        /// The provider of this device's API key that transcribes this dictation, known at Talk:
        /// this device's own models then load only should it fail.
        var apiSpeech: APIProvider?
        /// The provider hearing the recording live, and the samples it has been sent.
        var live: LiveSpeech?
        var liveOffset = 0
        var liveFeed: Task<Void, Never>?
        var timing: DictationTiming?
        var preconnect: URLSessionDataTask?
        var readAhead: Task<Void, Never>?
    }

    private func guardFor(_ model: CleanupModel) -> ModelGuard {
        if let existing = cleanupGuards[model] { return existing }
        let guardForModel = ModelGuard(name: "cleanup.\(model.rawValue)", rests: true)
        cleanupGuards[model] = guardForModel
        return guardForModel
    }

    /// The model must fit beside speech and pass its own crash guard.
    private func fits(_ model: CleanupModel) -> Bool {
        !guardFor(model).blocked
            && model.fitsKeyboard(limit: KeyboardMemory.limit, started: KeyboardMemory.startFootprint, beside: speechModel)
    }

    /// Where the next dictation's models run: on the GPU page where it can run them, otherwise in
    /// the keyboard. Only the page runs Cohere Transcribe 2 Nano; a cleanup model runs there on a
    /// device whose tier gives it that model (`fitsKeyboard`). The keyboard's memory rules count
    /// only what runs in the keyboard (`KeyboardMemoryPolicy`).
    private var placement: ModelPlacement {
        ModelPlacement(speechInPage: SharedModels.speech == .cohereNano && gpu.speechUsable,
                       cleanupInPage: pageCleanupModel != nil)
    }

    /// The cleanup model the GPU page can run for the next dictation, or nil.
    private var pageCleanupModel: CleanupModel? {
        guard let model = SharedModels.cleanup, !model.isCustom, gpu.cleanupUsable(model.file),
              model.fitsKeyboard(limit: KeyboardMemory.limit, started: KeyboardMemory.startFootprint, beside: speechModel) else { return nil }
        return model
    }

    /// The speech model this keyboard dictates with, or the default before one is installed.
    private var speechModel: SpeechModel { SharedModels.speech ?? DictationSettings().speechModel }
    /// Five minutes, the longest dictation, as in TalkMate.
    private static let longestRecording = 300 * SpeechWindow.sampleRate

    /// Why Talk cannot dictate here now, or nil when it can. The caller checks Full Access, which
    /// reading the App Group needs.
    var blocker: DictationBlocker? {
        guard let directory = speechDirectory else { return .speechModel }
        guard SharedModels.microphoneAllowed else { return .microphone }
        // Connected Computer and an installed iOS 26 on-device Apple Speech pack both dictate
        // without waiting on or needing memory for TalkMate's own speech model.
        // So does the provider of this device's own API key; its own models follow only should it fail.
        if computerSpeech || hasPersonalSpeech { return nil }
        guard SharedModels.speech != nil else { return .speechModel }
        if AppleSpeechRecognizer.isInstalled { return nil }
        return localBlocker(directory)
    }

    /// What keeps this device's speech model from dictating now, or nil: it ended the keyboard
    /// twice and no tap retries it, it failed, or it has no room. On the GPU page it needs no room
    /// here, and the keyboard's own copy does not run.
    private func localBlocker(_ directory: URL) -> DictationBlocker? {
        if placement.speechInPage { return failed ? .failed : nil }
        if speechGuard.blocked, !retrying { return .stopped }
        if failed { return .failed }
        return roomBlocker(directory)
    }

    /// What keeps this device's speech model from loading now, or nil. A model loaded or loading
    /// has its room already. With storage low, the load would not fit.
    private func roomBlocker(_ directory: URL) -> DictationBlocker? {
        speechLoaded == directory || speechLoad != nil ? nil : noRoom(directory)
    }

    /// Cached free-storage check so `@MainActor` does not query the filesystem on every poll tick.
    private var storageLow: Bool {
        let now = Date()
        if let cached = cachedStorageLow, now.timeIntervalSince(cached.updatedAt) < 5 {
            return cached.value
        }
        let value = SharedModels.storageLow
        cachedStorageLow = (value, now)
        return value
    }

    /// Whether memory and storage leave room for the speech model in `directory` to load now. Memory
    /// the cleanup model holds counts as room when `unloading`, as speech unloads it first
    /// (`makeRoomForSpeech`). The load itself checks without it.
    private func noRoom(_ directory: URL, unloading: Bool = true) -> DictationBlocker? {
        let model = SpeechModel.installed(in: directory) ?? speechModel
        if !KeyboardMemoryPolicy.speechHasRoom(requiredRoom: model.keyboardRoom, availableMemory: KeyboardMemory.available,
                                               cleanupUnloadable: unloading && cleanupUnloadable) { return .memory }
        return storageLow ? .storage : nil
    }

    /// Whether the cleanup model takes memory, loaded or loading, so speech can unload it to make
    /// its room. Never while a dictation cleans with it.
    private var cleanupUnloadable: Bool { cleaner.holdsModel && phase != .cleaning }

    /// Speech wins: when the speech model in `directory` lacks room to load, unloads the cleanup
    /// model that holds it. Cleanup loads again on its own paths once speech has loaded, where it
    /// fits. `releases` stays as it is, as a speech load under way asks for this room, and would
    /// not count as loaded after a release.
    private func makeRoomForSpeech(_ directory: URL) async {
        let model = SpeechModel.installed(in: directory) ?? speechModel
        guard KeyboardMemoryPolicy.unloadsCleanupForSpeech(requiredRoom: model.keyboardRoom, availableMemory: KeyboardMemory.available,
                                                           cleanupUnloadable: cleanupUnloadable) else { return }
        KeyboardDictationLog.write("cleanup released: speech needs its room")
        let preparation = cleanupPreparation
        cleanupPreparation = nil
        cleanupLoaded = nil
        preparation?.cancel()
        // A preparation that finished meanwhile counts its model as loaded.
        await preparation?.value
        // A dictation began to clean with it, or a new preparation began, meanwhile.
        guard phase != .cleaning, cleanupPreparation == nil else { return }
        cleanupLoaded = nil
        await cleaner.unload()
    }

    var available: Bool { blocker == nil }

    /// A tap on Talk after the speech model failed, or ended the keyboard twice: the next
    /// dictation tries it again.
    func tryAgain() {
        failed = false
        if speechGuard.blocked { retrying = true }
    }

    private var speechDirectory: URL? {
        guard let root = try? SharedModels.root() else { return nil }
        // A recording still needs a path when the API or computer is the only speech option.
        return SpeechRecognizer.directory(in: root, for: speechModel)
    }

    /// Gets ready ahead of the first Talk, once the keyboard is on screen and past its first frame:
    /// prewarms the recording WebView when memory headroom allows, and preloads this device's speech
    /// model when the Connected Computer is not standing in for it. Cleanup (`llama.cpp`) is never
    /// preloaded while merely typing.
    func prepare(host: UIView, store: TransportStore) {
        guard keyboardHost === host else { return }
        let now = Date()
        // A page kept while the keyboard was hidden comes back with it.
        gpu.appeared(in: host)
        guard !retranscribing, !memoryPolicy.isInCooldown(now: now), available, let directory = speechDirectory else { return }
        attachMicrophone(to: host, prewarming: true, now: now)
        // Only a dictation tries a speech model that ended the keyboard twice. With the Connected
        // Computer ready, its model transcribes, so this device's stays unloaded; should the
        // computer stop answering, the dictation loads it then.
        if computerKnown, !computerSpeech, !hasPersonalSpeech, SharedModels.speech != nil {
            preparePage(store: store, now: now)
            maybeLoadSpeech(directory, now: now)
        }
        if computerKnown { resumePending(store: store, directory: directory) }
    }

    /// Transcribes, cleans and saves to History each recording that waits for its text and no
    /// dictation in this process is working on, oldest first, while no dictation runs. One that
    /// still cannot be heard waits for the next time the keyboard appears.
    private func resumePending(store: TransportStore, directory: URL) {
        guard resuming == nil, phase == nil, let recordings, let root = try? SharedModels.root() else { return }
        // One the Dictation Screen offers Retry for is the user's to retry.
        let waiting = recordings.waiting().filter { !inFlight.contains($0.id) && !triedSinceAppearing.contains($0.id) && $0.id != kept?.id }
        guard !waiting.isEmpty else { return }
        resuming = Task { [weak self] in
            guard let self else { return }
            defer { self.resuming = nil }
            await Self.resume(waiting, recordings: recordings, store: store, begin: { id in
                guard !self.isActive, self.keyboardHost != nil else { return false }
                self.triedSinceAppearing.insert(id)
                return true
            }) { entry, file, existing in
                var recording = Recording(id: entry.id, store: store, root: root, speechDirectory: directory, pcmFile: file)
                recording.inHistory = existing != nil
                recording.createdAt = existing?.createdAt ?? entry.createdAt
                recording.purpose = .waiting
                self.inFlight.insert(entry.id)
                defer { self.inFlight.remove(entry.id) }
                KeyboardDictationLog.write("resuming a waiting dictation of \(String(format: "%.1f", file.durationSeconds)) s")
                _ = try await self.process(recording, context: nil)
            }
        }
    }

    /// Claim one recording at a time. A busy file or a failed attempt leaves the others eligible.
    static func resume(_ waiting: [DictationRecordings.Waiting], recordings: DictationRecordings, store: TransportStore,
                       begin: (UUID) -> Bool,
                       process: (DictationRecordings.Waiting, KeyboardPCMFile, HistoryEntry?) async throws -> Void) async {
        for entry in waiting {
            guard !Task.isCancelled else { return }
            let id = entry.id
            guard let access = recordings.acquire(id), recordings.isWaiting(id) else { continue }
            defer { withExtendedLifetime(access) {} }
            guard begin(id) else { return }
            do {
                let file = try KeyboardPCMFile(reading: recordings.recording(id))
                guard file.sampleCount > 0 else {
                    recordings.remove(id)
                    continue
                }
                let existing = try await store.historyEntry(id)
                guard recordings.isWaiting(id) else { continue }
                if existing?.hasTranscript == true {
                    recordings.textSaved(id)
                    continue
                }
                try Task.checkCancellation()
                try await process(entry, file, existing)
            } catch {
                KeyboardDictationLog.write("could not resume dictation: it waits for later")
            }
        }
    }

    /// Loads the models the GPU page runs, as the keyboard appears: speech, then cleanup with its
    /// prompt for the style in use. Not after a memory warning, until its cooldown is over.
    private func preparePage(store: TransportStore, now: Date) {
        guard pagePreparation == nil, memoryPolicy.canPreloadPage(availableMemory: KeyboardMemory.available, now: now) else { return }
        let speech = placement.speechInPage && gpu.speech == .none
        // A loaded model keeps its prompt until Talk, which evaluates the style in use then.
        let cleanup = pageCleanupModel.flatMap { gpu.cleanup == .none || gpu.cleanupFile != $0.file ? $0 : nil }
        guard speech || cleanup != nil else { return }
        let id = UUID()
        pagePreparationID = id
        pagePreparation = Task { [weak self, gpu] in
            if speech { try? await gpu.loadSpeech() }
            if let cleanup, let settings = try? await store.settings(now: Date()), settings.cleanup, !Task.isCancelled {
                try? await gpu.loadCleanup(file: cleanup.file, prefix: CleanupPrompt.prefix(style: settings.style, model: cleanup))
            }
            // A release meanwhile ended this preparation, and may have begun another.
            if let self, self.pagePreparationID == id { (self.pagePreparation, self.pagePreparationID) = (nil, nil) }
        }
    }

    /// Starts a non-blocking background load of TalkMate's local speech model when memory, storage,
    /// cooldown, and crash-guard policy allow, and the typing model is not loading simultaneously.
    /// The load unloads the cleanup model first when it needs that room (`speechMayLoad`).
    private func maybeLoadSpeech(_ directory: URL, now: Date = Date()) {
        // On the GPU page, the keyboard's own copy loads only should the page fail (`process`).
        guard !placement.speechInPage else { return }
        guard KeyboardNeuralLM.shared.status != .loading else { return }
        guard localBlocker(directory) == nil else { return }
        let model = SpeechModel.installed(in: directory) ?? speechModel
        guard memoryPolicy.canLoadSpeech(
            requiredRoom: model.keyboardRoom,
            availableMemory: KeyboardMemory.available,
            cleanupUnloadable: cleanupUnloadable,
            now: now
        ) else { return }
        loadSpeech(directory)
    }

    /// The keyboard came on screen: refresh model availability and Connected Computer status.
    /// Does NOT clear any active post-memory-warning cooldown.
    func keyboardAppeared(in host: UIView, isTyping: @escaping () -> Bool) {
        keyboardHost = host
        restoreActivePage(in: host)
        gpu.shouldDeferModelData = { [weak self] in
            guard let self, self.keyboardHost != nil, !self.isActive, self.resuming == nil else { return false }
            return isTyping()
        }
        triedSinceAppearing = []
        cachedStorageLow = nil
        // Asked afresh now, so Talk already knows whether the Connected Computer is there. Until it
        // answers, the last answer may be stale, so nothing loads ahead; the keyboard's poll calls
        // `prepare` again once it is known. With no computer paired, the answer is at once.
        computerKnown = false
        hasPersonalSpeech = PersonalAPI.savedChoice.speech.map { $0.transcribes && APIKeys.has($0) } ?? false
        Task { await refreshComputer(fresh: true) }
        Task { [weak self] in
            if await AppleSpeechRecognizer.refreshAvailability() {
                self?.onChange?()
            }
        }
    }

    /// Maintenance for the app can wait until the keys are on screen.
    func keyboardDidAppear(in host: UIView) {
        guard keyboardHost === host else { return }
        if let recordings {
            let retention = RecordingRetention.current
            Task.detached(priority: .utility) { recordings.prune(now: Date(), retention: retention) }
        }
        let limit = KeyboardMemory.limit, started = KeyboardMemory.startFootprint
        let models = KeyboardModels(
            speech: Set(SpeechModel.allCases.filter { $0.fitsKeyboard(limit: limit, started: started) }),
            cleanup: Set(CleanupModel.allCases.filter(fits)))
        if SharedModels.keyboardModels != models { SharedModels.keyboardModels = models }
    }

    /// Ongoing work needs its page back even when typing prevents speculative loads.
    func restoreActivePage(in host: UIView) {
        guard keyboardHost === host, isActive || resuming != nil else { return }
        gpu.appeared(in: host)
    }

    func setHandsFree(_ enabled: Bool, in host: UIView) {
        guard keyboardHost === host else { return }
        recording?.handsFree = enabled
    }

    /// Keep the existing stream while WebKit supplies audio. If iOS suspends it, the next
    /// appearance either reopens the microphone or picks up the file in a new process.
    func keyboardWillHide(in host: UIView, document: UUID?) {
        guard keyboardHost === host else { return }
        keyboardHost = nil
        discardKept()
        gpu.hidden()
        resumeCheck?.cancel()
        resumeCheck = nil
        if let recording, recording.handsFree, phase == .recording || phase == .starting, let recordings {
            let now = Date()
            hidden = recordings.hide(recording.id, document: document, now: now)
            if phase == .starting { suspendMicrophone() }
            else { microphone?.setHiddenDeadline(now + DictationRecordings.Hidden.window) }
            hiddenTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(DictationRecordings.Hidden.window)) } catch { return }
                self?.finishHiddenRecording()
            }
            return
        }
        finishHiddenRecording()
        microphone?.detach()
    }

    private func finishHiddenRecording() {
        guard phase == .starting || phase == .recording else { return }
        guard let recording, recording.pcmFile.sampleCount > 0 else { cancel(); return }
        phase = .recording
        stop()
    }

    private func clearHidden() {
        hiddenTimeout?.cancel()
        hiddenTimeout = nil
        if let hidden {
            recordings?.discardHidden(hidden)
            self.hidden = nil
        }
        resumeCheck?.cancel()
        resumeCheck = nil
    }

    /// Claim the previous recording before idle preparation can transcribe it into History.
    /// iOS can also show the new controller before the old one disappears.
    func returnToRecording(in host: UIView, allowed: Bool) -> DictationRecordings.Hidden? {
        guard keyboardHost === host else { return nil }
        guard phase == .recording || phase == .starting else {
            guard phase == nil, let saved = recordings?.hiddenRecording() else { return nil }
            guard allowed else { recordings?.discardHidden(saved); return nil }
            return saved
        }
        let previous = hidden
        clearHidden()
        guard allowed, recording?.handsFree == true, previous?.canResume(at: Date()) != false else {
            finishHiddenRecording()
            return nil
        }
        if phase == .starting {
            microphone?.attach(to: host)
        } else if recording?.resampler == nil {
            restartMicrophone(in: host)
        } else {
            microphone?.attach(to: host)
            microphone?.setHiddenDeadline(nil)
            // A suspended page can silently stop sending samples without an interruption.
            // Give the existing stream half a second to prove it's still working.
            resumeCheck = Task { [weak self, weak host] in
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, let host, self.keyboardHost === host, self.phase == .recording else { return }
                self.restartMicrophone(in: host)
            }
        }
        return previous
    }

    private func suspendMicrophone() {
        startTimeout?.cancel()
        microphone?.tearDown()
        microphone = nil
        recording?.resampler = nil
        // There is audio to finish even if the microphone cannot reopen.
        phase = .recording
    }

    private func restartMicrophone(in host: UIView) {
        guard let id = recording?.id else { return }
        resumeCheck?.cancel()
        resumeCheck = nil
        suspendMicrophone()
        attachMicrophone(to: host, prewarming: false)
        startMicrophone(id: id)
        onChange?()
    }

    /// Whether the Dictation Screen may offer Retry for the last dictation.
    var canRetry: Bool { kept != nil }

    /// Retry: transcribes the last dictation's recording again, through the same routes as Stop.
    /// Like a tap on Talk, it lets the speech model try again.
    func retry() {
        guard phase == nil, var kept, !inFlight.contains(kept.id) else { return }
        self.kept = nil
        guard let recordings, let access = recordings.acquire(kept.id), recordings.isWaiting(kept.id) else {
            onEnd?(.message("This recording isn't available right now"))
            return
        }
        tryAgain()
        kept.access = access
        kept.timing = nil
        recording = kept
        transcribe(kept)
    }

    /// Stops offering Retry. The recording stays in `recordings`, waiting for its text.
    func discardKept() {
        kept = nil
    }

    /// Whether Talk can dictate only through the Connected Computer, this device lacking both
    /// room for its own model and an installed Apple Speech pack.
    var needsComputer: Bool {
        guard !hasPersonalSpeech, !AppleSpeechRecognizer.isInstalled else { return false }
        return speechDirectory.map { localBlocker($0) != nil } ?? false
    }

    /// Asks whether the Connected Computer answers, and whether it does all the work (`ComputerState`).
    /// `fresh` asks it now rather than trusting its last answer, unless it was left alone.
    @discardableResult
    func refreshComputer(fresh: Bool = false) async -> ComputerState {
        let computer = fresh ? await ComputerLink.shared.askNow() : await ComputerLink.shared.reached()
        let state = ComputerState(computer?.status)
        let ready = state == .ready
        computerPaidSpeech = ready && computer?.status.paidSpeech != nil
        computerKnown = true
        if computerSpeech != ready {
            computerSpeech = ready
            onChange?()
        }
        if fresh { releaseWhatTheComputerDoes() }
        return state
    }

    /// Lets go of each of this device's models that the Connected Computer now stands in for, such
    /// as one loaded while the computer was away. Never during a dictation, or while speech loads.
    private func releaseWhatTheComputerDoes() {
        guard !isActive else { return }
        if computerSpeech, speechLoad == nil, speechLoaded != nil {
            KeyboardDictationLog.write("speech released: the computer transcribes")
            speechLoaded = nil
            Task { [speech] in await speech.unload() }
        }
        if computerSpeech, gpu.holdsModels {
            gpu.release(because: "the computer does the work")
        }
        if computerSpeech, cleanupPreparation != nil || cleaner.holdsModel {
            KeyboardDictationLog.write("cleanup released: the computer does the work")
            // A preparation still under way does not count as loaded once it finishes.
            releases += 1
            cleanupLoaded = nil
            cleanupPreparation = nil
            Task { [cleaner] in await cleaner.unload() }
        }
    }

    /// Asked just before this device's speech model loads, also when the Connected Computer stops
    /// answering partway through a dictation: a load without room would end the keyboard. A load
    /// that goes ahead is watched by the speech guard.
    private func speechMayLoad(_ directory: URL) async throws {
        // Memory and storage as they are now: a load queued earlier counts for nothing here. A
        // model that ended the keyboard twice loads only for the tap that retries it. Otherwise
        // speech wins, and the cleanup model is unloaded first to make its room.
        let stopped = speechGuard.blocked && !retrying
        if !stopped { await makeRoomForSpeech(directory) }
        if let blocker = stopped ? .stopped : noRoom(directory, unloading: false) {
            computerSpeech = false
            KeyboardDictationLog.write("speech: no room to load")
            throw SpeechRefused(blocker: blocker)
        }
        speechGuard.begin()
    }

    private func attachMicrophone(to host: UIView, prewarming: Bool, now: Date = Date()) {
        if microphone?.isTornDown == true { microphone = nil }
        if let microphone { return microphone.attach(to: host) }
        if prewarming, !memoryPolicy.canCreateWebView(availableMemory: KeyboardMemory.available, now: now) {
            return
        }
        let microphone = KeyboardMicrophone(host: host)
        microphone.onEvent = { [weak self] in self?.handle($0) }
        microphone.onStopped = { [weak self] in self?.handleMicrophoneStopped() }
        self.microphone = microphone
    }

    private func loadSpeech(_ directory: URL) {
        guard speechLoaded != directory, speechLoad == nil else { return }
        speechGuard.begin()
        KeyboardDictationLog.write("speech: loading")
        let started = Date()
        let releaseGen = releases
        speechLoad = Task { [weak self, speech] in
            var loaded = false, refused = false, cancelled = false
            do { try await speech.prewarm(directory: directory); loaded = true }
            catch is CancellationError { cancelled = true }
            catch is SpeechRefused { refused = true }
            catch {}
            guard let self else { return }
            // Keep the guard armed only if TalkMate's own Core ML model is actively decoding.
            if !self.localTranscribing { self.speechGuard.pause() }
            self.speechLoad = nil
            if loaded, (self.releases != releaseGen || Task.isCancelled) {
                self.speechLoaded = nil
                Task { [speech] in await speech.unload() }
                return
            }
            self.speechLoaded = loaded ? directory : nil
            // Refused for want of room or cancelled by a memory warning: do not mark as failed.
            if !loaded, !refused, !cancelled { self.failed = true }
            KeyboardDictationLog.write("speech: \(loaded ? "loaded" : cancelled ? "cancelled" : "did not load") in \(Self.seconds(since: started)) s")
            // The computer may have answered during the load that it transcribes.
            if loaded, self.phase == nil, self.computerSpeech { self.releaseWhatTheComputerDoes() }
            self.onChange?()
        }
    }

    /// Talk: switches the microphone on. The recording starts once audio arrives.
    func start(host: UIView, store: TransportStore, handsFree: Bool, continuing hidden: DictationRecordings.Hidden? = nil) {
        if phase == nil { discardKept() }
        guard !isActive, available, let root = try? SharedModels.root(), let directory = speechDirectory else { return }
        let id = hidden?.id ?? UUID()
        let pcmFile: KeyboardPCMFile
        let access: DictationRecordings.Access
        if let hidden {
            // No fresh dictation if the old audio is missing, busy or already transcribed.
            guard keyboardHost === host, let saved = recordings?.reopen(hidden),
                  saved.0.sampleCount < Self.longestRecording else { return }
            (pcmFile, access) = saved
        } else {
            guard let recordings, (try? recordings.begin(id)) != nil,
                  let file = try? KeyboardPCMFile(url: recordings.recording(id)),
                  let lock = recordings.acquire(id) else {
                recordings?.remove(id)
                onEnd?(.message("Recording didn't start. Try again."))
                return
            }
            (pcmFile, access) = (file, lock)
            try? FileManager.default.setAttributes([.protectionKey: DictationRecordings.protection], ofItemAtPath: pcmFile.url.path)
        }
        attachMicrophone(to: host, prewarming: false)
        gpu.appeared(in: host)
        let personalAPI = PersonalAPI.choice
        hasPersonalSpeech = personalAPI.speech != nil
        // With the Connected Computer ready, its model transcribes, and this device's stays
        // unloaded, as it does for the provider of this device's API key. Otherwise kick off a
        // non-blocking background load while Apple Speech handles dictation immediately if the
        // model is not ready yet.
        if computerKnown, !computerSpeech, personalAPI.speech == nil { maybeLoadSpeech(directory) }
        let recording = Recording(id: id, store: store, root: root, speechDirectory: directory, pcmFile: pcmFile, access: access)
        self.recording = recording
        self.recording?.handsFree = handsFree
        if hidden != nil, let created = try? pcmFile.url.resourceValues(forKeys: [.creationDateKey]).creationDate {
            self.recording?.createdAt = created
        }
        startMicrophone(id: id)
        Task { [weak self] in
            let settings = (try? await store.settings(now: Date())) ?? DictationSettings()
            guard let self, self.recording?.id == id else { return }
            let state = await self.refreshComputer()
            // The computer does all of this dictation's work, or this device does all of it.
            let computer = state == .ready
            guard self.recording?.id == id, self.phase == .starting || self.phase == .recording else { return }
            // This device's own API key works only while the computer does not.
            let api = computer ? PersonalAPIChoice() : personalAPI
            if !computer, api.speech == nil, SharedModels.speech == nil {
                return self.end(.blocked(.speechModel))
            }
            if !computer, api.speech == nil, !AppleSpeechRecognizer.isInstalled, let blocker = self.localBlocker(directory) {
                return self.end(.blocked(blocker))
            }
            self.recording?.apiSpeech = api.speech
            if let provider = api.speech, api.live || api.usesRealtime {
                let readAhead = settings.cleanup && !api.usesCombined && api.cloudCleanup == nil && self.pageCleanupModel != nil
                let prefix = readAhead ? LiveCleanup() : nil
                let keywords = VocabularyMatcher.recognitionTerms(vocabulary: settings.vocabulary, shortcuts: settings.shortcuts).map(\.term)
                self.recording?.live = LiveSpeech.start(provider, mode: api.geminiMode, realtime: api.usesRealtime,
                                                        keywords: keywords, showPreview: self.canPreview?() == true) { [weak self] text in
                    self?.partial(text, id: id)
                    if let marked = prefix?.marked(text) { self?.readAhead(marked, id: id) }
                }
                self.feedLive()
                KeyboardDictationLog.write("speech: live on the \(provider.name) API\(api.usesRealtime ? " (GPT-Realtime-2.1)" : "")")
            }
            // Known now that this device does the work of a paired computer, and why.
            if !computer, ComputerStore.active != nil {
                self.noteTakeover(computerWorked: false, tookOver: state == .broken ? .broken : .away)
            }
            // Load TalkMate's own model in the background if headroom allows; dictation never waits for
            // it. On the GPU page, Stop waits for its load instead.
            if !computer, api.speech == nil { self.maybeLoadSpeech(directory) }
            if !computer, api.speech == nil, self.placement.speechInPage { Task { [gpu = self.gpu] in try? await gpu.loadSpeech() } }
            self.recording?.settings = settings
            if computer {
                ComputerLink.shared.prepare(for: settings)
            } else if !(api.chatGPT && (ChatGPT.pausedUntil ?? .distantPast) > Date()),
                      let request = self.connections.prepare(api, enabled: settings.cleanup) {
                // Use the cleanup session so its connection pool can keep the socket even on a 405.
                let task = PersonalAPI.session.dataTask(with: request) { _, _, _ in }
                task.priority = URLSessionTask.lowPriority
                self.recording?.preconnect = task
                task.resume()
            }
            // When this dictation needs this device's speech model, neither loaded nor loading, it
            // loads first, so cleanup never takes its room: cleanup loads after transcription.
            let speechMissing = !computer && !AppleSpeechRecognizer.isInstalled
                && self.speechLoaded != directory && self.speechLoad == nil
            if !computer, !api.usesCombined, api.cloudCleanup == nil, let model = self.cleanupModel,
               self.memoryPolicy.canPreloadCleanup(
                   speechLoading: self.speechLoad != nil,
                   speechMissing: speechMissing,
                   requiredRoom: model.keyboardRoom,
                   availableMemory: KeyboardMemory.available,
                   placement: self.placement
               ) {
                self.prepareCleanup(settings, root: root)
            }
        }
        onChange?()
    }

    private func startMicrophone(id: UUID) {
        phase = .starting
        restoreGeneration &+= 1
        restoreTask?.cancel()
        restoreTask = nil
        awaitingStopGeneration = nil
        KeyboardDictationLog.write("start")
        let allowBluetooth = MicrophonePreference.current == .headset
        Task { [weak self, weak microphone] in
            let setup = await Self.configureAudioSession(allowBluetooth: allowBluetooth)
            guard let self, let microphone, self.microphone === microphone, self.phase == .starting, self.recording?.id == id else { return }
            if setup.playingAtStart || self.pendingOtherAudioRestore { self.recording?.otherAudio = true }
            self.pendingOtherAudioRestore = false
            microphone.start(preferredName: setup.preferredName, builtInFallback: !allowBluetooth)
        }
        // Long enough for AirPods to switch to their microphone, which opens it a second time.
        startTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled, self.recording?.id == id, self.phase == .starting else { return }
            self.microphoneDidNotStart()
        }
    }

    /// Only the already loaded GPU page can extend a prompt in place. The
    /// native cleaner would need another context under the keyboard's memory limit.
    private func readAhead(_ marked: String, id: UUID) {
        guard phase == .recording, let recording, recording.id == id, recording.readAhead == nil,
              let model = pageCleanupModel, gpu.cleanup == .loaded, gpu.cleanupFile == model.file else { return }
        var settings = recording.settings
        settings.cleanupModel = model
        if let format = recording.format { settings.format = format }
        let window = (documentContext?()).flatMap(ContextualCleanup.window)
        self.recording?.readAhead = Task { [weak self, settings] in
            let prompt = await Task.detached(priority: .utility) {
                LiveCleanup.prompt(marked, settings: settings, context: window)
            }.value
            guard let self, self.recording?.id == id else { return }
            defer { if self.recording?.id == id { self.recording?.readAhead = nil } }
            guard !Task.isCancelled, self.phase == .recording, let prompt else { return }
            await self.gpu.readAhead(file: model.file, prompt: prompt)
        }
    }

    /// Loads cleanup and evaluates its prompt while the person speaks, as TalkMate does, so cleanup
    /// after Stop starts warm.
    private func prepareCleanup(_ settings: DictationSettings, root: URL) {
        guard settings.cleanup, let model = cleanupModel else { return }
        if placement.cleanupInPage {
            Task { [gpu] in try? await gpu.loadCleanup(file: model.file, prefix: CleanupPrompt.prefix(style: settings.style, model: model)) }
            return
        }
        cleanupInUse = model
        let previous = cleanupPreparation
        let releases = releases
        cleanupPreparation = Task { [weak self, cleaner] in
            await previous?.value
            // A release came while it waited, or the computer does the work now and no dictation needs this model.
            // It leaves the guard alone: a dictation may have armed it for its own cleaning.
            if let self, self.releases != releases || (self.computerSpeech && self.phase == nil) { return }
            // Armed only for the load itself.
            self?.guardFor(model).begin()
            let started = Date()
            let loaded = self?.cleanupLoaded
            let prepared = (try? await cleaner.prepare(modelURL: root.appendingPathComponent(model.file), model: model, style: settings.style)) != nil
            if let self {
                if prepared, self.releases == releases { self.cleanupLoaded = model }
                // Loaded, it is no longer in use, so the keyboard ending during the recording is
                // not put on it; whether it fits is still unknown, and cleaning arms it again.
                self.guardFor(model).pause()
                self.onChange?()
            }
            // A model already loaded has nothing to prepare, which the log leaves out.
            if !prepared || loaded != model {
                KeyboardDictationLog.write("cleanup: \(prepared ? "prepared" : "not prepared") in \(Self.seconds(since: started)) s")
            }
        }
    }

    /// The cleanup model the keyboard can run now, or nil: the one TalkMate uses, where it fits.
    /// TalkMate moves to Lite by itself when the chosen one does not. On the GPU page it needs no
    /// room in the keyboard.
    private var cleanupModel: CleanupModel? {
        pageCleanupModel ?? nativeCleanupModel
    }

    /// The cleanup model the keyboard's own process can run now, or nil.
    private var nativeCleanupModel: CleanupModel? {
        guard let model = SharedModels.cleanup, fits(model) else { return nil }
        return cleanupLoaded == model || KeyboardMemory.hasRoom(model.keyboardRoom) ? model : nil
    }

    enum AudioWriteFailure {
        case empty, saved, unknown

        var message: String {
            switch self {
            case .empty: "Recording stopped. No audio saved."
            case .saved: "Recording stopped. Audio kept for retry."
            case .unknown: "Recording stopped. Couldn't check the audio."
            }
        }
    }

    /// A short write can leave complete samples on disk before append advances its count.
    static func writeAudio(_ file: KeyboardPCMFile, _ write: (KeyboardPCMFile) throws -> Void) -> AudioWriteFailure? {
        do {
            try write(file)
            return nil
        } catch {
            do { try file.finalize() }
            catch { KeyboardDictationLog.write("could not finish interrupted recording") }
            guard let saved = try? KeyboardPCMFile(reading: file.url) else { return .unknown }
            return saved.sampleCount > 0 ? .saved : .empty
        }
    }

    private func handle(_ event: KeyboardMicrophone.Event) {
        switch event {
        case .started(let sampleRate, let device):
            guard phase == .starting else { return }
            recording?.resampler = SpeechResampler(sampleRate: sampleRate)
            // The device's own is named as TalkMate's settings name it; a headset by its own name.
            let own = device.isEmpty || device.range(of: "iphone|ipad|built-in", options: [.regularExpression, .caseInsensitive]) != nil
            microphoneName = MicrophonePreference.current == .builtIn || own ? MicrophonePreference.builtIn.title : device
        case .samples(let data, let current):
            guard phase == .starting || phase == .recording, let resampler = recording?.resampler,
                  let file = recording?.pcmFile else { return }
            if let hidden, !hidden.canResume(at: Date()) { finishHiddenRecording(); return }
            let samples = resampler.convert(data)
            guard !samples.isEmpty else { return }
            if current {
                resumeCheck?.cancel()
                resumeCheck = nil
            }
            if let failure = Self.writeAudio(file, { try $0.append(samples) }) {
                return end(.message(failure.message), writeFailure: failure)
            }
            let level = samples.withUnsafeBufferPointer {
                recording?.level.measure($0, seconds: Float($0.count) / Float(SpeechWindow.sampleRate)) ?? 0
            }
            if level > recording?.loudest ?? 1 { recording?.loudest = level }
            if phase == .starting {
                startTimeout?.cancel()
                phase = .recording
                KeyboardDictationLog.write("recording")
                onChange?()
            }
            onLevel?(level)
            transcribeAhead()
            feedLive()
            if (recording?.pcmFile.sampleCount ?? 0) >= Self.longestRecording { stop() }
        case .interrupted:
            if hidden != nil { suspendMicrophone(); return }
            if resumeCheck != nil, let keyboardHost { restartMicrophone(in: keyboardHost); return }
            // What was heard is still delivered, as when a call interrupts it.
            if phase == .recording { stop() }
            else if phase == .starting { microphoneDidNotStart() }
            else {
                // Idle WebKit process terminated: tear it down so it stays unloaded until next Talk.
                microphone?.tearDown()
                microphone = nil
            }
        case .failed(let denied):
            guard phase == .starting else { return }
            microphoneDidNotStart(denied: denied)
        }
    }

    /// Without the microphone's permission, Talk goes back to opening TalkMate, which asks for it.
    /// Otherwise the next Talk tries again here: what kept the microphone, such as a call, passes.
    private func microphoneDidNotStart(denied: Bool = false) {
        KeyboardDictationLog.write("microphone did not start\(denied ? ": not allowed" : "")")
        if denied { SharedModels.microphoneAllowed = false }
        if let recording, recording.pcmFile.sampleCount > 0 {
            let failure = Self.writeAudio(recording.pcmFile) { try $0.finalize() }
            let saved = failure ?? .saved
            end(.message(saved.message), writeFailure: saved)
            return
        }
        end(denied ? .blocked(.microphone) : .message("Recording didn't start. Try again."))
    }

    /// Hands recognition the audio recorded since the last call, a second or more at a time, so
    /// Stop leaves only the last of it to transcribe. Never runs while the local model is still
    /// loading, since doing so would wait on the in-flight load instead of using Apple Speech.
    private func transcribeAhead() {
        // A provider hears the whole recording: live, or at Stop.
        guard let recording, recording.apiSpeech == nil, !(computerSpeech && computerPaidSpeech) else { return }
        let localLoaded = speech.isLoadedSync(recording.speechDirectory)
        let pageLoaded = !computerSpeech && placement.speechInPage && gpu.speech == .loaded
        guard SpeechEngineChoice.shouldStartTranscribeAhead(
            computerAvailable: computerSpeech,
            localModelLoaded: localLoaded,
            pageLoaded: pageLoaded
        ) else { return }
        if !computerSpeech, !pageLoaded {
            let model = SpeechModel.installed(in: recording.speechDirectory) ?? speechModel
            let audioSeconds = recording.pcmFile.durationSeconds
            guard audioSeconds <= SpeechEngineChoice.maxLocalAudioSeconds(for: model),
                  memoryPolicy.canTranscribe(audioSeconds: audioSeconds, availableMemory: KeyboardMemory.available) else {
                return
            }
        }
        // Only a live preview needs the audio sooner than once a second.
        let step = canPreview?() != true || computerSpeech ? SpeechWindow.sampleRate
            : (pageLoaded ? SpeechWindow.sampleRate / 10 : SpeechWindow.sampleRate / 2)
        let total = recording.pcmFile.sampleCount
        guard total - recording.aheadOffset >= step else { return }
        let offset = recording.aheadOffset
        guard let samples = try? recording.pcmFile.readSamples(from: offset, count: total - offset), !samples.isEmpty else { return }
        if !computerSpeech, !pageLoaded, localLoaded { speechGuard.begin() }
        let (id, directory, previous) = (recording.id, recording.speechDirectory, recording.ahead)
        let hear: SpeechRecognizer.WindowHearer = { [gpu] in try await gpu.transcribe($0) }
        let page = pageLoaded ? hear : nil
        self.recording?.aheadOffset = total
        let preview: SpeechRecognizer.Preview? = if canPreview?() == true {
            { [weak self] text in self?.partial(text, id: id) }
        } else { nil }
        self.recording?.ahead = Task { [weak self, speech] in
            await previous?.value
            guard self?.recording?.id == id else { return }
            let live = (self?.phase == .recording && self?.canPreview?() == true) ? preview : nil
            await speech.transcribeAhead(samples, from: offset, id: id, directory: directory, page: page, preview: live)
        }
    }

    /// Sends the live provider the audio recorded since the last call, a tenth of a second or more
    /// at a time, in order.
    private func feedLive(all: Bool = false) {
        guard let recording, let live = recording.live else { return }
        let total = recording.pcmFile.sampleCount
        let offset = recording.liveOffset
        guard total - offset >= (all ? 1 : SpeechWindow.sampleRate / 10),
              let samples = try? recording.pcmFile.readSamples(from: offset, count: total - offset) else { return }
        let previous = recording.liveFeed
        self.recording?.liveOffset = total
        self.recording?.liveFeed = Task {
            await previous?.value
            await live.append(samples)
        }
    }

    func fieldVisible(_ display: DictationTiming.Display, id: UUID, at time: ContinuousClock.Instant = .now) {
        guard let fieldTiming, fieldTiming.id == id else { return }
        if let summary = fieldTiming.timing.fieldVisible(display, at: time) {
            KeyboardDictationLog.write(summary)
            self.fieldTiming = nil
        }
    }

    /// Stop: switches the microphone off, then transcribes, cleans and delivers what was heard.
    func stop() {
        guard phase == .recording, var recording else { return }
        clearHidden()
        if let failure = Self.writeAudio(recording.pcmFile, { try $0.finalize() }) {
            return end(.message(failure.message), writeFailure: failure)
        }
        let timing = DictationTiming()
        recording.timing = timing
        fieldTiming = (recording.id, timing)
        Task { [speech, id = recording.id] in await speech.stopPreview(id: id) }
        releaseMicrophone()
        transcribe(recording)
    }

    /// Transcribes, cleans and delivers `recording`: after Stop, and again on Retry. One that no
    /// speech model could hear is offered for Retry while the keyboard is on screen.
    private func transcribe(_ recording: Recording) {
        let context = documentContext?()
        phase = .transcribing
        onChange?()
        inFlight.insert(recording.id)
        work = Task { [weak self] in
            guard let self else { return }
            defer { self.inFlight.remove(recording.id) }
            let ending: Ending
            var threw = false, notHeard = false
            do { ending = try await self.process(recording, context: context) }
            catch is CancellationError { ending = .cancelled }
            catch let refused as SpeechRefused { ending = .blocked(refused.blocker) }
            // It waits, and is transcribed on the page when the keyboard is back.
            catch is SpeechDeferred { ending = .cancelled }
            catch is SpeechNotHeard { ending = .blocked(.failed); threw = true; notHeard = true }
            catch { ending = .blocked(.failed); threw = true }
            // A cancelled dictation must not end the one after it.
            guard self.recording?.id == recording.id else { return }
            // The bar keeps saying so until the next tap tries again.
            if threw { self.failed = true }
            if notHeard, self.keyboardHost != nil {
                self.kept = recording
                self.kept?.access = nil
                self.kept?.inHistory = true
                // Retry asks the provider again only when the user taps it: once, after the recording.
                self.kept?.live = nil
                self.kept?.liveFeed = nil
            }
            self.end(ending)
        }
    }

    /// Re-transcribe has no microphone, document context or delivery to the app at the cursor.
    func retranscribe(_ entry: HistoryEntry, host: UIView, store: TransportStore) async throws -> HistoryEntry {
        try Task.checkCancellation()
        guard !isActive, resuming == nil, inFlight.isEmpty else {
            throw OptionsScreenModel.RetranscriptionError.message("Another dictation is in progress")
        }
        guard let recordings else { throw OptionsScreenModel.RetranscriptionError.unavailable }
        gpu.appeared(in: host)
        retranscribing = true
        defer {
            retranscribing = false
            if speechLoad == nil { speechGuard.pause() }
        }
        return try await Self.replaceTranscript(entry, recordings: recordings, store: store) { file in
            // A Connected Computer can still transcribe while the local model is unavailable.
            let root = try SharedModels.root()
            let directory = SpeechRecognizer.directory(in: root, for: speechModel)
            let recording = Recording(id: entry.id, store: store, root: root, speechDirectory: directory,
                                      pcmFile: file, createdAt: entry.createdAt, purpose: .retranscription)
            do { return try await transcript(recording, context: nil) }
            catch let refused as SpeechRefused { throw OptionsScreenModel.RetranscriptionError.message(refused.blocker.message) }
        }
    }

    /// The recording is read-only. Update only after speech and cleanup finish, and never insert
    /// a row that was deleted in TalkMate while the keyboard was working.
    static func replaceTranscript(_ entry: HistoryEntry, recordings: DictationRecordings, store: TransportStore,
                                  transcribe: (KeyboardPCMFile) async throws -> HistoryEntry?) async throws -> HistoryEntry {
        guard recordings.contains(entry.id) else { throw OptionsScreenModel.RetranscriptionError.unavailable }
        guard let access = recordings.acquire(entry.id) else {
            throw OptionsScreenModel.RetranscriptionError.message("This recording is already in use")
        }
        defer { withExtendedLifetime(access) {} }
        guard let file = try? KeyboardPCMFile(reading: recordings.recording(entry.id)), file.sampleCount > 0 else {
            throw OptionsScreenModel.RetranscriptionError.unavailable
        }
        guard let updated = try await transcribe(file), updated.hasTranscript else {
            throw OptionsScreenModel.RetranscriptionError.message("No speech detected")
        }
        try Task.checkCancellation()
        try await store.updateHistory(updated)
        guard let saved = try await store.historyEntry(entry.id) else { throw OptionsScreenModel.RetranscriptionError.deleted }
        recordings.textSaved(entry.id)
        return saved
    }

    /// Only a new dictation whose first insert didn't succeed can insert at the end.
    /// Once a row has existed, a missing row means it was deleted.
    @MainActor
    final class TranscriptSave {
        let store: TransportStore
        let recordings: DictationRecordings?
        let isRetry: Bool
        private(set) var savedFirst = false
        /// Keep the recognizer's wording until insertion. Prose formatting can join code digits.
        var spoken: String?

        init(store: TransportStore, recordings: DictationRecordings?, isRetry: Bool) {
            self.store = store
            self.recordings = recordings
            self.isRetry = isRetry
        }

        func first(_ entry: HistoryEntry, storageLow: Bool) async {
            guard !isRetry, entry.hasTranscript else { return }
            do {
                try await store.saveHistory(entry)
                savedFirst = true
                if storageLow { recordings?.remove(entry.id) } else { recordings?.textSaved(entry.id) }
            } catch {
                KeyboardDictationLog.write("could not save first transcript")
            }
        }

        func finish(_ entry: HistoryEntry) async -> Ending {
            let saved: Bool
            do {
                if isRetry || savedFirst {
                    saved = try await store.updateHistory(entry)
                } else {
                    try await store.saveHistory(entry)
                    saved = true
                }
                // A deliberate deletion also ends retries.
                recordings?.textSaved(entry.id)
            } catch {
                KeyboardDictationLog.write("could not save final transcript")
                saved = false
            }
            return .text(entry.finalText, spoken: spoken ?? entry.rawText, id: entry.id, isRetry: isRetry, saved: saved)
        }
    }

    private func process(_ recording: Recording, context: DocumentContext?) async throws -> Ending {
        let save = TranscriptSave(store: recording.store, recordings: recordings, isRetry: recording.inHistory)
        let entry: HistoryEntry?
        do {
            entry = try await transcript(recording, context: context, save: save)
        } catch {
            // A failed model can recover when the keyboard returns. Leave it waiting.
            if !(error is CancellationError), !save.savedFirst {
                try await saveWithoutTranscript(recording, waiting: true)
            }
            throw error
        }
        try Task.checkCancellation()
        guard let entry, entry.hasTranscript else {
            if !save.savedFirst { try await saveWithoutTranscript(recording, waiting: false) }
            return .message("No speech detected")
        }
        let ending = await save.finish(entry)
        try Task.checkCancellation()
        return ending
    }

    private func saveWithoutTranscript(_ recording: Recording, waiting: Bool) async throws {
        try Task.checkCancellation()
        guard recordings?.contains(recording.id) == true else { return }
        if !recording.inHistory {
            try await recording.store.saveHistory(.noTranscript(id: recording.id, createdAt: recording.createdAt))
        }
        if !waiting { keepRecording(recording) }
        try Task.checkCancellation()
    }

    private func transcript(_ recording: Recording, context: DocumentContext?, save: TranscriptSave? = nil) async throws -> HistoryEntry? {
        // As saved now: the style can change while recording, and a quick Stop can come before
        // the settings read at Talk.
        var steps = StopSteps()
        var settings = (try? await recording.store.settings(now: Date())) ?? recording.settings
        let replacing = recording.purpose == .retranscription
        // Saved audio is unrelated to the last words spoken or the format tried in setup.
        let speechID = replacing ? nil : recording.id
        if !replacing, let format = recording.format { settings.format = format }
        steps.mark("settings")
        let started = Date()
        await recording.ahead?.value
        try Task.checkCancellation()
        steps.mark("ahead")
        let terms = VocabularyMatcher.recognitionTerms(vocabulary: settings.vocabulary, shortcuts: settings.shortcuts)
        let audioSeconds = recording.pcmFile.durationSeconds
        let model = SpeechModel.installed(in: recording.speechDirectory) ?? speechModel
        // The computer does all the work only when everything chosen there works; otherwise this
        // device does all of it.
        let computer = replacing ? await ComputerLink.shared.askNow() : await ComputerLink.shared.reached()
        let computerStatus = computer?.status
        steps.mark("computer")
        let computerState = ComputerState(computerStatus)
        let providers = DictationProviders(computer: computerStatus, choice: PersonalAPI.choice,
                                           live: recording.live == nil ? nil : recording.apiSpeech,
                                           resuming: recording.purpose == .waiting)
        let computerAvailable = providers.useComputer
        var api = providers.personal
        // A live session keeps the mode that was sent at Talk, even if Settings changed.
        if let live = recording.live, recording.purpose == .live {
            api.geminiMode = live.mode
            api.openaiRealtime = live.realtime
        }
        let window = context.flatMap(ContextualCleanup.window)
        let cloudWindow = context.flatMap(ContextualCleanup.realtimeWindow)
        let keywords = terms.map(\.term)
        let realtimeInstructions = (api.usesRealtime || (computerAvailable && computerStatus?.openaiRealtime == true))
            ? CleanupPrompt.audioInstructions(for: settings, context: cloudWindow) : nil
        let installed = SharedModels.speech == model
        let localLoaded = installed && speech.isLoadedSync(recording.speechDirectory)
        // Before a load, memory the cleanup model holds counts: the load unloads it first (`speechMayLoad`).
        let localAllowedByMemory = memoryPolicy.canTranscribe(
            audioSeconds: audioSeconds,
            availableMemory: KeyboardMemory.available
        ) || (!localLoaded && cleanupUnloadable)
        let placement = placement
        let routes = SpeechEngineChoice.orderedRoutes(for: SpeechRoutingInput(
            computerAvailable: computerAvailable,
            localModelLoaded: localLoaded,
            localModelLoading: speechLoad != nil,
            localModelAllowedByMemory: localAllowedByMemory,
            localModelOnDisk: installed,
            audioSeconds: audioSeconds,
            maxLocalAudioSeconds: SpeechEngineChoice.maxLocalAudioSeconds(for: model),
            appleSpeechAvailable: AppleSpeechRecognizer.isInstalled,
            pageAvailable: placement.speechInPage && installed,
            personalAPIAvailable: api.speech != nil
        ), retranscribing: replacing)
        if speechModel == .cohereNano, !computerAvailable, !placement.speechInPage {
            KeyboardDictationLog.write("speech: the GPU page is not used (\(gpu.speechUnusableReason ?? "it cannot run here now"))")
        }

        var transcript = ""
        var engineUsed: SpeechEngineRoute?
        /// How the GPU page failed this dictation's speech, if it did.
        var pageFailure: GPUEngineError?
        /// The native fallback had no room or was left alone: said only once nothing else heard it.
        var refusal: SpeechRefused?
        /// Whether a speech model ran on the whole recording, even if it heard no words. Only then
        /// is it "No speech detected"; otherwise the dictation failed.
        var heard = false
        var appleText: String?
        /// The page ran on the recording. The keyboard's own copy is the same model, so it does
        /// not load to hear the recording again.
        var pageHeard = false
        /// Whether the recording was clearly louder than the room, so a page hearing no words in it
        /// is worth a second try. A resumed one's loudness is not known.
        let loud = recording.purpose != .live || recording.loudest >= Self.loudSpeech
        /// The page could not run while the keyboard is away: the recording waits for the page
        /// when the keyboard is back, rather than for a native load in a hidden keyboard.
        var deferred = false
        /// Whether the page, the computer or this device's own model ran on the recording.
        var ownModelHeard = false
        let hearOnPage: SpeechRecognizer.WindowHearer = { [gpu] in try await gpu.transcribe($0) }

        for route in routes {
            try Task.checkCancellation()
            switch route {
            case .gpuPage:
                do {
                    let output = try await speech.transcribePage(pcmFile: recording.pcmFile, directory: recording.speechDirectory,
                                                                 id: speechID, vocabulary: terms, page: hearOnPage)
                    (heard, pageHeard, ownModelHeard) = (true, true, true)
                    var trimmed = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty, loud {
                        // Each call checks again that the GPU runs work, before and after.
                        KeyboardDictationLog.write("speech: the GPU page heard no words in loud audio, trying once more")
                        trimmed = ((try? await speech.transcribePage(pcmFile: recording.pcmFile, directory: recording.speechDirectory,
                                                                     id: nil, vocabulary: terms, page: hearOnPage))?.text ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if !trimmed.isEmpty {
                        transcript = trimmed
                        engineUsed = .gpuPage
                    } else {
                        KeyboardDictationLog.write("speech: the GPU page heard no words, so the keyboard's own copy does not load\(loud ? "" : ", nor Apple Speech: the audio was quiet")")
                    }
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    pageFailure = error as? GPUEngineError ?? .failed
                    KeyboardDictationLog.write("speech: the GPU page did not transcribe (\(pageFailure!)), falling back")
                }
            case .personalAPI:
                guard let provider = api.speech else { continue }
                let apiStarted = Date()
                do {
                    let reply: String
                    if let live = recording.live, recording.purpose == .live {
                        // The rest of the recording, then its end.
                        try stillCurrent(recording)
                        feedLive(all: true)
                        await self.recording?.liveFeed?.value
                        reply = try await live.finish(instructions: api.usesRealtime ? realtimeInstructions : nil)
                    } else {
                        reply = try await PersonalAPI.transcribe(recording.pcmFile, with: provider, mode: api.geminiMode,
                                                                 realtime: api.usesRealtime, keywords: keywords,
                                                                 instructions: api.usesRealtime ? realtimeInstructions : nil)
                    }
                    let text = api.usesRealtime ? CleanupPrompt.audioText(reply, context: cloudWindow) : reply
                    heard = true
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        transcript = trimmed
                        engineUsed = .personalAPI
                    }
                    KeyboardDictationLog.write("speech: the \(provider.name) API answered in \(Self.seconds(since: apiStarted)) s")
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    // Never another paid provider: this device's own models follow.
                    KeyboardDictationLog.write("speech: the \(provider.name) API failed (\(error is APIFailure ? "\(error)" : "no answer")), falling back to the iPhone")
                }
            case .connectedComputer:
                if let computer, let output = try await speech.transcribeOnComputer(
                    computer,
                    pcmFile: recording.pcmFile,
                    id: speechID,
                    vocabulary: terms,
                    instructions: computerStatus?.openaiRealtime == true ? realtimeInstructions : nil
                ) {
                    (heard, ownModelHeard) = (true, true)
                    let text = computerStatus?.openaiRealtime == true
                        ? CleanupPrompt.audioText(output.text, context: cloudWindow)
                        : output.text
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        transcript = trimmed
                        engineUsed = .connectedComputer
                    }
                }
            case .localModel:
                if pageHeard { continue }
                speechGuard.begin()
                localTranscribing = true
                defer { localTranscribing = false }
                do {
                    if let output = try await speech.transcribeLoaded(
                        pcmFile: recording.pcmFile,
                        directory: recording.speechDirectory,
                        id: speechID,
                        vocabulary: terms
                    ) {
                        speechGuard.end()
                        (heard, ownModelHeard) = (true, true)
                        if speech.isLoadedSync(recording.speechDirectory) {
                            speechLoaded = recording.speechDirectory
                        }
                        let trimmed = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            transcript = trimmed
                            engineUsed = .localModel
                        }
                    } else if speechLoad == nil {
                        speechGuard.pause()
                    }
                } catch is CancellationError {
                    if speechLoad == nil { speechGuard.pause() }
                    if Task.isCancelled { throw CancellationError() }
                    KeyboardDictationLog.write("speech: local model cancelled during decode, falling back")
                } catch {
                    if speechLoad == nil { speechGuard.pause() }
                    KeyboardDictationLog.write("speech: local model failed, falling back (\(error.localizedDescription))")
                }
            case .appleSpeech:
                // After the page heard no words in quiet audio, that is the answer. In loud audio,
                // Apple Speech, another model that needs no room here, has a try.
                if pageHeard, !loud { continue }
                appleText = await AppleSpeechRecognizer.transcribe(
                    wavURL: recording.pcmFile.url,
                    hints: terms.map(\.term),
                    audioSeconds: audioSeconds
                )
                if let text = appleText {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        transcript = trimmed
                        engineUsed = .appleSpeech
                    }
                }
            case .localModelFallback:
                if pageHeard { continue }
                if pageFailure == .interrupted, !gpu.visible, recording.purpose == .live {
                    deferred = true
                    continue
                }
                speechGuard.begin()
                localTranscribing = true
                defer { localTranscribing = false }
                do {
                    let output = try await speech.transcribe(
                        pcmFile: recording.pcmFile,
                        directory: recording.speechDirectory,
                        id: speechID,
                        vocabulary: terms
                    )
                    speechGuard.end()
                    (heard, ownModelHeard) = (true, true)
                    if speech.isLoadedSync(recording.speechDirectory) {
                        speechLoaded = recording.speechDirectory
                    }
                    let trimmed = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        transcript = trimmed
                        engineUsed = .localModelFallback
                    }
                } catch let refused as SpeechRefused {
                    if speechLoad == nil { speechGuard.pause() }
                    refusal = refused
                } catch is CancellationError {
                    if speechLoad == nil { speechGuard.pause() }
                    if Task.isCancelled { throw CancellationError() }
                    refusal = SpeechRefused(blocker: .memory)
                } catch {
                    if speechLoad == nil { speechGuard.pause() }
                    KeyboardDictationLog.write("speech: local fallback failed (\(error.localizedDescription))")
                }
            }
            if engineUsed != nil { break }
        }
        // Nothing else heard it after the page closed under it: the page opens once more, rather
        // than the dictation being lost.
        if engineUsed == nil, pageFailure == .dead, gpu.usable, gpu.visible {
            KeyboardDictationLog.write("speech: the GPU page opens again for this dictation")
            if let output = try? await speech.transcribePage(pcmFile: recording.pcmFile, directory: recording.speechDirectory,
                                                             id: speechID, vocabulary: terms, page: hearOnPage) {
                (heard, ownModelHeard) = (true, true)
                // The page is back: cleanup may run there too.
                pageFailure = nil
                let trimmed = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    transcript = trimmed
                    engineUsed = .gpuPage
                }
            }
        }
        try Task.checkCancellation()
        if engineUsed == nil, deferred, !ownModelHeard {
            KeyboardDictationLog.write("speech: waits, to be transcribed on the GPU page when the keyboard is back")
            throw SpeechDeferred()
        }
        if engineUsed == nil, let refusal { throw refusal }
        // Every route failed: the dictation fails, rather than saying no speech was heard. Its
        // recording waits, and is tried again when the keyboard next appears.
        if engineUsed == nil {
            try Self.confirmSilence(appleText: appleText, heardByOtherEngine: heard,
                                    modelAvailable: installed || computerAvailable || api.speech != nil)
        }
        let route: DictationTiming.Speech = switch engineUsed {
        case .personalAPI?: recording.live == nil ? .upload : .live
        case .connectedComputer?: .computer
        default: computerAvailable || api.speech != nil ? .localFallback : .local
        }
        recording.timing?.ready(route, seconds: audioSeconds)
        steps.mark("speech")
        if self.placement.speechInPage { releaseNativeSpeechBesidePage(recording.speechDirectory) }
        if engineUsed != .connectedComputer && engineUsed != .localModel && engineUsed != .localModelFallback && engineUsed != .gpuPage {
            Task { [speech, id = recording.id] in await speech.discardAhead(id: id) }
        }
        try Task.checkCancellation()
        save?.spoken = transcript
        let raw = await Task.detached { [settings] in TranscriptRules.apply(transcript, settings: settings) }.value
        steps.mark("rules")
        let audio = String(format: "%.1f", audioSeconds)
        // Known here when the computer stopped answering after Talk, while the spinner still turns.
        // Only the computer's speech counts as it doing the work again: one that only cleans
        // would bring the message back on every dictation.
        let onDevice = engineUsed != .connectedComputer
        if recording.purpose == .live {
            if onDevice, ComputerStore.active != nil {
                noteTakeover(computerWorked: false, tookOver: computerState == .broken ? .broken : .away)
            } else if !onDevice { noteTakeover(computerWorked: true, tookOver: nil) }
        }
        let speechRan = switch engineUsed {
        case .personalAPI?: "the \(api.speech?.name ?? "") API"
        case .connectedComputer?: "the computer"
        case .localModel?, .localModelFallback?: "the iPhone (local model)"
        case .gpuPage?: "the iPhone (GPU page)"
        case .appleSpeech?: "the iPhone (Apple Speech)"
        case nil: "none"
        }
        let loudest = String(format: "%.2f", recording.loudest)
        KeyboardDictationLog.write("transcribed \(audio) s of audio (loudest \(loudest)) in \(Self.seconds(since: started)) s on \(speechRan) (\(steps))")
        try Task.checkCancellation()
        guard !raw.isEmpty else { return nil }
        // History's original text keeps Shortcuts expanded, so Undo AI edits reverts only cleanup.
        let place = CleanupPlace(cleanupOn: settings.cleanup, engine: engineUsed, api: api, computer: computerStatus)
        let original = DeliveredText.apply(raw, cleaned: place == .included, settings: settings, context: context)
        if recording.purpose == .live, self.recording?.id == recording.id, place != .none, place != .included {
            onPreview?(original, true)
        }
        var outcome: CleanupOutcome = place == .included ? .cleaned : .raw
        if let save, !recording.inHistory {
            let first = HistoryEntry(id: recording.id, createdAt: recording.createdAt, rawText: original, finalText: original, outcome: outcome)
            await save.first(first, storageLow: storageLow)
        }
        try Task.checkCancellation()
        var cleaned = raw
        var deviceCleans = place == .device || place == .personalAPI
        var cleanupPlace = place
        /// Where cleanup ran, for the log.
        let combinedByRealtime = (engineUsed == .personalAPI && api.usesRealtime)
            || (engineUsed == .connectedComputer && computerStatus?.openaiRealtime == true)
        var cleanupRan: String? = place == .included ? (combinedByRealtime ? "GPT-Realtime-2.1" : "Gemini Smart") : nil
        if place == .computer {
            try stillCurrent(recording)
            showCleaning(recording)
            if let computer, let done = try await ComputerLink.shared.clean(raw, settings: settings, context: cloudWindow, on: computer) { (cleaned, outcome) = done }
            KeyboardDictationLog.write("cleanup on the computer: \(outcome.rawValue)")
            if outcome != .raw { cleanupRan = "the computer" }
            // Should the computer stop answering or fail, this device cleans, as when it is away.
            deviceCleans = true
        }
        // This device's API key or ChatGPT plan cleans a dictation this device transcribed. Should
        // it fail, this device's own model cleans what was said, never another paid provider.
        if place == .personalAPI, let cloud = api.cloudCleanup {
            try stillCurrent(recording)
            showCleaning(recording)
            let cleanupStarted = Date()
            do {
                (cleaned, outcome) = try await PersonalAPI.clean(raw, settings: settings, context: cloudWindow, with: cloud, choice: api)
                cleanupRan = cloud.title
            } catch {
                if Task.isCancelled { throw CancellationError() }
                (cleaned, outcome) = (raw, .raw)
            }
            KeyboardDictationLog.write("cleanup on the \(cloud.title): \(cleanupRan == nil ? "failed, falling back to the iPhone" : outcome.rawValue) in \(Self.seconds(since: cleanupStarted)) s")
        }
        // Cleanup runs on the GPU page where it can, unless the page itself failed this dictation's
        // speech: both then run natively. A cleanup the page cannot finish runs natively, below,
        // unless the keyboard is hidden.
        let pageDown = pageFailure.map { $0 != .failed } ?? false
        if deviceCleans, outcome == .raw, placement.cleanupInPage, !pageDown, let model = pageCleanupModel {
            try stillCurrent(recording)
            showCleaning(recording)
            cleanupPlace = .device
            settings.cleanupModel = model
            let cleanupStarted = Date()
            do {
                let prefix = CleanupPrompt.prefix(style: settings.style, model: model)
                try await gpu.onScreen("cleanup load") {
                    try await gpu.loadCleanup(file: model.file, prefix: prefix, waitingAtMost: KeyboardGPUEngine.dictationLoadWait)
                }
                (cleaned, outcome) = try await cleaner.clean(raw, settings: settings, context: window, runner: gpu)
                cleanupRan = "GPU page"
            } catch CleanerError.timedOut {
                outcome = .timedOut
                cleanupRan = "GPU page"
            } catch {
                if Task.isCancelled { throw CancellationError() }
                (cleaned, outcome) = (raw, .raw)
                KeyboardDictationLog.write("cleanup: the GPU page did not clean (\(error)), falling back")
            }
            if cleanupRan != nil {
                KeyboardDictationLog.write("cleanup on the iPhone (GPU page): \(outcome.rawValue) in \(Self.seconds(since: cleanupStarted)) s")
            }
        }
        let deviceCleansNatively = deviceCleans && cleanupRan == nil
        // A load still in progress has taken its room already, so the room is checked after it.
        if deviceCleansNatively, outcome == .raw { await cleanupPreparation?.value }
        // A speech load still under way: cleanup loads beside it only with room for both peaks,
        // otherwise once it is over. The phase stays as it is meanwhile.
        if deviceCleansNatively, outcome == .raw, let chosen = SharedModels.cleanup,
           KeyboardMemoryPolicy.cleanupWaitsForSpeechLoad(speechLoading: speechLoad != nil, cleanupLoaded: cleanupLoaded == chosen,
                                                          cleanupRoom: chosen.keyboardRoom, speechRoom: model.keyboardRoom,
                                                          availableMemory: KeyboardMemory.available) {
            KeyboardDictationLog.write("cleanup: waits for the speech load")
            await speechLoad?.value
        }
        // A hidden keyboard does not load a cleanup model: iOS may end it meanwhile, which would
        // count against the model (`ModelGuard`), and its text is not inserted anyway. It stays in
        // History as transcribed. A model already loaded still cleans.
        var cleanupSkipped: String?
        if deviceCleansNatively, outcome == .raw, !gpu.visible, let model = nativeCleanupModel, cleanupLoaded != model {
            cleanupSkipped = "none (the keyboard is hidden, so the text stays as transcribed)"
        }
        if deviceCleansNatively, outcome == .raw, cleanupSkipped == nil, let model = nativeCleanupModel {
            try stillCurrent(recording)
            showCleaning(recording)
            cleanupPlace = .device
            settings.cleanupModel = model
            cleanupInUse = model
            cleanupGuard.begin()
            defer { if replacing { cleanupGuard.pause() } }
            let cleanupStarted = Date()
            do {
                (cleaned, outcome) = try await cleaner.clean(raw, settings: settings, context: window,
                                                             modelURL: recording.root.appendingPathComponent(model.file))
                cleanupLoaded = model
                cleanupGuard.end()
            }
            catch is CancellationError { throw CancellationError() }
            catch CleanerError.timedOut { outcome = .timedOut }
            catch { outcome = .failed }
            KeyboardDictationLog.write("cleanup on the iPhone: \(outcome.rawValue) in \(Self.seconds(since: cleanupStarted)) s")
            cleanupRan = "native"
        }
        recording.timing?.finished(cleanupPlace)
        let speechLabel = switch engineUsed {
        case .personalAPI?: "\(api.speech?.name ?? "") API"
        case .connectedComputer?: "the computer"
        case .gpuPage?: "GPU page"
        case .localModel?, .localModelFallback?: "native"
        case .appleSpeech?: "Apple Speech"
        case nil: "none"
        }
        let cleanupLabel = cleanupRan ?? cleanupSkipped ?? (!settings.cleanup ? "off (AI Text Cleanup is off)"
            : engineUsed == .connectedComputer && computerStatus?.cleanupChoice == nil ? "none (none chosen on the computer)"
            : SharedModels.cleanup == nil ? "none (no cleanup model shared with the keyboard)"
            : "none (the cleanup model does not fit here now)")
        KeyboardDictationLog.write("models: speech \(speechLabel), cleanup \(cleanupLabel)")
        releaseNativeCleanupBesidePage()
        try Task.checkCancellation()
        let final = DeliveredText.apply(cleaned, cleaned: outcome == .cleaned, settings: settings, context: context)
        return HistoryEntry(id: recording.id, createdAt: recording.createdAt, rawText: original, finalText: final, outcome: outcome)
    }

    /// Only a completed recognition can confirm silence. A failed route leaves the audio waiting.
    static func confirmSilence(appleText: String?, heardByOtherEngine: Bool, modelAvailable: Bool) throws {
        guard appleText == nil, !heardByOtherEngine else { return }
        if !modelAvailable { throw SpeechRefused(blocker: .speechModel) }
        KeyboardDictationLog.write("speech: nothing could transcribe this dictation")
        throw SpeechNotHeard()
    }

    /// The page can run speech for the next dictation: the keyboard's own copy, such as one loaded
    /// when the page failed this dictation, lets go, so the keyboard never holds both. A page that
    /// closed too often to run again (`KeyboardGPUEngine.usable`) leaves it loaded.
    private func releaseNativeSpeechBesidePage(_ directory: URL) {
        guard speechLoad == nil, !localTranscribing, speechLoaded != nil || speech.isLoadedSync(directory) else { return }
        KeyboardDictationLog.write("speech released: the GPU page transcribes")
        speechLoaded = nil
        Task { [speech] in await speech.unload() }
    }

    /// As `releaseNativeSpeechBesidePage`, for the cleanup model, once this dictation's cleanup is
    /// over. A native preparation under way is left to finish.
    private func releaseNativeCleanupBesidePage() {
        guard pageCleanupModel != nil, cleanupPreparation == nil, cleaner.holdsModel else { return }
        KeyboardDictationLog.write("cleanup released: the GPU page cleans")
        cleanupLoaded = nil
        Task { [cleaner] in await cleaner.unload() }
    }

    /// Only live dictation shows Cleaning on the Dictation Screen.
    private func showCleaning(_ recording: Recording) {
        guard recording.purpose == .live else { return }
        recording.timing?.cleaning()
        phase = .cleaning
        onChange?()
    }

    /// A transcript or confirmed silence ends automatic retries. Keep the recording for
    /// Re-transcribe unless storage is low.
    private func keepRecording(_ recording: Recording) {
        if storageLow { recordings?.remove(recording.id) } else { recordings?.textSaved(recording.id) }
    }

    /// The waveform's level, from 0 to 1, that only speech reaches: about 15 dB above the room.
    private static let loudSpeech: Float = 0.3

    /// After an await in `transcript`: a Cancel meanwhile ended this dictation, which must not show a
    /// phase again. Saved audio has no Dictation Screen to follow.
    private func stillCurrent(_ recording: Recording) throws {
        try Task.checkCancellation()
        if recording.purpose != .live { return }
        guard self.recording?.id == recording.id else { throw CancellationError() }
    }

    /// Notes who did a dictation's work, and shows the takeover when `ComputerTakeover` says so,
    /// kept in the App Group as iOS makes the keyboard's process again often. A dictation already
    /// showing one says no other.
    private func noteTakeover(computerWorked: Bool, tookOver: ComputerTakeover.Reason?) {
        if !computerWorked, takeover != nil { return }
        var said = KeyboardPreferences.computerTakeoverSaid
        let say = ComputerTakeover.note(computerWorked: computerWorked, tookOver: tookOver, said: &said)
        KeyboardPreferences.computerTakeoverSaid = said
        guard say, phase != nil, let tookOver else { return }
        KeyboardDictationLog.write("screen: the iPhone took over from the computer (\(tookOver.rawValue))")
        takeover = tookOver
        onChange?()
    }

    /// Only a new dictation owns the recording it can discard. A retry borrows it from History.
    static func discardIfNew(_ id: UUID, isRetry: Bool, store: TransportStore, recordings: DictationRecordings?) async {
        guard !isRetry else { return }
        recordings?.remove(id)
        try? await store.deleteHistory(id)
    }

    /// Cancel: the dictation is thrown away, with its entry in History and its recording once its
    /// last write is done.
    func cancel() {
        guard let phase else { return }
        KeyboardDictationLog.write("cancelled while \(phase)")
        work?.cancel()
        if let work, let recording {
            Task { [recordings] in
                await work.value
                await Self.discardIfNew(recording.id, isRetry: recording.inHistory, store: recording.store, recordings: recordings)
            }
        }
        if let recording {
            Task { [speech, id = recording.id, ahead = recording.ahead] in
                await ahead?.value
                await speech.discardAhead(id: id)
            }
        }
        end(.cancelled)
    }

    private func end(_ result: Ending, writeFailure: AudioWriteFailure? = nil) {
        guard phase != nil else { return }
        clearHidden()
        var ending = result
        if phase == .starting || phase == .recording { releaseMicrophone() }
        if work == nil, let recording {
            // A model can become unavailable after the microphone started.
            var keep = writeFailure == .saved || writeFailure == .unknown
            if case .blocked = result, recording.pcmFile.sampleCount > 0 {
                keep = true
                if let failure = Self.writeAudio(recording.pcmFile, { try $0.finalize() }) {
                    ending = .message(failure.message)
                    keep = failure != .empty
                }
            }
            if keep {
                Task { try? await saveWithoutTranscript(recording, waiting: true) }
            } else {
                recording.pcmFile.remove()
                recordings?.remove(recording.id)
            }
        }
        startTimeout?.cancel()
        recording?.preconnect?.cancel()
        recording?.readAhead?.cancel()
        gpu.discardReadAhead()
        // A live session not finished by now is not needed: it stops at once.
        if let live = recording?.live { Task { await live.cancel() } }
        work = nil
        recording = nil
        phase = nil
        retrying = false
        takeover = nil
        microphoneName = nil
        // A dictation that ended without its transcription, or without cleaning, says nothing
        // about either model, once its load is over: a speech load still under way pauses the
        // guard itself when it finishes.
        if speechLoad == nil { speechGuard.pause() }
        let preparation = cleanupPreparation
        Task { [weak self] in
            await preparation?.value
            if let self, !self.isActive { self.cleanupGuard.pause() }
        }
        // Fixed messages only: never the dictated text.
        let how = switch ending {
        case .text: "text ready"
        case .message(let message): message
        case .blocked(let reason): reason.message
        case .cancelled: "cancelled"
        }
        KeyboardDictationLog.write("ended: \(how)")
        if releaseAfterDictation {
            releaseAfterDictation = false
            unloadIdleResources(because: "deferred memory warning")
        }
        onChange?()
        switch ending {
        case .text: break // Delivery may wait for a held key.
        default: fieldTiming = nil
        }
        onEnd?(ending)
    }

    /// Configures `AVAudioSession` on a dedicated serial queue before WebKit opens the microphone,
    /// requesting iOS 26+ full-bandwidth AirPods recording when Bluetooth is enabled and falling back
    /// cleanly to HFP + `.measurement` if `setCategory` rejects the high-quality option.
    nonisolated private static func configureAudioSession(allowBluetooth: Bool) async -> AudioSessionSetup {
        await withCheckedContinuation { continuation in
            audioSessionQueue.async {
                let session = AVAudioSession.sharedInstance()
                let playingAtStart = session.isOtherAudioPlaying
                let plan = MicrophoneRoute.plan(allowBluetooth: allowBluetooth, highQualityAvailable: true)
                var preferredName: String?
                do {
                    do {
                        try session.setCategory(.playAndRecord, mode: plan.mode.avAudioSessionMode, options: plan.categoryOptions)
                    } catch {
                        if let fallback = plan.fallbackWithoutHighQuality {
                            try session.setCategory(.playAndRecord, mode: fallback.mode.avAudioSessionMode, options: fallback.categoryOptions)
                        } else {
                            throw error
                        }
                    }
                    try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
                    let available = session.availableInputs ?? []
                    let inputs = available.map(MicrophoneInput.init)
                    let picked = MicrophoneRoute.pickInput(from: inputs, allowBluetooth: allowBluetooth)
                    let preferredPort = picked.flatMap { chosen in available.first { $0.uid == chosen.id } }
                    try? session.setPreferredInput(preferredPort)
                    preferredName = picked?.name
                    let listed = inputs.map { "\($0.name) (\($0.kind))" }.joined(separator: ", ")
                    KeyboardDictationLog.write("audioSession allowBluetooth=\(allowBluetooth) otherAudio=\(playingAtStart) picked=\(preferredName ?? "none") of [\(listed)]")
                } catch {
                    KeyboardDictationLog.write("audioSession configure failed: \(error.localizedDescription)")
                }
                continuation.resume(returning: AudioSessionSetup(preferredName: preferredName, playingAtStart: playingAtStart))
            }
        }
    }

    /// Switches the microphone off, and asks audio it interrupted, such as music, to carry on.
    private func releaseMicrophone() {
        let shouldRestore = (recording?.otherAudio ?? false) || pendingOtherAudioRestore
        recording?.otherAudio = false
        pendingOtherAudioRestore = shouldRestore
        restoreGeneration &+= 1
        let generation = restoreGeneration
        restoreTask?.cancel()
        restoreTask = nil
        awaitingStopGeneration = nil
        if shouldRestore {
            awaitingStopGeneration = generation
            restoreTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                self?.runAudioRestore(generation: generation)
            }
        }
        microphone?.stop()
        if keyboardHost == nil { microphone?.detach() }
    }

    private func handleMicrophoneStopped() {
        guard let generation = awaitingStopGeneration, generation == restoreGeneration else { return }
        awaitingStopGeneration = nil
        restoreTask?.cancel()
        restoreTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.runAudioRestore(generation: generation)
        }
    }

    private func runAudioRestore(generation: UInt64) {
        guard restoreGeneration == generation, phase != .starting, phase != .recording, pendingOtherAudioRestore else { return }
        awaitingStopGeneration = nil
        restoreTask = nil
        pendingOtherAudioRestore = false
        Self.audioSessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            guard let action = InterruptedAudioRestore.restore(
                wasPlayingAtStart: true,
                isOtherAudioPlayingNow: session.isOtherAudioPlaying
            ) else { return }
            do {
                try session.setCategory(.playback, mode: .default, options: action.categoryOptions)
                do {
                    try session.setActive(true, options: [])
                } catch {
                    try? session.setActive(false, options: .notifyOthersOnDeactivation)
                    throw error
                }
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                KeyboardDictationLog.write("audioSession restore failed: \(error.localizedDescription)")
            }
        }
    }

    /// iOS warned the keyboard about memory: record the 5-minute reload cooldown, cancel in-flight
    /// model loads, tear down any idle `WKWebView`, and unload models now (or immediately after the
    /// active dictation finishes).
    func handleMemoryWarning() {
        memoryPolicy.recordMemoryWarning()
        releases += 1
        if let inFlight = speechLoad {
            speechLoad = nil
            inFlight.cancel()
            if phase == nil { speechGuard.pause() }
            Task { [speech] in await speech.cancelLoad() }
            KeyboardDictationLog.write("speech: load cancelled for memory warning")
        }
        if let prep = cleanupPreparation {
            cleanupPreparation = nil
            prep.cancel()
        }
        if phase != .starting && phase != .recording {
            microphone?.tearDown()
            microphone = nil
        }
        if phase != nil {
            releaseAfterDictation = true
            KeyboardDictationLog.write("memory warning during dictation: models queued for release")
            return
        }
        unloadIdleResources(because: "memory warning")
    }

    private func unloadIdleResources(because reason: String) {
        guard phase == nil else { return }
        releases += 1
        KeyboardDictationLog.write("models released: \(reason)")
        speechLoaded = nil
        cleanupLoaded = nil
        cleanupPreparation?.cancel()
        cleanupPreparation = nil
        microphone?.tearDown()
        microphone = nil
        pagePreparation?.cancel()
        (pagePreparation, pagePreparationID) = (nil, nil)
        gpu.release(because: reason)
        Task { [speech, cleaner] in
            await speech.unload()
            await cleaner.unload()
        }
    }

    private static func seconds(since start: Date) -> String { String(format: "%.2f", Date().timeIntervalSince(start)) }
}

/// The keyboard's memory, as iOS counts it against the keyboard's limit.
enum KeyboardMemory {
    static let megabyte = 1_048_576

    /// Bytes remaining below iOS's extension memory limit (`0` when unset, as in Simulator).
    static var available: Int { os_proc_available_memory() }

    /// Whether `bytes` are left before the limit. Always, where iOS sets no limit, as in the simulator.
    static func hasRoom(_ bytes: Int) -> Bool {
        let available = os_proc_available_memory()
        return available == 0 || available >= bytes
    }

    /// The memory iOS lets the keyboard use, in all: what it uses now and what is left. Nil where
    /// iOS sets no limit, as in the simulator.
    static var limit: Int? {
        let available = os_proc_available_memory()
        return available == 0 ? nil : footprint + available
    }

    /// What the keyboard used when it started, before any model loaded.
    static let startFootprint = footprint

    /// The memory iOS counts against the limit now.
    static var footprint: Int {
        Int(memoryInfo()?.phys_footprint ?? 0)
    }

    private static func memoryInfo() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info : nil
    }

    #if DEBUG
    /// Memory in use, what is left before the limit, and the Neural Engine's, which iOS does not
    /// count against the limit.
    static var summary: String {
        guard let info = memoryInfo() else { return "memory unknown" }
        let neural = Int(info.ledger_tag_neural_nofootprint + info.ledger_tag_neural_nofootprint_compressed)
        return "footprint=\(Int(info.phys_footprint) / megabyte) available=\(os_proc_available_memory() / megabyte) neural=\(neural / megabyte) MB"
    }
    #endif
}

/// This device's speech model was not loaded, for this reason.
struct SpeechRefused: Error {
    let blocker: DictationBlocker
}

/// No speech model could run on a recording, so the dictation failed rather than heard nothing.
struct SpeechNotHeard: Error {}

/// The GPU page could not run while the keyboard is away, so the recording waits for its text,
/// and is transcribed on the page when the keyboard is back (`DictationRecordings`).
struct SpeechDeferred: Error {}

/// How long each step after Stop took, for the log: "settings 3, ahead 0, computer 1, speech 870, rules 2 ms".
struct StopSteps: CustomStringConvertible {
    private var last = ContinuousClock.now
    private var steps: [String] = []

    mutating func mark(_ step: String) {
        let now = ContinuousClock.now
        steps.append("\(step) \(Int((last.duration(to: now) / .milliseconds(1)).rounded()))")
        last = now
    }

    var description: String { steps.joined(separator: ", ") + " ms" }
}

/// Remembers a model that ended the keyboard. iOS ends a keyboard that passes its memory limit
/// without a warning the keyboard could act on, so the keyboard writes down that a model is in use
/// and crosses it out after. A note still there at the next launch means the keyboard ended with
/// the model in use. After two in a row, the model is left alone: for a day when `rests`, otherwise
/// until it comes through its work, which a tap on Talk lets it try once.
@MainActor
struct ModelGuard {
    private let busyKey: String
    private let endedKey: String
    private let lastKey: String
    private let rests: Bool

    init(name: String, rests: Bool) {
        busyKey = "dictation.\(name).busy"
        endedKey = "dictation.\(name).ended"
        lastKey = "dictation.\(name).lastEnded"
        self.rests = rests
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: busyKey) {
            defaults.set(false, forKey: busyKey)
            defaults.set(defaults.integer(forKey: endedKey) + 1, forKey: endedKey)
            defaults.set(Date(), forKey: lastKey)
            KeyboardDictationLog.write("\(name): the keyboard ended with it in use")
            // A dictation that ended the keyboard came to nothing, which setup offers a way past.
            KeyboardPreferences.talkFailedAt = Date()
        }
    }

    /// Whether the model is left alone in this keyboard.
    var blocked: Bool {
        let defaults = UserDefaults.standard
        guard defaults.integer(forKey: endedKey) >= 2 else { return false }
        guard rests else { return true }
        let last = defaults.object(forKey: lastKey) as? Date ?? .distantPast
        return Date().timeIntervalSince(last) < 24 * 3600
    }

    func begin() { UserDefaults.standard.set(true, forKey: busyKey) }

    /// The model is no longer in use, and whether it fits is still unknown.
    func pause() { UserDefaults.standard.set(false, forKey: busyKey) }

    /// The model came through its work, so it fits.
    func end() {
        guard UserDefaults.standard.bool(forKey: busyKey) else { return }
        UserDefaults.standard.set(false, forKey: busyKey)
        reset()
    }

    /// The model is tried again.
    func reset() { UserDefaults.standard.set(0, forKey: endedKey) }
}

/// Development builds write each step of the keyboard's dictation, with the keyboard's memory, to
/// `Library/Caches/keyboard-dictation.log` in the App Group, to measure what fits under the keyboard's limit.
/// Never any text or audio.
enum KeyboardDictationLog {
    static func write(_ event: @autoclosure () -> String) {
        #if DEBUG
        // In Library, which Xcode's device tools can read back from the iPhone.
        guard let file = try? SharedContainer.root().appendingPathComponent("Library/Caches/keyboard-dictation.log") else { return }
        let stamp = Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let line = Data("\(stamp) \(event()) [\(KeyboardMemory.summary)]\n".utf8)
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile(); handle.write(line); try? handle.close()
        } else {
            try? line.write(to: file)
        }
        #endif
    }
}

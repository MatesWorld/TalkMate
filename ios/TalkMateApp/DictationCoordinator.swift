import AVFoundation
import Combine
import Security
import Speech
import SwiftUI
import TalkMateCore
import TalkMateStorage

@MainActor
final class DictationCoordinator: ObservableObject {
    private static let modelsMissing = "Download models to begin"
    @Published var status = modelsMissing
    /// Whether every model this device needs as set up now is installed (`ModelReadiness`).
    @Published private(set) var ready = false
    @Published var progress: Double?
    /// When the running download began and how far along it picked up, since it resumes after a
    /// relaunch, so setup can say how long is left.
    private(set) var downloadStarted: Date?
    private(set) var downloadBaseline: Double?
    /// Whether storage is open, so what is installed and in History is known.
    @Published private(set) var prepared = false
    @Published var downloadSize = ""
    /// An update of TalkMate replaced a default or retired a model, and the one needed now isn't
    /// installed. TalkMate waits on Getting ready until it is. Decided once, at launch: a change in
    /// Settings never sets it.
    @Published private(set) var needsModelUpdate = false
    /// Every model whose files are all installed.
    @Published private(set) var installed: Set<LocalModel> = []
    /// The chosen cleanup model once its files are installed, or nil until it is downloaded.
    @Published private(set) var cleanupInUse: CleanupModel?
    @Published private(set) var imports: [ImportedModel] = []
    @Published private(set) var importing = false
    @Published private(set) var importProgress = 0.0
    private var importBackgroundTime = UIBackgroundTaskIdentifier.invalid

    private func endImportBackgroundTime() {
        guard importBackgroundTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(importBackgroundTime)
        importBackgroundTime = .invalid
    }

    func addModel(kind: ModelKind, source: URL?, repository: String, token: String,
                  file: String?, instructions: String) async throws -> [String] {
        guard let installer, !importing, modelDownloadTask == nil, download == nil else { throw InstallError.response }
        importing = true
        importProgress = 0
        // Background sessions follow redirects automatically. Keep the private
        // download in the foreground so its token stays on huggingface.co.
        let app = UIApplication.shared
        let wasDisabled = app.isIdleTimerDisabled
        app.isIdleTimerDisabled = true
        importBackgroundTime = app.beginBackgroundTask(withName: "Import model") { [weak self] in
            self?.endImportBackgroundTime()
        }
        defer {
            endImportBackgroundTime()
            app.isIdleTimerDisabled = wasDisabled
            importing = false
        }
        let choices = try await installer.addModel(kind: kind, source: source, repository: repository,
                                                   token: token, file: file, instructions: instructions) { [weak self] value in
            await self?.showImportProgress(value)
        }
        await refreshInstalled()
        return choices
    }

    private func showImportProgress(_ value: Double) {
        if importing { importProgress = max(importProgress, min(value, 1)) }
    }

    /// A download started from a model picker in Settings.
    @Published private(set) var modelDownload: ModelDownload?
    struct ModelDownload: Equatable {
        let id = UUID()
        let model: LocalModel
        var progress = 0.0
        /// Why it stopped, once it has.
        var failure: String?
    }
    private var modelDownloadTask: Task<Void, Never>?
    /// Changes when History or recording availability changes, so Home reloads.
    @Published private(set) var historyRevision = 0
    /// Every note, the most recently changed first.
    @Published private(set) var notes: [Note] = []
    /// The end of the last note write, so writes land in order and a reload reads them all.
    private var noteWrites: Task<Void, Never>?
    /// The notes whose last change storage refused.
    private var unstoredNotes: Set<String> = []
    @Published private(set) var settings = DictationSettings()
    @Published var settingsSaveFailed = false
    let network = NetworkSync()

    /// Apply just this edit to the latest stored copy, including changes from the keyboard and sync.
    /// Neither the screens nor sync see it until the transaction commits.
    func saveSettings(_ edit: @Sendable (inout DictationSettings) throws -> Void) async throws {
        guard let store else { throw StorageError.unavailable }
        let saved: DictationSettings
        do { saved = try await store.updateSettings(edit) }
        catch let conflict as StaleEdit {
            await loadSavedShortcuts(notifySync: false)
            throw conflict
        }
        catch is DecodingError { throw StorageError.invalidData }
        let old = settings
        guard saved != old else { return }
        settings = saved
        if saved.vocabulary != old.vocabulary || saved.shortcuts != old.shortcuts { network.localChange() }
        if saved.cleanup != old.cleanup || saved.speechModel != old.speechModel || saved.cleanupModel != old.cleanupModel {
            modelChoiceChanged()
        }
    }

    func saveModel(_ model: LocalModel) async throws {
        try await saveSettings { saved in
            switch model {
            case .speech(let speech): saved.speechModel = speech
            case .cleanup(let cleanup): saved.cleanupModel = cleanup
            }
        }
    }

    func deleteWord(_ term: VocabularyTerm) async -> String? {
        do { try await saveSettings { try $0.delete(term) } }
        catch is StaleEdit { return "This word changed before it could be deleted." }
        catch { return "Could not delete this word. Try again." }
        return nil
    }

    func deleteShortcut(_ shortcut: VoiceShortcut) async -> String? {
        do { try await saveSettings { try $0.delete(shortcut) } }
        catch is StaleEdit { return "This shortcut changed before it could be deleted." }
        catch { return "Could not delete this shortcut. Try again." }
        return nil
    }

    /// Replaces the chosen format for the keyboard's next dictations without saving it, for
    /// setup's email try.
    var formatOverride: WritingFormat? {
        get { KeyboardPreferences.formatOverride }
        set { KeyboardPreferences.formatOverride = newValue }
    }
    @Published var sharedAccess = false
    private var store: TransportStore?
    /// Every dictation's recording, which the keyboard makes and keeps as Keep recordings says.
    private let recordings = DictationRecordings.shared
    /// The models Re-transcribe runs here, in TalkMate. They load for it and go once it is done.
    private let speech = SpeechRecognizer()
    private let cleaner = TextCleaner()
    private let gpu: KeyboardGPUEngine
    private var retranscription: Task<Void, Error>?
    private var cancellingLoad: Task<Void, Never>?
    /// Watches the API keys and what they are used for.
    private var apiKeysChange: AnyCancellable?

    init(gpu: KeyboardGPUEngine = KeyboardGPUEngine()) {
        self.gpu = gpu
        apiKeysChange = NotificationCenter.default.publisher(for: APIKeys.changed).receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.modelChoiceChanged() }
        }
    }

    #if DEBUG
    var holdsRetranscriptionModels: Bool {
        if gpu.holdsModels || cleaner.holdsModel { return true }
        guard let modelRoot else { return false }
        return SpeechModel.allCases.contains { speech.isLoadedSync(SpeechRecognizer.directory(in: modelRoot, for: $0)) }
    }
    #endif
    /// The dictation Re-transcribe works on, one at a time as on the desktop.
    @Published private(set) var retranscribing: UUID?
    /// Off only for the recordings harness, so its test dictation never reaches paired devices.
    var syncs = true
    private var installer: ModelInstaller?
    private var modelRoot: URL?
    /// Whether the models are in the App Group, where the keyboard can read them.
    private var modelsShared = false
    private var download: Task<Void, Never>?
    /// Watches the keyboard's report of the models it can run, which can change while TalkMate is
    /// on screen, such as during setup's first dictation.
    private var keyboardReport: NSKeyValueObservation?
    private var clipboardReport: NSKeyValueObservation?
    /// The models the keyboard last found it can run, nil until it has run. Published, so an open
    /// picker greys a model as soon as the keyboard reports it.
    @Published private(set) var keyboardModels = SharedModels.keyboardModels

    /// Whether the keyboard, where dictation runs, can run `model`, as far as is known.
    func runsInKeyboard(_ model: LocalModel) -> Bool {
        guard let keyboardModels else { return true }
        switch model {
        case .speech(let speech): return keyboardModels.speech.contains(speech.isCustom ? .balanced : speech)
        case .cleanup(let cleanup): return keyboardModels.cleanup.contains(cleanup.isCustom ? .precise : cleanup)
        }
    }

    /// Reads the keyboard's latest report, then moves to Lite if the model in use no longer fits.
    private func readKeyboardReport() {
        let report = SharedModels.keyboardModels
        if keyboardModels != report { keyboardModels = report }
        followKeyboard()
    }

    /// Remove only the old TalkMate login. Device and provider keys use separate entries.
    private nonisolated static func forgetLegacySignIn() {
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: "com.talkmate.app",
                                   kSecAttrAccount as String: "account"]
        let result = SecItemDelete(item as CFDictionary)
        if result == errSecSuccess || result == errSecItemNotFound {
            UserDefaults.standard.removeObject(forKey: "account")
        }
    }

    func prepare() async {
        guard store == nil else { return }
        Task.detached(priority: .utility) { Self.forgetLegacySignIn() }
        // A ChatGPT disconnect that TalkMate was closed in the middle of.
        Task { await ChatGPT.finishDisconnect() }
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            do { store = try SharedContainer.open(); sharedAccess = true }
            catch { store = try SharedContainer.open(at: support); sharedAccess = false }
            // In the App Group, so the keyboard can dictate with them by itself.
            var root = support.appendingPathComponent("Models")
            if sharedAccess, let shared = try? SharedModels.adopt(from: support) { root = shared; modelsShared = true }
            // Models are re-downloadable and large, so keep them out of backups however they were installed.
            var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
            try? root.setResourceValues(excluded)
            modelRoot = root
            // Pre-install Apple's on-device Speech asset in the background (no Speech permission
            // prompt on iOS 26+) so instant keyboard dictation works while our Core ML model loads.
            Task.detached(priority: .utility) { await Self.ensureAppleSpeechAsset() }
            // What TalkMate's own recording left for a retry, before the keyboard did all dictation.
            try? FileManager.default.removeItem(at: support.appendingPathComponent("AudioRecovery"))
            let installer = try ModelInstaller(root: root)
            self.installer = installer
            await installer.removeLeftovers()
            // Shortcuts and vocabulary saved before sync existed get their ids here, once, so every
            // later read names them the same way. A model TalkMate no longer offers, saved in
            // settings, also rewrites to the default here, so an interrupted download resumes cleanly.
            if let saved = try? await store?.updateSettings({ _ in }) { settings = saved }
            else if let saved = try? await store?.settings(now: Date()) { settings = saved }
            await loadNotes()
            await refreshInstalled()
            try await store?.prune(now: Date())
            await pruneRecordings()
            status = ready ? "Ready" : Self.modelsMissing
            // A download left running in the background carries on from where it got to.
            if !ready, await installer.hasTransfers(for: readiness.missing) { downloadModels() }
            followKeyboard()
            keyboardReport = KeyboardPreferences.store?.observe(\.keyboardModels) { [weak self] _, _ in
                Task { @MainActor in self?.readKeyboardReport() }
            }
            clipboardReport = KeyboardPreferences.store?.observe(\.keyboardClipboardRevision) { [weak self] _, _ in
                Task { @MainActor in self?.historyRevision += 1 }
            }
            prepared = true
            // Home may have read History before the store was open.
            historyRevision += 1
            if let store, syncs {
                network.onApplied = { [weak self] in
                    await self?.loadSynced()
                }
                network.start(store: store, shared: sharedAccess)
            }
        } catch { status = "Could not open local storage" }
    }

    /// Downloads the required models that are missing.
    func downloadModels() {
        guard download == nil, modelDownloadTask == nil, !ready, let installer else { return }
        let models = readiness.missing
        progress = 0
        downloadStarted = Date()
        downloadBaseline = nil
        status = "Downloading models"
        download = Task {
            defer { progress = nil; download = nil }
            do {
                try await installer.install(models) { [weak self] value in await self?.setProgress(value) }
                await refreshInstalled()
                followKeyboard()
                // Settings can ask for another model while these download.
                status = ready ? "Ready" : installed.isSuperset(of: models) ? Self.modelsMissing : "Model installation failed"
            } catch is CancellationError { status = ready ? "Ready" : "Download cancelled" }
            catch InstallError.insufficientSpace { status = "Not enough free storage. Free up space, then try again." }
            catch { status = "Check your connection, then try again." }
        }
    }
    /// Updates arrive on their own tasks, so one can land after the download ended or out of order.
    private func setProgress(_ value: Double) {
        guard download != nil, value > progress ?? 0 else { return }
        if downloadBaseline == nil { downloadBaseline = value }
        progress = value
    }
    func cancelDownload() { download?.cancel() }

    /// Reads what is installed, then works out what follows from it.
    private func refreshInstalled() async {
        guard let installer else { return }
        let installedBefore = await installer.installedBefore()
        imports = await installer.imports()
        installed = await installer.installed().union(imports.compactMap(\.model))
        if !launchChecked {
            launchChecked = true
            needsModelUpdate = readiness.needsUpdate(installedBefore: installedBefore, wasReady: Self.wasReady)
        }
        updateReadiness()
    }

    /// Whether this launch has read what is installed and decided `needsModelUpdate`.
    private var launchChecked = false

    /// Whether the last launch had every model it needed, or still waited for an update's.
    private static var wasReady: Bool? {
        get { UserDefaults.standard.object(forKey: "modelsWereReady") as? Bool }
        set { UserDefaults.standard.set(newValue, forKey: "modelsWereReady") }
    }

    private var publicSpeech: SpeechModel? {
        SpeechModel.allCases.first { installed.contains(.speech($0)) && runsInKeyboard(.speech($0)) }
    }

    private var publicCleanup: CleanupModel? {
        [CleanupModel.defaultModel(), .miniDictate, .lite, .precise]
            .first { installed.contains(.cleanup($0)) && runsInKeyboard(.cleanup($0)) }
    }

    // If an imported file is missing, use an installed model until it is restored.
    var availableSettings: DictationSettings {
        var current = settings
        if current.speechModel.isCustom && !installed.contains(.speech(current.speechModel)) {
            current.speechModel = publicSpeech ?? .cohereNano
        }
        if current.cleanupModel.isCustom && !installed.contains(.cleanup(current.cleanupModel)) {
            current.cleanupModel = publicCleanup ?? .defaultModel()
        }
        return current
    }

    private var readiness: ModelReadiness { ModelReadiness(settings: availableSettings, api: PersonalAPI.choice, installed: installed) }

    /// A model, AI Text Cleanup, or an API key changed. A download that nothing needs any more
    /// stops; the pickers still offer each model.
    private func modelChoiceChanged() {
        guard launchChecked else { return }
        updateReadiness()
        if ready { download?.cancel() }
    }

    /// Which cleanup model cleanup runs with, whether dictation is ready, and what is still to download.
    private func updateReadiness() {
        guard let installer else { return }
        let readiness = readiness
        ready = readiness.ready
        if ready { needsModelUpdate = false }
        Self.wasReady = ready || needsModelUpdate
        downloadSize = ByteCountFormatter.string(fromByteCount: installer.downloadBytes(for: readiness.missing), countStyle: .file)
        // A download says how it goes itself, and why one stopped stays until everything is in.
        if download == nil {
            if ready { status = "Ready" } else if status == "Ready" { status = Self.modelsMissing }
        }
        let chosen = availableSettings.cleanupModel
        cleanupInUse = installed.contains(.cleanup(chosen)) ? chosen : nil
        // What the keyboard dictates with by itself.
        let speech = availableSettings.speechModel
        SharedModels.speech = modelsShared && installed.contains(.speech(speech)) ? speech : nil
        SharedModels.cleanup = modelsShared ? cleanupInUse : nil
        SharedModels.microphoneAllowed = microphoneAllowed
    }

    /// Downloads `model` for a model picker, without switching to it. One download runs at a time.
    func downloadModel(_ model: LocalModel) {
        guard download == nil, modelDownloadTask == nil, let installer else { return }
        guard !model.isImported else { return }
        let attempt = ModelDownload(model: model)
        modelDownload = attempt
        modelDownloadTask = Task { [weak self] in
            do {
                try await installer.install([model]) { [weak self] value in await self?.setModelProgress(value, for: attempt.id) }
                self?.modelDownload = nil
            } catch is CancellationError {
                self?.modelDownload = nil
            } catch InstallError.insufficientSpace {
                self?.modelDownload?.failure = "Not enough storage"
            } catch {
                self?.modelDownload?.failure = "Download stopped"
            }
            self?.modelDownloadTask = nil
            await self?.refreshInstalled()
            // Switches to Lite once its download for the move is in. A failed one waits for the next return.
            if self?.installed.contains(model) == true, model == .cleanup(.lite) { self?.followKeyboard() }
        }
    }

    func cancelModelDownload() { modelDownloadTask?.cancel() }

    /// The keyboard does all dictation, so cleanup uses a model the keyboard can run, which only it
    /// can measure. When the chosen one cannot, TalkMate moves to Lite: at once when Lite is in,
    /// after its download otherwise, which waits while a provider cleans or AI Text Cleanup is off.
    /// The other model stays installed, to pick again should the keyboard find room for it.
    private func followKeyboard() {
        guard ready, let cleanupInUse, cleanupInUse != .lite,
              !runsInKeyboard(.cleanup(cleanupInUse)), runsInKeyboard(.cleanup(.lite)) else { return }
        if installed.contains(.cleanup(.lite)) {
            Task {
                do { try await saveModel(.cleanup(.lite)) }
                catch { settingsSaveFailed = true }
            }
        } else if readiness.required.contains(.cleanup(cleanupInUse)) { downloadModel(.cleanup(.lite)) }
    }

    /// How big `model`'s download is, in whole megabytes, such as "634 MB".
    func modelSize(_ model: LocalModel) -> String {
        let bytes = imports.first { $0.model == model }?.bytes ?? installer?.bytes(of: model) ?? 0
        return "\((bytes + 500_000) / 1_000_000) MB"
    }

    /// Updates arrive on their own tasks, so one can land after its download was replaced.
    private func setModelProgress(_ value: Double, for attempt: UUID) {
        guard modelDownload?.id == attempt, modelDownload?.failure == nil, value > modelDownload?.progress ?? 0 else { return }
        modelDownload?.progress = value
    }

    /// Deletes a model that isn't in use, to free its space, and returns once it is gone. It runs
    /// when Undo's time is over, so what is in use is checked here: a model chosen meanwhile stays.
    /// Nothing is deleted during setup's download. A picker's download of another model, started
    /// while this one waited, does not stop it: the two share no files.
    func deleteModel(_ model: LocalModel) async {
        guard download == nil, modelDownload?.model != model, let installer else { return }
        switch model {
        case .speech(let speech): guard speech != settings.speechModel else { return }
        case .cleanup(let cleanup): guard cleanup != cleanupInUse else { return }
        }
        await installer.remove(model)
        await refreshInstalled()
    }

    var microphoneAllowed: Bool { AVAudioApplication.shared.recordPermission == .granted }
    var microphoneDenied: Bool { AVAudioApplication.shared.recordPermission == .denied }
    func requestMicrophone() async -> Bool {
        let allowed = await AVAudioApplication.requestRecordPermission()
        SharedModels.microphoneAllowed = allowed
        return allowed
    }

    /// TalkMate came on screen: it picks up what the keyboard changed meanwhile.
    func refresh() async {
        // Runs whenever TalkMate comes on screen, such as after a change in Settings, or after the
        // keyboard found which cleanup models fit.
        SharedModels.microphoneAllowed = microphoneAllowed
        readKeyboardReport()
        guard UIApplication.shared.isProtectedDataAvailable else { return }
        // The API keys could not be read while the phone was locked.
        modelChoiceChanged()
        // The keyboard may have changed the style while TalkMate was in the background.
        if let shared = try? await store?.settings(now: Date()), shared.style != settings.style {
            settings.style = shared.style
        }
        await loadSavedShortcuts()
        let beforeNotes = notes
        await loadNotes()
        if notes != beforeNotes { network.localChange() }
        try? await store?.prune(now: Date())
        await pruneRecordings()
    }

    /// Every dictation in History, newest first.
    func history() async -> [HistoryEntry] {
        (try? await store?.history(limit: 5000, now: Date())) ?? []
    }

    /// Dictation `id` as History has it, or nil.
    func historyEntry(_ id: UUID) async -> HistoryEntry? {
        try? await store?.historyEntry(id)
    }

    func recents() async -> [RecentEntry] {
        let entries = await history()
        let clipboard = (try? await store?.clipboard()) ?? []
        return RecentEntry.newestFirst(dictations: entries, clipboard: clipboard)
    }

    func deleteClipboard(_ id: UUID) async -> String? {
        guard let store, (try? await store.editClipboard { $0.filter { $0.id != id } }) != nil else {
            return "Couldn't delete the clipboard item. Try again."
        }
        historyRevision += 1
        network.localChange()
        return nil
    }

    /// Deletes a dictation from History, with its recording. False when storage refused, and the
    /// dictation stays.
    func deleteHistory(_ id: UUID) async -> Bool {
        guard let store else { return false }
        do { try await store.deleteHistory(id, recordings: recordings) } catch { return false }
        network.localChange()
        return true
    }

    // MARK: Recordings

    /// The dictations whose recording is still kept, which Re-transcribe can run on.
    func recordingIDs() -> Set<UUID> { recordings?.ids() ?? [] }

    /// Removes the recordings past Keep recordings, and those whose dictation left History, such
    /// as one deleted on another device. Without a list of History, only by age.
    func pruneRecordings() async {
        defer { historyRevision += 1 }
        guard let recordings else { return }
        let history = try? await store?.historyIDs()
        let retention = RecordingRetention.current
        await Task.detached(priority: .utility) { recordings.prune(now: Date(), retention: retention, history: history) }.value
    }

    /// Re-transcribe: the dictation's recording is transcribed and cleaned again as a new
    /// dictation would be now, with the speech model, AI Text Cleanup setting, Vocabulary
    /// and Connected Computer of now, whatever its first run used. Here in TalkMate, not the
    /// keyboard. Its History entry takes the new text and keeps its date; nothing is inserted
    /// anywhere, as on the desktop. Nil when it worked, else what went wrong, in the desktop's words.
    func retranscribe(_ entry: HistoryEntry, cleanup: Bool? = nil) async -> String? {
        guard retranscribing == nil else { return nil }
        retranscribing = entry.id
        let work = Task { try await transcribeAgain(entry, cleanup: cleanup) }
        retranscription = work
        let result = await withTaskCancellationHandler {
            await work.result
        } onCancel: { work.cancel() }
        retranscription = nil
        // There is no idle period. Finish releasing this run's models before accepting another.
        closePage()
        await cancellingLoad?.value
        cancellingLoad = nil
        await speech.unload()
        await cleaner.unload()
        retranscribing = nil
        do {
            try result.get()
        } catch let failure as RetranscribeFailure {
            return "Transcription failed: \(failure.reason)"
        } catch is CancellationError {
            return "Transcription interrupted. Try again."
        } catch {
            return "Transcription failed: Something went wrong. Try again."
        }
        historyRevision += 1
        network.localChange()
        return nil
    }

    private struct RetranscribeFailure: Error { let reason: String }

    /// A hidden page cannot run GPU work. Stop the run before closing it so the interruption
    /// cannot start a native load in the background or during a memory warning.
    func interruptRetranscription() {
        guard let retranscription, cancellingLoad == nil else { return }
        retranscription.cancel()
        closePage()
        cancellingLoad = Task { [speech] in await speech.cancelLoad() }
    }

    private func closePage() {
        gpu.release(because: "Re-transcribe ended")
        gpu.hidden()
    }

    /// Only shared models are readable by the page. WebKit needs a view in a foreground window.
    private func showPage() -> Bool {
        guard modelsShared, let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow else { return false }
        gpu.appeared(in: window)
        return true
    }

    private func transcribeLocally(_ file: KeyboardPCMFile, directory: URL, terms: [VocabularyTerm]) async throws -> String {
        try Task.checkCancellation()
        if SpeechModel.installed(in: directory) == .cohereNano, gpu.speechUsable, showPage() {
            do {
                return try await speech.transcribePage(pcmFile: file, directory: directory, vocabulary: terms) { [gpu] in
                    try await gpu.transcribe($0)
                }.text
            } catch {
                try Task.checkCancellation()
                closePage()
            }
        }
        return try await speech.transcribe(pcmFile: file, directory: directory, vocabulary: terms).text
    }

    private func cleanLocally(_ raw: String, settings: DictationSettings, root: URL) async throws -> (String, CleanupOutcome) {
        try Task.checkCancellation()
        let model = settings.cleanupModel
        if !model.isCustom, gpu.cleanupUsable(model.file), showPage() {
            do {
                let prefix = CleanupPrompt.prefix(style: settings.style, model: model)
                try await gpu.loadCleanup(file: model.file, prefix: prefix, waitingAtMost: KeyboardGPUEngine.dictationLoadWait)
                return try await cleaner.clean(raw, settings: settings, context: nil, runner: gpu)
            } catch CleanerError.timedOut {
                throw CleanerError.timedOut
            } catch {
                try Task.checkCancellation()
                closePage()
            }
        }
        return try await cleaner.clean(raw, settings: settings, context: nil, modelURL: root.appendingPathComponent(model.file))
    }

    /// `cleanup` stands in for the AI Text Cleanup setting, for the recordings harness.
    private func transcribeAgain(_ entry: HistoryEntry, cleanup: Bool?) async throws {
        guard let store, let recordings, let modelRoot, recordings.contains(entry.id) else {
            throw RetranscribeFailure(reason: "This recording isn't available")
        }
        guard let access = recordings.acquire(entry.id) else {
            throw RetranscribeFailure(reason: "This recording is already in use")
        }
        defer { withExtendedLifetime(access) {} }
        guard let file = try? KeyboardPCMFile(reading: recordings.recording(entry.id)), file.sampleCount > 0 else {
            throw RetranscribeFailure(reason: "This recording isn't available")
        }
        var settings = (try? await store.settings(now: Date())) ?? self.settings
        if let cleanup { settings.cleanup = cleanup }
        let terms = VocabularyMatcher.recognitionTerms(vocabulary: settings.vocabulary, shortcuts: settings.shortcuts)
        // As a new dictation: the computer does the work while all it has chosen works, else this
        // device does (`ComputerState`). Asked now, as one tapped Re-transcribe: a computer back
        // since it was away does the work.
        let computer = await ComputerLink.shared.askNow()
        let computerStatus = computer?.status
        try Task.checkCancellation()
        var transcript = ""
        var engine: SpeechEngineRoute = .localModel
        let providers = DictationProviders(computer: computerStatus, choice: PersonalAPI.choice)
        // This device's own API key works only while the computer does not. Should it fail, this
        // device's own model transcribes, never another paid provider.
        let api = providers.personal
        let keywords = terms.map(\.term)
        let realtimeInstructions = (api.usesRealtime || (providers.useComputer && computerStatus?.openaiRealtime == true))
            ? CleanupPrompt.audioInstructions(for: settings, context: nil) : nil
        if let provider = api.speech {
            do {
                let heard = try await PersonalAPI.transcribe(file, with: provider, mode: api.geminiMode,
                                                             realtime: api.usesRealtime, keywords: keywords,
                                                             instructions: api.usesRealtime ? realtimeInstructions : nil)
                transcript = api.usesRealtime ? CleanupPrompt.audioText(heard, context: nil) : heard
                engine = .personalAPI
            } catch {
                try Task.checkCancellation()
            }
        } else if providers.useComputer, let computer,
                  let output = try await speech.transcribeOnComputer(computer, pcmFile: file, vocabulary: terms,
                                                                     instructions: computerStatus?.openaiRealtime == true ? realtimeInstructions : nil) {
            let text = computerStatus?.openaiRealtime == true ? CleanupPrompt.audioText(output.text, context: nil) : output.text
            (transcript, engine) = (text, .connectedComputer)
        }
        if engine == .localModel {
            settings.speechModel = availableSettings.speechModel
            guard installed.contains(.speech(settings.speechModel)) else {
                throw RetranscribeFailure(reason: "Download the speech model in Settings")
            }
            let directory = SpeechRecognizer.directory(in: modelRoot, for: settings.speechModel)
            transcript = try await transcribeLocally(file, directory: directory, terms: terms)
            await speech.unload()
        }
        let raw = await Task.detached { [transcript, settings] in TranscriptRules.apply(transcript, settings: settings) }.value
        guard !raw.isEmpty else { throw RetranscribeFailure(reason: "No speech detected") }
        let place = CleanupPlace(cleanupOn: settings.cleanup, engine: engine, api: api, computer: computerStatus)
        let original = DeliveredText.apply(raw, cleaned: place == .included, settings: settings, context: nil)
        var (cleaned, outcome) = (raw, place == .included ? CleanupOutcome.cleaned : .raw)
        if place == .computer, let computer, let done = try await ComputerLink.shared.clean(raw, settings: settings, context: nil, on: computer) {
            (cleaned, outcome) = done
        }
        if place == .personalAPI, let cloud = api.cloudCleanup {
            do {
                (cleaned, outcome) = try await PersonalAPI.clean(raw, settings: settings, context: nil, with: cloud, choice: api)
            } catch {
                try Task.checkCancellation()
                (cleaned, outcome) = (raw, .raw)
            }
        }
        if place != .none, outcome == .raw, let model = cleanupInUse {
            var local = settings
            local.cleanupModel = model
            do { (cleaned, outcome) = try await cleanLocally(raw, settings: local, root: modelRoot) }
            catch is CancellationError { throw CancellationError() }
            catch CleanerError.timedOut { outcome = .timedOut }
            catch { outcome = .failed }
        }
        try Task.checkCancellation()
        let final = DeliveredText.apply(cleaned, cleaned: outcome == .cleaned, settings: settings, context: nil)
        let updated = HistoryEntry(id: entry.id, createdAt: entry.createdAt, rawText: original, finalText: final, outcome: outcome)
        guard updated.hasTranscript else { throw RetranscribeFailure(reason: "No speech detected") }
        try await store.updateHistory(updated)
        recordings.textSaved(entry.id)
    }

    // MARK: Notes

    /// Saves a note's text now: a new note without an `id`, else that note's edit. The list changes
    /// at once and storage follows. Nil when the note is gone, such as one deleted on another device.
    @discardableResult
    func saveNote(html: String, id: String? = nil) -> Note? {
        let existing = notes.first { $0.id == id }
        guard id == nil || existing != nil else { return nil }
        let note = existing?.edited(html: html) ?? Note(html: html)
        guard note != existing else { return note }
        notes.removeAll { $0.id == note.id }
        notes.insert(note, at: 0)
        storeNote(note)
        return note
    }

    /// Waits until note `id` is stored as it shows. A change that storage refused is tried once
    /// more. False when storage still refuses.
    func noteStored(_ id: String) async -> Bool {
        await noteWrites?.value
        guard unstoredNotes.contains(id) else { return true }
        if let note = notes.first(where: { $0.id == id }) { storeNote(note) }
        await noteWrites?.value
        return !unstoredNotes.contains(id)
    }

    /// Deletes a note, after the changes before it are stored. False when storage refused, and
    /// the note stays.
    func deleteNote(_ id: String) async -> Bool {
        guard let store else { return false }
        let delete = Task { [noteWrites] in
            await noteWrites?.value
            do { try await store.deleteNote(id) } catch { return false }
            return true
        }
        noteWrites = Task { _ = await delete.value }
        guard await delete.value else { return false }
        unstoredNotes.remove(id)
        notes.removeAll { $0.id == id }
        network.localChange()
        return true
    }

    /// Stores a note after the changes before it, then tells sync.
    private func storeNote(_ note: Note) {
        noteWrites = Task { [store, network, noteWrites] in
            await noteWrites?.value
            // Storage that never opened refuses too.
            if (try? await store?.saveNote(note)) != nil {
                unstoredNotes.remove(note.id)
                network.localChange()
            } else {
                unstoredNotes.insert(note.id)
            }
        }
    }

    /// Reads the stored notes once every change made here is stored, so none is lost from the list.
    private func loadNotes() async {
        while true {
            let writes = noteWrites
            await writes?.value
            guard let saved = try? await store?.notes() else { return }
            guard noteWrites == writes else { continue }
            // A failed write can still be retried. Keep that draft over any older stored copy.
            let drafts = notes.filter { unstoredNotes.contains($0.id) }
            notes = drafts.isEmpty ? saved : (drafts + saved.filter { !unstoredNotes.contains($0.id) })
                .sorted { $0.updatedAt > $1.updatedAt }
            return
        }
    }

    /// The keyboard can add, edit and delete Shortcuts, so a dictation it starts, and the app
    /// when it returns, use the saved list.
    /// Picks up what the keyboard saved: Shortcuts, and words Learn how I type added to
    /// Vocabulary, so the next dictation uses them and sync sends them.
    private func loadSavedShortcuts(notifySync: Bool = true) async {
        guard let saved = try? await store?.settings(now: Date()),
              saved.shortcuts != settings.shortcuts || saved.vocabulary != settings.vocabulary else { return }
        settings.shortcuts = saved.shortcuts
        settings.vocabulary = saved.vocabulary
        if notifySync { network.localChange() }
    }

    /// Shows what sync stored: the saved Shortcuts and Vocabulary, notes, and History.
    private func loadSynced() async {
        await loadNotes()
        if let saved = try? await store?.settings(now: Date()) {
            settings.vocabulary = saved.vocabulary
            settings.shortcuts = saved.shortcuts
        }
        // A dictation deleted on another device takes its recording here with it.
        await pruneRecordings()
    }

    /// Requests installation of Apple's on-device Speech asset for the user's locale when not yet
    /// installed, without invoking `SFSpeechRecognizer.requestAuthorization`.
    private nonisolated static func ensureAppleSpeechAsset() async {
        let candidates = [Locale.current] + Locale.preferredLanguages.map(Locale.init(identifier:)) + [Locale(identifier: "en-US")]
        var seen = Set<String>()
        let unique = candidates.filter { seen.insert($0.identifier(.bcp47).lowercased()).inserted }
        if SpeechTranscriber.isAvailable {
            for locale in unique {
                guard let match = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { continue }
                let transcriber = SpeechTranscriber(locale: match, preset: .transcription)
                let status = await AssetInventory.status(forModules: [transcriber])
                if status == .installed { return }
                if let request = try? await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try? await request.downloadAndInstall()
                    return
                }
            }
        }
        for locale in unique {
            guard let match = await DictationTranscriber.supportedLocale(equivalentTo: locale) else { continue }
            let transcriber = DictationTranscriber(locale: match, preset: .longDictation)
            let status = await AssetInventory.status(forModules: [transcriber])
            if status == .installed { return }
            if let request = try? await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try? await request.downloadAndInstall()
                return
            }
        }
    }
}

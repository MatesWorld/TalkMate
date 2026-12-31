import os
import TalkMateCore
import UIKit
import WebKit

/// Why the keyboard's GPU page did not run a call. Each one falls back to the native path, and
/// none is shown to the person.
enum GPUEngineError: Error, Equatable {
    /// This device cannot run the page: no WebGPU, no shader-f16, or GPU limits too small.
    case unsupported
    /// The page cannot be trusted any more: iOS ended it, its GPU device was lost, the GPU stopped
    /// running work while the keyboard was on screen, or a call took too long. The page is closed,
    /// and opens again for a later dictation.
    case dead
    /// The keyboard was hidden before or while the call ran, so nothing it did was kept. A
    /// transcription runs again first, once the keyboard is back (`interruptionWait`).
    case interrupted
    /// This model failed. The other model and the page carry on.
    case failed
    /// The model is not loaded, or the page closed meanwhile.
    case notLoaded
}

/// The keyboard and TalkMate each own a hidden GPU page that runs TalkMate's speech model (Cohere
/// Transcribe 2 Nano) and cleanup model on the GPU through WebGPU. Their memory is the page's, in
/// WebKit's processes. The page reads the model files TalkMate installed in the
/// App Group through `GPUEngineFiles`; nothing is copied.
///
/// iOS runs no GPU work for a hidden keyboard and reads back zeros, so the page runs only while the
/// keyboard is on screen, and keeps nothing from a call during which it was hidden (`interrupted`).
/// A load asked for while hidden runs once the keyboard appears again. One call runs at a time.
///
/// A call that takes too long, iOS ending the page, a lost GPU device, or a GPU that stops running
/// work on screen closes the page (`dead`). A later load opens it again, unless it closed so twice
/// with no transcription or cleanup through in between: the keyboard then dictates natively until
/// iOS starts its process again.
@MainActor
final class KeyboardGPUEngine: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    /// The keyboard's one page.
    static let shared = KeyboardGPUEngine()

    enum Support: String { case unknown, supported, unsupported }
    enum State: Equatable { case none, loading, loaded, failed }

    /// Whether this device can run the page, as last found under this iOS version.
    private(set) var support: Support
    private(set) var speech = State.none
    private(set) var cleanup = State.none
    /// The cleanup model file (under `Models`) that `cleanup` is about.
    private(set) var cleanupFile: String?
    /// Called when `speech`, `cleanup` or `support` may have changed.
    var onChange: (() -> Void)?
    /// Fixed messages only: never text or audio.
    var log: (String) -> Void = { _ in }

    var shouldDeferModelData: () -> Bool {
        get { files.shouldDeferModelData }
        set { files.shouldDeferModelData = newValue }
    }
    private let files: GPUEngineFiles
    private let messageName = "gpu"
    private var webView: WKWebView?
    private weak var host: UIView?
    private(set) var visible = false
    private var hiddenAt: Date?
    private var opened = false
    private var opening: Task<Void, Error>?
    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var cleanupPrefix: String?
    private var readAheadPending = false
    private var speechLoad: (id: UUID, task: Task<Void, Error>)?
    private var cleanupLoad: (id: UUID, file: String, prefix: String, task: Task<Void, Error>)?
    /// Loads asked for while the keyboard was hidden, run when it appears.
    private var deferredSpeech = false
    private var deferredCleanup: (file: String, prefix: String)?
    private var deathsInARow = 0
    /// Models this GPU cannot run, such as one that needs a larger buffer than its limit: they run
    /// natively for the rest of this process. Only a device without WebGPU or shader-f16 is
    /// remembered across launches (`support`).
    private var speechUnsupported = false
    private var unsupportedCleanup: Set<String> = []
    /// Counts the keyboard's hides, so a call during which it hid is told apart.
    private var hides = 0
    /// When the keyboard last came on screen: the GPU may take a moment to run work again.
    private var shownAt = ContinuousClock.now
    /// Bumped whenever the page closes, so a call that finishes after it counts for nothing.
    private var generation = 0
    private var previewCache: (generation: Int, key: String, sentCount: Int)?
    private var releaseTimer: Task<Void, Never>?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var inFlight: CallReply?

    /// How long a hidden keyboard keeps the page's models.
    static let keptWhileHidden: TimeInterval = 300
    /// The longest a dictation waits for a page load under way before going native: a healthy
    /// open and load take 0.5 to 1 s, and native speech takes about 20 s to load, so 8 s leaves
    /// room for a slow first read of the files and still beats native. The load goes on for the
    /// next dictation.
    static let dictationLoadWait: Duration = .seconds(8)
    /// After this long on screen, the GPU not running work means the page is broken; sooner, the
    /// keyboard is still coming back.
    private static let settleTime: Duration = .seconds(1)
    /// A page that closed this many times in a row stays closed in this process.
    private static let deathLimit = 2
    private static let supportKey = "gpuEngine.support." + ProcessInfo.processInfo.operatingSystemVersionString

    init(files: GPUEngineFiles = GPUEngineFiles()) {
        self.files = files
        support = UserDefaults.standard.string(forKey: Self.supportKey).flatMap(Support.init) ?? .unknown
        super.init()
    }

    /// Whether dictation may use the page at all: the device runs it as far as is known, it has not
    /// closed too often, and no development override sends everything native.
    var usable: Bool {
        support != .unsupported && deathsInARow < Self.deathLimit && !Self.forcedNative
    }

    /// Whether the speech model may run here for the next dictation, loaded or not.
    var speechUsable: Bool { usable && speech != .failed && !speechUnsupported }

    /// Why the speech model may not run here, for the log, or nil when it may.
    var speechUnusableReason: String? {
        if Self.forcedNative { return "the development override sends everything native" }
        if support == .unsupported { return "this iPhone cannot run it" }
        if speechUnsupported { return "this iPhone's GPU cannot run the speech model" }
        if deathsInARow >= Self.deathLimit { return "it closed \(deathsInARow) times in a row" }
        if speech == .failed { return "its speech model failed until the page is released" }
        return nil
    }

    /// Whether the cleanup model in `file` may run here for the next dictation, loaded or not.
    func cleanupUsable(_ file: String) -> Bool {
        usable && !(cleanup == .failed && cleanupFile == file) && !unsupportedCleanup.contains(file)
    }

    /// Whether the page holds a model or is loading one.
    var holdsModels: Bool { webView != nil }

    #if DEBUG
    /// Development only: TalkMate's harness, or a developer, sets this App Group key to send every
    /// dictation down the native path.
    static let forceNativeKey = "debug.gpuEngine.forceNative"
    static var forcedNative: Bool { KeyboardPreferences.store?.bool(forKey: forceNativeKey) ?? false }
    #else
    static var forcedNative: Bool { false }
    #endif

    // MARK: Keyboard on and off screen

    /// The keyboard is on screen in `host`. A page kept while hidden moves into it, and any load
    /// asked for meanwhile starts. One hidden past `keptWhileHidden`, whose timer iOS may have
    /// suspended, lets its models go first.
    func appeared(in host: UIView) {
        if visible, self.host === host, webView?.superview ?? host === host { return }
        releaseTimer?.cancel()
        releaseTimer = nil
        if let hiddenAt, Date().timeIntervalSince(hiddenAt) >= Self.keptWhileHidden {
            release(because: "hidden for 5 minutes")
        }
        hiddenAt = nil
        self.host = host
        if !visible { shownAt = .now }
        visible = true
        if let webView {
            if webView.superview !== host { host.addSubview(webView) }
            webView.evaluateJavaScript("void (window.tm && tm.setVisible(true))")
        }
        if deferredSpeech {
            deferredSpeech = false
            Task { try? await self.loadSpeech() }
        }
        if let deferred = deferredCleanup {
            deferredCleanup = nil
            Task { try? await self.loadCleanup(file: deferred.file, prefix: deferred.prefix) }
        }
    }

    /// The keyboard is going off screen: the page stops trusting GPU work at once, leaves the
    /// keyboard's views, and lets its models go `keptWhileHidden` later unless the keyboard comes back.
    func hidden() {
        guard visible else { return }
        visible = false
        hides += 1
        hiddenAt = Date()
        webView?.evaluateJavaScript("void (window.tm && tm.setVisible(false))")
        webView?.removeFromSuperview()
        releaseTimer?.cancel()
        guard webView != nil else { return }
        releaseTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.keptWhileHidden))
            guard !Task.isCancelled, let self, !self.visible else { return }
            self.release(because: "hidden for 5 minutes")
        }
    }

    /// Closes the page and lets both models go, such as on a memory warning. A load under way ends.
    func release(because reason: String) {
        deferredSpeech = false
        deferredCleanup = nil
        guard webView != nil || opening != nil else { return }
        log("gpu page: released (\(reason))")
        close(.notLoaded)
    }

    // MARK: Models

    /// Loads the speech model, or waits for the load under way, for at most `limit` when given:
    /// past it the caller goes on without the page (`notLoaded`) and the load goes on.
    func loadSpeech(waitingAtMost limit: Duration? = nil) async throws {
        let deadline = limit.map { ContinuousClock.now + $0 }
        if speech == .loaded, opened { return }
        if speech == .failed { throw GPUEngineError.failed }
        if speechUnsupported { throw GPUEngineError.unsupported }
        if let speechLoad { return try await wait(for: speechLoad.task, until: deadline) }
        guard usable else { throw GPUEngineError.unsupported }
        guard visible else {
            deferredSpeech = true
            throw GPUEngineError.interrupted
        }
        let id = UUID()
        // The load forgets itself as it ends, before anyone waiting on it carries on.
        let task = Task {
            defer { if self.speechLoad?.id == id { self.speechLoad = nil } }
            try await self.runSpeechLoad()
        }
        speechLoad = (id, task)
        speech = .loading
        onChange?()
        try await wait(for: task, until: deadline)
    }

    private func runSpeechLoad() async throws {
        let started = Date()
        do {
            try await open()
            let gen = generation
            let reply = try await call("loadSpeech", ["decBits": 8, "chunkMB": 2], timeout: .seconds(120))
            guard gen == generation else { throw GPUEngineError.notLoaded }
            speech = .loaded
            log("gpu page: speech loaded in \(Self.seconds(since: started)) s (\(Self.number(reply["gpuMB"])) MB on the GPU)")
            onChange?()
        } catch {
            let failure = error as? GPUEngineError ?? .failed
            speech = failure == .failed ? .failed : .none
            if failure == .interrupted { deferredSpeech = true }
            log("gpu page: speech did not load (\(failure))")
            onChange?()
            throw failure
        }
    }

    /// Loads the cleanup model in `file` (under `Models`) and evaluates `prefix`, the prompt up to
    /// the transcript, or waits for that load under way. A loaded model only evaluates a new
    /// prefix. Another load under way, of another model or prompt, ends first. `limit` bounds the
    /// whole wait as in `loadSpeech`.
    func loadCleanup(file: String, prefix: String, waitingAtMost limit: Duration? = nil) async throws {
        let deadline = limit.map { ContinuousClock.now + $0 }
        while let other = cleanupLoad, other.file != file || other.prefix != prefix {
            // Each load forgets itself as it ends, so this never finds a finished one again.
            _ = try? await wait(for: other.task, until: deadline)
            if let deadline, ContinuousClock.now >= deadline { throw GPUEngineError.notLoaded }
        }
        if cleanup == .loaded, opened, cleanupFile == file, cleanupPrefix == prefix { return }
        if cleanup == .failed, cleanupFile == file { throw GPUEngineError.failed }
        if unsupportedCleanup.contains(file) { throw GPUEngineError.unsupported }
        if let cleanupLoad { return try await wait(for: cleanupLoad.task, until: deadline) }
        guard usable else { throw GPUEngineError.unsupported }
        guard visible else {
            deferredCleanup = (file, prefix)
            throw GPUEngineError.interrupted
        }
        let id = UUID()
        let task = Task {
            defer { if self.cleanupLoad?.id == id { self.cleanupLoad = nil } }
            try await self.runCleanupLoad(file: file, prefix: prefix)
        }
        cleanupLoad = (id, file, prefix, task)
        cleanup = .loading
        cleanupFile = file
        onChange?()
        try await wait(for: task, until: deadline)
    }

    /// Waits for `task`, or until `deadline`, after which the caller goes on without the page.
    private func wait(for task: Task<Void, Error>, until deadline: ContinuousClock.Instant?) async throws {
        guard let deadline else { return try await task.value }
        let reply = CallReply()
        _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PageAnswer, Error>) in
            reply.continuation = continuation
            Task { reply.finish(await task.result.map { $0 as Any }) }
            Task { [weak self, weak reply] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard let reply, reply.continuation != nil else { return }
                self?.log("gpu page: a load is still under way, so this dictation goes on without the page")
                reply.finish(.failure(GPUEngineError.notLoaded))
            }
        }
    }

    private func runCleanupLoad(file: String, prefix: String) async throws {
        let started = Date()
        do {
            try await open()
            let gen = generation
            let reply = try await call("loadCleanup", ["file": file, "prefix": prefix, "chunkMB": 2], timeout: .seconds(120))
            guard gen == generation else { throw GPUEngineError.notLoaded }
            cleanup = .loaded
            cleanupFile = file
            cleanupPrefix = prefix
            log("gpu page: cleanup prepared in \(Self.seconds(since: started)) s (\(Self.number(reply["gpuMB"])) MB on the GPU)")
            onChange?()
        } catch {
            let failure = error as? GPUEngineError ?? .failed
            cleanup = failure == .failed ? .failed : .none
            cleanupFile = file
            cleanupPrefix = nil
            if failure == .interrupted { deferredCleanup = (file, prefix) }
            log("gpu page: cleanup did not load (\(failure))")
            onChange?()
            throw failure
        }
    }

    /// Transcribes one window of 16 kHz mono samples, loading the speech model first if needed.
    /// A window the keyboard hiding interrupted runs again once it is back on screen, within
    /// `interruptionWait`, rather than leaving the dictation to a native load. A failure other
    /// than that leaves the speech model to the native path until the page is released.
    func transcribe(_ samples: [Float]) async throws -> String {
        let previewID = SpeechRecognizer.previewID
        let previewKey = SpeechRecognizer.previewSessionKey
        if previewID == nil { previewCache = nil }
        let seconds = Double(samples.count) / 16_000
        return try await onScreen("transcribe") {
            let deltaOffset: Int
            let payload: [Float]
            if previewID != nil, let previewKey, let cached = self.previewCache,
               cached.generation == self.generation, cached.key == previewKey,
               cached.sentCount > 0, cached.sentCount < samples.count {
                deltaOffset = cached.sentCount
                payload = Array(samples[deltaOffset...])
            } else {
                deltaOffset = 0
                payload = samples
            }
            let expectedGen = self.generation
            let encoded = await Task.detached(priority: .userInitiated) {
                payload.withUnsafeBytes { Data($0).base64EncodedString() }
            }.value
            try Task.checkCancellation()
            if deltaOffset > 0,
               self.generation != expectedGen || self.previewCache?.key != previewKey || self.previewCache?.sentCount != deltaOffset {
                let full = await Task.detached(priority: .userInitiated) {
                    samples.withUnsafeBytes { Data($0).base64EncodedString() }
                }.value
                try Task.checkCancellation()
                return try await self.transcribe(encoded: full, seconds: seconds, sampleCount: samples.count,
                                                 previewID: previewID, previewKey: previewKey, appendOffset: 0)
            }
            return try await self.transcribe(encoded: encoded, seconds: seconds, sampleCount: samples.count,
                                             previewID: previewID, previewKey: previewKey, appendOffset: deltaOffset)
        }
    }

    /// How long work the keyboard hiding interrupted waits to run again on the page.
    var interruptionWait: Duration = .seconds(10)

    /// Runs `work` again while the keyboard hiding interrupts it, once it is back on screen, up to
    /// `interruptionWait`: a brief hide, such as a system sheet, then costs no native load.
    func onScreen<T>(_ label: String, _ work: () async throws -> T) async throws -> T {
        let deadline = ContinuousClock.now + interruptionWait
        var tries = 0
        while true {
            do {
                tries += 1
                let result = try await work()
                if tries > 1 {
                    #if DEBUG
                    onRetry?(label)
                    #endif
                    log("gpu page: \(label) went through on try \(tries)")
                }
                return result
            } catch GPUEngineError.interrupted where ContinuousClock.now < deadline {
                if tries == 1 { log("gpu page: \(label) interrupted (keyboard \(visible ? "on screen" : "hidden")), trying again on screen") }
                try await Task.sleep(for: .milliseconds(300))
                while !visible, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
            }
        }
    }

    private func transcribe(encoded: String, seconds: Double, sampleCount: Int,
                            previewID: String?, previewKey: String?, appendOffset: Int) async throws -> String {
        try await loadSpeech(waitingAtMost: Self.dictationLoadWait)
        do {
            let started = ContinuousClock.now
            // A 35 s window takes about 1 s.
            var args: [String: Any] = ["samples": encoded]
            if let previewID { args["previewID"] = previewID }
            if let previewKey {
                args["previewKey"] = previewKey
                args["appendOffset"] = appendOffset
            }
            let gen = generation
            let reply = try await call("transcribe", args, timeout: .seconds(15))
            guard let text = reply["text"] as? String else { throw GPUEngineError.failed }
            if previewID != nil, let previewKey, reply["cachedLength"] as? Int == sampleCount, gen == generation {
                previewCache = (gen, previewKey, sampleCount)
            } else {
                previewCache = nil
            }
            deathsInARow = 0
            if previewID == nil, seconds >= 5 {
                let ms = { (key: String) in Self.number(reply[key]) }
                let took = started.duration(to: .now)
                log("gpu page: \(String(format: "%.1f", seconds)) s window in \(Int(took.components.seconds * 1000 + took.components.attoseconds / 1_000_000_000_000_000)) ms "
                    + "(page \(ms("ms")): mel \(ms("melMS")), encoder \(ms("encMS")), decoder \(ms("decMS")) ms, \(ms("calls")) calls, \(ms("tokens")) tokens)")
            }
            if previewID == nil, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                log("gpu page: heard no words in \(String(format: "%.1f", seconds)) s (finish \(reply["finish"] as? String ?? "?"))")
            }
            return text
        } catch GPUEngineError.failed {
            previewCache = nil
            speech = .failed
            onChange?()
            throw GPUEngineError.failed
        } catch {
            previewCache = nil
            throw error
        }
    }

    /// How many tokens the loaded cleanup model makes of `text`.
    func tokenCount(_ text: String) async throws -> Int {
        try await onScreen("tokenCount") {
            try await self.cleanupReady()
            let reply = try await self.call("tokenCount", ["text": text], timeout: .seconds(10))
            guard let count = reply["count"] as? Int else { throw GPUEngineError.failed }
            return count
        }
    }

    /// Best effort only. Never queue a speculative pass behind other work,
    /// reload a model or save a transcript as the page's deferred load.
    func readAhead(file: String, prompt: String) async {
        guard !busy, visible, opened, cleanup == .loaded, cleanupFile == file else { return }
        readAheadPending = true
        let gen = generation
        do {
            _ = try await call("readAhead", ["prefix": prompt], timeout: .seconds(4))
        } catch {
            // The page may have discarded its cache on an interrupted pass.
            // Re-prime the fixed instructions before the next real turn.
            guard generation == gen else { return }
            cleanupPrefix = nil
            discardReadAhead()
        }
    }

    func discardReadAhead() {
        guard readAheadPending else { return }
        readAheadPending = false
        webView?.evaluateJavaScript("void (window.tm && tm.discardReadAhead())")
    }

    /// One turn of the loaded cleanup model, as `WebGPULLM.clean` runs it.
    /// A turn the keyboard hiding interrupted runs again once it is back on screen (`onScreen`).
    func complete(prompt: String, draftSource: String, replyLimit: Int) async throws -> CleanupTurnOutput {
        try await onScreen("complete") { try await self.completeOnce(prompt: prompt, draftSource: draftSource, replyLimit: replyLimit) }
    }

    private func completeOnce(prompt: String, draftSource: String, replyLimit: Int) async throws -> CleanupTurnOutput {
        try await cleanupReady()
        do {
            let reply = try await call("complete", ["prompt": prompt, "draftSource": draftSource, "replyLimit": replyLimit,
                                                    "endMarker": CleanupPrompt.endMarker], timeout: .seconds(40))
            guard let pieces = reply["pieces"] as? [[Int]], let endedByModel = reply["eog"] as? Bool,
                  let remaining = reply["remaining"] as? Int,
                  pieces.allSatisfy({ $0.allSatisfy { (0...255).contains($0) } }) else { throw GPUEngineError.failed }
            deathsInARow = 0
            return CleanupTurnOutput(pieces: pieces.map { $0.map(UInt8.init) }, endedByModel: endedByModel, remaining: remaining)
        } catch GPUEngineError.failed {
            cleanup = .failed
            onChange?()
            throw GPUEngineError.failed
        }
    }

    /// Waits for a cleanup load under way, up to `dictationLoadWait`; the model must be loaded,
    /// as `loadCleanup` leaves it.
    private func cleanupReady() async throws {
        if let cleanupLoad { try await wait(for: cleanupLoad.task, until: .now + Self.dictationLoadWait) }
        guard cleanup == .loaded, opened else { throw GPUEngineError.notLoaded }
    }

    // MARK: The page

    private func open() async throws {
        if opened, webView != nil { return }
        if let opening { return try await opening.value }
        guard support != .unsupported else { throw GPUEngineError.unsupported }
        guard visible, let host else { throw GPUEngineError.interrupted }
        guard KeyboardMemoryPolicy.pageHasRoom(availableMemory: os_proc_available_memory()) else {
            log("gpu page: no room to open")
            throw GPUEngineError.notLoaded
        }
        // A release before the page starts ends this opening.
        let gen = generation
        let task = Task { try await self.start(in: host, generation: gen) }
        opening = task
        defer { opening = nil }
        try await task.value
    }

    private func start(in host: UIView, generation gen: Int) async throws {
        guard gen == generation, visible else { throw GPUEngineError.notLoaded }
        let started = Date()
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(files, forURLScheme: GPUEngineFiles.scheme)
        configuration.userContentController.add(WeakMessageHandler(self), name: messageName)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: configuration)
        webView.navigationDelegate = self
        webView.isUserInteractionEnabled = false
        // WebKit runs GPU work only for a page in a window, so it sits there, too small and faint to see.
        webView.alpha = 0.02
        host.addSubview(webView)
        self.webView = webView
        let hidesBefore = hides
        log("gpu page: opening")
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                readyWaiter = continuation
                webView.load(URLRequest(url: URL(string: "\(GPUEngineFiles.scheme)://app/engine.html")!))
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(20))
                    guard let self, self.generation == gen, let waiter = self.readyWaiter else { return }
                    self.readyWaiter = nil
                    waiter.resume(throwing: self.hides == hidesBefore && self.visible ? GPUEngineError.dead : GPUEngineError.interrupted)
                }
            }
            guard gen == generation else { throw GPUEngineError.notLoaded }
            _ = try? await webView.evaluateJavaScript("void tm.setVisible(\(visible))")
            opened = true
            // The GPU answers the probe in well under a second.
            _ = try await call("probe", [:], timeout: .seconds(10))
            if support != .supported {
                support = .supported
                UserDefaults.standard.set(support.rawValue, forKey: Self.supportKey)
            }
            log("gpu page: open in \(Self.seconds(since: started)) s")
        } catch {
            // Only a page that stopped answering on screen counts as dead. Hidden before it could
            // answer, or with no GPU for it right now, it opens again with a later dictation.
            let failure = error as? GPUEngineError ?? .failed
            if gen == generation { close(failure == .dead ? .dead : failure == .unsupported ? .unsupported : .notLoaded) }
            throw failure == .dead || failure == .unsupported ? failure : failure == .interrupted ? .interrupted : .notLoaded
        }
    }

    /// Runs `window.tm[method](args)` once the calls before it are done, and returns its answer.
    private func call(_ method: String, _ args: [String: Any], timeout: Duration) async throws -> [String: Any] {
        await lock()
        defer { unlock() }
        try Task.checkCancellation()
        let previewID = args["previewID"] as? String
        guard let webView, opened else { throw GPUEngineError.notLoaded }
        guard visible else { throw GPUEngineError.interrupted }
        let gen = generation
        let hidesBefore = hides
        let settled = shownAt.duration(to: .now) >= Self.settleTime
        // A failure while the keyboard hid, or just after it came back, is not the page's fault:
        // the call is interrupted, and does not count toward `deathLimit`.
        let hideRelated = { self.hides != hidesBefore || !self.visible || !settled }
        // A long typing session must still leave ample time for the 120 s load timeout.
        if method == "loadSpeech" || method == "loadCleanup" {
            files.deferUntil = .now + .seconds(15)
        }
        let reply = CallReply()
        inFlight = reply
        defer { if inFlight === reply { inFlight = nil } }
        let answer: PageAnswer
        do {
            answer = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    reply.continuation = continuation
                    webView.callAsyncJavaScript("return await window.tm[method](args)", arguments: ["method": method, "args": args],
                                                in: nil, in: .page) { result in
                        reply.finish(result.mapError { $0 as Error })
                    }
                    #if DEBUG
                    onCall?(method)
                    #endif
                    Task { [weak reply] in
                        try? await Task.sleep(for: timeout)
                        reply?.finish(.failure(CallTimedOut()))
                    }
                }
            } onCancel: {
                // Go around the serial call queue so the preview can yield
                // the GPU before the final request takes its place.
                Task { @MainActor [weak self] in
                    if let previewID, self?.generation == gen {
                        self?.webView?.callAsyncJavaScript("window.tm.cancelPreview(id)", arguments: ["id": previewID],
                                                           in: nil, in: .page, completionHandler: nil)
                    }
                    reply.finish(.failure(CancellationError()))
                }
            }
        } catch is CallTimedOut {
            log("gpu page: \(method) took too long")
            // A slow speculative pass alone is no evidence the page died.
            // The real turn still has its own timeout and recovery.
            if method == "readAhead" { throw GPUEngineError.interrupted }
            let interrupted = hideRelated()
            if gen == generation { close(interrupted ? .notLoaded : .dead) }
            throw interrupted ? GPUEngineError.interrupted : GPUEngineError.dead
        } catch let error as GPUEngineError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The page threw outside its own answers, or WebKit could not run the call.
            log("gpu page: \(method) did not run")
            let interrupted = hideRelated()
            if gen == generation { close(interrupted ? .notLoaded : .dead) }
            throw interrupted ? GPUEngineError.interrupted : GPUEngineError.dead
        }
        try Task.checkCancellation()
        guard gen == generation else { throw GPUEngineError.notLoaded }
        guard let result = answer.value as? [String: Any] else { throw GPUEngineError.failed }
        if result["ok"] as? Bool == true { return result }
        let kind = result["kind"] as? String ?? "failed"
        log("gpu page: \(method) answered \(kind)")
        #if DEBUG
        if method != "readAhead" { log("gpu page: \(result["message"] as? String ?? "")") }
        #endif
        switch kind {
        case "unsupported" where method == "probe":
            // Only the probe speaks for the whole device: no WebGPU, or no shader-f16.
            support = .unsupported
            UserDefaults.standard.set(support.rawValue, forKey: Self.supportKey)
            close(.unsupported)
            throw GPUEngineError.unsupported
        case "unsupported", "modelUnsupported":
            // This model does not fit this GPU; the other model and the page carry on.
            if method == "loadSpeech" { speechUnsupported = true }
            if method == "loadCleanup", let file = args["file"] as? String { unsupportedCleanup.insert(file) }
            onChange?()
            throw GPUEngineError.unsupported
        case "dead":
            let lost = result["lost"] as? Bool == true
            if hideRelated() {
                // The GPU stops running work while the keyboard is hidden, and for a moment after.
                // A lost device needs a new page all the same.
                if lost { close(.notLoaded) }
                throw GPUEngineError.interrupted
            }
            close(.dead)
            throw GPUEngineError.dead
        case "interrupted":
            throw GPUEngineError.interrupted
        default:
            throw GPUEngineError.failed
        }
    }

    private func lock() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func unlock() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    /// Closes the page. `reason` is what a call waiting on it gets; `dead` counts toward `deathLimit`.
    private func close(_ reason: GPUEngineError) {
        if reason == .dead {
            deathsInARow += 1
            log("gpu page: closed as dead (\(deathsInARow) in a row)")
        }
        generation += 1
        previewCache = nil
        opened = false
        releaseTimer?.cancel()
        releaseTimer = nil
        readyWaiter?.resume(throwing: reason)
        readyWaiter = nil
        inFlight?.finish(.failure(reason))
        inFlight = nil
        speechLoad?.task.cancel()
        cleanupLoad?.task.cancel()
        if let webView {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.configuration.userContentController.removeScriptMessageHandler(forName: messageName)
            webView.loadHTMLString("", baseURL: nil)
            webView.removeFromSuperview()
        }
        webView = nil
        files.cancelAll()
        speech = speech == .failed ? .failed : .none
        cleanup = cleanup == .failed ? .failed : .none
        cleanupPrefix = nil
        if reason != .dead {
            // A release starts afresh: a model that failed may load again.
            speech = .none
            cleanup = .none
        }
        onChange?()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        pageFailed(webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        pageFailed(webView)
    }

    private func pageFailed(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        log("gpu page: the page did not load")
        close(.dead)
    }

    #if DEBUG
    /// Let the harness interrupt an actual page call and observe retries.
    var onCall: ((String) -> Void)?
    var onRetry: ((String) -> Void)?

    /// Development only: ends the page as iOS ending its process would, for TalkMate's harness.
    func simulatePageEnded() {
        if let webView { webViewWebContentProcessDidTerminate(webView) }
    }
    #endif

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        // iOS ends a hidden keyboard's page to free memory: that is no fault of the page's.
        let onScreen = visible && shownAt.duration(to: .now) >= Self.settleTime
        log("gpu page: iOS ended the page\(onScreen ? "" : " while the keyboard was away")")
        close(onScreen ? .dead : .notLoaded)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView, let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            readyWaiter?.resume()
            readyWaiter = nil
        case "log":
            #if DEBUG
            log("gpu page says: \(body["text"] as? String ?? "")")
            #endif
        default:
            break
        }
    }

    private static func seconds(since start: Date) -> String { String(format: "%.2f", Date().timeIntervalSince(start)) }
    private static func number(_ value: Any?) -> String { (value as? Double).map { String(format: "%.0f", $0) } ?? "?" }
}

/// TextCleaner runs the page's cleanup model through this (`TextCleaner.clean(_:settings:context:runner:)`).
extension KeyboardGPUEngine: CleanupTurnRunner {}

/// The answer to one page call, given once: by the page, a timeout, or the page closing.
@MainActor
private final class CallReply {
    var continuation: CheckedContinuation<PageAnswer, Error>?

    func finish(_ result: Result<Any, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        switch result {
        case .success(let value): continuation.resume(returning: PageAnswer(value: value))
        case .failure(let error): continuation.resume(throwing: error)
        }
    }
}

private struct CallTimedOut: Error {}

/// What the page answered, as WebKit gives it. It is read only on the main actor, where it arrives.
private struct PageAnswer: @unchecked Sendable {
    let value: Any
}

/// WebKit retains its handler, so forward to the engine or microphone weakly.
final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

/// Serves the GPU page its files under `talkmate-gpu://app/`: the engine files shipped in the
/// keyboard's `GPUEngine` folder, and under `models/` only the model files the page runs, read in
/// place from the App Group. A read takes a slice (`from`, `size`, or a `Range` header) and says
/// the file's whole size in `X-Total`. Files are read off the main thread.
@MainActor
final class GPUEngineFiles: NSObject, WKURLSchemeHandler {
    static let scheme = "talkmate-gpu"
    /// The largest read one request may take: the page reads model weights in 2 MB slices.
    private static let largestRead = 32 * 1_048_576

    /// Where a request path's file is, and the folder it must stay inside once links are followed.
    struct Location: Sendable {
        let file: URL
        let inside: URL
    }

    private let resolve: @Sendable (String) -> Location?
    private var tasks: [ObjectIdentifier: any WKURLSchemeTask] = [:]
    var shouldDeferModelData: () -> Bool = { false }
    var deferUntil = ContinuousClock.now

    /// `resolve` maps a request path to its file; the default serves the product page.
    init(resolve: @escaping @Sendable (String) -> Location? = GPUEngineFiles.product) {
        self.resolve = resolve
    }

    /// TalkMate reads the same engine files from its embedded keyboard.
    nonisolated static var engineFolder: URL? {
        Bundle.main.url(forResource: "GPUEngine", withExtension: nil)
            ?? Bundle.main.builtInPlugInsURL?.appendingPathComponent("TalkMateKeyboard.appex/GPUEngine", isDirectory: true)
    }

    /// The model files the page may read, under `Models`: the speech model's folder and each
    /// cleanup model's file.
    nonisolated static let modelPaths = [SpeechModel.cohereNano.folder + "/"] + CleanupModel.allCases.map(\.file)

    /// The product page's files: an engine file by name, or an allowed model file under `models/`.
    nonisolated static func product(_ path: String) -> Location? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        if parts.first == "models" {
            let relative = parts.dropFirst().joined(separator: "/")
            guard modelPaths.contains(where: { $0.hasSuffix("/") ? relative.hasPrefix($0) : relative == $0 }),
                  let root = try? SharedModels.root() else { return nil }
            return Location(file: root.appendingPathComponent(relative), inside: root)
        }
        guard parts.count == 1, let folder = engineFolder else { return nil }
        return Location(file: folder.appendingPathComponent(path), inside: folder)
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func integer(_ name: String) -> Int? { query.first { $0.name == name }?.value.flatMap(Int.init) }
        var from = integer("from") ?? 0
        var size = integer("size")
        var isRange = false
        if let range = task.request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes=") {
            let bounds = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2, let start = Int(bounds[0]) {
                from = start
                if let end = Int(bounds[1]), end >= start { size = end - start + 1 }
                isRange = true
            }
        }
        let read = FileRead(path: String(url.path.dropFirst()), resolve: resolve, from: from, size: size,
                            isRange: isRange, largest: Self.largestRead)
        let id = ObjectIdentifier(task)
        tasks[id] = task
        Task {
            let result = await Task.detached(priority: .userInitiated) { read.perform() }.value
            // WebKit takes each model slice on the main thread. Pause an in-progress
            // preload between slices, checking again promptly if Talk starts.
            if read.path.hasPrefix("models/") {
                while self.tasks[id] === task, ContinuousClock.now < self.deferUntil, self.shouldDeferModelData() {
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
            // Only this task: WebKit may reuse a stopped task's address for a new one.
            guard let current = self.tasks[id], current === task else { return }
            self.tasks[id] = nil
            Self.respond(to: task, url: url, from: from, isRange: isRange, result: result)
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        tasks[ObjectIdentifier(task)] = nil
    }

    /// Drops every read under way, as the page closes.
    func cancelAll() { tasks.removeAll() }

    private static func respond(to task: any WKURLSchemeTask, url: URL, from: Int, isRange: Bool, result: FileRead.Result) {
        let types = ["html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8",
                     "json": "application/json", "txt": "text/plain"]
        var headers = [
            "Content-Type": types[url.pathExtension] ?? "application/octet-stream",
            "Content-Length": "\(result.data.count)",
            "X-Total": "\(result.total)",
            "Accept-Ranges": "bytes",
            "Cross-Origin-Opener-Policy": "same-origin",
            "Cross-Origin-Embedder-Policy": "require-corp",
            "Cross-Origin-Resource-Policy": "same-origin",
        ]
        if result.status == 206 {
            headers["Content-Range"] = "bytes \(from)-\(result.data.isEmpty ? from : from + result.data.count - 1)/\(result.total)"
        }
        task.didReceive(HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1", headerFields: headers)!)
        task.didReceive(result.data)
        task.didFinish()
    }
}

/// One file read for the GPU page, done off the main thread, from finding the file on. The file
/// must stay inside its folder once links are followed.
private struct FileRead: Sendable {
    let path: String
    let resolve: @Sendable (String) -> GPUEngineFiles.Location?
    let from: Int
    let size: Int?
    let isRange: Bool
    let largest: Int

    struct Result: Sendable {
        var status: Int
        var total: Int
        var data: Data
    }

    func perform() -> Result {
        autoreleasepool {
            guard let location = resolve(path) else { return Result(status: 404, total: 0, data: Data()) }
            let inside = location.inside.resolvingSymlinksInPath().path + "/"
            let file = location.file.resolvingSymlinksInPath()
            guard file.path.hasPrefix(inside), let handle = try? FileHandle(forReadingFrom: file),
                  let end = try? handle.seekToEnd() else { return Result(status: 404, total: 0, data: Data()) }
            defer { try? handle.close() }
            let total = Int(end)
            let start = max(0, min(from, total))
            let count = min(size ?? (total - start), total - start)
            guard count <= largest else { return Result(status: 413, total: total, data: Data()) }
            var data = Data()
            if count > 0, (try? handle.seek(toOffset: UInt64(start))) != nil {
                data = (try? handle.read(upToCount: count)) ?? Data()
            }
            return Result(status: isRange ? 206 : 200, total: total, data: data)
        }
    }
}

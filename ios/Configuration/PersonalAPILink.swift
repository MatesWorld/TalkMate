import Foundation
import Security
import TalkMateCore

/// The API keys saved on this device: one per provider, in the Keychain that TalkMate and its
/// keyboard share through the App Group, readable only on this device after its first unlock. They
/// are never synced, backed up to another device, logged or shown again once saved. TalkMate saves
/// them; the keyboard only reads them.
enum APIKeys {
    /// Posted in this process when a key or the choice changes, so a screen that shows them reads them again.
    static let changed = Notification.Name("TalkMate.APIKeysChanged")

    static func key(_ provider: APIProvider) -> String? {
        var result: CFTypeRef?
        let query = item(provider).merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { first, _ in first }
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func has(_ provider: APIProvider) -> Bool { key(provider) != nil }

    /// The providers with a key saved.
    static var saved: Set<APIProvider> { Set(APIProvider.allCases.filter(has)) }

    /// Keeps `key` in place of any other for `provider`, and uses it for `kind` if one is given.
    /// False when it is not a key or could not be kept.
    static func save(_ key: String, for provider: APIProvider, use kind: ModelKind? = nil) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard KeyCheckFailure.isWellFormed(key) else { return false }
        let query = item(provider)
        let data = Data(key.utf8)
        // A failed replacement must leave the previous key in the Keychain.
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { return false }
        } else if status != errSecSuccess { return false }
        PersonalAPI.lastFailure = nil
        PersonalAPI.savedChoice = PersonalAPI.savedChoice.keySaved(provider, hadKey: status == errSecSuccess, for: kind)
        return true
    }

    /// Checks a new key with its provider before it is saved: its form first, on this device, then
    /// a request that costs nothing. Throws `KeyCheckFailure`, or `CancellationError` when the
    /// page that asked went away. Neither the key nor the provider's reply is kept or shown.
    static func check(_ key: String, for provider: APIProvider) async throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard KeyCheckFailure.isWellFormed(key) else { throw KeyCheckFailure.format }
        let status: Int
        do {
            let (_, response) = try await PersonalAPI.session.data(for: PersonalAPI.urlRequest(.keyCheck(provider, key: key)))
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw KeyCheckFailure.unreachable
        }
        try Task.checkCancellation()
        if let failure = KeyCheckFailure(provider, status: status) { throw failure }
    }

    /// Removes the key. A choice that used it goes back to this device's own models.
    static func remove(_ provider: APIProvider) {
        SecItemDelete(item(provider) as CFDictionary)
        // Saving the choice also posts `changed`.
        PersonalAPI.savedChoice = PersonalAPI.savedChoice.keyRemoved(provider)
    }

    private static func item(_ provider: APIProvider) -> [String: Any] {
        var item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.talkmate.app",
                                   kSecAttrAccount as String: "api.\(provider.rawValue)"]
        if let group = SharedContainer.identifier { item[kSecAttrAccessGroup as String] = group }
        return item
    }
}

/// Speech and AI Text Cleanup with this device's own API keys (`PersonalAPIChoice`). Used only
/// while no Connected Computer does the work. A request that fails is never sent to another paid
/// provider: this device's own models do the work instead.
enum PersonalAPI {
    enum TextTask: Sendable {
        case dictation(DictationSettings, CleanupContext?)
        case rewrite(String)
    }

    static var writingProvider: CloudCleanup? {
        savedChoice.writingProvider(connected: ChatGPT.connected, saved: APIKeys.saved,
                                    pausedUntil: ChatGPT.pausedUntil, needsSignIn: ChatGPT.needsSignIn)
    }

    enum WritingRoute {
        case computer(ReachedComputer, provider: String, models: [String?])
        case device(CloudCleanup)
    }

    static func writingRoute() async -> WritingRoute? {
        if let computer = await ComputerLink.shared.reached(), computer.status.hasWritingAccount {
            guard let route = computer.status.writingChoice else { return nil }
            return .computer(computer, provider: route.provider, models: route.models)
        }
        return writingProvider.map(WritingRoute.device)
    }

    static func rewrite(_ text: String, instructions: String) async throws -> String {
        let task = TextTask.rewrite(instructions)
        guard let route = await writingRoute() else { throw APIFailure.key }
        SignedListStore.useSaved()
        switch route {
        case .computer(let computer, let provider, let models):
            return try await turns(text, task: task) { calls, instructions, input in
                for model in models {
                    let body = ComputerRequest.text(provider: provider, model: model, instructions: instructions, input: input)
                    do {
                        let reply: ComputerRequest.Generated = try calls.send(computer, "/v1/text", body)
                        SharedContainer.record(.cleanup(provider: provider, model: model, reported: reply.usage,
                                                        instructions: instructions, input: input, output: reply.text))
                        return reply.text
                    } catch ComputerProblem.unknownModel { continue }
                }
                throw ComputerProblem.unknownModel
            }.0
        case .device(.api(let api)):
            let models = CloudModels.current(api).forWriting(provider: api.serverID)
            return try await generate(text, task: task, with: api, models: models).0
        case .device(.chatGPT):
            // API-key speed tiers do not establish subscription support.
            let models = ChatGPT.models?.forWriting(provider: ChatGPTPlan.provider)
                ?? CloudModels.current(.openai).forWriting(provider: ChatGPTPlan.provider).map { APIModel($0.id, $0.name) }
            return try await ChatGPT.generate(text, task: task, models: models).0
        }
    }

    /// The choice as saved, whether or not its keys are there.
    static var savedChoice: PersonalAPIChoice {
        get { PersonalAPIChoice.load(from: KeyboardPreferences.store) }
        set {
            newValue.save(to: KeyboardPreferences.store)
            NotificationCenter.default.post(name: APIKeys.changed, object: nil)
        }
    }

    /// Changes part of the saved choice and leaves the rest of it.
    static func change(_ edit: (inout PersonalAPIChoice) -> Void) {
        var choice = savedChoice
        edit(&choice)
        savedChoice = choice
    }

    /// What a dictation uses now: only providers whose key is saved. Every dictation reads this as
    /// it starts, so it is also where a newer signed model list is picked up.
    static var choice: PersonalAPIChoice {
        SignedListStore.useSaved()
        let saved = savedChoice
        return saved.usable(chatGPT: saved.chatGPT && ChatGPT.connected, hasKey: APIKeys.has)
    }

    private static let failureKey = "personalAPI.lastFailure"

    /// What went wrong with the last request, for Settings › API keys. Cleared by the next success.
    static var lastFailure: String? {
        get { KeyboardPreferences.store?.string(forKey: failureKey) }
        set { KeyboardPreferences.store?.set(newValue, forKey: failureKey) }
    }

    /// No cookies, no cache and no redirects: each request carries its key and nothing else.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func urlRequest(_ request: APIRequest) -> URLRequest {
        var url = URLRequest(url: request.url, timeoutInterval: request.timeout)
        url.httpMethod = request.method
        if request.method != "GET" { url.httpBody = request.body }
        for (field, value) in request.headers { url.setValue(value, forHTTPHeaderField: field) }
        return url
    }

    /// The whole recording, sent once it ends.
    static func transcribe(_ file: KeyboardPCMFile, with provider: APIProvider, mode: GeminiTranscription,
                           realtime: Bool = false, keywords: [String] = [], languages: [String] = [],
                           instructions: String? = nil) async throws -> String {
        guard let key = APIKeys.key(provider) else { throw APIFailure.key }
        if provider == .openai, realtime {
            guard file.durationSeconds <= provider.longestRecording(live: true) else { throw APIFailure.tooLong }
            let totalSamples = file.sampleCount
            guard totalSamples > 0 else { return "" }
            guard let live = LiveSpeech.start(.openai, mode: mode, realtime: true, keywords: keywords,
                                              languages: languages, instructions: instructions,
                                              showPreview: false, recordAsLive: false) else {
                throw APIFailure.key
            }
            var offset = 0
            do {
                while offset < totalSamples {
                    try Task.checkCancellation()
                    let count = min(SpeechWindow.sampleRate, totalSamples - offset)
                    let chunk = try file.readSamples(from: offset, count: count)
                    try await live.appendBounded(chunk)
                    offset += count
                }
                try Task.checkCancellation()
            } catch {
                await live.cancel()
                throw error
            }
            return try await live.finish(instructions: instructions)
        }
        guard file.durationSeconds <= provider.longestRecording(live: false) else { throw APIFailure.tooLong }
        let samples = try file.readSamples(from: 0, count: file.sampleCount)
        let request = try APIRequest.transcription(provider, wav: WAV.pcm16(samples), key: key, mode: mode,
                                                   keywords: keywords, languages: languages)
        return try await noting {
            let (data, response) = try await session.data(for: urlRequest(request))
            let reply = try APIReply.transcriptReply(provider, status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data)
            SharedContainer.record(.speech(provider, live: false, seconds: file.durationSeconds, mode: mode, counted: reply.usage))
            return reply.text
        }
    }

    /// How long cleanup with a provider may take, all its turns together, before this device's
    /// own model cleans instead.
    static let cleanupBudget: TimeInterval = 20

    /// AI Text Cleanup with `provider`, under TalkMate's own rules (`core/`), as a plan's chat model
    /// cleans on the computer.
    private static func generate(_ raw: String, task: TextTask,
                                 with provider: APIProvider, models: [APIModel]) async throws -> (String, CleanupOutcome) {
        guard let key = APIKeys.key(provider) else { throw APIFailure.key }
        return try await noting {
            try await turns(raw, task: task) { calls, instructions, input in
                for model in models {
                    let request = APIRequest.cleanup(provider, model: model, instructions: instructions, input: input, key: key)
                    let (data, status) = try calls.send(urlRequest(request))
                    if APIReply.modelUnavailable(status: status, body: data) { continue }
                    let reply = try APIReply.cleanupReply(provider, status: status, body: data)
                    SharedContainer.record(.cleanup(provider: provider.serverID, model: model.id, reported: reply.usage,
                                                    instructions: instructions, input: input, output: reply.text))
                    return reply.text
                }
                throw APIFailure.failed
            }
        }
    }

    /// AI Text Cleanup with what the choice names: the provider of a key, or the ChatGPT plan.
    /// Whichever it is, a failure is thrown and nothing else paid is asked in its place.
    static func clean(_ raw: String, settings: DictationSettings, context: CleanupContext?,
                      with cleanup: CloudCleanup, choice: PersonalAPIChoice) async throws -> (String, CleanupOutcome) {
        try await generate(raw, task: .dictation(settings, context), with: cleanup, choice: choice)
    }

    private static func generate(_ raw: String, task: TextTask, with cleanup: CloudCleanup,
                                 choice: PersonalAPIChoice) async throws -> (String, CleanupOutcome) {
        switch cleanup {
        case .api(let provider):
            return try await generate(raw, task: task, with: provider, models: [choice.cleanupModel(for: provider)])
        case .chatGPT:
            let model = ChatGPT.model(choice)
            return try await ChatGPT.generate(raw, task: task, models: [APIModel(model.id, model.name)])
        }
    }

    /// Runs the cleanup rules off the caller's thread. `reply` is one model turn, a call that
    /// waits for its answer over `BlockingRequests`; all the turns together end within
    /// `cleanupBudget`, or at once when the dictation is cancelled.
    static func turns(_ raw: String, task: TextTask,
                      reply: @escaping @Sendable (_ calls: BlockingRequests, _ instructions: String, _ input: String) throws -> String)
        async throws -> (String, CleanupOutcome) {
        let calls = BlockingRequests(deadline: Date().addingTimeInterval(cleanupBudget))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        switch task {
                        case .rewrite(let instructions):
                            return (try reply(calls, instructions, raw), .cleaned)
                        case .dictation(let settings, let context):
                            return try CleanupPipeline.clean(raw, settings: settings, context: context) { instructions, input in
                                try reply(calls, instructions, input)
                            }
                        }
                    })
                }
            }
        } onCancel: { calls.cancel() }
    }

    /// Notes a failure for Settings, or clears the last one.
    static func noting<T>(_ request: () async throws -> T) async throws -> T {
        do {
            let value = try await request()
            try Task.checkCancellation()
            if lastFailure != nil { lastFailure = nil }
            return value
        } catch {
            try Task.checkCancellation()
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            let timedOut = (error as? URLError)?.code == .timedOut
            let failure = error as? APIFailure ?? (timedOut ? APIFailure.timedOut : APIFailure.failed)
            lastFailure = failure.message
            throw error
        }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

/// Requests made one at a time from a thread that waits for each, for the cleanup rules, which run
/// a model turn as a plain call. All of them together end at `deadline`.
final class BlockingRequests: @unchecked Sendable {
    let deadline: Date
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    init(deadline: Date) { self.deadline = deadline }

    func send(_ request: URLRequest) throws -> (Data, Int) {
        let left = deadline.timeIntervalSinceNow
        guard left > 0 else { throw APIFailure.timedOut }
        var request = request
        request.timeoutInterval = min(request.timeoutInterval, left)
        let (data, response, error) = try perform(request, in: PersonalAPI.session)
        if lock.withLock({ cancelled }) || (error as? URLError)?.code == .cancelled { throw CancellationError() }
        guard let data, let status = (response as? HTTPURLResponse)?.statusCode else {
            throw (error as? URLError)?.code == .timedOut ? APIFailure.timedOut : APIFailure.failed
        }
        return (data, status)
    }

    func perform(_ request: URLRequest, in session: URLSession) throws -> (Data?, URLResponse?, (any Error)?) {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: (Data?, URLResponse?, (any Error)?) = (nil, nil, nil)
        let task = session.dataTask(with: request) { data, response, error in
            result = (data, response, error)
            done.signal()
        }
        lock.lock()
        let stopped = cancelled
        if !stopped { self.task = task }
        lock.unlock()
        guard !stopped else { throw CancellationError() }
        task.resume()
        done.wait()
        return result
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = task
        lock.unlock()
        task?.cancel()
    }
}

/// One live transcription: the provider hears the recording while the person speaks, so its text
/// is ready soon after Stop. Opened at Talk, fed the recording as it comes, and finished at Stop.
/// Any failure ends it; the dictation then falls back to this device's own models, never to a
/// second paid request.
actor LiveSpeech {
    private let provider: APIProvider
    private let task: URLSessionWebSocketTask
    private var ready = false
    private var queued: [String] = []
    private var resampler = LiveResampler()
    let mode: GeminiTranscription
    let realtime: Bool
    private let keywords: [String]
    private let languages: [String]
    private let initialInstructions: String?
    private let showPreview: Bool
    private let recordAsLive: Bool
    private var endInstructions: String?
    private var sentPCM24Bytes = 0
    private var transcript: LiveTranscript
    private let preview: @MainActor @Sendable (String) -> Void
    private var ended = false
    private var finished: Result<String, Error>?
    private var waiting: CheckedContinuation<String, Error>?
    private var readyWaiters: [CheckedContinuation<Void, Error>] = []
    /// Seconds of audio sent, which stops at the provider's limit.
    private var seconds = 0.0
    /// The last message on its way: each waits for the one before, so the audio arrives in order.
    private var sending: Task<Void, Never>?

    /// Opens a session with `provider`'s key, or nil without one.
    static func start(_ provider: APIProvider, mode: GeminiTranscription, realtime: Bool = false,
                      keywords: [String] = [], languages: [String] = [], instructions: String? = nil,
                      showPreview: Bool = false, recordAsLive: Bool = true,
                      preview: @escaping @MainActor @Sendable (String) -> Void = { _ in }) -> LiveSpeech? {
        let isRealtime = provider == .openai && realtime
        guard let key = APIKeys.key(provider), let url = LiveTranscription.url(provider, realtime: isRealtime) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 12)
        let (field, value) = LiveTranscription.keyHeader(provider, key: key)
        request.setValue(value, forHTTPHeaderField: field)
        let live = LiveSpeech(provider: provider, mode: mode, realtime: isRealtime, keywords: keywords,
                              languages: languages, instructions: instructions, showPreview: showPreview,
                              recordAsLive: recordAsLive, preview: preview,
                              task: PersonalAPI.session.webSocketTask(with: request))
        Task { await live.open() }
        return live
    }

    private init(provider: APIProvider, mode: GeminiTranscription, realtime: Bool, keywords: [String],
                 languages: [String], instructions: String?, showPreview: Bool, recordAsLive: Bool,
                 preview: @escaping @MainActor @Sendable (String) -> Void, task: URLSessionWebSocketTask) {
        self.mode = mode
        self.realtime = realtime
        self.keywords = keywords
        self.languages = languages
        self.initialInstructions = instructions
        self.showPreview = showPreview
        self.recordAsLive = recordAsLive
        self.preview = preview
        self.transcript = LiveTranscript(mode: mode, realtime: realtime)
        self.provider = provider
        self.task = task
        task.maximumMessageSize = 1 << 20
    }

    private func open() async {
        task.resume()
        do {
            try await task.send(.string(LiveTranscription.setup(provider, mode: mode, realtime: realtime,
                                                                keywords: keywords, languages: languages,
                                                                instructions: initialInstructions,
                                                                preview: showPreview)))
            // Setup must answer in time, as on the desktop.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                await self?.failIfNotReady()
            }
            while finished == nil {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: continue
                }
                guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                if !ready, LiveTranscription.isReady(event) {
                    ready = true
                    if provider == .gemini { send(LiveTranscription.geminiStart) }
                    queued.forEach(send)
                    queued = []
                    let waiters = readyWaiters
                    readyWaiters = []
                    for waiter in waiters { waiter.resume() }
                    if ended { sendEnd() }
                }
                if let done = try transcript.update(event, provider: provider, ended: ended) {
                    if done { finish(.success(transcript.text)) }
                    else if !ended { await preview(transcript.preview) }
                }
            }
        } catch {
            finish(.failure(error))
        }
    }

    private func failIfNotReady() { if !ready { finish(.failure(APIFailure.timedOut)) } }

    private func send(_ text: String) {
        let previous = sending
        sending = Task { [weak self, task] in
            if let previous {
                await withTaskCancellationHandler {
                    await previous.value
                } onCancel: {
                    previous.cancel()
                }
            }
            guard !Task.isCancelled else { return }
            do {
                try await task.send(.string(text))
            } catch {
                if !Task.isCancelled {
                    await self?.finish(.failure(error))
                }
            }
        }
    }

    private func sendEnd() {
        if provider == .openai {
            guard sentPCM24Bytes > 0 else {
                finish(.success(""))
                return
            }
            if sentPCM24Bytes < LiveTranscription.minRealtimePCM24Bytes {
                let padding = Data(count: LiveTranscription.minRealtimePCM24Bytes - sentPCM24Bytes)
                sentPCM24Bytes += padding.count
                send(LiveTranscription.openAIAudio24k(padding))
            }
        }
        for event in LiveTranscription.endEvents(provider, realtime: realtime,
                                                 instructions: endInstructions ?? initialInstructions,
                                                 languages: languages) {
            send(event)
        }
    }

    /// Sends the next part of the recording.
    func append(_ samples: [Float]) {
        guard finished == nil, !ended, !samples.isEmpty else { return }
        seconds += Double(samples.count) / Double(SpeechWindow.sampleRate)
        guard seconds <= provider.longestRecording(live: true) else { return finish(.failure(APIFailure.tooLong)) }
        let audio: String
        if provider == .openai {
            let pcm24 = resampler.push(WAV.pcm16Samples(samples))
            sentPCM24Bytes += pcm24.count
            audio = LiveTranscription.openAIAudio24k(pcm24)
        } else {
            audio = LiveTranscription.audio(provider, pcm16: WAV.pcm16Samples(samples), resampler: &resampler)
        }
        if ready { send(audio) } else { queued.append(audio) }
    }

    /// Waits until the session is ready for audio, sends one chunk, and awaits the WebSocket write
    /// so disk-backed uploads stay bounded in memory.
    func appendBounded(_ samples: [Float]) async throws {
        try Task.checkCancellation()
        if !ready {
            if let finished {
                switch finished {
                case .success: return
                case .failure(let error): throw error
                }
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if ready {
                        continuation.resume()
                    } else if let finished {
                        switch finished {
                        case .success: continuation.resume()
                        case .failure(let error): continuation.resume(throwing: error)
                        }
                    } else {
                        readyWaiters.append(continuation)
                    }
                }
            } onCancel: { Task { await self.cancel() } }
        }
        try Task.checkCancellation()
        if let finished {
            switch finished {
            case .success: return
            case .failure(let error): throw error
            }
        }
        append(samples)
        if let pending = sending {
            await withTaskCancellationHandler {
                await pending.value
            } onCancel: {
                pending.cancel()
                Task { await self.cancel() }
            }
        }
        try Task.checkCancellation()
        if case .failure(let error) = finished { throw error }
    }

    /// Stop: the recording is over. The final text, or the failure that ended the session.
    func finish(instructions: String? = nil) async throws -> String {
        if Task.isCancelled {
            cancel()
            throw CancellationError()
        }
        return try await withTaskCancellationHandler {
            if !ended {
                ended = true
                if let instructions { endInstructions = instructions }
                if ready { sendEnd() }
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(45))
                    await self?.finish(.failure(APIFailure.timedOut))
                }
            }
            if let finished { return try finished.get() }
            return try await withCheckedThrowingContinuation { waiting = $0 }
        } onCancel: { Task { await self.cancel() } }
    }

    /// Ends the session at once, sending nothing more.
    func cancel() { finish(.failure(CancellationError())) }

    private func finish(_ result: Result<String, Error>) {
        guard finished == nil else { return }
        finished = result
        sending?.cancel()
        sending = nil
        task.cancel(with: .normalClosure, reason: nil)
        let waiters = readyWaiters
        readyWaiters = []
        switch result {
        case .failure(let error):
            for waiter in waiters { waiter.resume(throwing: error) }
            if !(error is CancellationError) {
                PersonalAPI.lastFailure = (error as? APIFailure ?? .failed).message
            }
        case .success:
            for waiter in waiters { waiter.resume() }
            SharedContainer.record(.speech(provider, live: recordAsLive, seconds: seconds, mode: mode,
                                           realtime: realtime, counted: transcript.usage))
            if provider == .openai, realtime, showPreview, seconds > 0 {
                SharedContainer.record(.speech(.openai, live: true, seconds: seconds, realtime: false))
            }
            if PersonalAPI.lastFailure != nil { PersonalAPI.lastFailure = nil }
        }
        waiting?.resume(with: result)
        waiting = nil
    }
}

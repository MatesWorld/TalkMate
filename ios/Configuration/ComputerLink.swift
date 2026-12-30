import Foundation
import Network
import Security
import Synchronization
import TalkMateCore

/// The Connected Computer as this device keeps it: the computer in the App Group, where the keyboard
/// reads it, and its Device Key in the Keychain, which TalkMate and its keyboard share through the
/// App Group. TalkMate saves both; the keyboard only reads them.
enum ComputerStore {
    private static let computerKey = "computer"
    private static let awayKey = "computer.awayUntil"

    /// A computer saved before traffic was encrypted has no key fingerprint: it is forgotten, and
    /// the user connects again.
    static var computer: ConnectedComputer? {
        guard let data = KeyboardPreferences.store?.data(forKey: computerKey) else { return nil }
        guard let computer = try? JSONDecoder().decode(ConnectedComputer.self, from: data) else { forget(); return nil }
        return computer
    }

    /// A phone can sync with several computers. Their model keys are
    /// independent. Only the selected computer may receive dictations.
    static func save(_ computer: ConnectedComputer, key: String) -> Bool {
        guard let store = KeyboardPreferences.store, let data = try? JSONEncoder().encode(computer) else { return false }
        let item = keyItem(computer.device)
        let attributes = item.merging([kSecValueData as String: Data(key.utf8),
                                       kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { first, _ in first }
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { return false }
        store.set(data, forKey: savedKey(computer.device))
        if self.computer == nil {
            ComputerUse.reset(in: store)
            store.set(data, forKey: computerKey)
            awayUntil = .distantPast
        }
        NotificationCenter.default.post(name: changed, object: nil)
        return true
    }

    private static func savedKey(_ device: String) -> String { "computer.saved." + device }

    static func saved(_ device: String?) -> ConnectedComputer? {
        guard let device else { return nil }
        if let current = computer, current.device == device { return current }
        guard let data = KeyboardPreferences.store?.data(forKey: savedKey(device)) else { return nil }
        return try? JSONDecoder().decode(ConnectedComputer.self, from: data)
    }

    /// Include older connections even after a different computer is selected.
    static var savedComputers: [ConnectedComputer] {
        var result = [computer].compactMap { $0 }
        guard let store = KeyboardPreferences.store else { return result }
        for name in store.dictionaryRepresentation().keys.sorted() where name.hasPrefix("computer.saved.") {
            guard let data = store.data(forKey: name),
                  let saved = try? JSONDecoder().decode(ConnectedComputer.self, from: data),
                  !result.contains(where: { $0.device == saved.device }) else { continue }
            result.append(saved)
        }
        return result
    }

    static func select(_ next: ConnectedComputer) {
        guard let store = KeyboardPreferences.store, let data = try? JSONEncoder().encode(next) else { return }
        if let old = computer, old.device != next.device, let saved = try? JSONEncoder().encode(old) {
            store.set(saved, forKey: savedKey(old.device))
            // A pairing from before multiple computers had a single unscoped key.
            if readKey(keyItem(old.device)) == nil, let key {
                let attributes = keyItem(old.device).merging([kSecValueData as String: Data(key.utf8),
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { first, _ in first }
                guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { return }
                SecItemDelete(item as CFDictionary)
            }
        }
        ComputerUse.reset(in: store)
        store.set(data, forKey: computerKey)
        awayUntil = .distantPast
    }

    /// Posted in this process when a computer is connected or forgotten, so a screen that shows it
    /// reads it again.
    static let changed = Notification.Name("TalkMate.ConnectedComputerChanged")

    /// The same computer, found at another address or port. The key stays as it is.
    static func update(_ computer: ConnectedComputer) {
        guard let data = try? JSONEncoder().encode(computer) else { return }
        KeyboardPreferences.store?.set(data, forKey: computerKey)
    }

    /// Forgets the computer and its key: this device's own models do everything again.
    static func forget(_ device: String? = nil) {
        let current = KeyboardPreferences.store?.data(forKey: computerKey).flatMap {
            try? JSONDecoder().decode(ConnectedComputer.self, from: $0)
        }
        if let id = device ?? current?.device {
            KeyboardPreferences.store?.removeObject(forKey: savedKey(id))
            SecItemDelete(keyItem(id) as CFDictionary)
            if id != current?.device {
                NotificationCenter.default.post(name: changed, object: nil)
                return
            }
        }
        KeyboardPreferences.store?.removeObject(forKey: computerKey)
        SecItemDelete(item as CFDictionary)
        awayUntil = .distantPast
        ComputerUse.reset(in: KeyboardPreferences.store)
        NotificationCenter.default.post(name: changed, object: nil)
    }

    static var inUse: Bool { ComputerUse.isOn(in: KeyboardPreferences.store) }

    /// The computer dictations may use: the paired one, while Use computer is on.
    static var active: ConnectedComputer? { ComputerUse.active(computer, in: KeyboardPreferences.store) }

    static var key: String? {
        guard let computer else { return nil }
        return key(for: computer)
    }

    static func key(for computer: ConnectedComputer) -> String? {
        if let key = readKey(keyItem(computer.device)) { return key }
        return self.computer?.device == computer.device ? readKey(item) : nil
    }

    private static func keyItem(_ device: String) -> [String: Any] {
        var fields = item
        fields[kSecAttrAccount as String] = savedKey(device)
        return fields
    }

    private static func readKey(_ item: [String: Any]) -> String? {
        var result: CFTypeRef?
        let query = item.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { first, _ in first }
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Until then the computer is not asked: it did not answer, so dictations do not wait for it.
    /// TalkMate and the keyboard share it.
    static var awayUntil: Date {
        get { KeyboardPreferences.store?.object(forKey: awayKey) as? Date ?? .distantPast }
        set { KeyboardPreferences.store?.set(newValue, forKey: awayKey) }
    }

    private static var item: [String: Any] {
        var item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.talkmate.app",
                                   kSecAttrAccount as String: "computer"]
        // An App Group is also a Keychain group, which is how the keyboard reads the key.
        if let group = SharedContainer.identifier { item[kSecAttrAccessGroup as String] = group }
        return item
    }
}

extension ConnectedComputer {
    /// A separate row for an older connection, without exposing its key.
    var legacyID: String { "legacy:" + device }
}

/// The Connected Computer once it has answered: what it offers now, and where it answered.
struct ReachedComputer: Sendable {
    let computer: ConnectedComputer
    let key: String
    let host: String
    let status: ComputerStatus

    /// How long the computer may take over one window of audio, as on the desktop. A loaded model
    /// answers in well under a second; the first window also loads it.
    private static let speechBudget: TimeInterval = 20

    /// A request that carries the key, for `session`.
    func request(_ path: String, method: String = "POST", body: Data? = nil, timeout: TimeInterval) -> URLRequest? {
        // A long dictation can have more windows to send after the switch changes.
        guard ComputerStore.active?.device == computer.device else { return nil }
        return ComputerLink.request(computer.url(path, host: host), key: key, method: method, body: body, timeout: timeout)
    }

    /// The connections to this computer, which trust only its pinned key.
    var session: URLSession { ComputerLink.session(pinning: computer.fingerprint) }

    /// The transcript of one window, from the computer's speech model `model`.
    func transcribe(_ samples: [Float], model: String, tokenTimes: Bool) async throws -> ComputerRequest.Heard {
        guard let request = request("/v1/speech", body: ComputerRequest.speech(model: model, samples: samples, tokenTimes: tokenTimes),
                                    timeout: Self.speechBudget) else { throw ComputerProblem.other }
        let (data, response) = try await session.data(for: request)
        return try ComputerLink.read(data, response)
    }

    /// The transcript of a whole recording from the API provider the computer uses
    /// (`ComputerStatus.paidSpeech`). The computer keeps the key; this device sends only the audio.
    func transcribePaid(_ samples: [Float], provider: String) async throws -> String {
        guard let request = request("/v1/api/\(provider)/dictate", body: ComputerRequest.paidSpeech(samples: samples, mode: status.geminiMode),
                                    timeout: 120) else { throw ComputerProblem.other }
        let (data, response) = try await session.data(for: request)
        let reply: ComputerRequest.Generated = try ComputerLink.read(data, response)
        if let api = APIProvider(serverID: provider) {
            SharedContainer.record(.speech(api, live: false, seconds: Double(samples.count) / Double(SpeechWindow.sampleRate),
                                           mode: status.geminiMode, counted: reply.speech))
        }
        return reply.text
    }
}

/// This device's link to its Connected Computer, one for the process. While the computer answers
/// with everything chosen there working (`ComputerState`), a dictation's speech and cleanup models
/// run there; whatever it cannot do in time, this device's own models do.
///
/// A dictation never waits for a computer that is away: it is asked with a short timeout, its
/// answer counts for a few seconds, and after no answer it is left alone for a minute and then
/// asked again in the background. With Use computer off, dictations never ask it (`ComputerStore.active`).
actor ComputerLink {
    static let shared = ComputerLink()

    /// A computer that is off or on another network must not hold a dictation up.
    private static let answerTimeout: TimeInterval = 1.5
    /// How long the computer's last answer stands for its being there.
    private static let fresh: TimeInterval = 10
    /// How long a computer that did not answer is left alone.
    private static let away: TimeInterval = 60
    /// How long the computer may take over one dictation's cleanup, all its passes together, before
    /// this device's model takes it instead, as on the desktop.
    private static let cleanupBudget: TimeInterval = 6

    /// One session for each pinned key, kept for the process, so its connections stay open between
    /// requests and a dictation pays for no new TLS handshake.
    private static let sessions = Mutex<[String: URLSession]>([:])

    /// The session that reaches only a server whose key has `fingerprint`. Every request to a
    /// computer goes through one: any other key fails the handshake before a request is sent.
    static func session(pinning fingerprint: String) -> URLSession {
        sessions.withLock { sessions in
            if let session = sessions[fingerprint] { return session }
            let session = newSession(pinning: fingerprint)
            sessions[fingerprint] = session
            return session
        }
    }

    private static func newSession(pinning fingerprint: String) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: PinnedKey(fingerprint), delegateQueue: nil)
    }

    /// The last answer, with the network it came on.
    private var last: (reached: ReachedComputer, at: Date, network: Int)?
    private var asking: Task<ReachedComputer?, Never>?

    /// The Connected Computer, when it answers now. Its last answer is used while it is fresh and
    /// this device is still on the same network. On another network the address it answered at may
    /// lead nowhere, so the computer is asked again rather than failing a dictation. A computer
    /// that did not answer is left alone for a minute, then asked again in the background: no one
    /// waits for it, so Stop never waits out its timeout (`askNow` does wait).
    func reached() async -> ReachedComputer? {
        guard let computer = ComputerStore.active else { last = nil; return nil }
        if let last, last.reached.computer == computer, Date().timeIntervalSince(last.at) < Self.fresh,
           last.network == NetworkChanges.count { return last.reached }
        let awayUntil = ComputerStore.awayUntil
        guard Date() >= awayUntil else { return nil }
        if awayUntil != .distantPast {
            if asking == nil { Task { _ = await ask(computer) } }
            return nil
        }
        return await ask(computer)
    }

    /// Asks the computer now rather than trusting its last answer, unless it was left alone for not
    /// answering, such as before Talk records with no room for this device's model.
    func askNow() async -> ReachedComputer? {
        guard let computer = ComputerStore.active else { last = nil; return nil }
        guard Date() >= ComputerStore.awayUntil else { return nil }
        return await ask(computer)
    }

    /// Asks the computer now, whatever was last known, for the screen that shows whether it is
    /// reachable. A computer that moved is looked for on the network before the answer.
    func check() async -> ReachedComputer? {
        guard let computer = ComputerStore.active else { last = nil; return nil }
        if let reached = await ask(computer) { return reached }
        guard await find(computer), let moved = ComputerStore.active else { return nil }
        return await ask(moved)
    }

    /// A Bonjour browse running, so only one runs at a time.
    private var finding: Task<Bool, Never>?

    /// Looks for the computer on the local network by its server id, for when its address or port
    /// changed since pairing, and saves where it answers; true when it was found. The keyboard
    /// browses too: an app extension shares TalkMate's Local Network permission and its
    /// `NSBonjourServices` (Apple's TN3179).
    private func find(_ computer: ConnectedComputer) async -> Bool {
        guard ComputerStore.active == computer else { return false }
        if let finding { return await finding.value }
        let task = Task { () -> Bool in
            for (host, port) in await ComputerFinder.find(server: computer.id) {
                guard ComputerStore.inUse else { return false }
                guard await Self.isComputer(computer, at: host, port: port), ComputerStore.active == computer else { continue }
                ComputerStore.update(computer.moved(to: host, port: port))
                ComputerStore.awayUntil = .distantPast
                return true
            }
            return false
        }
        finding = task
        let found = await task.value
        finding = nil
        return found
    }

    /// The computer did not do what a dictation asked of it, so it is left alone for a minute.
    func wentAway() {
        last = nil
        ComputerStore.awayUntil = Date().addingTimeInterval(Self.away)
    }

    /// One question at a time: whoever asks meanwhile gets the same answer.
    private func ask(_ computer: ConnectedComputer) async -> ReachedComputer? {
        guard ComputerStore.active == computer else { return nil }
        if let asking {
            let answer = await asking.value
            return ComputerStore.active?.device == answer?.computer.device ? answer : nil
        }
        let network = NetworkChanges.count
        // An answer that started on an earlier network is no answer, for every caller waiting on it.
        let task = Task { () -> ReachedComputer? in
            let reached = await Self.status(of: computer)
            return NetworkChanges.count == network ? reached : nil
        }
        asking = task
        let reached = await task.value
        asking = nil
        // The user may have disconnected while the computer answered.
        guard ComputerStore.active == computer else { last = nil; return nil }
        if var reached {
            // The addresses it has now are kept, to find it again on another network.
            let current = computer.adding(reached.status.addresses ?? [], answeredAt: reached.host)
            if current != computer {
                ComputerStore.update(current)
                reached = ReachedComputer(computer: current, key: reached.key, host: reached.host, status: reached.status)
            }
            last = (reached, Date(), network)
            if ComputerStore.awayUntil != .distantPast { ComputerStore.awayUntil = .distantPast }
        } else {
            wentAway()
            // A dictation does not wait for the search; the next one finds the computer saved.
            Task { _ = await find(computer) }
        }
        return reached
    }

    /// Asks every address at once what the computer offers; the first that answers as this
    /// computer is used. A computer that refuses the key has disconnected this device.
    static func status(of computer: ConnectedComputer) async -> ReachedComputer? {
        guard let key = ComputerStore.key(for: computer) else { return nil }
        enum Answer { case reached(ReachedComputer), refused }
        let session = session(pinning: computer.fingerprint)
        let answer: Answer? = await first(computer.hosts) { host in
            // Another machine at this address fails the handshake, so it never sees the key.
            guard let request = request(computer.url("/v1/status", host: host), key: key, method: "GET", timeout: answerTimeout),
                  let (data, response) = try? await session.data(for: request) else { return nil }
            do {
                let status: ComputerStatus = try read(data, response)
                guard status.id == computer.id, status.api == ComputerStatus.api else { return nil }
                return .reached(ReachedComputer(computer: computer, key: key, host: host, status: status))
            } catch ComputerProblem.wrongKey {
                return .refused
            } catch {
                return nil
            }
        }
        switch answer {
        case .reached(let reached): return reached
        case .refused:
            if ComputerStore.key(for: computer) == key { ComputerStore.forget(computer.device) }
            return nil
        case nil: return nil
        }
    }

    // MARK: A dictation

    /// Talk was pressed: asks the computer, so its answer is fresh at Stop, and has it get ready
    /// what this dictation will use while the person speaks. Best effort.
    nonisolated func prepare(for settings: DictationSettings) {
        Task {
            guard let reached = await reached() else { return }
            var bodies: [Data] = []
            if let model = reached.status.speechModel { bodies.append(ComputerRequest.warm(provider: "speech", model: model)) }
            if settings.cleanup {
                switch reached.status.cleanupChoice {
                case .model(let model):
                    bodies.append(ComputerRequest.warm(provider: "local", model: model.rawValue,
                                                       prompt: CleanupPrompt.prefix(style: settings.style, model: model)))
                case .chat(let provider, let model):
                    let needsInstructions = provider == "claude_code" || provider == "antigravity"
                    let instructions = needsInstructions
                        ? reached.status.cleanupInstructions(CleanupPrompt.instructions(for: settings), style: settings.style)
                        : nil
                    bodies.append(ComputerRequest.warm(provider: provider, model: model, instructions: instructions))
                case nil: break
                }
            }
            let session = reached.session
            await withTaskGroup(of: Void.self) { group in
                for body in bodies {
                    guard let request = reached.request("/v1/warm", body: body, timeout: Self.answerTimeout) else { continue }
                    group.addTask { _ = try? await session.data(for: request) }
                }
            }
        }
    }

    /// AI Text Cleanup on the Connected Computer, with what its owner chose there and this app's
    /// own rules. Nil when the computer does not clean this dictation, so this device's model
    /// does: none is connected, it does not answer, it has nothing ready to clean with, or it
    /// failed or ran out of time.
    nonisolated func clean(_ raw: String, settings: DictationSettings, context: CleanupContext?,
                           on reached: ReachedComputer) async throws -> (String, CleanupOutcome)? {
        guard let choice = reached.status.cleanupChoice else { return nil }
        let calls = BlockingCalls(deadline: Date().addingTimeInterval(Self.cleanupBudget))
        do {
            // The rules run each model turn as a plain call, so they get a thread of their own.
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(with: Result { try Self.clean(raw, settings: settings, context: context, with: choice, on: reached, calls: calls) })
                    }
                }
            } onCancel: { calls.cancel() }
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private static func clean(_ raw: String, settings: DictationSettings, context: CleanupContext?, with choice: ComputerCleanup,
                              on reached: ReachedComputer, calls: BlockingCalls) throws -> (String, CleanupOutcome) {
        switch choice {
        case .model(let model):
            var settings = settings
            settings.cleanupModel = model
            return try CleanupPipeline.clean(raw, settings: settings, context: context) { prompt, draftSource, replySource, finished in
                let body = ComputerRequest.completion(model: model, prompt: prompt, draft: draftSource, replySource: replySource)
                let reply: ComputerRequest.Completed = try calls.send(reached, "/v1/completions", body)
                return reply.end(finished: finished)
            }
        case .chat(let provider, let model):
            return try CleanupPipeline.clean(raw, settings: settings, context: context) { instructions, input in
                let instructions = reached.status.cleanupInstructions(instructions, style: settings.style)
                let body = ComputerRequest.text(provider: provider, model: model, instructions: instructions, input: input)
                let reply: ComputerRequest.Generated = try calls.send(reached, "/v1/text", body)
                SharedContainer.record(.cleanup(provider: provider, model: model, reported: reply.usage,
                                                instructions: instructions, input: input, output: reply.text))
                return reply.text
            }
        }
    }

    // MARK: Settings › Computer

    /// What the computer offers now, asked now, for Settings › Computer. Nil when it does not answer.
    func overview() async -> ComputerStatus? {
        await check()?.status
    }

    /// Changes what the computer uses, for every device that uses it, with `PUT /v1/settings`,
    /// `POST` or `DELETE /v1/models/{id}`. The computer's status after it, or why it refused.
    func change(_ path: String, method: String, body: Data? = nil) async -> Result<ComputerStatus, ComputerProblem> {
        var found = await reached()
        if found == nil { found = await check() }
        guard let reached = found else { return .failure(.other) }
        guard let request = reached.request(path, method: method, body: body, timeout: 8) else { return .failure(.other) }
        do {
            let (data, response) = try await reached.session.data(for: request)
            if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
                return .failure(ComputerProblem(body: data))
            }
            // Dictations read the computer's choices again.
            last = nil
            if method == "DELETE", let result = try? JSONDecoder().decode([String: Bool].self, from: data),
               result["removed"] == false { return .failure(.modelInUse) }
            if let status = try? JSONDecoder().decode(ComputerStatus.self, from: data) { return .success(status) }
            return await overview().map(Result.success) ?? .failure(.other)
        } catch {
            return .failure(.other)
        }
    }

    // MARK: Connecting

    enum PairingFailure: Error {
        /// No computer answered as the one the code names.
        case noAnswer
        /// The Pairing Code no longer works.
        case wrongCode
        case failed
    }

    /// Connects to the computer a scanned code names: finds where it answers, trades the Pairing
    /// Code for this device's key, and keeps both. `name` is how the computer lists this device.
    /// The first request also makes iOS ask for the local network, which the keyboard cannot do.
    nonisolated func pair(_ link: PairingLink, name: String, system: String) async -> Result<ConnectedComputer, PairingFailure> {
        // The code's key is pinned from the first request: no other server sees the code.
        // Pairing has no key yet, and the computer closes a connection that sends none within ten
        // seconds, so its connections are its own and end with it: a keyed request never reuses one.
        let session = Self.newSession(pinning: link.fingerprint)
        defer { session.finishTasksAndInvalidate() }
        let url: @Sendable (String, String) -> URL? = { host, path in URL(string: "https://\(host):\(link.port)\(path)") }
        // The computer is asked again while the user answers iOS's local network question.
        var host: String?
        for attempt in 0..<5 where host == nil {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
            host = await Self.first(link.hosts) { host in
                let info = await Self.info(url(host, "/v1/info"), session: session)
                return info?.id == link.server && info?.api == ComputerStatus.api ? host : nil
            }
        }
        guard let host else { return .failure(.noAnswer) }
        guard let request = Self.request(url(host, "/v1/devices"), key: nil, method: "POST",
                                         body: ComputerRequest.pair(code: link.code, name: name, system: system), timeout: 8),
              let (data, response) = try? await session.data(for: request) else { return .failure(.noAnswer) }
        do {
            let paired: ComputerRequest.Paired = try Self.read(data, response)
            // The address that answered is asked first from now on.
            let computer = ConnectedComputer(id: paired.server, name: paired.computer, port: link.port,
                                             hosts: [host] + link.hosts.filter { $0 != host }, device: paired.id,
                                             fingerprint: link.fingerprint)
            guard paired.server == link.server, ComputerStore.save(computer, key: paired.key) else {
                // A device this iPhone cannot use would stay on the computer's list, and keep it
                // answering the network, so it is disconnected again with the key just given.
                if let revoke = Self.request(url(host, "/v1/devices/\(paired.id)"), key: paired.key,
                                             method: "DELETE", timeout: Self.answerTimeout) {
                    _ = try? await session.data(for: revoke)
                }
                return .failure(.failed)
            }
            return .success(computer)
        } catch ComputerProblem.wrongCode {
            return .failure(.wrongCode)
        } catch {
            return .failure(.failed)
        }
    }

    /// Disconnects: tells the computer, which ends this device's key there, and forgets it here.
    /// A computer that is away is forgotten all the same; its list keeps the device until removed there.
    func disconnect(_ target: ConnectedComputer? = nil) async {
        guard let computer = target ?? ComputerStore.computer else { return }
        if let key = ComputerStore.key(for: computer) {
            let session = Self.session(pinning: computer.fingerprint)
            _ = await Self.first(computer.hosts) { host -> Bool? in
                guard let request = Self.request(computer.url("/v1/devices/\(computer.device)", host: host), key: key,
                                                 method: "DELETE", timeout: Self.answerTimeout),
                      let (_, response) = try? await session.data(for: request) else { return nil }
                return (response as? HTTPURLResponse)?.statusCode == 204 ? true : nil
            }
        }
        ComputerStore.forget(computer.device)
        last = nil
    }

    // MARK: Requests

    private struct Info: Decodable {
        let id: String
        let api: Int
    }

    /// Whether the ServeMate at `host` and `port` is `computer`'s, in a version this app
    /// speaks: it showed the pinned key, then named the computer's id.
    /// The key goes with it: the computer closes a kept connection that has not sent one.
    private static func isComputer(_ computer: ConnectedComputer, at host: String, port: Int) async -> Bool {
        let info = await info(URL(string: "https://\(host):\(port)/v1/info"), key: ComputerStore.key,
                              session: session(pinning: computer.fingerprint))
        return info?.id == computer.id && info?.api == ComputerStatus.api
    }

    /// What anyone may ask a ServeMate: that it is one, and which. `key` is this device's
    /// Device Key, once it has one.
    private static func info(_ url: URL?, key: String? = nil, session: URLSession) async -> Info? {
        guard let request = request(url, key: key, method: "GET", timeout: answerTimeout),
              let (data, response) = try? await session.data(for: request) else { return nil }
        return try? read(data, response)
    }

    static func request(_ url: URL?, key: String?, method: String, body: Data? = nil, timeout: TimeInterval) -> URLRequest? {
        guard let url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// The reply as `Reply`, or the problem the computer named.
    static func read<Reply: Decodable>(_ data: Data, _ response: URLResponse) throws -> Reply {
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw ComputerProblem(body: data)
        }
        return try JSONDecoder().decode(Reply.self, from: data)
    }

    /// Asks every host at once and returns the first answer `ask` gives, or nil when none does.
    private static func first<Answer: Sendable>(_ hosts: [String], _ ask: @escaping @Sendable (String) async -> Answer?) async -> Answer? {
        await withTaskGroup(of: Answer?.self) { group in
            for host in hosts { group.addTask { await ask(host) } }
            for await answer in group where answer != nil {
                group.cancelAll()
                return answer
            }
            return nil
        }
    }
}

/// Accepts only a server whose certificate holds the key `fingerprint` names, whatever the
/// certificate's name, dates or issuer. Any other server fails the handshake, before a request is
/// sent. TLS itself checks that the server holds the key. A redirect is never followed, so every
/// request stays on that pinned connection.
private final class PinnedKey: NSObject, URLSessionTaskDelegate {
    private let fingerprint: String
    init(_ fingerprint: String) { self.fingerprint = fingerprint }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              ServerKey.matches(trust, fingerprint: fingerprint) else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

/// Requests made one at a time from a thread that waits for each, for the cleanup rules, which run
/// a model turn as a plain call. All of them together end at `deadline`.
private final class BlockingCalls: @unchecked Sendable {
    private let deadline: Date
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    init(deadline: Date) { self.deadline = deadline }

    func send<Reply: Decodable>(_ reached: ReachedComputer, _ path: String, _ body: Data) throws -> Reply {
        let left = deadline.timeIntervalSinceNow
        guard left > 0, let request = reached.request(path, body: body, timeout: left) else { throw URLError(.timedOut) }
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<(Data, URLResponse), any Error> = .failure(URLError(.unknown))
        let task = reached.session.dataTask(with: request) { data, response, error in
            if let data, let response { result = .success((data, response)) } else { result = .failure(error ?? URLError(.unknown)) }
            done.signal()
        }
        lock.lock()
        let stopped = cancelled
        if !stopped { self.task = task }
        lock.unlock()
        guard !stopped else { throw CancellationError() }
        task.resume()
        done.wait()
        let (data, response) = try result.get()
        return try ComputerLink.read(data, response)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = task
        lock.unlock()
        task?.cancel()
    }
}

/// Finds ServeMates on the local network through Bonjour (`_talkmate._tcp`). The port comes
/// from the service. Its TXT record's id puts the likeliest first; the caller checks the id itself,
/// since two servers on one computer can answer for each other's record.
enum ComputerFinder {
    /// How long the network is browsed and each service resolved.
    private static let browsing: Duration = .seconds(3)

    /// The address and port of each TalkMate service found within a few seconds, those whose
    /// record names `server` first.
    static func find(server: String, service: String = "_talkmate._tcp") async -> [(host: String, port: Int)] {
        var found: [(host: String, port: Int)] = []
        for endpoint in await services(server: server, service: service) {
            if let address = await resolve(endpoint) { found.append(address) }
        }
        return found
    }

    struct Candidate: Sendable {
        let host: String
        let port: Int
        let fingerprint: String
    }

    static func pairingCandidates() async -> [Candidate] {
        var candidates: [Candidate] = []
        for result in await browse("_talkmate-sync._tcp") {
            guard case .bonjour(let txt) = result.metadata,
                  let fingerprint = txt["fp"], ServerKey.isFingerprint(fingerprint),
                  !candidates.contains(where: { $0.fingerprint == fingerprint }),
                  let address = await resolve(result.endpoint) else { continue }
            candidates.append(Candidate(host: address.host, port: address.port, fingerprint: fingerprint))
        }
        return candidates
    }

    private static func browse(_ service: String) async -> [NWBrowser.Result] {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: service, domain: "local."), using: NWParameters())
        let latest = Matches()
        browser.browseResultsChangedHandler = { results, _ in latest.set(results) }
        browser.start(queue: .global(qos: .userInitiated))
        try? await Task.sleep(for: browsing)
        browser.cancel()
        return latest.all
    }

    private static func services(server: String, service: String) async -> [NWEndpoint] {
        let results = await browse(service)
        let named = { (result: NWBrowser.Result) -> Bool in
            if case .bonjour(let txt) = result.metadata { return txt["id"] == server }
            return false
        }
        let matches = results.filter(named).map(\.endpoint)
        if service == "_talkmate-sync._tcp" { return matches }
        return matches + results.filter { !named($0) }.map(\.endpoint)
    }

    /// The service's address, through a connection that resolves it and is closed at once. Asking
    /// for IPv4 only kept the connection from resolving at all, so an IPv6 address is taken too.
    private static func resolve(_ endpoint: NWEndpoint) async -> (host: String, port: Int)? {
        let connection = NWConnection(to: endpoint, using: .tcp)
        let answer = Once<(host: String, port: Int)?>()
        return await withCheckedContinuation { continuation in
            answer.continuation = continuation
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    answer.resume(connection.currentPath?.remoteEndpoint.flatMap(address))
                    connection.cancel()
                case .failed, .cancelled: answer.resume(nil)
                default: break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { connection.cancel() }
        }
    }

    /// An endpoint as a URL takes its host, and its port. An address can carry its interface, as
    /// in "192.168.1.20%en0", which a URL cannot; a link-local IPv6 address needs it, so it is skipped.
    private static func address(_ endpoint: NWEndpoint) -> (host: String, port: Int)? {
        guard case .hostPort(let host, let port) = endpoint else { return nil }
        let bare = { (address: String) in address.split(separator: "%").first.map(String.init) ?? address }
        switch host {
        case .ipv4(let address): return (bare("\(address)"), Int(port.rawValue))
        case .ipv6(let address) where !address.isLinkLocal: return ("[\(bare("\(address)"))]", Int(port.rawValue))
        default: return nil
        }
    }

    /// The browser's latest results.
    private final class Matches: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [NWBrowser.Result] = []
        func set(_ results: Set<NWBrowser.Result>) { lock.withLock { self.results = Array(results) } }
        var all: [NWBrowser.Result] { lock.withLock { results } }
    }

    /// Resumes its continuation once, whichever state comes first.
    private final class Once<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        var continuation: CheckedContinuation<Value, Never>?
        func resume(_ value: Value) {
            let continuation = lock.withLock { () -> CheckedContinuation<Value, Never>? in
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(returning: value)
        }
    }
}

/// Counts the changes of this device's network path, such as joining another Wi-Fi, so an answer
/// from the computer is not trusted on a network other than the one it came on. One for the
/// process, in TalkMate and in the keyboard alike.
private enum NetworkChanges {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var changes = 0
    /// The monitor reports the path it starts on, which is no change.
    nonisolated(unsafe) private static var started = false
    private static let monitor: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in
            lock.withLock {
                if started { changes += 1 } else { started = true }
            }
        }
        monitor.start(queue: DispatchQueue(label: "TalkMate.network-changes"))
        return monitor
    }()

    /// Changes so far; the first read starts watching.
    static var count: Int {
        _ = monitor
        return lock.withLock { changes }
    }
}

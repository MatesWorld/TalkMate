import AuthenticationServices
import Foundation
@preconcurrency import Network
import TalkMateCore
import UIKit

// Signing in to ChatGPT, which only TalkMate does: the keyboard never signs in, and never learns
// who did. It is OpenAI's sign-in for apps that run on the user's own device. The system browser
// opens OpenAI's page, and OpenAI sends it back to this device's own address (127.0.0.1), where
// TalkMate listens for that one answer while the browser is open. No other device can reach it.

extension ChatGPT {
    private static let accountItem = Item(account: "chatgpt.account")
    private static let hostItem = Item(account: "chatgpt.host")

    /// The client OpenAI issued this device, and whose account it is for. Kept in TalkMate's own
    /// Keychain, which the keyboard cannot read. It stays after Disconnect, without the address,
    /// so that signing in to the same account again registers nothing new at OpenAI.
    static var registration: ChatGPTRegistration? {
        guard offered, let data = accountItem.read() else { return nil }
        return try? JSONDecoder().decode(ChatGPTRegistration.self, from: data)
    }

    /// The account this device is connected to, or waits to be signed in to again. Nil once the
    /// user disconnected.
    static var account: ChatGPTRegistration? {
        registration.flatMap { $0.signedOut ? nil : $0 }
    }

    /// This installation's name at OpenAI, made once and sent with every sign-in. It says nothing
    /// about the user or the device.
    static var hostID: String {
        if let saved = hostItem.read().map({ String(decoding: $0, as: UTF8.self) }), !saved.isEmpty { return saved }
        let made = ChatGPTPlan.newHostID()
        hostItem.write(Data(made.utf8))
        return made
    }

    enum Status: Equatable {
        case notConnected
        case connected
        /// The session ended or was revoked. The account stays, to sign in to again.
        case signInAgain
    }

    static var status: Status {
        guard account != nil else { return .notConnected }
        return session != nil ? .connected : .signInAgain
    }

    /// A previous renewal must finish before we replace the account it belonged to.
    fileprivate static func storeSignIn(_ session: ChatGPTSession, for identity: ChatGPTIdentity) async -> Bool {
        await blocking {
            var stored = false
            do {
                try exclusively { stored = keep(session, for: identity) }
            } catch { return false }
            return stored
        }
    }

    private static func keep(_ session: ChatGPTSession, for identity: ChatGPTIdentity) -> Bool {
        let before = accountItem.read()
        guard let data = try? JSONEncoder().encode(ChatGPTRegistration(clientID: session.clientID, identity: identity)),
              accountItem.write(data) else { return false }
        guard keep(session, signingIn: true) else {
            if let before { accountItem.write(before) } else { accountItem.remove() }
            return false
        }
        clearFailure()
        // Connected again, an earlier disconnect has nothing left to say.
        UserDefaults.standard.removeObject(forKey: unconfirmedKey)
        return true
    }

    // MARK: The first sign-in

    private static let welcomedKey = "chatgpt.welcomed"

    /// Whether Connect ChatGPT has said, once, that the plan is now in use. Later sign-ins do
    /// not say it again.
    static var welcomed: Bool {
        get { UserDefaults.standard.bool(forKey: welcomedKey) }
        set { UserDefaults.standard.set(newValue, forKey: welcomedKey) }
    }

    // MARK: Disconnect

    /// What a disconnect has left to say.
    enum SignOut: Equatable {
        /// OpenAI is being asked to end the session. No sign-in starts until it is done.
        case ending
        /// This device is signed out, but OpenAI did not confirm that the session ended there.
        /// The user can end it in ChatGPT's own settings.
        case unconfirmed
    }

    private static let unconfirmedKey = "chatgpt.signOutUnconfirmed"
    @MainActor private static var ending = false

    @MainActor static var signOut: SignOut? {
        guard offered else { return nil }
        if ending { return .ending }
        return account == nil && UserDefaults.standard.bool(forKey: unconfirmedKey) ? .unconfirmed : nil
    }

    /// Puts away what an unconfirmed disconnect said.
    @MainActor static func dismissSignOut() {
        UserDefaults.standard.removeObject(forKey: unconfirmedKey)
        NotificationCenter.default.post(name: APIKeys.changed, object: nil)
    }

    /// Signs out. Requests stop first, and AI Text Cleanup goes back to this device's own model.
    /// The tokens then leave this device whether or not OpenAI can be reached, and OpenAI is
    /// asked to end the session, a few times if it has to be. The issued client stays for the
    /// next sign-in. Nothing else changes: dictations, notes, keys and sync stay as they are.
    @MainActor static func disconnect() async {
        guard !ending, account != nil || session != nil else { return }
        ending = true
        PersonalAPI.change { choice in
            choice.chatGPT = false
            choice.chatGPTModel = nil
        }
        // Noted before OpenAI is asked, so that a TalkMate closed half way still says so.
        UserDefaults.standard.set(true, forKey: unconfirmedKey)
        if let kept = registration?.afterSignOut {
            // A record that cannot be kept signed out is not kept at all.
            let saved = (try? JSONEncoder().encode(kept)).map { accountItem.write($0) } ?? false
            if !saved { accountItem.remove() }
        }
        await endSession()
    }

    /// Finishes a disconnect that TalkMate was closed in the middle of: tokens with no account
    /// to go with them leave this device, and OpenAI is asked again to end their session.
    @MainActor static func finishDisconnect() async {
        guard offered, !ending, account == nil, session != nil else { return }
        ending = true
        await endSession()
    }

    @MainActor private static func endSession() async {
        NotificationCenter.default.post(name: APIKeys.changed, object: nil)
        let confirmed = await blocking { removeSession() }
        ending = false
        if confirmed { UserDefaults.standard.removeObject(forKey: unconfirmedKey) }
        NotificationCenter.default.post(name: APIKeys.changed, object: nil)
    }

    /// Takes the tokens off this device, then asks OpenAI to end the session they were for.
    /// False when a session may live on at OpenAI.
    private static func removeSession() -> Bool {
        // A renewal under way in the keyboard finishes first, so the token ended is the one
        // that still works. A renewal that answers later can neither use nor restore it.
        var ended: ChatGPTSession?
        let alone = (try? exclusively {
            ended = session
            keep(nil)
        }) != nil
        if !alone {
            // The tokens go all the same. What a renewal still under way was given is not known
            // here, so nothing is confirmed.
            ended = session
            keep(nil)
        }
        // With the tokens gone, nothing reads the account's models again.
        KeyboardPreferences.store?.removeObject(forKey: ChatGPTModels.key)
        [modelsReadKey, modelsAskedKey].forEach(UserDefaults.standard.removeObject(forKey:))
        clearFailure()
        guard let ended else { return true }
        let confirmed = ChatGPTSignOut.end(ended, send: { request in
            try BlockingRequests(deadline: Date().addingTimeInterval(8)).send(PersonalAPI.urlRequest(request))
        }, wait: { Thread.sleep(forTimeInterval: $0) })
        return confirmed && alone
    }

    private static let modelsReadKey = "chatgpt.modelsRead"
    private static let modelsAskedKey = "chatgpt.modelsAsked"

    /// Reads the account's models again, for the picker and the keyboard. Once a day is enough
    /// unless `now`, and a read that failed waits ten minutes. It sends none of the user's words,
    /// and a failure keeps the list there was.
    static func readModels(now: Bool = false) async {
        guard let client = session?.clientID else { return }
        let defaults = UserDefaults.standard
        if !now {
            if let asked = defaults.object(forKey: modelsAskedKey) as? Date, Date().timeIntervalSince(asked) < 10 * 60 { return }
            if models != nil, let last = defaults.object(forKey: modelsReadKey) as? Date, Date().timeIntervalSince(last) < 24 * 60 * 60 { return }
        }
        defaults.set(Date(), forKey: modelsAskedKey)
        let read = await blocking {
            try? ChatGPT.client(BlockingRequests(deadline: Date().addingTimeInterval(20))).models()
        }
        guard session?.clientID == client, let read, !read.isEmpty else { return }
        UserDefaults.standard.set(Date(), forKey: modelsReadKey)
        let list = ChatGPTModels(read)
        guard list != ChatGPTModels.load(from: KeyboardPreferences.store) else { return }
        list.save(to: KeyboardPreferences.store)
        NotificationCenter.default.post(name: APIKeys.changed, object: nil)
    }

    /// Runs work that waits on the network off the caller's thread.
    private static func blocking<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}

/// Runs one sign-in at a time, from the browser to the saved session.
@MainActor
final class ChatGPTConnector {
    static let shared = ChatGPTConnector()

    private var browser: ASWebAuthenticationSession?
    private var connecting = false

    /// Signs in and keeps the session. Throws `ChatGPTSignInFailure`. Until it returns, nothing
    /// is saved: a sign-in that is closed, declined or fails leaves everything as it was, the
    /// chosen models and the account this device knows included. `differentAccount` leaves that
    /// account aside, and the one that signs in takes its place.
    func connect(differentAccount: Bool = false) async throws {
        guard ChatGPT.offered, !connecting, ChatGPT.signOut != .ending else { throw ChatGPTSignInFailure.failed }
        connecting = true
        defer { connecting = false }

        let listener = ChatGPTCallbackListener()
        defer { listener.stop() }
        guard let port = await listener.start() else { throw ChatGPTSignInFailure.failed }
        // The account this device knows signs in again with the client OpenAI issued for it,
        // after a disconnect too. A different account registers a client of its own.
        let account = differentAccount ? nil : ChatGPT.registration
        let signIn = ChatGPTSignIn(port: port, hostID: ChatGPT.hostID, clientID: account?.clientID)
        let grant = try await answer(to: signIn, on: listener).get()

        let session: ChatGPTSession
        let identity: ChatGPTIdentity
        do {
            let tokens = try await Self.fetch(signIn.exchange(grant))
            let keys = try await Self.fetch(ChatGPTPlan.keySet)
            guard keys.status == 200 else { throw ChatGPTSignInFailure.failed }
            (session, identity) = try signIn.session(for: grant, status: tokens.status, body: tokens.body, keys: keys.body,
                                                     account: account?.identity)
        } catch let failure as ChatGPTSignInFailure {
            throw failure
        } catch {
            throw error is URLError ? ChatGPTSignInFailure.offline : ChatGPTSignInFailure.failed
        }
        guard await ChatGPT.storeSignIn(session, for: identity) else { throw ChatGPTSignInFailure.failed }
        // The picker fills in once they are read. Until then cleanup uses the standard model.
        Task { await ChatGPT.readModels(now: true) }
    }

    private static func fetch(_ request: APIRequest) async throws -> (body: Data, status: Int) {
        let (body, response) = try await PersonalAPI.session.data(for: PersonalAPI.urlRequest(request))
        return (body, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Opens the browser at OpenAI and waits for what it sends back to this device, or for the
    /// user to close it.
    private func answer(to signIn: ChatGPTSignIn,
                        on listener: ChatGPTCallbackListener) async -> Result<ChatGPTSignIn.Grant, ChatGPTSignInFailure> {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = scenes.first(where: { $0.activationState == .foregroundActive && $0.keyWindow != nil })?.keyWindow
        else { return .failure(.failed) }
        let presentation = BrowserPresentation(window)
        // ASWebAuthenticationSession holds its presentation provider weakly.
        defer { withExtendedLifetime(presentation) {} }
        // The system may stop the listener while TalkMate is behind another app, such as one
        // that gives a sign-in code.
        let active = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                                            queue: nil) { _ in listener.resume() }
        defer { NotificationCenter.default.removeObserver(active) }
        let outcome: Result<ChatGPTSignIn.Grant, ChatGPTSignInFailure> = await withCheckedContinuation { continuation in
            let once = Once(continuation)
            listener.accept { target in
                do {
                    guard let grant = try signIn.grant(from: target) else { return false }
                    once.give(.success(grant))
                } catch {
                    once.give(.failure(error as? ChatGPTSignInFailure ?? .failed))
                }
                return true
            }
            // OpenAI answers on this device's own address, so the browser never returns by itself:
            // TalkMate closes it once the answer is in. Nothing is read from its own callback.
            let browser = ASWebAuthenticationSession(url: signIn.address, callback: .customScheme(Self.unusedScheme)) { @Sendable _, _ in
                once.give(.failure(.cancelled))
            }
            browser.presentationContextProvider = presentation
            self.browser = browser
            if !browser.start() { once.give(.failure(.failed)) }
        }
        browser?.cancel()
        browser = nil
        return outcome
    }

    /// The browser asks for a scheme to return by. OpenAI's flow has none, and this one is never
    /// registered or sent.
    private static let unusedScheme = "talkmate-chatgpt-sign-in"

    @MainActor
    private final class BrowserPresentation: NSObject, ASWebAuthenticationPresentationContextProviding {
        private let window: UIWindow

        init(_ window: UIWindow) { self.window = window }

        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
    }
}

/// Gives a waiting sign-in its one answer, whichever comes first: the browser's or the user's.
private final class Once<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

    func give(_ value: Value) {
        lock.lock()
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: value)
    }
}

/// Listens on this device's own address for the browser coming back from OpenAI, and answers it
/// with one small page (`ChatGPTCallback`). Only this device can connect, only while a sign-in
/// is open, and what a request says is handed on and never kept. Everything runs on `queue`.
final class ChatGPTCallbackListener: @unchecked Sendable {
    private let queue = DispatchQueue(label: "talkmate.chatgpt.callback")
    private var listener: NWListener?
    /// The port the first listener got. One that takes its place keeps it, as OpenAI was told it.
    private var port: NWEndpoint.Port?
    private var ready = false
    private var starting: CheckedContinuation<UInt16?, Never>?
    private var decide: (@Sendable (String) -> Bool)?
    private var stopped = false
    private var reopened = 0

    /// Starts listening. The port it listens on, or nil when it could not.
    func start() async -> UInt16? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.starting = continuation
                self.open()
            }
        }
    }

    /// `decide` is given where each request was sent, such as `/auth/callback?code=…`, and says
    /// whether it was the sign-in's answer.
    func accept(_ decide: @escaping @Sendable (String) -> Bool) {
        queue.async { self.decide = decide }
    }

    /// Listens again if the system stopped it.
    func resume() {
        queue.async { if !self.ready { self.reopen() } }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.decide = nil
            self.close()
            self.started(nil)
        }
    }

    private func open() {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.acceptLocalOnly = true
        // This device's own address, which nothing outside it can reach.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port ?? .any)
        guard !stopped, let listener = try? NWListener(using: parameters) else { return started(nil) }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.ready = true
                self.port = self.listener?.port ?? self.port
                self.started(self.port?.rawValue)
            case .failed, .waiting:
                self.reopen()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
    }

    private func close() {
        ready = false
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
    }

    private func reopen() {
        close()
        guard !stopped, reopened < 5 else { return started(nil) }
        reopened += 1
        // A moment for the system to let go of the port.
        queue.asyncAfter(deadline: .now() + 0.2) { if !self.stopped, self.listener == nil { self.open() } }
    }

    private func started(_ port: UInt16?) {
        starting?.resume(returning: port)
        starting = nil
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, received: Data())
        // A connection that says nothing is not kept open.
        queue.asyncAfter(deadline: .now() + 10) { connection.cancel() }
    }

    private func read(_ connection: NWConnection, received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            guard let self else { return connection.cancel() }
            let request = received + (data ?? Data())
            if !ChatGPTCallback.hasFirstLine(request), request.count <= ChatGPTCallback.largestRequest, !complete, error == nil {
                return self.read(connection, received: request)
            }
            let accepted = ChatGPTCallback.target(of: request).map { self.decide?($0) ?? false } ?? false
            connection.send(content: ChatGPTCallback.response(accepted: accepted), contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

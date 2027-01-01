import Foundation
import Security
import TalkMateCore

/// AI Text Cleanup with the plan of the ChatGPT account the user signed in to (`ChatGPTPlan`).
/// The user signs in from TalkMate, in the system browser. What that gives is kept in the Keychain
/// TalkMate and its keyboard share through the App Group, readable only on this device after its
/// first unlock, and is never synced, backed up to another device, logged or handed to the
/// screens. The keyboard reads it to clean a dictation, and renews it when it is about to end,
/// since a dictation may come long after TalkMate was last open.
enum ChatGPT {
    /// Whether this build offers the connection at all (`CHATGPT_SIGN_IN` in `Project.xcconfig`).
    /// Without it nothing here is shown, read or sent.
    static let offered = (Bundle.main.object(forInfoDictionaryKey: "TalkMateChatGPTSignIn") as? String)?.uppercased() == "YES"

    // MARK: The session

    /// One thing kept in the Keychain. `shared` is readable by the keyboard too; anything else is
    /// TalkMate's alone.
    struct Item {
        let account: String
        var shared = false

        private var query: [String: Any] {
            var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.talkmate.app",
                                        kSecAttrAccount as String: account]
            if shared, let group = SharedContainer.identifier { query[kSecAttrAccessGroup as String] = group }
            return query
        }

        func read() -> Data? {
            var result: CFTypeRef?
            let query = query.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { first, _ in first }
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
            return result as? Data
        }

        /// False when it could not be kept. What was there before then stays.
        @discardableResult
        func write(_ data: Data, allowInsert: Bool = true) -> Bool {
            let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            guard status == errSecItemNotFound, allowInsert else { return status == errSecSuccess }
            var attributes = query
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
        }

        func remove() { SecItemDelete(query as CFDictionary) }
    }

    private static let sessionItem = Item(account: "chatgpt.session", shared: true)

    /// The tokens, or nil when this device is not signed in.
    static var session: ChatGPTSession? {
        guard offered, let data = sessionItem.read() else { return nil }
        return try? JSONDecoder().decode(ChatGPTSession.self, from: data)
    }

    /// Keeps `session` in place of the one before, or ends it with nil. False when it could not be kept.
    @discardableResult
    static func keep(_ session: ChatGPTSession?, signingIn: Bool = false) -> Bool {
        defer { NotificationCenter.default.post(name: APIKeys.changed, object: nil) }
        guard let session else {
            sessionItem.remove()
            return true
        }
        guard let data = try? JSONEncoder().encode(session) else { return false }
        // A renewal cannot recreate a Keychain item that Disconnect removed.
        return sessionItem.write(data, allowInsert: signingIn)
    }

    /// Whether a dictation can be cleaned with the plan now.
    static var connected: Bool { session != nil }

    // MARK: Models

    /// The account's models as TalkMate last read them, for the picker and the keyboard.
    static var models: APIModels? { ChatGPTModels.load(from: KeyboardPreferences.store)?.models }

    /// The model a dictation is cleaned with: the chosen one while the account still lists it,
    /// else its standard one. Before the list was ever read it is the model TalkMate uses with an
    /// OpenAI key.
    static func model(_ choice: PersonalAPIChoice) -> APIModel {
        models?.model(choice.chatGPTModel) ?? CloudModels.current(.openai).standard
    }

    // MARK: Failures

    private static let failureKey = "chatgpt.lastFailure"
    private static let lostSessionKey = "chatgpt.needsSignIn"
    static var needsSignIn: Bool {
        KeyboardPreferences.store?.bool(forKey: lostSessionKey) == true || lastFailure == .signIn
    }
    private static let pauseKey = "chatgpt.pausedUntil"

    /// Why the last cleanup with the plan failed, for Settings. Cleared by the next success.
    static var lastFailure: ChatGPTFailure? {
        get { KeyboardPreferences.store?.string(forKey: failureKey).flatMap(ChatGPTFailure.init(rawValue:)) }
        set { KeyboardPreferences.store?.set(newValue?.rawValue, forKey: failureKey) }
    }

    /// Until when the plan is not asked, after it said the limit is reached. Dictations until
    /// then are cleaned on this device without waiting for the same refusal.
    static var pausedUntil: Date? {
        get { KeyboardPreferences.store?.object(forKey: pauseKey) as? Date }
        set { KeyboardPreferences.store?.set(newValue, forKey: pauseKey) }
    }

    /// Forgets what the last failure left, such as after signing in.
    static func clearFailure() {
        KeyboardPreferences.store?.removeObject(forKey: lostSessionKey)
        if lastFailure != nil { lastFailure = nil }
        if pausedUntil != nil { pausedUntil = nil }
    }

    private static func note(_ failure: ChatGPTFailure) {
        lastFailure = failure
        pausedUntil = failure.pause.map { Date().addingTimeInterval($0) }
    }

    // MARK: Cleanup

    /// One process at a time renews the session: a refresh token works once, so two renewals at
    /// the same moment would end it. The lock is a folder in the App Group, which only one of
    /// them can make. One left behind by a process that was stopped is taken over.
    static func exclusively(_ work: () throws -> Void) throws {
        guard let root = try? SharedContainer.root() else { throw ChatGPTFailure.unavailable }
        let lock = root.appendingPathComponent("chatgpt-renewal.lock", isDirectory: true)
        let files = FileManager.default
        let patience = Date().addingTimeInterval(8)
        while (try? files.createDirectory(at: lock, withIntermediateDirectories: false)) == nil {
            let made = (try? files.attributesOfItem(atPath: lock.path))?[.creationDate] as? Date
            if let made, Date().timeIntervalSince(made) > 30 {
                guard Date() < patience else { throw ChatGPTFailure.unavailable }
                do { try files.removeItem(at: lock) } catch { throw ChatGPTFailure.unavailable }
                continue
            }
            guard Date() < patience else { throw ChatGPTFailure.unavailable }
            Thread.sleep(forTimeInterval: 0.05)
        }
        defer { try? files.removeItem(at: lock) }
        try work()
    }

    /// The plan over this device's network and Keychain. Requests go through `calls`, which a
    /// cancelled dictation ends; a renewal has its own, which it does not.
    static func client(_ calls: BlockingRequests) -> ChatGPTClient {
        ChatGPTClient(send: { try calls.send(PersonalAPI.urlRequest($0)) },
                      renew: { try BlockingRequests(deadline: Date().addingTimeInterval(15)).send(PersonalAPI.urlRequest($0)) },
                      load: { ChatGPT.session },
                      save: { session in
                          // Renewal can end during a model refresh or after cancellation.
                          // Only a new sign-in or explicit disconnect releases the account.
                          if session == nil { KeyboardPreferences.store?.set(true, forKey: lostSessionKey) }
                          _ = ChatGPT.keep(session)
                      },
                      exclusively: ChatGPT.exclusively)
    }

    /// AI Text Cleanup with the plan, under TalkMate's own rules (`core/`). Only the text and the
    /// lines around the cursor that cleanup works from are sent, never a recording. A failure is
    /// thrown, and the caller cleans on this device instead: nothing else paid is asked.
    static func generate(_ raw: String, task: PersonalAPI.TextTask,
                         models: [APIModel]) async throws -> (String, CleanupOutcome) {
        if let until = pausedUntil {
            guard until <= Date() else { throw lastFailure ?? ChatGPTFailure.usageLimit }
            pausedUntil = nil
        }
        do {
            let cleaned = try await PersonalAPI.turns(raw, task: task) { calls, instructions, input in
                let reply = try ChatGPT.client(calls).respond(models: models, instructions: instructions, input: input)
                SharedContainer.record(.cleanup(provider: ChatGPTPlan.provider, model: reply.model, reported: reply.usage,
                                                instructions: instructions, input: input, output: reply.text))
                return reply.text
            }
            try Task.checkCancellation()
            if lastFailure != nil { lastFailure = nil }
            return cleaned
        } catch {
            try Task.checkCancellation()
            if !(error is CancellationError) {
                note(error as? ChatGPTFailure ?? ((error as? APIFailure) == .timedOut ? .timedOut : .failed))
            }
            throw error
        }
    }
}

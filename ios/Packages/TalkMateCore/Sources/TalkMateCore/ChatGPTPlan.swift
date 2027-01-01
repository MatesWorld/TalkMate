import CryptoKit
import Foundation
import Security

// ChatGPT plan: AI Text Cleanup with the plan of the ChatGPT account the user signs in to, in
// place of an API key. It is OpenAI's "ChatGPT plan usage" for apps that run on the user's own
// device (https://developers.openai.com/siwc/token-sharing-open-source): the user registers
// TalkMate as an app of theirs while signing in, OpenAI issues a client ID for that account, and
// the access token it grants pays for Responses API requests from the plan. There is no client
// secret and no key of TalkMate's. Text only: a recording never goes this way.
//
// Everything here is that interface as data, with no network or storage, so it can be tested.
// `ChatGPTClient` runs it over whatever sends the requests and keeps the session.

public enum ChatGPTPlan {
    public static let issuer = "https://auth.openai.com"
    static let authorize = "https://auth.openai.com/api/accounts/authorize"
    static let token = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    /// Asks for the keys OpenAI signs ID tokens with.
    public static let keySet = document("https://auth.openai.com/.well-known/jwks.json")
    /// Asks for the document that names the address that ends a session (`revocation_endpoint`).
    public static let discovery = document("https://auth.openai.com/.well-known/openid-configuration")
    static let resource = "https://api.openai.com/v1"
    static let responses = URL(string: "https://api.openai.com/v1/responses")!
    static let modelList = URL(string: "https://api.openai.com/v1/models")!
    /// Where the user sees and limits what TalkMate uses of their plan.
    public static let usagePage = URL(string: "https://chatgpt.com/settings/usage")!

    /// Asks OpenAI to register a new client for the account that signs in. Never saved or used
    /// for anything else: the callback brings the client ID that is.
    static let registration = "dynamic_agent_client"
    /// What the user sees TalkMate named as while they approve it.
    static let agentName = "TalkMate"
    /// Who the user is, then the three that let their plan pay for requests.
    static let scopes = ["openid", "profile", "email", "offline_access", "resource.invoke", planScope]
    static let planScope = "chatgpt.tokens.use.direct"

    /// The name Usage keeps these requests under, as ServeMate names the same plan.
    public static let provider = "chatgpt"
    /// What Settings and the logs call it.
    public static let name = "ChatGPT subscription"

    /// A new name for this installation, kept for as long as it lasts and sent with every
    /// sign-in. It says nothing about the user or the device.
    public static func newHostID() -> String { "urn:uuid:\(UUID().uuidString.lowercased())" }

    /// `count` bytes nobody can guess.
    public static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// The account's models, for the picker. It sends none of the person's words.
    public static func models(token: String) -> APIRequest {
        APIRequest(url: modelList, headers: ["Authorization": "Bearer \(token)"], body: Data(), timeout: 10, method: "GET")
    }

    /// The models the account lists for a picker, in OpenAI's order.
    public static func models(status: Int, body: Data) throws -> [APIModel] {
        if let rejection = ChatGPTReply.rejection(status: status, body: body) { throw rejection }
        guard let reply = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let listed = reply["models"] as? [[String: Any]] else { throw ChatGPTRejection(.failed) }
        return listed.filter { $0["visibility"] as? String == "list" }.prefix(64).compactMap { model -> APIModel? in
            guard let slug = model["slug"] as? String, (1...128).contains(slug.utf8.count) else { return nil }
            let name = (model["display_name"] as? String).flatMap { (1...128).contains($0.utf8.count) ? $0 : nil }
            return APIModel(slug, name ?? slug, fast: model["fast"] as? Bool ?? false)
        }
    }

    /// One AI Text Cleanup turn, as this route takes it: nothing stored, the answer as a stream,
    /// the input as a list, and none of the fields it refuses.
    static func cleanup(model: String, instructions: String, input: String, token: String, reasoning: Bool, fast: Bool = false) -> APIRequest {
        var body: [String: Any] = ["model": model, "instructions": instructions,
                                   "input": [["role": "user", "content": input]], "store": false, "stream": true]
        if fast { body["service_tier"] = "fast" }
        if reasoning { body["reasoning"] = ["effort": "low"] }
        return APIRequest(url: responses,
                          headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json", "Accept": "text/event-stream"],
                          body: (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data(), timeout: 55)
    }

    /// One of OpenAI's public documents. The request names nobody.
    private static func document(_ address: String) -> APIRequest {
        APIRequest(url: URL(string: address)!, headers: ["Accept": "application/json"], body: Data(), timeout: 10, method: "GET")
    }

    static func query(_ fields: [(String, String)]) -> String {
        fields.map { "\(escaped($0.0))=\(escaped($0.1))" }.joined(separator: "&")
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func escaped(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    static func formRequest(_ url: URL, _ fields: [(String, String)]) -> APIRequest {
        APIRequest(url: url, headers: ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"],
                   body: Data(query(fields).utf8), timeout: 10)
    }
}

extension Data {
    /// Base64 as tokens and PKCE write it: `-` and `_`, no padding.
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL text: String) {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
}

// MARK: Failures

/// Why the ChatGPT plan did not clean a dictation. None is retried with a paid provider: this
/// device's own model cleans instead, and the words the user spoke are kept.
public enum ChatGPTFailure: String, Error, Equatable, Sendable {
    /// The session ended, was revoked, or was not accepted. Only signing in again helps.
    case signIn
    /// The account, its workspace or its plan may not be used this way.
    case notEligible
    /// The plan's limit, or the limit the user set for TalkMate, is reached.
    case usageLimit
    /// OpenAI could not check the plan just now.
    case unavailable
    /// A rule of OpenAI's, such as where the request came from, refused it.
    case notAllowed
    case timedOut
    case failed

    /// What Settings says after the last request failed.
    public var message: String {
        switch self {
        case .signIn: "ChatGPT needs you to sign in again."
        case .notEligible: "This ChatGPT account can’t use its subscription in TalkMate."
        case .usageLimit: "Usage limit reached. Review your subscription or TalkMate’s limit in ChatGPT settings."
        case .unavailable: "ChatGPT couldn’t check your subscription. Try again later."
        case .notAllowed: "ChatGPT didn’t allow this request."
        case .timedOut: "ChatGPT took too long to answer."
        case .failed: "ChatGPT did not answer as expected."
        }
    }

    /// How long nothing more is asked of the plan after this failure: asking again at once would
    /// only make each dictation wait for the same refusal.
    public var pause: TimeInterval? {
        switch self {
        case .usageLimit: 15 * 60
        case .notEligible, .notAllowed: 60 * 60
        case .unavailable: 3 * 60
        default: nil
        }
    }
}

/// OpenAI's refusal of one request, and what can be done about it within the same cleanup.
public struct ChatGPTRejection: Error, Equatable, Sendable {
    public let failure: ChatGPTFailure
    /// The token was not accepted, so a renewed one is worth one more try.
    let unauthorized: Bool
    /// What the request named that this route does not take.
    let unsupported: String?

    init(_ failure: ChatGPTFailure, unauthorized: Bool = false, unsupported: String? = nil) {
        (self.failure, self.unauthorized, self.unsupported) = (failure, unauthorized, unsupported)
    }
}

/// Reads what the Responses API answered on this route.
public enum ChatGPTReply {
    /// Why a request was refused before any answer, or nil when it was not. A refusal here does
    /// not always have the API's `error` object, so the status decides when there is no code.
    static func rejection(status: Int, body: Data) -> ChatGPTRejection? {
        guard !(200..<300).contains(status) else { return nil }
        let error = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["error"] as? [String: Any]
        return rejection(code: error?["code"] as? String, param: error?["param"] as? String, status: status)
    }

    static func rejection(code: String?, param: String?, status: Int?) -> ChatGPTRejection {
        switch code {
        case "model_not_found", "model_not_available", "model_unavailable", "unsupported_model":
            if status == nil || status == 400 || status == 403 || status == 404 || status == 503 {
                return .init(.failed, unsupported: "model")
            }
        case "subscription_sharing_user_not_eligible": return .init(.notEligible)
        case "subscription_sharing_usage_limit_exceeded": return .init(.usageLimit)
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable": return .init(.unavailable)
        case "subscription_sharing_unsupported_capability": return .init(.failed, unsupported: param ?? "")
        case "subscription_sharing_route_not_supported", "chatpass_v2_scope_not_authorized",
             "chatpass_v2_invalid_authorization_context": return .init(.notAllowed)
        case "subscription_sharing_invalid_user": return .init(.signIn, unauthorized: true)
        default: break
        }
        switch status {
        case 400: return .init(.failed, unsupported: param)
        case 401: return .init(.signIn, unauthorized: true)
        case 403: return .init(.notAllowed)
        case 408, 504: return .init(.timedOut)
        case 429, 503: return .init(.unavailable)
        default: return .init(.failed)
        }
    }

    /// The answer's text once the stream says it completed, and what it counted. A stream that
    /// fails, stops short or ends without `response.completed` is no answer. Only the answer's
    /// text is kept: a model's thinking never is.
    static func text(status: Int, body: Data) throws -> (text: String, usage: CloudTokens?) {
        if let rejection = rejection(status: status, body: body) { throw rejection }
        var written = ""
        // SSE uses CR/LF delimiters. A Unicode line separator can be part of the answer.
        for line in String(decoding: body, as: UTF8.self).split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            guard line.hasPrefix("data:"),
                  let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] else { continue }
            switch event["type"] as? String {
            case "response.output_text.delta":
                written += event["delta"] as? String ?? ""
            case "response.completed":
                let response = event["response"] as? [String: Any] ?? [:]
                let text = whole(response) ?? written
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ChatGPTRejection(.failed) }
                return (text, CloudTokens.reported(.openai, reply: response))
            case "response.failed":
                guard written.isEmpty else { throw ChatGPTRejection(.failed) }
                let error = (event["response"] as? [String: Any])?["error"] as? [String: Any]
                throw rejection(code: error?["code"] as? String, param: error?["param"] as? String, status: nil)
            case "response.incomplete":
                throw ChatGPTRejection(.failed)
            case "error":
                guard written.isEmpty else { throw ChatGPTRejection(.failed) }
                let error = event["error"] as? [String: Any] ?? event
                throw rejection(code: error["code"] as? String, param: error["param"] as? String, status: nil)
            default:
                continue
            }
        }
        throw ChatGPTRejection(.failed)
    }

    /// The finished answer as the last event repeats it, when it does.
    private static func whole(_ response: [String: Any]) -> String? {
        guard let output = response["output"] as? [[String: Any]] else { return nil }
        let text = output.filter { $0["type"] as? String == "message" }
            .flatMap { $0["content"] as? [[String: Any]] ?? [] }
            .filter { $0["type"] as? String == "output_text" }
            .compactMap { $0["text"] as? String }
            .joined()
        return text.isEmpty ? nil : text
    }
}

// MARK: The session

/// What lets this device use the plan: the client OpenAI issued for the account, and its tokens.
/// Kept in the Keychain only. Printing one shows none of it.
public struct ChatGPTSession: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let clientID: String
    public let accessToken: String
    /// Each renewal replaces it, and the old one then stops working.
    let refreshToken: String
    public let expiresAt: Date
    /// OpenAI's word on when a renewal is first welcome, when it gives one.
    let earliestRenewal: Date?
    let scopes: [String]

    public var description: String { "ChatGPTSession" }
    public var debugDescription: String { description }

    /// How long before the access token ends a renewal is asked for.
    static let renewalMargin: TimeInterval = 5 * 60

    /// Whether the access token is renewed before the next request.
    public func needsRenewal(at now: Date) -> Bool {
        let due = expiresAt.addingTimeInterval(-Self.renewalMargin)
        return now >= max(due, min(earliestRenewal ?? due, expiresAt))
    }

    /// Whether the access token has ended.
    func hasEnded(at now: Date) -> Bool { now >= expiresAt }

    /// Asks for new tokens. No scope is named, which keeps what was granted.
    var renewal: APIRequest {
        ChatGPTPlan.formRequest(ChatGPTPlan.token, [("grant_type", "refresh_token"), ("client_id", clientID),
                                                    ("refresh_token", refreshToken), ("resource", ChatGPTPlan.resource)])
    }

    /// Ends the session at OpenAI, at the address its discovery document names. Nil unless that
    /// address is OpenAI's own.
    public func revocation(discovery: Data) -> APIRequest? {
        guard let document = (try? JSONSerialization.jsonObject(with: discovery)) as? [String: Any],
              let address = document["revocation_endpoint"] as? String, let url = URL(string: address),
              url.scheme == "https", url.host() == URL(string: ChatGPTPlan.issuer)?.host() else { return nil }
        return ChatGPTPlan.formRequest(url, [("token", refreshToken), ("token_type_hint", "refresh_token"), ("client_id", clientID)])
    }

    /// The session a token answer makes for `clientID`, with the ID token it came with. `renewing`
    /// keeps what a renewal's answer may leave out.
    static func read(status: Int, body: Data, clientID: String, renewing: ChatGPTSession? = nil,
                     now: Date) throws -> (session: ChatGPTSession, idToken: String?) {
        let reply = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        guard status == 200 else {
            let error = reply["error"]
            let code = error as? String ?? (error as? [String: Any])?["code"] as? String ?? reply["code"] as? String
            throw TokenRefusal(code: code, status: status)
        }
        guard let access = reply["access_token"] as? String, !access.isEmpty,
              (reply["token_type"] as? String)?.lowercased() == "bearer",
              let seconds = (reply["expires_in"] as? NSNumber)?.doubleValue, seconds > 0,
              let refresh = reply["refresh_token"] as? String ?? renewing?.refreshToken, !refresh.isEmpty else {
            throw TokenRefusal(code: nil, status: status)
        }
        let scopes = (reply["scope"] as? String)?.split(separator: " ").map(String.init) ?? renewing?.scopes ?? []
        return (ChatGPTSession(clientID: clientID, accessToken: access, refreshToken: refresh,
                               expiresAt: now.addingTimeInterval(seconds), earliestRenewal: date(reply["earliest_refresh_at"]),
                               scopes: scopes), reply["id_token"] as? String)
    }

    /// Whether the user let their plan be used. A sign-in alone does not.
    var usesPlan: Bool { scopes.contains(ChatGPTPlan.planScope) }

    private static func date(_ value: Any?) -> Date? {
        if let seconds = (value as? NSNumber)?.doubleValue, seconds > 0 { return Date(timeIntervalSince1970: seconds) }
        return (value as? String).flatMap { try? Date($0, strategy: .iso8601) }
    }
}

/// The token address said no.
struct TokenRefusal: Error, Equatable {
    let code: String?
    let status: Int

    /// The refresh token will never work again, so only signing in helps. Anything else, such
    /// as a server that is down, leaves the session as it is.
    var endsSession: Bool {
        ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated",
         "refresh_token_reused", "invalid_client"].contains(code ?? "")
    }
}

/// Cleans with the plan over `send`, keeping the session with `load` and `save`. Each call waits
/// for its answer, as the cleanup rules run a model turn. The app and the keyboard both renew
/// the one session, so `exclusively` lets one of them at a time.
public struct ChatGPTClient {
    /// Sends one request and waits. It throws when no answer came.
    public var send: (APIRequest) throws -> (Data, Int)
    /// Sends a renewal and waits. Its answer holds the only copy of the next refresh token, so
    /// this one is not given up when the dictation is: an answer nobody read would end the session.
    public var renew: (APIRequest) throws -> (Data, Int)
    public var load: () -> ChatGPTSession?
    /// Nil ends the session on this device.
    public var save: (ChatGPTSession?) -> Void
    /// Runs its work while no other process does the same.
    public var exclusively: (() throws -> Void) throws -> Void
    public var now: () -> Date

    public init(send: @escaping (APIRequest) throws -> (Data, Int), renew: ((APIRequest) throws -> (Data, Int))? = nil,
                load: @escaping () -> ChatGPTSession?, save: @escaping (ChatGPTSession?) -> Void,
                exclusively: @escaping (() throws -> Void) throws -> Void, now: @escaping () -> Date = { Date() }) {
        (self.send, self.renew, self.load, self.save) = (send, renew ?? send, load, save)
        (self.exclusively, self.now) = (exclusively, now)
    }

    /// A session whose access token works now, renewed first when it is about to end. `refused`
    /// is a session OpenAI just turned down, which is renewed whatever its age.
    public func session(inPlaceOf refused: ChatGPTSession? = nil) throws -> ChatGPTSession {
        guard let saved = load(), saved.usesPlan else { throw ChatGPTFailure.signIn }
        // Never retry an earlier dictation with a different account's plan.
        if let refused, refused.clientID != saved.clientID { throw CancellationError() }
        if refused == nil, !saved.needsRenewal(at: now()) { return saved }
        var result: Result<ChatGPTSession, any Error> = .failure(ChatGPTFailure.unavailable)
        try exclusively {
            // The other process may have renewed it, or ended it, while this one waited.
            guard let current = load() else {
                result = .failure(ChatGPTFailure.signIn)
                return
            }
            guard current.clientID == saved.clientID, current.usesPlan else { throw CancellationError() }
            if current.accessToken != (refused ?? saved).accessToken, !current.needsRenewal(at: now()) {
                result = .success(current)
                return
            }
            result = Result { try renewal(of: current, required: refused != nil) }
        }
        return try result.get()
    }

    private func renewal(of current: ChatGPTSession, required: Bool) throws -> ChatGPTSession {
        // A token that still works is used when its renewal could not be asked for or decided.
        let fallback = required || current.hasEnded(at: now()) ? nil : current
        let answer: (Data, Int)
        do { answer = try renew(current.renewal) } catch {
            if error is CancellationError { throw error }
            guard load() == current else { throw CancellationError() }
            if let fallback { return fallback }
            throw ChatGPTFailure.unavailable
        }
        // Disconnect can happen while the keyboard is waiting for a reply.
        // An old response must neither restore nor clear a later session.
        guard load() == current else { throw CancellationError() }
        let session: ChatGPTSession
        do {
            session = try ChatGPTSession.read(status: answer.1, body: answer.0, clientID: current.clientID, renewing: current, now: now()).session
        } catch {
            if (error as? TokenRefusal)?.endsSession == true {
                save(nil)
                throw ChatGPTFailure.signIn
            }
            if let fallback { return fallback }
            throw ChatGPTFailure.unavailable
        }
        guard session.usesPlan else {
            save(nil)
            throw ChatGPTFailure.signIn
        }
        save(session)
        guard load()?.accessToken == session.accessToken else { throw ChatGPTFailure.unavailable }
        return session
    }

    public func respond(model: String, instructions: String, input: String) throws -> (text: String, usage: CloudTokens?) {
        let reply = try respond(models: [APIModel(model, model)], instructions: instructions, input: input)
        return (reply.text, reply.usage)
    }

    /// Retry only an explicit refusal of a model or parameter, never a lost reply.
    public func respond(models: [APIModel], instructions: String, input: String) throws -> (model: String, text: String, usage: CloudTokens?) {
        guard var model = models.first else { throw ChatGPTFailure.failed }
        var alternative = models.dropFirst().first
        var fast = model.fast
        var current = try session()
        var (reasoning, renewed) = (true, false)
        while true {
            let (body, status) = try send(ChatGPTPlan.cleanup(model: model.id, instructions: instructions, input: input,
                                                              token: current.accessToken, reasoning: reasoning, fast: fast))
            do {
                let reply = try ChatGPTReply.text(status: status, body: body)
                return (model.id, reply.text, reply.usage)
            } catch let rejection as ChatGPTRejection {
                if rejection.unauthorized, !renewed {
                    renewed = true
                    current = try session(inPlaceOf: current)
                } else if fast, rejection.unsupported == "service_tier" {
                    fast = false
                } else if rejection.unsupported == "model", let next = alternative {
                    model = next
                    fast = next.fast
                    alternative = nil
                } else if reasoning, rejection.unsupported?.hasPrefix("reasoning") == true {
                    reasoning = false
                } else if rejection.unauthorized {
                    // The token endpoint just renewed the grant. A second refusal of
                    // this request doesn't establish revocation of the whole session.
                    throw ChatGPTFailure.notAllowed
                } else {
                    throw rejection.failure
                }
            }
        }
    }

    /// The account's models, for the picker.
    public func models() throws -> [APIModel] {
        let current = try session()
        let (body, status) = try send(ChatGPTPlan.models(token: current.accessToken))
        do { return try ChatGPTPlan.models(status: status, body: body) } catch let rejection as ChatGPTRejection { throw rejection.failure }
    }
}

// MARK: Models

/// The account's models as the app last read them, kept so the keyboard knows which to ask for.
/// Names only: nothing here is secret.
public struct ChatGPTModels: Codable, Equatable, Sendable {
    public static let key = "chatgpt.models"

    private let saved: [APIModel]

    public init(_ models: [APIModel]) { saved = models }

    /// In OpenAI's order. The one used until the user chooses is the model TalkMate uses with
    /// an OpenAI key, when the account has it, and the first otherwise.
    public var models: APIModels? {
        APIModels(saved, standard: CloudModels.current(.openai).standard.id)
    }

    public static func load(from store: UserDefaults?) -> ChatGPTModels? {
        store?.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    public func save(to store: UserDefaults?) {
        store?.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }
}

// MARK: Signing in

/// Why a sign-in ended without a connection. Nothing is saved or changed by one that fails.
public enum ChatGPTSignInFailure: Error, Equatable, Sendable {
    /// The user closed the browser.
    case cancelled
    /// The user said no at OpenAI.
    case declined
    /// The user signed in but did not let their plan be used.
    case planNotAllowed
    /// Another account than the one this device was connected to, whose client it signed in with.
    case otherAccount
    /// OpenAI could not be reached.
    case offline
    case failed

    /// What the sheet says. Nil for a sign-in the user ended, which needs no words.
    public var message: String? {
        switch self {
        case .cancelled: nil
        case .declined: "ChatGPT wasn’t connected."
        case .planNotAllowed: "TalkMate needs your permission to use your ChatGPT subscription. Try again and allow it."
        case .otherAccount: "That’s a different ChatGPT account from the one connected before. To connect it, choose Use a different account."
        case .offline: "Couldn’t reach ChatGPT. Check your connection and try again."
        case .failed: "Couldn’t connect ChatGPT. Try again."
        }
    }
}

/// Who signed in, from an ID token that passed every check. Only what TalkMate needs: the
/// account's own ID, to tell the same account by, and the address the user knows it by.
public struct ChatGPTIdentity: Codable, Equatable, Sendable {
    public let subject: String
    public let email: String?

    public init(subject: String, email: String?) { (self.subject, self.email) = (subject, email) }
}

/// One sign-in, from the browser's address to the session. Its `state`, nonce and PKCE secret
/// are made new each time and never leave this device, except as OpenAI's flow sends them.
public struct ChatGPTSignIn: Sendable {
    /// The path OpenAI sends the browser back to on this device, the same from the first sign-in on.
    public static let callbackPath = "/auth/callback"

    let state: String
    let nonce: String
    private let verifier: String
    /// Exactly what is sent with the sign-in and again with its code.
    let redirect: String
    /// The client OpenAI issued for the account that signs in again. Nil registers a new one.
    let clientID: String?
    let hostID: String

    /// `port` is where this device listens for the browser, on its own address only.
    public init(port: UInt16, hostID: String, clientID: String? = nil, random: (Int) -> Data = ChatGPTPlan.randomBytes) {
        state = random(32).base64URL
        nonce = random(32).base64URL
        verifier = random(32).base64URL
        redirect = "http://127.0.0.1:\(port)\(Self.callbackPath)"
        (self.clientID, self.hostID) = (clientID, hostID)
    }

    /// Where the system browser starts. It carries no token.
    public var address: URL {
        var fields = [("client_id", clientID ?? ChatGPTPlan.registration)]
        // The name is for a new registration only.
        if clientID == nil { fields.append(("agent_name_hint", ChatGPTPlan.agentName)) }
        fields += [("ext_agent_host_id", hostID), ("response_type", "code"), ("redirect_uri", redirect),
                   ("scope", ChatGPTPlan.scopes.joined(separator: " ")), ("resource", ChatGPTPlan.resource),
                   ("state", state), ("nonce", nonce), ("code_challenge_method", "S256"),
                   ("code_challenge", Data(SHA256.hash(data: Data(verifier.utf8))).base64URL)]
        return URL(string: "\(ChatGPTPlan.authorize)?\(ChatGPTPlan.query(fields))")!
    }

    /// What the browser brought back: the code, and the client it is for.
    public struct Grant: Equatable, Sendable {
        let code: String
        public let clientID: String
    }

    /// Reads the request the browser made to this device, such as `/auth/callback?code=…`. Nil
    /// for one that is not this sign-in's answer, which is ignored: anything on the device can
    /// knock on the port. A refusal throws `ChatGPTSignInFailure`, as `session` does.
    public func grant(from target: String) throws -> Grant? {
        guard let parts = URLComponents(string: "http://127.0.0.1\(target)"), parts.path == Self.callbackPath,
              let items = parts.queryItems else { return nil }
        var fields: [String: String] = [:]
        for item in items {
            // A field given twice could be read two ways.
            guard fields.updateValue(item.value ?? "", forKey: item.name) == nil else { return nil }
        }
        guard fields["state"] == state else { return nil }
        if let error = fields["error"] { throw error == "access_denied" ? ChatGPTSignInFailure.declined : .failed }
        guard let code = fields["code"], !code.isEmpty else { throw ChatGPTSignInFailure.failed }
        let issued = fields["client_id"].flatMap { $0.isEmpty ? nil : $0 }
        if let clientID {
            // The callback may leave it out, but never names another client.
            guard issued == nil || issued == clientID else { throw ChatGPTSignInFailure.failed }
            return Grant(code: code, clientID: clientID)
        }
        guard let issued, issued != ChatGPTPlan.registration else { throw ChatGPTSignInFailure.failed }
        return Grant(code: code, clientID: issued)
    }

    /// Trades the code for tokens. No secret is sent: the PKCE secret proves who asked.
    public func exchange(_ grant: Grant) -> APIRequest {
        ChatGPTPlan.formRequest(ChatGPTPlan.token, [("grant_type", "authorization_code"), ("client_id", grant.clientID),
                                                    ("code", grant.code), ("code_verifier", verifier),
                                                    ("redirect_uri", redirect), ("resource", ChatGPTPlan.resource)])
    }

    /// The session and who it is for, from the token answer, once the ID token's signature and
    /// claims are right and the user let their plan be used. `keys` is OpenAI's key set
    /// (`ChatGPTPlan.keySet`). `account` is the account this device was connected to, which a
    /// sign-in with its client must be for.
    public func session(for grant: Grant, status: Int, body: Data, keys: Data, account: ChatGPTIdentity? = nil,
                        now: Date = Date()) throws -> (session: ChatGPTSession, identity: ChatGPTIdentity) {
        guard let read = try? ChatGPTSession.read(status: status, body: body, clientID: grant.clientID, now: now),
              let idToken = read.idToken else { throw ChatGPTSignInFailure.failed }
        let identity = try ChatGPTIDToken.identity(idToken, keys: keys, clientID: grant.clientID, nonce: nonce, now: now)
        if let account, account.subject != identity.subject { throw ChatGPTSignInFailure.otherAccount }
        guard read.session.usesPlan else { throw ChatGPTSignInFailure.planNotAllowed }
        return (read.session, identity)
    }
}

/// Checks an ID token before anything in it is believed: OpenAI's signature, that it was made
/// for this client and this sign-in, and that it has not ended.
enum ChatGPTIDToken {
    static func identity(_ token: String, keys: Data, clientID: String, nonce: String,
                         now: Date) throws -> ChatGPTIdentity {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let header = object(parts[0]), let claims = object(parts[1]),
              let signature = Data(base64URL: String(parts[2])),
              header["alg"] as? String == "RS256", let keyID = header["kid"] as? String, !keyID.isEmpty,
              let signer = signingKey(keyID, in: keys),
              SecKeyVerifySignature(signer, .rsaSignatureMessagePKCS1v15SHA256, Data("\(parts[0]).\(parts[1])".utf8) as CFData,
                                    signature as CFData, nil) else { throw ChatGPTSignInFailure.failed }
        let audience = claims["aud"] as? [String] ?? (claims["aud"] as? String).map { [$0] } ?? []
        guard claims["iss"] as? String == ChatGPTPlan.issuer, audience.contains(clientID),
              let expires = (claims["exp"] as? NSNumber)?.doubleValue, now.timeIntervalSince1970 < expires + 5,
              claims["nonce"] as? String == nonce,
              let subject = claims["sub"] as? String, !subject.isEmpty else { throw ChatGPTSignInFailure.failed }
        return ChatGPTIdentity(subject: subject, email: (claims["email"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }

    private static func object(_ part: Substring) -> [String: Any]? {
        Data(base64URL: String(part)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    /// The RSA signing key named `id` in OpenAI's key set. A token never says where its key is.
    private static func signingKey(_ id: String, in keys: Data) -> SecKey? {
        guard let set = (try? JSONSerialization.jsonObject(with: keys)) as? [String: Any],
              let listed = set["keys"] as? [[String: Any]],
              let entry = listed.first(where: { $0["kid"] as? String == id }),
              entry["kty"] as? String == "RSA", (entry["alg"] as? String ?? "RS256") == "RS256",
              (entry["use"] as? String ?? "sig") == "sig",
              let modulus = (entry["n"] as? String).flatMap({ Data(base64URL: $0) }), modulus.drop(while: { $0 == 0 }).count >= 256,
              let exponent = (entry["e"] as? String).flatMap({ Data(base64URL: $0) }) else { return nil }
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        return SecKeyCreateWithData(der(sequence: der(integer: modulus) + der(integer: exponent)) as CFData,
                                    attributes as CFDictionary, nil)
    }

    /// An RSA public key as the system reads one: its two numbers in a sequence.
    private static func der(integer: Data) -> Data {
        var bytes = Data(integer.drop(while: { $0 == 0 }))
        // A first bit that is set would read as a minus sign.
        if bytes.first.map({ $0 & 0x80 != 0 }) ?? true { bytes.insert(0, at: 0) }
        return Data([0x02]) + length(bytes.count) + bytes
    }

    private static func der(sequence: Data) -> Data { Data([0x30]) + length(sequence.count) + sequence }

    private static func length(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        let bytes = withUnsafeBytes(of: UInt32(count).bigEndian) { Data($0) }.drop(while: { $0 == 0 })
        return Data([0x80 | UInt8(bytes.count)]) + bytes
    }
}

/// The few lines of HTTP this device speaks while it waits for the browser: it reads where the
/// browser was sent and answers with one small page. Nothing else is served.
public enum ChatGPTCallback {
    /// The longest request read. A browser's is far shorter.
    public static let largestRequest = 16 << 10

    /// Whether `request` has all of its first line, so `target` can read it.
    public static func hasFirstLine(_ request: Data) -> Bool { request.contains(0x0A) }

    /// Where a GET request was sent, such as `/auth/callback?code=…`. Nil for anything else.
    public static func target(of request: Data) -> String? {
        guard request.count <= largestRequest, let end = request.firstIndex(of: 0x0A) else { return nil }
        let line = String(decoding: request[request.startIndex..<end], as: UTF8.self).split(separator: " ", omittingEmptySubsequences: true)
        guard line.count == 3, line[0] == "GET", line[1].hasPrefix("/"), line[2].hasPrefix("HTTP/1.") else { return nil }
        return String(line[1])
    }

    /// The page the browser shows for the moment before TalkMate closes it, or a plain refusal
    /// for a request that was not the sign-in's answer. Neither is kept, and neither names
    /// another page, so the code in the address goes nowhere.
    public static func response(accepted: Bool) -> Data {
        let page = accepted
            ? "<!doctype html><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><title>TalkMate</title><p style=\"font: 17px -apple-system, sans-serif; text-align: center; margin-top: 30vh\">You can go back to TalkMate.</p>"
            : ""
        let head = [accepted ? "HTTP/1.1 200 OK" : "HTTP/1.1 404 Not Found", "Content-Type: text/html; charset=utf-8",
                    "Content-Length: \(page.utf8.count)", "Cache-Control: no-store", "Referrer-Policy: no-referrer",
                    "Connection: close", "", ""].joined(separator: "\r\n")
        return Data((head + page).utf8)
    }
}

import Foundation
import Testing
@testable import TalkMateCore

// AI Text Cleanup with the user's ChatGPT plan: the sign-in, the session and its renewal, and the
// requests, each against answers written here. Nothing in these tests reaches OpenAI.

private let now = Date(timeIntervalSince1970: ChatGPTFixtures.now)
private let host = "urn:uuid:11111111-2222-4333-8444-555555555555"
private let granted = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"

/// Bytes that count up with each call, so a sign-in's state, nonce and PKCE secret are known.
private func counted() -> (Int) -> Data {
    var next: UInt8 = 0
    return { count in
        next += 1
        return Data(repeating: next, count: count)
    }
}

func signIn(clientID: String? = nil) -> ChatGPTSignIn {
    ChatGPTSignIn(port: 49152, hostID: host, clientID: clientID, random: counted())
}

/// The fields of an address, read as a server reads them.
private func query(_ url: URL) -> [String: String] {
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    return Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
}

/// The fields of a form, read as a server reads them.
private func form(_ request: APIRequest) -> [String: String] {
    let pairs = String(decoding: request.body, as: UTF8.self).split(separator: "&").map { pair -> (String, String) in
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { String($0).removingPercentEncoding ?? "" }
        return (parts[0], parts.count > 1 ? parts[1] : "")
    }
    return Dictionary(pairs) { first, _ in first }
}

private func json(_ object: [String: Any]) -> Data {
    (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
}

/// What the token address answers a sign-in or a renewal with.
func tokens(access: String = "access-1", refresh: String? = "refresh-1", idToken: String? = nil, scope: String? = granted,
            type: String = "Bearer", seconds: Int = 3600) -> Data {
    var answer: [String: Any] = ["access_token": access, "token_type": type, "expires_in": seconds]
    if let refresh { answer["refresh_token"] = refresh }
    if let idToken { answer["id_token"] = idToken }
    if let scope { answer["scope"] = scope }
    return json(answer)
}

private func session(access: String = "access-1", refresh: String = "refresh-1", expiresIn seconds: TimeInterval = 3600,
                     earliestRenewal: Date? = nil) -> ChatGPTSession {
    ChatGPTSession(clientID: "client-123", accessToken: access, refreshToken: refresh, expiresAt: now.addingTimeInterval(seconds),
                   earliestRenewal: earliestRenewal, scopes: granted.split(separator: " ").map(String.init))
}

/// An answer's stream, one event to a line as the Responses API sends it.
private func stream(_ events: [[String: Any]]) -> Data {
    Data(events.map { event in
        "event: \(event["type"] as? String ?? "")\ndata: \(String(decoding: json(event), as: UTF8.self))\n\n"
    }.joined().utf8)
}

private func completed(_ text: String, input: Int = 40, output: Int = 9) -> Data {
    stream([
        ["type": "response.created", "response": ["id": "resp_1"]],
        ["type": "response.output_text.delta", "delta": text],
        ["type": "response.completed", "response": ["usage": ["input_tokens": input, "output_tokens": output]]],
    ])
}

private func refusal(_ code: String, param: String? = nil) -> Data {
    var error: [String: Any] = ["code": code, "message": "Refused."]
    if let param { error["param"] = param }
    return json(["error": error])
}

/// A stand-in for OpenAI and the Keychain: it answers each request with the next answer written
/// for it, and keeps the session as the app and the keyboard would.
private final class Plan {
    var saved: ChatGPTSession?
    /// Every session kept, and nil for each time it was ended.
    var kept: [ChatGPTSession?] = []
    var sent: [APIRequest] = []
    var renewals: [APIRequest] = []
    var answers: [Result<(Data, Int), any Error>] = []
    var renewalAnswers: [Result<(Data, Int), any Error>] = []
    var locks = 0
    var time = now
    /// What another process does to the session while this one waits for the lock.
    var whileWaiting: (() -> Void)?
    var duringRenewal: (() -> Void)?

    init(_ saved: ChatGPTSession?) { self.saved = saved }

    var client: ChatGPTClient {
        ChatGPTClient(
            send: { [self] request in
                sent.append(request)
                return try answers.isEmpty ? (Data(), 500) : answers.removeFirst().get()
            },
            renew: { [self] request in
                renewals.append(request)
                duringRenewal?()
                return try renewalAnswers.isEmpty ? (Data(), 500) : renewalAnswers.removeFirst().get()
            },
            load: { [self] in saved },
            save: { [self] session in
                saved = session
                kept.append(session)
            },
            exclusively: { [self] work in
                locks += 1
                whileWaiting?()
                try work()
            },
            now: { [self] in time })
    }

    /// The request's JSON body.
    func body(_ index: Int) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: sent[index].body)) as? [String: Any] ?? [:]
    }
}

// MARK: Signing in

@Test func theFirstSignInRegistersTalkMateAndCarriesNoToken() {
    let address = signIn().address
    #expect(address.absoluteString.hasPrefix("https://auth.openai.com/api/accounts/authorize?"))
    #expect(query(address) == [
        "client_id": "dynamic_agent_client", "agent_name_hint": "TalkMate", "ext_agent_host_id": host,
        "response_type": "code", "redirect_uri": "http://127.0.0.1:49152/auth/callback", "scope": granted,
        "resource": "https://api.openai.com/v1", "state": ChatGPTFixtures.state, "nonce": ChatGPTFixtures.nonce,
        "code_challenge_method": "S256", "code_challenge": ChatGPTFixtures.challenge,
    ])
    // The PKCE secret stays on this device, and every value is escaped.
    #expect(!address.absoluteString.contains(ChatGPTFixtures.verifier))
    #expect(address.absoluteString.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A49152%2Fauth%2Fcallback"))
    #expect(address.absoluteString.contains("scope=openid%20profile%20email"))
}

@Test func signingInAgainUsesTheIssuedClientAndNamesNobody() {
    let sent = query(signIn(clientID: "client-123").address)
    #expect(sent["client_id"] == "client-123")
    #expect(sent["ext_agent_host_id"] == host)
    // The name is for a new registration. No token or address ever goes in the browser's address.
    #expect(sent["agent_name_hint"] == nil && sent["id_token_hint"] == nil && sent["login_hint"] == nil)
    #expect(sent.count == 10)
}

@Test func eachSignInHasItsOwnStateNonceAndSecret() {
    let (first, second) = (ChatGPTSignIn(port: 1, hostID: host), ChatGPTSignIn(port: 1, hostID: host))
    #expect(first.state != second.state && first.nonce != second.nonce)
    #expect(first.state != first.nonce)
    #expect(query(first.address)["code_challenge"] != query(second.address)["code_challenge"])
    // 32 bytes each, as base64 without padding.
    #expect(first.state.count == 43 && first.nonce.count == 43)
    #expect(ChatGPTPlan.newHostID().hasPrefix("urn:uuid:") && ChatGPTPlan.newHostID() != ChatGPTPlan.newHostID())
}

@Test func theBrowsersAnswerIsReadOnlyForThisSignIn() throws {
    let first = signIn()
    let state = ChatGPTFixtures.state
    #expect(try first.grant(from: "/auth/callback?code=abc&state=\(state)&client_id=client-123")
        == ChatGPTSignIn.Grant(code: "abc", clientID: "client-123"))
    // Anything on the device can knock: what is not this sign-in's answer is ignored.
    #expect(try first.grant(from: "/") == nil)
    #expect(try first.grant(from: "/favicon.ico") == nil)
    #expect(try first.grant(from: "/auth/callback") == nil)
    #expect(try first.grant(from: "/auth/callback/more?code=abc&state=\(state)&client_id=client-123") == nil)
    #expect(try first.grant(from: "/auth/callback?code=abc&client_id=client-123") == nil)
    #expect(try first.grant(from: "/auth/callback?code=abc&state=another&client_id=client-123") == nil)
    #expect(try first.grant(from: "/auth/callback?error=access_denied&state=another") == nil)
    // A field given twice could be read two ways.
    #expect(try first.grant(from: "/auth/callback?code=abc&code=xyz&state=\(state)&client_id=client-123") == nil)
    #expect(try first.grant(from: "/auth/callback?code=abc&state=\(state)&state=\(state)&client_id=client-123") == nil)
}

@Test func aRefusedSignInSaysWhy() {
    let first = signIn()
    let state = ChatGPTFixtures.state
    #expect(throws: ChatGPTSignInFailure.declined) { try first.grant(from: "/auth/callback?error=access_denied&state=\(state)") }
    #expect(throws: ChatGPTSignInFailure.failed) { try first.grant(from: "/auth/callback?error=server_error&state=\(state)") }
    #expect(throws: ChatGPTSignInFailure.failed) { try first.grant(from: "/auth/callback?state=\(state)&client_id=client-123") }
    #expect(throws: ChatGPTSignInFailure.failed) { try first.grant(from: "/auth/callback?code=&state=\(state)&client_id=client-123") }
    // A new registration must bring the client OpenAI issued, which is never the placeholder.
    #expect(throws: ChatGPTSignInFailure.failed) { try first.grant(from: "/auth/callback?code=abc&state=\(state)") }
    #expect(throws: ChatGPTSignInFailure.failed) { try first.grant(from: "/auth/callback?code=abc&state=\(state)&client_id=") }
    #expect(throws: ChatGPTSignInFailure.failed) {
        try first.grant(from: "/auth/callback?code=abc&state=\(state)&client_id=dynamic_agent_client")
    }
}

@Test func signingInAgainKeepsItsClient() throws {
    let again = signIn(clientID: "client-123")
    let state = ChatGPTFixtures.state
    let expected = ChatGPTSignIn.Grant(code: "abc", clientID: "client-123")
    // The answer may leave the client out, but never names another.
    #expect(try again.grant(from: "/auth/callback?code=abc&state=\(state)") == expected)
    #expect(try again.grant(from: "/auth/callback?code=abc&state=\(state)&client_id=client-123") == expected)
    #expect(throws: ChatGPTSignInFailure.failed) { try again.grant(from: "/auth/callback?code=abc&state=\(state)&client_id=client-999") }
}

@Test func theCodeIsTradedWithThePKCESecretAndNoOtherSecret() {
    let request = signIn().exchange(.init(code: "ab/c+d=&grant_type=x", clientID: "client-123"))
    #expect(request.url.absoluteString == "https://auth.openai.com/api/accounts/oauth/token")
    #expect(request.method == "POST")
    #expect(request.headers == ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"])
    #expect(form(request) == [
        "grant_type": "authorization_code", "client_id": "client-123", "code": "ab/c+d=&grant_type=x",
        "code_verifier": ChatGPTFixtures.verifier, "redirect_uri": "http://127.0.0.1:49152/auth/callback",
        "resource": "https://api.openai.com/v1",
    ])
    // A value cannot add a field of its own.
    #expect(String(decoding: request.body, as: UTF8.self).contains("code=ab%2Fc%2Bd%3D%26grant_type%3Dx&"))
}

@Test func aSignInGivesTheSessionAndWhoItIsFor() throws {
    let first = signIn()
    let grant = ChatGPTSignIn.Grant(code: "abc", clientID: "client-123")
    let answer = try first.session(for: grant, status: 200, body: tokens(idToken: ChatGPTFixtures.valid), keys: ChatGPTFixtures.keys, now: now)
    #expect(answer.identity == ChatGPTIdentity(subject: "user-abc", email: "sam@example.com"))
    #expect(answer.session == session())
    #expect(answer.session.usesPlan)
    // Printing a session shows none of it.
    #expect("\(answer.session)" == "ChatGPTSession" && String(reflecting: answer.session) == "ChatGPTSession")

    // An account may have no address, and a token may be made for several clients.
    let nameless = try first.session(for: grant, status: 200, body: tokens(idToken: ChatGPTFixtures.noEmail), keys: ChatGPTFixtures.keys, now: now)
    #expect(nameless.identity == ChatGPTIdentity(subject: "user-abc", email: nil))
    #expect(try first.session(for: grant, status: 200, body: tokens(idToken: ChatGPTFixtures.audienceList), keys: ChatGPTFixtures.keys,
                              now: now).identity.subject == "user-abc")
}

@Test(arguments: [
    ChatGPTFixtures.wrongIssuer, ChatGPTFixtures.wrongAudience, ChatGPTFixtures.expired, ChatGPTFixtures.wrongNonce,
    ChatGPTFixtures.noSubject, ChatGPTFixtures.otherKey, ChatGPTFixtures.unknownKey, ChatGPTFixtures.otherAlgorithm,
    "", "not.a.token", ChatGPTFixtures.valid + "A", String(ChatGPTFixtures.valid.dropLast(4)) + "AAAA",
])
func anIDTokenThatIsNotOpenAIsForThisSignInIsRefused(_ idToken: String) {
    let grant = ChatGPTSignIn.Grant(code: "abc", clientID: "client-123")
    #expect(throws: ChatGPTSignInFailure.failed) {
        try signIn().session(for: grant, status: 200, body: tokens(idToken: idToken), keys: ChatGPTFixtures.keys, now: now)
    }
}

@Test func anIDTokenIsCheckedBeforeAnythingInItIsBelieved() {
    let first = signIn()
    let grant = ChatGPTSignIn.Grant(code: "abc", clientID: "client-123")
    let good = tokens(idToken: ChatGPTFixtures.valid)
    func refused(_ failure: ChatGPTSignInFailure, grant other: ChatGPTSignIn.Grant? = nil, status: Int = 200, body: Data? = nil,
                 keys: Data = ChatGPTFixtures.keys, at time: Date = now) {
        #expect(throws: failure) {
            try first.session(for: other ?? grant, status: status, body: body ?? good, keys: keys, now: time)
        }
    }
    // The payload changed after it was signed.
    let parts = ChatGPTFixtures.valid.split(separator: ".").map(String.init)
    let other = ChatGPTFixtures.otherSubject.split(separator: ".").map(String.init)
    refused(.failed, body: tokens(idToken: [parts[0], other[1], parts[2]].joined(separator: ".")))
    // No key set, another client, another sign-in's nonce, and a token past its end.
    refused(.failed, keys: Data())
    refused(.failed, keys: json(["keys": [[String: Any]]()]))
    refused(.failed, grant: .init(code: "abc", clientID: "client-999"))
    #expect(throws: ChatGPTSignInFailure.failed) {
        try ChatGPTSignIn(port: 49152, hostID: host).session(for: grant, status: 200, body: good, keys: ChatGPTFixtures.keys, now: now)
    }
    refused(.failed, at: now.addingTimeInterval(3606))
    // An answer without an ID token, without a refresh token, or that is no token answer at all.
    refused(.failed, body: tokens())
    refused(.failed, body: tokens(refresh: nil, idToken: ChatGPTFixtures.valid))
    refused(.failed, body: tokens(idToken: ChatGPTFixtures.valid, type: "mac"))
    refused(.failed, status: 400, body: json(["error": "invalid_grant"]))
    refused(.failed, body: Data("<html>".utf8))
}

@Test func aSignInWithoutThePlanOrForAnotherAccountConnectsNothing() {
    let first = signIn()
    let grant = ChatGPTSignIn.Grant(code: "abc", clientID: "client-123")
    // Signed in, but the plan was not allowed.
    #expect(throws: ChatGPTSignInFailure.planNotAllowed) {
        try first.session(for: grant, status: 200, body: tokens(idToken: ChatGPTFixtures.valid, scope: "openid profile email offline_access"),
                          keys: ChatGPTFixtures.keys, now: now)
    }
    #expect(throws: ChatGPTSignInFailure.planNotAllowed) {
        try first.session(for: grant, status: 200, body: tokens(idToken: ChatGPTFixtures.valid, scope: nil), keys: ChatGPTFixtures.keys, now: now)
    }
    // Signing in again must be to the account this device was connected to.
    let account = ChatGPTIdentity(subject: "user-abc", email: "sam@example.com")
    #expect(throws: ChatGPTSignInFailure.otherAccount) {
        try first.session(for: grant, status: 200, body: tokens(idToken: ChatGPTFixtures.otherSubject), keys: ChatGPTFixtures.keys,
                          account: account, now: now)
    }
    #expect((try? first.session(for: grant, status: 200, body: tokens(idToken: ChatGPTFixtures.valid), keys: ChatGPTFixtures.keys,
                                account: account, now: now)) != nil)
    // Only a sign-in the user closed has no words.
    #expect(ChatGPTSignInFailure.cancelled.message == nil)
    for failure in [ChatGPTSignInFailure.declined, .planNotAllowed, .otherAccount, .offline, .failed] {
        #expect(failure.message?.isEmpty == false)
    }
}

// MARK: The browser's way back

@Test func onlyAGETForAPathIsReadFromTheBrowser() {
    func target(_ request: String) -> String? { ChatGPTCallback.target(of: Data(request.utf8)) }
    #expect(target("GET /auth/callback?code=abc&state=xyz HTTP/1.1\r\nHost: 127.0.0.1:49152\r\n\r\n") == "/auth/callback?code=abc&state=xyz")
    #expect(target("GET / HTTP/1.0\n") == "/")
    #expect(target("POST /auth/callback?code=abc HTTP/1.1\r\n\r\n") == nil)
    #expect(target("GET http://example.com/auth/callback HTTP/1.1\r\n\r\n") == nil)
    #expect(target("GET /auth/callback HTTP/2\r\n\r\n") == nil)
    #expect(target("GET /auth/callback\r\n\r\n") == nil)
    #expect(target("GET /auth/callback?code=abc HTTP/1.1") == nil)
    #expect(target("") == nil)
    #expect(target("GET /" + String(repeating: "a", count: ChatGPTCallback.largestRequest) + " HTTP/1.1\r\n") == nil)
    #expect(!ChatGPTCallback.hasFirstLine(Data("GET /auth/callback?co".utf8)))
    #expect(ChatGPTCallback.hasFirstLine(Data("GET / HTTP/1.1\r\n".utf8)))
}

@Test func theBrowserIsAnsweredWithOnePageThatGoesNowhere() {
    let page = String(decoding: ChatGPTCallback.response(accepted: true), as: UTF8.self)
    #expect(page.hasPrefix("HTTP/1.1 200 OK\r\n"))
    #expect(page.contains("Cache-Control: no-store\r\n") && page.contains("Referrer-Policy: no-referrer\r\n"))
    #expect(page.contains("Connection: close\r\n"))
    #expect(page.contains("You can go back to TalkMate."))
    // Nothing in it loads or leads anywhere, so the code in the address is sent on to nobody.
    #expect(!page.contains("http") && !page.contains("<script") && !page.contains("src=") && !page.contains("href="))
    let parts = page.components(separatedBy: "\r\n\r\n")
    #expect(parts.count == 2 && page.contains("Content-Length: \(parts[1].utf8.count)\r\n"))

    let refused = String(decoding: ChatGPTCallback.response(accepted: false), as: UTF8.self)
    #expect(refused.hasPrefix("HTTP/1.1 404 Not Found\r\n") && refused.contains("Content-Length: 0\r\n") && refused.hasSuffix("\r\n\r\n"))
}

// MARK: The session

@Test func aSessionIsRenewedBeforeItEnds() {
    let fresh = session()
    #expect(!fresh.needsRenewal(at: now) && !fresh.needsRenewal(at: now.addingTimeInterval(3299)))
    #expect(fresh.needsRenewal(at: now.addingTimeInterval(3300)) && fresh.needsRenewal(at: now.addingTimeInterval(4000)))
    #expect(!fresh.hasEnded(at: now.addingTimeInterval(3599)) && fresh.hasEnded(at: now.addingTimeInterval(3600)))
    // OpenAI's word on when a renewal is first welcome is kept to, but never past the token's end.
    let later = session(earliestRenewal: now.addingTimeInterval(3500))
    #expect(!later.needsRenewal(at: now.addingTimeInterval(3400)) && later.needsRenewal(at: now.addingTimeInterval(3500)))
    let never = session(earliestRenewal: now.addingTimeInterval(9000))
    #expect(!never.needsRenewal(at: now.addingTimeInterval(3599)) && never.needsRenewal(at: now.addingTimeInterval(3600)))
    let early = session(earliestRenewal: now.addingTimeInterval(60))
    #expect(!early.needsRenewal(at: now.addingTimeInterval(3299)) && early.needsRenewal(at: now.addingTimeInterval(3300)))
}

@Test func aRenewalSendsTheRefreshTokenToOpenAIOnly() {
    let request = session(refresh: "refresh/1+").renewal
    #expect(request.url.absoluteString == "https://auth.openai.com/api/accounts/oauth/token")
    #expect(request.method == "POST")
    // No scope is named, which keeps what was granted.
    #expect(form(request) == ["grant_type": "refresh_token", "client_id": "client-123", "refresh_token": "refresh/1+",
                              "resource": "https://api.openai.com/v1"])
    #expect(request.headers["Authorization"] == nil)
}

@Test func aTokenAnswerIsReadWithItsDates() throws {
    let body = json(["access_token": "access-2", "refresh_token": "refresh-2", "token_type": "bearer", "expires_in": 1800,
                     "scope": "openid chatgpt.tokens.use.direct", "earliest_refresh_at": ChatGPTFixtures.now + 600])
    let read = try ChatGPTSession.read(status: 200, body: body, clientID: "client-123", now: now).session
    #expect(read.accessToken == "access-2" && read.refreshToken == "refresh-2")
    #expect(read.expiresAt == now.addingTimeInterval(1800))
    #expect(read.earliestRenewal == now.addingTimeInterval(600))
    #expect(read.scopes == ["openid", "chatgpt.tokens.use.direct"] && read.usesPlan)
    // A renewal's answer may leave out what it does not change.
    let renewed = try ChatGPTSession.read(status: 200, body: json(["access_token": "access-3", "token_type": "Bearer", "expires_in": 3600]),
                                          clientID: "client-123", renewing: read, now: now).session
    #expect(renewed.accessToken == "access-3" && renewed.refreshToken == "refresh-2" && renewed.scopes == read.scopes)
    #expect(renewed.earliestRenewal == nil)
    // A session survives being saved.
    #expect(try JSONDecoder().decode(ChatGPTSession.self, from: JSONEncoder().encode(read)) == read)
    // An answer that is no session.
    #expect(throws: TokenRefusal.self) { try ChatGPTSession.read(status: 200, body: json(["access_token": "", "token_type": "Bearer", "expires_in": 3600, "refresh_token": "r"]), clientID: "c", now: now) }
    #expect(throws: TokenRefusal.self) { try ChatGPTSession.read(status: 200, body: json(["access_token": "a", "token_type": "Bearer", "expires_in": 0, "refresh_token": "r"]), clientID: "c", now: now) }
}

@Test func onlyARefreshTokenThatWillNeverWorkEndsTheSession() {
    for code in ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated",
                 "refresh_token_reused", "invalid_client"] {
        #expect(TokenRefusal(code: code, status: 400).endsSession, "\(code)")
    }
    let passing: [String?] = ["server_error", "temporarily_unavailable", "slow_down", nil]
    for code in passing {
        #expect(!TokenRefusal(code: code, status: 503).endsSession)
    }
    // The code is read wherever the answer puts it.
    func refused(_ body: [String: Any]) -> TokenRefusal? {
        do { _ = try ChatGPTSession.read(status: 400, body: json(body), clientID: "c", now: now) } catch { return error as? TokenRefusal }
        return nil
    }
    #expect(refused(["error": "invalid_grant"]) == TokenRefusal(code: "invalid_grant", status: 400))
    #expect(refused(["error": ["code": "refresh_token_reused"]]) == TokenRefusal(code: "refresh_token_reused", status: 400))
    #expect(refused(["code": "token_expired"]) == TokenRefusal(code: "token_expired", status: 400))
    #expect(refused([:]) == TokenRefusal(code: nil, status: 400))
}

@Test func endingASessionGoesOnlyToOpenAIsOwnAddress() {
    let ended = session(refresh: "refresh-1")
    let request = ended.revocation(discovery: json(["revocation_endpoint": "https://auth.openai.com/oauth/revoke"]))
    #expect(request?.url.absoluteString == "https://auth.openai.com/oauth/revoke")
    #expect(request.map(form) == ["token": "refresh-1", "token_type_hint": "refresh_token", "client_id": "client-123"])
    // A discovery document that names anyone else's address, or none, sends the token nowhere.
    for address in ["http://auth.openai.com/oauth/revoke", "https://auth.openai.com.example.com/revoke", "https://example.com/revoke", ""] {
        #expect(ended.revocation(discovery: json(["revocation_endpoint": address])) == nil, "\(address)")
    }
    #expect(ended.revocation(discovery: json([:])) == nil && ended.revocation(discovery: Data()) == nil)
    #expect(ChatGPTPlan.keySet.url.absoluteString == "https://auth.openai.com/.well-known/jwks.json")
    #expect(ChatGPTPlan.keySet.headers["Authorization"] == nil)
}

// MARK: Cleanup

@Test func aCleanupTurnGoesToTheResponsesAPIAsThePlanTakesIt() throws {
    let plan = Plan(session())
    plan.answers = [.success((completed("Hello, world."), 200))]
    let reply = try plan.client.respond(model: "gpt-mini", instructions: "Clean this up.", input: "hello world")
    #expect(reply.text == "Hello, world.")
    #expect(reply.usage == CloudTokens(input: 40, output: 9))

    #expect(plan.sent.count == 1 && plan.renewals.isEmpty && plan.kept.isEmpty)
    let request = plan.sent[0]
    #expect(request.url.absoluteString == "https://api.openai.com/v1/responses")
    #expect(request.method == "POST")
    #expect(request.headers == ["Authorization": "Bearer access-1", "Content-Type": "application/json", "Accept": "text/event-stream"])
    let body = plan.body(0)
    // Nothing stored, the answer as a stream, the input as a list, and none of the fields this route refuses.
    #expect(Set(body.keys) == ["model", "instructions", "input", "store", "stream", "reasoning"])
    #expect(body["model"] as? String == "gpt-mini" && body["instructions"] as? String == "Clean this up.")
    #expect(body["store"] as? Bool == false && body["stream"] as? Bool == true)
    let input = try #require(body["input"] as? [[String: String]])
    #expect(input == [["role": "user", "content": "hello world"]])
    #expect(body["reasoning"] as? [String: String] == ["effort": "low"])
    // The token is in a header only.
    #expect(!String(decoding: request.body, as: UTF8.self).contains("access-1") && !request.url.absoluteString.contains("access-1"))
}

@Test func onlyACompletedAnswerCounts() throws {
    func text(_ events: [[String: Any]]) throws -> String { try ChatGPTReply.text(status: 200, body: stream(events)).text }
    // The whole answer, as the last event repeats it, stands before the pieces. A model's thinking is never kept.
    let thinking: [String: Any] = ["type": "reasoning", "summary": [["type": "summary_text", "text": "Thinking."]]]
    let message: [String: Any] = ["type": "message", "content": [["type": "output_text", "text": "Hello, "],
                                                                  ["type": "output_text", "text": "world."]]]
    let whole: [String: Any] = ["type": "response.completed", "response": ["output": [thinking, message]]]
    #expect(try text([["type": "response.output_text.delta", "delta": "Hel"], whole]) == "Hello, world.")
    #expect(try text([["type": "response.output_text.delta", "delta": "Hello"], ["type": "response.output_text.delta", "delta": ", world."],
                      ["type": "response.completed", "response": [String: Any]()]]) == "Hello, world.")
    #expect(try ChatGPTReply.text(status: 200, body: stream([["type": "response.output_text.delta", "delta": "Hi."],
                                                             ["type": "response.completed", "response": [String: Any]()]])).usage == nil)

    func failure(_ events: [[String: Any]]) -> ChatGPTFailure? {
        do { _ = try ChatGPTReply.text(status: 200, body: stream(events)) } catch { return (error as? ChatGPTRejection)?.failure }
        return nil
    }
    // A stream that stops short, says nothing, fails or is cut off is no answer.
    #expect(failure([["type": "response.output_text.delta", "delta": "Hello"]]) == .failed)
    #expect(failure([]) == .failed)
    #expect(failure([["type": "response.completed", "response": [String: Any]()]]) == .failed)
    #expect(failure([["type": "response.output_text.delta", "delta": "  \n"], ["type": "response.completed", "response": [String: Any]()]]) == .failed)
    #expect(failure([["type": "response.output_text.delta", "delta": "Hello"], ["type": "response.incomplete", "response": [String: Any]()]]) == .failed)
    #expect(failure([["type": "response.failed", "response": ["error": ["code": "server_error"]]]]) == .failed)
    #expect(failure([["type": "response.failed", "response": ["error": ["code": "subscription_sharing_usage_limit_exceeded"]]]]) == .usageLimit)
    #expect(failure([["type": "response.failed", "response": ["error": ["code": "subscription_sharing_usage_unavailable"]]]]) == .unavailable)
    #expect(failure([["type": "error", "error": ["code": "subscription_sharing_user_not_eligible"]]]) == .notEligible)
    #expect(failure([["type": "error", "code": "subscription_sharing_usage_limit_exceeded", "message": "Limit."]]) == .usageLimit)
}

@Test func aRefusalSaysWhatCanBeDoneAboutIt() {
    func rejection(_ status: Int, _ body: Data = Data()) -> ChatGPTRejection? { ChatGPTReply.rejection(status: status, body: body) }
    #expect(rejection(200) == nil && rejection(204) == nil)
    #expect(rejection(403, refusal("subscription_sharing_user_not_eligible"))?.failure == .notEligible)
    #expect(rejection(429, refusal("subscription_sharing_usage_limit_exceeded"))?.failure == .usageLimit)
    #expect(rejection(503, refusal("subscription_sharing_usage_unavailable"))?.failure == .unavailable)
    #expect(rejection(503, refusal("subscription_sharing_user_unavailable"))?.failure == .unavailable)
    #expect(rejection(400, refusal("subscription_sharing_route_not_supported"))?.failure == .notAllowed)
    #expect(rejection(403, refusal("chatpass_v2_scope_not_authorized"))?.failure == .notAllowed)
    #expect(rejection(403, refusal("chatpass_v2_invalid_authorization_context"))?.failure == .notAllowed)
    #expect(rejection(400, refusal("subscription_sharing_unsupported_capability", param: "reasoning.effort"))
        == ChatGPTRejection(.failed, unsupported: "reasoning.effort"))
    #expect(rejection(401, refusal("subscription_sharing_invalid_user")) == ChatGPTRejection(.signIn, unauthorized: true))
    // Before any answer there may be no error object, so the status decides.
    #expect(rejection(401, json(["detail": "Unauthorized"])) == ChatGPTRejection(.signIn, unauthorized: true))
    #expect(rejection(403, json(["detail": "Forbidden"]))?.failure == .notAllowed)
    #expect(rejection(503, Data("upstream".utf8))?.failure == .unavailable)
    #expect(rejection(429)?.failure == .unavailable)
    #expect(rejection(504)?.failure == .timedOut && rejection(408)?.failure == .timedOut)
    #expect(rejection(500)?.failure == .failed && rejection(0)?.failure == .failed)
    // Repeatedly sending text when requests are refused would delay local fallback.
    // Typed, so each is compared as the seconds it is and not as a whole number.
    let (minute, hour): (TimeInterval, TimeInterval) = (60, 60 * 60)
    #expect(ChatGPTFailure.usageLimit.pause == 15 * minute && ChatGPTFailure.notEligible.pause == hour)
    #expect(ChatGPTFailure.notAllowed.pause == hour)
    #expect(ChatGPTFailure.unavailable.pause == 3 * minute)
    for failure in [ChatGPTFailure.signIn, .timedOut, .failed] { #expect(failure.pause == nil) }
}

@Test func unicodeLineSeparatorsAreTextInsideAnEvent() throws {
    let words = "First\u{2028}second\u{2029}third"
    let answer = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"\(words)\"}\r\n\r\ndata: {\"type\":\"response.completed\"}\r\n\r\n"
    #expect(try ChatGPTReply.text(status: 200, body: Data(answer.utf8)).text == words)
}

@Test func aSessionAboutToEndIsRenewedFirstAndTheNewTokensAreKept() throws {
    let plan = Plan(session(expiresIn: 120))
    plan.renewalAnswers = [.success((tokens(access: "access-2", refresh: "refresh-2"), 200))]
    plan.answers = [.success((completed("Done."), 200))]
    #expect(try plan.client.respond(model: "gpt-mini", instructions: "i", input: "t").text == "Done.")

    #expect(plan.renewals.count == 1 && plan.locks == 1)
    #expect(form(plan.renewals[0])["refresh_token"] == "refresh-1")
    #expect(plan.sent[0].headers["Authorization"] == "Bearer access-2")
    // The refresh token works once: the one that came back is the one kept.
    let kept = try #require(plan.saved)
    #expect(plan.kept == [kept])
    #expect(kept.accessToken == "access-2" && kept.refreshToken == "refresh-2" && kept.clientID == "client-123")
    #expect(kept.expiresAt == now.addingTimeInterval(3600) && kept.usesPlan)
}

@Test func aSessionTheOtherProcessRenewedIsNotRenewedTwice() throws {
    // The keyboard waits for the lock while TalkMate renews.
    let plan = Plan(session(expiresIn: 120))
    plan.whileWaiting = { plan.saved = session(access: "access-2", refresh: "refresh-2") }
    plan.answers = [.success((completed("Done."), 200))]
    #expect(try plan.client.respond(model: "gpt-mini", instructions: "i", input: "t").text == "Done.")
    #expect(plan.renewals.isEmpty && plan.kept.isEmpty)
    #expect(plan.sent[0].headers["Authorization"] == "Bearer access-2")

    // Or TalkMate signed out meanwhile.
    let gone = Plan(session(expiresIn: 120))
    gone.whileWaiting = { gone.saved = nil }
    #expect(throws: ChatGPTFailure.signIn) { try gone.client.respond(model: "gpt-mini", instructions: "i", input: "t") }
    #expect(gone.renewals.isEmpty && gone.sent.isEmpty)
}

@Test func aLateRenewalCannotRestoreADisconnectedAccountOrClearANewSession() {
    for status in [200, 400] {
        let plan = Plan(session(expiresIn: 10))
        let replacement = status == 200 ? nil : session(access: "signed-in-again")
        plan.duringRenewal = { [weak plan] in plan?.saved = replacement }
        let body = status == 200 ? tokens(access: "late") : json(["error": "invalid_grant"])
        plan.renewalAnswers = [.success((body, status))]
        #expect(throws: CancellationError.self) {
            try plan.client.respond(model: "gpt-mini", instructions: "i", input: "private")
        }
        #expect(plan.saved == replacement && plan.sent.isEmpty && plan.kept.isEmpty)
    }
}

@Test func aRenewalWithoutPlanPermissionNeverSendsText() {
    let plan = Plan(session(expiresIn: 10))
    plan.renewalAnswers = [.success((tokens(access: "new", scope: "openid profile"), 200))]
    #expect(throws: ChatGPTFailure.signIn) {
        try plan.client.respond(model: "gpt-mini", instructions: "i", input: "private")
    }
    #expect(plan.saved == nil && plan.sent.isEmpty)
}

@Test func aRefreshTokenThatNoLongerWorksEndsTheSessionAndSendsNoText() {
    for code in ["invalid_grant", "refresh_token_reused", "refresh_token_expired"] {
        let plan = Plan(session(expiresIn: -10))
        plan.renewalAnswers = [.success((json(["error": code]), 400))]
        #expect(throws: ChatGPTFailure.signIn) { try plan.client.respond(model: "gpt-mini", instructions: "i", input: "secret words") }
        #expect(plan.saved == nil && plan.kept == [nil], "\(code)")
        #expect(plan.sent.isEmpty)
    }
}

@Test func aRenewalThatCouldNotBeDecidedKeepsTheSession() throws {
    // The token still works: it is used, and the renewal waits for another time.
    let undecided: [Result<(Data, Int), any Error>] = [.failure(APIFailure.failed), .success((Data("down".utf8), 503)), .success((json([:]), 200))]
    for answer in undecided {
        let plan = Plan(session(expiresIn: 120))
        plan.renewalAnswers = [answer]
        plan.answers = [.success((completed("Done."), 200))]
        #expect(try plan.client.respond(model: "gpt-mini", instructions: "i", input: "t").text == "Done.")
        #expect(plan.sent[0].headers["Authorization"] == "Bearer access-1")
        #expect(plan.saved == session(expiresIn: 120) && plan.kept.isEmpty)
    }
    // The token has ended: nothing is sent, and the session stays for the next try.
    let unanswered: [Result<(Data, Int), any Error>] = [.failure(APIFailure.timedOut), .success((Data(), 500))]
    for answer in unanswered {
        let plan = Plan(session(expiresIn: -10))
        plan.renewalAnswers = [answer]
        #expect(throws: ChatGPTFailure.unavailable) { try plan.client.respond(model: "gpt-mini", instructions: "i", input: "t") }
        #expect(plan.saved == session(expiresIn: -10) && plan.kept.isEmpty && plan.sent.isEmpty)
    }
    // A dictation that was cancelled is not a failure of the plan.
    let cancelled = Plan(session(expiresIn: 120))
    cancelled.renewalAnswers = [.failure(CancellationError())]
    #expect(throws: CancellationError.self) { try cancelled.client.respond(model: "gpt-mini", instructions: "i", input: "t") }
    #expect(cancelled.saved != nil && cancelled.sent.isEmpty)
    // Without a session there is nothing to ask with.
    let none = Plan(nil)
    #expect(throws: ChatGPTFailure.signIn) { try none.client.respond(model: "gpt-mini", instructions: "i", input: "t") }
    #expect(none.sent.isEmpty && none.renewals.isEmpty && none.locks == 0)
}

@Test func aTokenOpenAITurnsDownIsRenewedAndTriedOnce() throws {
    let plan = Plan(session())
    plan.answers = [.success((json(["detail": "Unauthorized"]), 401)), .success((completed("Done."), 200))]
    plan.renewalAnswers = [.success((tokens(access: "access-2", refresh: "refresh-2"), 200))]
    #expect(try plan.client.respond(model: "gpt-mini", instructions: "i", input: "t").text == "Done.")
    #expect(plan.sent.map { $0.headers["Authorization"] } == ["Bearer access-1", "Bearer access-2"])
    #expect(plan.renewals.count == 1 && plan.saved?.refreshToken == "refresh-2")

    // Turned down again, it is not asked a third time.
    let twice = Plan(session())
    twice.answers = [.success((Data(), 401)), .success((Data(), 401)), .success((completed("Never."), 200))]
    twice.renewalAnswers = [.success((tokens(access: "access-2", refresh: "refresh-2"), 200))]
    #expect(throws: ChatGPTFailure.notAllowed) { try twice.client.respond(model: "gpt-mini", instructions: "i", input: "t") }
    #expect(twice.sent.count == 2 && twice.renewals.count == 1)
    #expect(twice.saved?.refreshToken == "refresh-2")

    // A token turned down whose renewal cannot be had is not used again.
    let down = Plan(session())
    down.answers = [.success((Data(), 401))]
    down.renewalAnswers = [.failure(APIFailure.failed)]
    #expect(throws: ChatGPTFailure.unavailable) { try down.client.respond(model: "gpt-mini", instructions: "i", input: "t") }
    #expect(down.sent.count == 1 && down.saved == session())
}

@Test func writingRetriesOnlyRefusedOptionsOnTheSameAccount() throws {
    let plan = Plan(session())
    plan.answers = [.success((refusal("subscription_sharing_unsupported_capability", param: "service_tier"), 400)),
                    .success((refusal("model_not_found"), 404)), .success((completed("Done."), 200))]
    let models = [APIModel("small", "Small", fast: true), APIModel("other", "Other")]
    let result = try plan.client.respond(models: models, instructions: "edit", input: "hello")
    #expect(result.model == "other")
    #expect(plan.body(0)["service_tier"] as? String == "fast")
    #expect(plan.body(1)["service_tier"] == nil)
    #expect(plan.body(2)["model"] as? String == "other")
    plan.answers = [.success((refusal("subscription_sharing_usage_limit_exceeded"), 429))]
    #expect(throws: ChatGPTFailure.usageLimit) { try plan.client.respond(models: models, instructions: "i", input: "t") }
    #expect(plan.sent.count == 4)
}

@Test func aFieldThePlanDoesNotTakeIsLeftOutOnce() throws {
    let plan = Plan(session())
    plan.answers = [.success((refusal("subscription_sharing_unsupported_capability", param: "reasoning.effort"), 400)),
                    .success((completed("Done."), 200))]
    #expect(try plan.client.respond(model: "gpt-mini", instructions: "i", input: "t").text == "Done.")
    #expect(plan.sent.count == 2)
    #expect(plan.body(0)["reasoning"] != nil && plan.body(1)["reasoning"] == nil)
    #expect(Set(plan.body(1).keys) == ["model", "instructions", "input", "store", "stream"])

    // Anything else it does not take is a failure, not a guess.
    let other = Plan(session())
    other.answers = [.success((refusal("subscription_sharing_unsupported_capability", param: "model"), 400)), .success((completed("Never."), 200))]
    #expect(throws: ChatGPTFailure.failed) { try other.client.respond(model: "gpt-mini", instructions: "i", input: "t") }
    #expect(other.sent.count == 1)
    // And it is left out once only.
    let still = Plan(session())
    still.answers = [.success((refusal("invalid_request_error", param: "reasoning"), 400)), .success((refusal("invalid_request_error", param: "reasoning"), 400))]
    #expect(throws: ChatGPTFailure.failed) { try still.client.respond(model: "gpt-mini", instructions: "i", input: "t") }
    #expect(still.sent.count == 2)
}

@Test func aRefusedCleanupIsNeverAskedAgain() {
    let refusals: [(Data, Int, ChatGPTFailure)] = [
        (refusal("subscription_sharing_usage_limit_exceeded"), 429, .usageLimit),
        (refusal("subscription_sharing_user_not_eligible"), 403, .notEligible),
        (refusal("subscription_sharing_usage_unavailable"), 503, .unavailable),
        (refusal("chatpass_v2_scope_not_authorized"), 403, .notAllowed),
        (Data(), 500, .failed),
        (stream([["type": "response.failed", "response": ["error": ["code": "subscription_sharing_usage_limit_exceeded"]]]]), 200, .usageLimit),
        (stream([["type": "response.output_text.delta", "delta": "Half an ans"]]), 200, .failed),
    ]
    for (body, status, failure) in refusals {
        let plan = Plan(session())
        plan.answers = [.success((body, status)), .success((completed("Never."), 200))]
        #expect(throws: failure) { try plan.client.respond(model: "gpt-mini", instructions: "i", input: "t") }
        // The session is kept: these are not about who is signed in.
        #expect(plan.sent.count == 1 && plan.renewals.isEmpty && plan.saved == session())
    }
    // No answer at all is thrown on as it came.
    let offline = Plan(session())
    offline.answers = [.failure(APIFailure.timedOut)]
    #expect(throws: APIFailure.timedOut) { try offline.client.respond(model: "gpt-mini", instructions: "i", input: "t") }
    #expect(offline.sent.count == 1 && offline.saved == session())
}

// MARK: Models

@Test func theAccountsModelsAreReadForThePicker() throws {
    let listed = json(["models": [
        ["slug": "gpt-mini", "display_name": "GPT mini", "visibility": "list"],
        ["slug": "gpt-hidden", "display_name": "Hidden", "visibility": "hide"],
        ["slug": "gpt-nameless", "visibility": "list"],
        ["display_name": "No slug", "visibility": "list"],
        ["slug": String(repeating: "a", count: 200), "display_name": "Too long", "visibility": "list"],
    ]])
    #expect(try ChatGPTPlan.models(status: 200, body: listed) == [APIModel("gpt-mini", "GPT mini"), APIModel("gpt-nameless", "gpt-nameless")])
    #expect(try ChatGPTPlan.models(status: 200, body: json(["models": [[String: Any]]()])).isEmpty)
    #expect(throws: ChatGPTRejection(.failed)) { try ChatGPTPlan.models(status: 200, body: json(["data": [[String: Any]]()])) }
    #expect(throws: ChatGPTRejection(.signIn, unauthorized: true)) { try ChatGPTPlan.models(status: 401, body: Data()) }

    let plan = Plan(session())
    plan.answers = [.success((listed, 200))]
    #expect(try plan.client.models().map(\.id) == ["gpt-mini", "gpt-nameless"])
    let request = plan.sent[0]
    // It asks with the token in a header, and sends none of the user's words.
    #expect(request.url.absoluteString == "https://api.openai.com/v1/models" && request.method == "GET" && request.body.isEmpty)
    #expect(request.headers == ["Authorization": "Bearer access-1"])
    let refused = Plan(session())
    refused.answers = [.success((refusal("subscription_sharing_user_not_eligible"), 403))]
    #expect(throws: ChatGPTFailure.notEligible) { try refused.client.models() }
}

@Test func theModelUsedIsTheChosenOneWhileTheAccountListsIt() throws {
    let standard = CloudModels.current(.openai).standard
    let list = ChatGPTModels([APIModel("gpt-other", "GPT other"), APIModel(standard.id, standard.name), APIModel("gpt-third", "GPT third")])
    let models = try #require(list.models)
    // Until the user chooses, the model TalkMate uses with an OpenAI key, when the account has it.
    #expect(models.model(nil).id == standard.id)
    #expect(models.model("gpt-third").id == "gpt-third")
    #expect(models.model("gpt-gone").id == standard.id)
    #expect(models.models.map(\.id) == ["gpt-other", standard.id, "gpt-third"])
    // An account without that model starts with its first, and one without any has none.
    #expect(ChatGPTModels([APIModel("gpt-other", "GPT other"), APIModel("gpt-third", "GPT third")]).models?.model(nil).id == "gpt-other")
    #expect(ChatGPTModels([]).models == nil)

    let suite = "chatgpt-models-\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    #expect(ChatGPTModels.load(from: store) == nil && ChatGPTModels.load(from: nil) == nil)
    let existing = Data(#"{"saved":[{"id":"gpt-other","name":"GPT other"}]}"#.utf8)
    store.set(existing, forKey: ChatGPTModels.key)
    #expect(ChatGPTModels.load(from: store) == ChatGPTModels([APIModel("gpt-other", "GPT other")]))

    list.save(to: store)
    #expect(ChatGPTModels.load(from: store) == list)
}

// MARK: The choice

@Test func theChatGPTPlanCleansInPlaceOfAKeyNeverBesideOne() {
    var choice = PersonalAPIChoice(speech: .openai, cleanup: .claude)
    #expect(!choice.chatGPT && choice.cloudCleanup == .api(.claude))
    choice.chatGPT = true
    #expect(choice.chatGPT && choice.cleanup == nil && choice.cloudCleanup == .chatGPT)
    // Speech is a job of its own: its provider stays.
    #expect(choice.speech == .openai)
    #expect(choice.title(for: .cleanup) == "ChatGPT subscription" && choice.title(for: .speech) == "OpenAI API")
    #expect(choice.provider(of: .cleanup) == "ChatGPT" && choice.provider(of: .speech) == "OpenAI")
    #expect(choice.uses(of: .claude).isEmpty)

    // Choosing a provider, or this device's own model, stops using the plan.
    var provider = choice
    provider.cleanup = .gemini
    #expect(!provider.chatGPT && provider.cloudCleanup == .api(.gemini))
    var own = choice
    own[.cleanup] = nil
    #expect(!own.chatGPT && own.cloudCleanup == nil && own.provider(of: .cleanup) == nil && own.title(for: .cleanup) == nil)
    var picked = choice
    picked[.cleanup] = .openai
    #expect(!picked.chatGPT && picked.cleanup == .openai)
    // Changing speech does not.
    var speech = choice
    speech[.speech] = nil
    #expect(speech.chatGPT && speech.speech == nil)

    #expect(CloudCleanup.chatGPT.title == "ChatGPT subscription" && CloudCleanup.api(.openai).title == "OpenAI API")
    #expect(CloudCleanup.chatGPT.name == "ChatGPT" && CloudCleanup.api(.claude).name == "Claude")
}

@Test func thePlanIsUsedOnlyWhileSignedInAndNothingPaidTakesItsPlace() throws {
    var choice = PersonalAPIChoice(speech: .gemini)
    choice.geminiMode = .verbatim
    choice.chatGPT = true
    choice.chatGPTModel = "gpt-mini"
    #expect(choice.usable(chatGPT: true) { _ in true } == choice)
    // Signed out, cleanup is this device's own model, though keys for others are saved.
    let signedOut = choice.usable(chatGPT: false) { _ in true }
    #expect(!signedOut.chatGPT && signedOut.cloudCleanup == nil && signedOut.speech == .gemini)
    #expect(!choice.usable { _ in true }.chatGPT)
    // The saved choice is untouched, so signing in again takes it up.
    #expect(choice.chatGPT && choice.chatGPTModel == "gpt-mini")

    // A choice survives being saved, and one saved before the plan existed reads as before.
    #expect(try JSONDecoder().decode(PersonalAPIChoice.self, from: JSONEncoder().encode(choice)) == choice)
    let old = try JSONDecoder().decode(PersonalAPIChoice.self, from: Data(#"{"speech":"openai","live":false,"cleanup":"claude","cleanupModels":{}}"#.utf8))
    #expect(old == PersonalAPIChoice(speech: .openai, live: false, cleanup: .claude))
    #expect(!old.chatGPT && old.chatGPTModel == nil && old.cloudCleanup == .api(.claude))
}

@Test func thePlanCleansOnlyADictationThisDeviceTranscribedAndNeedsNoDownload() {
    var plan = PersonalAPIChoice()
    plan.chatGPT = true
    #expect(CleanupPlace(cleanupOn: true, engine: .localModel, api: plan, computer: nil) == .personalAPI)
    #expect(CleanupPlace(cleanupOn: true, engine: .personalAPI, api: plan, computer: nil) == .personalAPI)
    #expect(CleanupPlace(cleanupOn: false, engine: .localModel, api: plan, computer: nil) == .none)
    // Gemini Smart returns finished text: the plan is not asked as well.
    var smart = PersonalAPIChoice(speech: .gemini)
    smart.chatGPT = true
    #expect(CleanupPlace(cleanupOn: true, engine: .personalAPI, api: smart, computer: nil) == .included)
    #expect(CleanupPlace(cleanupOn: true, engine: .localModel, api: smart, computer: nil) == .device)

    var settings = DictationSettings()
    (settings.cleanup, settings.speechModel, settings.cleanupModel) = (true, .cohereNano, .lite)
    #expect(ModelReadiness(settings: settings, api: plan, installed: []).required == [.speech(.cohereNano)])
    #expect(ModelReadiness(settings: settings, api: plan.usable { _ in true }, installed: []).required
        == [.speech(.cohereNano), .cleanup(.lite)])
    // A chat model follows the writing style, whatever this device's own model does.
    #expect(SettingsSummary.followsStyle(api: plan, model: .lite) && !SettingsSummary.followsStyle(api: .init(), model: .lite))
    #expect(!SettingsSummary.followsStyle(api: smart, model: .lite))
}

@Test func planUsageIsCountedButHasNoPrice() throws {
    let request = try #require(CloudUsage.cleanup(provider: ChatGPTPlan.provider, model: "gpt-mini", reported: CloudTokens(input: 40, output: 9),
                                                  instructions: "i", input: "t", output: "o"))
    #expect(request.provider == "chatgpt" && request.model == "gpt-mini")
    #expect(APIProvider(serverID: ChatGPTPlan.provider) == nil)
}

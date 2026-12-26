import Foundation
import Testing
@testable import TalkMateCore

// Disconnecting ChatGPT and connecting it again: what stays on this device after a sign-out, and
// how OpenAI is asked to end the session. Nothing in these tests reaches OpenAI.

private let revoke = "https://auth.openai.com/oauth/revoke"

private func json(_ object: [String: Any]) -> Data {
    (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
}

private let discovery: Result<(Data, Int), any Error> = .success((json(["revocation_endpoint": revoke]), 200))
private let offline: Result<(Data, Int), any Error> = .failure(URLError(.notConnectedToInternet))

private func answer(_ status: Int) -> Result<(Data, Int), any Error> { .success((Data(), status)) }

private func session() -> ChatGPTSession {
    ChatGPTSession(clientID: "client-123", accessToken: "access-1", refreshToken: "refresh-1",
                   expiresAt: Date(timeIntervalSince1970: ChatGPTFixtures.now + 3600), earliestRenewal: nil,
                   scopes: ["openid", "offline_access", "chatgpt.tokens.use.direct"])
}

/// A stand-in for OpenAI: it answers each request with the next answer written for it, and
/// notes what was asked and how long was waited.
private final class SignOut {
    var answers: [Result<(Data, Int), any Error>]
    var sent: [APIRequest] = []
    var waits: [TimeInterval] = []

    init(_ answers: [Result<(Data, Int), any Error>]) { self.answers = answers }

    /// Whether OpenAI confirmed that the session ended.
    func end() -> Bool {
        ChatGPTSignOut.end(session(), send: { request in
            sent.append(request)
            return try answers.isEmpty ? (Data(), 500) : answers.removeFirst().get()
        }, wait: { pause in waits.append(pause) })
    }

    /// The requests that carried the refresh token.
    var revocations: [APIRequest] { sent.filter { $0.method == "POST" } }
}

// MARK: The registration

@Test func aSignOutKeepsTheIssuedClientAndNoAddressOrToken() throws {
    let connected = ChatGPTRegistration(clientID: "client-123", identity: ChatGPTIdentity(subject: "user-abc", email: "sam@example.com"))
    #expect(!connected.signedOut)
    let kept = connected.afterSignOut
    #expect(kept.signedOut && kept.clientID == "client-123")
    #expect(kept.identity == ChatGPTIdentity(subject: "user-abc", email: nil))
    #expect(kept.afterSignOut == kept)

    // What is saved holds the client and the account's number, and nothing else.
    let saved = try JSONEncoder().encode(kept)
    let fields = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
    #expect(Set(fields.keys) == ["clientID", "identity", "signedOut"])
    #expect(fields["identity"] as? [String: String] == ["subject": "user-abc"])
    #expect(!String(decoding: saved, as: UTF8.self).contains("sam@example.com"))
    #expect(try JSONDecoder().decode(ChatGPTRegistration.self, from: saved) == kept)
}

@Test func anAccountSavedBeforeSignOutsWereKeptReadsAsConnected() throws {
    let saved = json(["clientID": "client-123", "identity": ["subject": "user-abc", "email": "sam@example.com"]])
    let read = try JSONDecoder().decode(ChatGPTRegistration.self, from: saved)
    #expect(read == ChatGPTRegistration(clientID: "client-123", identity: ChatGPTIdentity(subject: "user-abc", email: "sam@example.com")))
    #expect(!read.signedOut)
}

@Test func signingInAfterASignOutUsesTheIssuedClientAndNamesNobody() throws {
    let kept = ChatGPTRegistration(clientID: "client-123", identity: ChatGPTIdentity(subject: "user-abc", email: "sam@example.com")).afterSignOut
    let signIn = ChatGPTSignIn(port: 49152, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", clientID: kept.clientID)
    let items = URLComponents(url: signIn.address, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let fields = Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
    #expect(fields["client_id"] == "client-123")
    #expect(fields["ext_agent_host_id"] == "urn:uuid:11111111-2222-4333-8444-555555555555")
    // No new client is asked for, and neither a token nor an address rides in the address.
    #expect(fields["agent_name_hint"] == nil && fields["id_token_hint"] == nil && fields["login_hint"] == nil)
    #expect(!signIn.address.absoluteString.contains("example.com"))
}

@Test func signingInAfterASignOutMustBeToTheSameAccountUnlessADifferentOneIsAskedFor() throws {
    let kept = ChatGPTRegistration(clientID: "client-123", identity: ChatGPTIdentity(subject: "user-abc", email: "sam@example.com")).afterSignOut
    func tokens(_ idToken: String) -> Data {
        json(["access_token": "access-1", "refresh_token": "refresh-1", "id_token": idToken, "token_type": "Bearer", "expires_in": 3600,
              "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"])
    }
    let now = Date(timeIntervalSince1970: ChatGPTFixtures.now)
    func signIn(clientID: String?) -> ChatGPTSignIn {
        var next: UInt8 = 0
        return ChatGPTSignIn(port: 49152, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", clientID: clientID) { count in
            next += 1
            return Data(repeating: next, count: count)
        }
    }
    let grant = ChatGPTSignIn.Grant(code: "abc", clientID: "client-123")

    // The same account comes back with its address, read from the new ID token.
    let again = try signIn(clientID: kept.clientID).session(for: grant, status: 200, body: tokens(ChatGPTFixtures.valid),
                                                           keys: ChatGPTFixtures.keys, account: kept.identity, now: now)
    #expect(again.identity.subject == "user-abc" && again.session.clientID == "client-123")
    // Another account is never given the client that was issued for the first.
    #expect(throws: ChatGPTSignInFailure.otherAccount) {
        try signIn(clientID: kept.clientID).session(for: grant, status: 200, body: tokens(ChatGPTFixtures.otherSubject),
                                                    keys: ChatGPTFixtures.keys, account: kept.identity, now: now)
    }
    // A different account registers a client of its own, and is checked against nobody.
    let fresh = signIn(clientID: nil)
    let fields = URLComponents(url: fresh.address, resolvingAgainstBaseURL: false)?.queryItems ?? []
    #expect(fields.first { $0.name == "client_id" }?.value == "dynamic_agent_client")
    #expect(fields.contains { $0.name == "agent_name_hint" })
    let other = try fresh.session(for: grant, status: 200, body: tokens(ChatGPTFixtures.otherSubject), keys: ChatGPTFixtures.keys, now: now)
    #expect(other.identity.subject != "user-abc")
}

// MARK: Ending the session at OpenAI

@Test func aSessionOpenAIEndedIsConfirmed() {
    let openAI = SignOut([discovery, answer(200)])
    #expect(openAI.end())
    #expect(openAI.sent.map(\.url.absoluteString) == ["https://auth.openai.com/.well-known/openid-configuration", revoke])
    #expect(openAI.waits.isEmpty)
    // The refresh token goes in the form, with the issued client, and in no address.
    let form = String(decoding: openAI.sent[1].body, as: UTF8.self).split(separator: "&").map(String.init)
    #expect(Set(form) == ["token=refresh-1", "token_type_hint=refresh_token", "client_id=client-123"])
    #expect(openAI.sent.allSatisfy { !$0.url.absoluteString.contains("refresh-1") })
    #expect(openAI.sent[0].body.isEmpty && openAI.sent[0].headers["Authorization"] == nil)
}

@Test func anUnreachableOrFaultyOpenAIIsAskedAgainAfterAPause() {
    // Offline first, then a fault of OpenAI's own, then its answer.
    let openAI = SignOut([offline, discovery, answer(503), answer(200)])
    #expect(openAI.end())
    #expect(openAI.sent.count == 4 && openAI.revocations.count == 2)
    #expect(openAI.waits == ChatGPTSignOut.pauses)
}

@Test func theTriesAreBoundedAndThenNothingIsConfirmed() {
    // Never reachable: the document is asked for once and once after each pause, and the token is never sent.
    let unreachable = SignOut(Array(repeating: offline, count: 10))
    #expect(!unreachable.end())
    #expect(unreachable.sent.count == ChatGPTSignOut.pauses.count + 1 && unreachable.revocations.isEmpty)
    #expect(unreachable.waits == ChatGPTSignOut.pauses)

    // OpenAI's fault every time: the same bound holds across both requests.
    let faulty = SignOut([discovery] + Array(repeating: answer(500), count: 10))
    #expect(!faulty.end())
    #expect(faulty.sent.count == ChatGPTSignOut.pauses.count + 2 && faulty.revocations.count == ChatGPTSignOut.pauses.count + 1)
    #expect(faulty.waits == ChatGPTSignOut.pauses)
    #expect(ChatGPTSignOut.pauses.count <= 3 && ChatGPTSignOut.pauses.reduce(0, +) <= 5)
}

@Test func anAnswerAnotherTryWouldNotChangeIsNotAskedForAgain() {
    // A refusal is OpenAI's last word, and confirms nothing.
    for status in [400, 401, 403, 404, 429] {
        let refused = SignOut([discovery, answer(status)])
        #expect(!refused.end(), "\(status)")
        #expect(refused.sent.count == 2 && refused.waits.isEmpty, "\(status)")
    }
    // A document that is missing, or names no address of OpenAI's, sends the token nowhere.
    let documents: [Result<(Data, Int), any Error>] = [
        answer(404), .success((json([:]), 200)), .success((json(["revocation_endpoint": "https://example.com/revoke"]), 200)),
    ]
    for document in documents {
        let unknown = SignOut([document, answer(200)])
        #expect(!unknown.end())
        #expect(unknown.sent.count == 1 && unknown.revocations.isEmpty && unknown.waits.isEmpty)
    }
}

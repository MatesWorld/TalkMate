import Foundation

/// The client OpenAI issued this device for one ChatGPT account, and whose it is. It outlives a
/// sign-out, so that signing in to the same account again registers nothing new at OpenAI. No
/// token is part of it, the ID token included.
public struct ChatGPTRegistration: Codable, Equatable, Sendable {
    public let clientID: String
    /// Whose it is. A later sign-in with this client is checked against it.
    public let identity: ChatGPTIdentity
    /// The user disconnected. The client stays for the next sign-in, and the address does not.
    public let signedOut: Bool

    public init(clientID: String, identity: ChatGPTIdentity) {
        (self.clientID, self.identity, signedOut) = (clientID, identity, false)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        clientID = try values.decode(String.self, forKey: .clientID)
        identity = try values.decode(ChatGPTIdentity.self, forKey: .identity)
        signedOut = try values.decodeIfPresent(Bool.self, forKey: .signedOut) ?? false
    }

    /// What stays after Disconnect: the client and the account's number at OpenAI, which say
    /// nothing a person can read, and never the address.
    public var afterSignOut: ChatGPTRegistration {
        ChatGPTRegistration(clientID: clientID, identity: ChatGPTIdentity(subject: identity.subject, email: nil), signedOut: true)
    }

    private init(clientID: String, identity: ChatGPTIdentity, signedOut: Bool) {
        (self.clientID, self.identity, self.signedOut) = (clientID, identity, signedOut)
    }
}

/// Ending a session at OpenAI when the user disconnects. The tokens are off this device before
/// this is asked, so nothing here decides whether the user is signed out: only whether OpenAI
/// confirmed it.
public enum ChatGPTSignOut {
    /// The wait before each further try, when OpenAI could not be reached or said the fault was
    /// its own. There are no more tries than these.
    public static let pauses: [TimeInterval] = [1, 2]

    /// Asks OpenAI to end `session`. True only when OpenAI confirmed it, which it also does for a
    /// session that had already ended. `send` throws when OpenAI cannot be reached, and `wait`
    /// waits that many seconds.
    public static func end(_ session: ChatGPTSession, send: (APIRequest) throws -> (Data, Int),
                           wait: (TimeInterval) -> Void) -> Bool {
        var pauses = Self.pauses[...]
        // An answer that is OpenAI's last word. Nil once the tries ran out.
        func ask(_ request: APIRequest) -> (Data, Int)? {
            while true {
                if let answer = try? send(request), !(500...599).contains(answer.1) { return answer }
                guard let pause = pauses.popFirst() else { return nil }
                wait(pause)
            }
        }
        guard let discovery = ask(ChatGPTPlan.discovery), discovery.1 == 200,
              let revocation = session.revocation(discovery: discovery.0),
              let answer = ask(revocation) else { return false }
        return answer.1 == 200
    }
}

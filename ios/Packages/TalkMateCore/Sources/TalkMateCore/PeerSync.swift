import Foundation
internal import TalkMateBridge

// Network sync: Shortcuts, Vocabulary, notes and dictations synced straight with a
// computer of the user's that has Network access on, with no account and no cloud. The iPhone only
// asks; the computer answers. Everything here is the computer's interface as data, with no network
// or storage: the app carries the requests (`NetworkSync`). The steps live in `core/` (Rust), as
// on the desktop (`src-tauri/src/network_sync/`).
//
// Every request travels over TLS. The computer's certificate is its own, so this iPhone trusts only
// the key whose fingerprint the QR code gave, as with a Connected Computer.

/// What the QR code in the computer's Settings › Devices says: a one-time secret, and where the
/// computer answers.
public struct SyncPairingLink: Equatable, Sendable, Identifiable {
    /// The code's secret, which works for two minutes: 128 random bits as 22 characters of URL-safe
    /// base64. It is traded once for this iPhone's Device Key.
    public let code: String
    /// The computer's key fingerprint, the only key this iPhone trusts there.
    public let fingerprint: String
    public let port: Int
    /// The computer's id, which stays the same at every address.
    public let computer: String
    /// The computer's name, as its owner knows it.
    public let name: String
    /// The computer's addresses, the likeliest first: Wi-Fi, a cable, Tailscale.
    public let hosts: [String]

    /// Optional second one-time code from this computer's model server.
    public let models: PairingLink?

    public var id: String { computer + code }

    /// Reads `talkmate://sync?v=1&code=…&fp=…&port=…&id=…&name=…&host=…&host=…`. Unknown fields are
    /// ignored; any version but 1, or a link without the key's fingerprint, is refused.
    public init?(_ text: String) {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "talkmate", parts.host == "sync" else { return nil }
        let items = (parts.percentEncodedQueryItems ?? []).map { ($0.name, $0.value?.removingPercentEncoding ?? "") }
        func first(_ name: String) -> String? { items.first { $0.0 == name }?.1 }
        guard first("v") == "1",
              let code = first("code"), PairingLink.isSecret(code),
              let fingerprint = first("fp"), ServerKey.isFingerprint(fingerprint),
              let port = first("port").flatMap(Int.init), (1...65535).contains(port),
              let computer = first("id"), !computer.isEmpty,
              let name = first("name"), !name.isEmpty else { return nil }
        let hosts = items.filter { $0.0 == "host" }.map(\.1)
        guard !hosts.isEmpty, hosts.allSatisfy(PairingLink.isIPv4) else { return nil }
        if let text = first("models") {
            guard let link = PairingLink(text), !Set(hosts).isDisjoint(with: link.hosts) else { return nil }
            models = link
        } else {
            models = nil
        }
        (self.code, self.fingerprint, self.port, self.computer, self.name, self.hosts) = (code, fingerprint, port, computer, name, hosts)
    }
}

/// Each setting keeps its own revision. If both devices edited the same
/// switch offline, off wins a tie (also when migrating older permissions).
public struct PeerChoice: Codable, Sendable, Equatable {
    public let revision: UInt64
    public let on: Bool

    public init(_ on: Bool, revision: UInt64 = 0) {
        self.on = on
        self.revision = revision
    }

    public func merged(with other: Self) -> Self {
        if revision == other.revision { return on ? other : self }
        return revision > other.revision ? self : other
    }
}

public typealias PeerChoices = [String: PeerChoice]

public extension Dictionary where Key == String, Value == PeerChoice {
    static func initial(_ kinds: Set<SyncKind>) -> Self {
        var result = Self(uniqueKeysWithValues: SyncKind.allCases.map { ($0.rawValue, PeerChoice(kinds.contains($0))) })
        result["transcription"] = PeerChoice(false)
        return result
    }

    mutating func change(_ field: String, on: Bool) {
        guard let old = self[field], old.revision < UInt64.max else { return }
        self[field] = PeerChoice(on, revision: old.revision + 1)
    }

    var sharedKinds: [SyncKind] { SyncKind.allCases.filter { self[$0.rawValue]?.on == true } }

    var keyboardKinds: [SyncKind] {
        sharedKinds.filter { $0 == .shortcut || $0 == .vocabulary || $0 == .clipboard }
    }
}

/// The mobile client of the desktop's existing six-digit pairing protocol.
/// The fingerprint is pinned on the network and confirmed by both sides.
public final class PairingDigits {
    private let exchange: PhonePairing
    public init?(_ digits: String) {
        guard digits.count == 6, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        exchange = PhonePairing(digits: digits)
    }
    public var message: String { exchange.message() }
    public func confirm(reply: String, fingerprint: String) -> String? {
        exchange.confirmation(reply: reply, fingerprint: fingerprint)
    }
    public func verified(_ proof: String) -> Bool { exchange.verified(confirm: proof) }
}

/// A computer this iPhone syncs with. Its Device Key is kept apart, in the Keychain.
public struct SyncedComputer: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public var name: String
    public let fingerprint: String
    public var port: Int
    /// Where it answered, the likeliest first.
    public var hosts: [String]
    /// When the two last finished a sync.
    public var lastSynced: Date?
    public var choices: PeerChoices?
    /// The model connection belongs to this sync pairing only when the device IDs match.
    public var modelDevice: String?

    /// Re-pairing with the same computer must not inherit a late refusal of the old key.
    private var pairingID: UUID?
    private var removalKey: String { "networkSync.removed." + id + "." + (pairingID?.uuidString ?? fingerprint) }

    public func recordRemoval(in defaults: UserDefaults?) {
        defaults?.set(true, forKey: removalKey)
    }

    public func wasRemoved(in defaults: UserDefaults?) -> Bool {
        defaults?.bool(forKey: removalKey) == true
    }

    public init(id: String, name: String, fingerprint: String, port: Int, hosts: [String]) {
        (self.id, self.name, self.fingerprint, self.port, self.hosts) = (id, name, fingerprint, port, hosts)
    }

    public init(_ link: SyncPairingLink) {
        self.init(id: link.computer, name: link.name, fingerprint: link.fingerprint, port: link.port, hosts: link.hosts)
        pairingID = UUID()
    }

    /// Reads the saved computers. Each once had its own Sync switch: one that was switched off is
    /// left out of `paired`, so it does not start to sync again, and its id is in `switchedOff`.
    public static func read(_ data: Data) throws -> (paired: [SyncedComputer], switchedOff: [String]) {
        struct Switch: Decodable {
            let id: String
            let sync: Bool?
        }
        let switchedOff = try JSONDecoder().decode([Switch].self, from: data).filter { $0.sync == false }.map(\.id)
        let saved = try JSONDecoder().decode([SyncedComputer].self, from: data)
        return (saved.filter { !switchedOff.contains($0.id) }, switchedOff)
    }

    public func url(_ path: String, host: String) -> URL? { URL(string: "https://\(host):\(port)\(path)") }

    /// The same computer as it last described itself: its name, and the addresses it answers at
    /// first, keeping at most eight.
    public func learning(_ hello: PeerHello?, answeredAt host: String) -> SyncedComputer {
        var computer = self
        if let name = hello?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { computer.name = String(name.prefix(64)) }
        if let port = hello?.port, (1...65535).contains(port) { computer.port = port }
        var hosts: [String] = []
        for address in [host] + (hello?.hosts ?? []).filter(PairingLink.isIPv4) + self.hosts where !hosts.contains(address) { hosts.append(address) }
        computer.hosts = Array(hosts.prefix(8))
        return computer
    }
}

/// How a device names itself to another, as JSON. A phone answers nowhere: it has no port,
/// addresses or key.
public struct PeerHello: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public var system = ""
    public var kind = "phone"
    public var port = 0
    public var hosts: [String] = []
    public var api = 1

    public init(id: String, name: String, system: String) {
        (self.id, self.name, self.system) = (id, name, system)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        system = try values.decodeIfPresent(String.self, forKey: .system) ?? ""
        kind = try values.decodeIfPresent(String.self, forKey: .kind) ?? "computer"
        port = try values.decodeIfPresent(Int.self, forKey: .port) ?? 0
        hosts = try values.decodeIfPresent([String].self, forKey: .hosts) ?? []
        api = try values.decodeIfPresent(Int.self, forKey: .api) ?? 0
    }
}

/// The requests to a computer, as JSON.
public enum PeerRequest {
    /// `POST /peer/v1/pair/link`: trades the QR code's secret for this iPhone's Device Key.
    public static func pair(secret: String, phone: PeerHello, modelDevice: String? = nil, fresh: Bool = false) -> Data {
        (try? JSONEncoder().encode(PairLink(secret: secret, device: phone, model_device: modelDevice, fresh: fresh))) ?? Data()
    }

    private struct PairLink: Encodable {
        let secret: String
        let device: PeerHello
        let model_device: String?
        let fresh: Bool
    }

    /// The computer's answer to a pairing.
    public struct Paired: Decodable, Sendable {
        /// The Device Key this iPhone sends with every request.
        public let key: String
        public let device: PeerHello
        public let fresh: Bool?
    }
}

/// Why the computer refused, from its `{"error": {"problem", "message"}}`.
public enum PeerProblem: Error, Equatable, Sendable {
    /// The computer does not know this iPhone, or no longer: it removed it.
    case removed
    /// An older computer whose owner turned sync with this iPhone off there.
    case offThere
    /// The code is wrong, used, or ran out.
    case code
    /// It did not answer, or Network access is off there.
    case unreachable
    case failed

    /// The problem an HTTP reply says, or nil for a success.
    public init?(status: Int, body: Data) {
        guard !(200..<300).contains(status) else { return nil }
        struct Body: Decodable {
            struct Detail: Decodable { let problem: String }
            let error: Detail
        }
        let problem = (try? JSONDecoder().decode(Body.self, from: body))?.error.problem ?? ""
        switch (status, problem) {
        case (401, _): self = .removed
        case (_, "sync_off"): self = .offThere
        case (_, "wrong_code"), (_, "code_used"), (_, "no_code"): self = .code
        case (503, _): self = .unreachable
        default: self = .failed
        }
    }
}

/// What one sync with a computer did.
public struct PeerSyncResult: Sendable {
    /// Items were stored or removed on this iPhone.
    public var applied: Bool
    /// Both devices have read everything.
    public var done: Bool
    /// How the computer last described itself.
    public var computer: PeerHello?
}

/// The keyboard can expire old dictations while the app is closed. Persist those
/// ids until the network ledger has forgotten them, even after a long time offline.
public protocol PeerSyncLocal: SyncLocal {
    func expiredForPeers() async throws -> [String]
    func savePeerLedger(_ ledger: String, forgotten: [String]) async throws
}

/// One sync with a paired computer: send this iPhone's changes, take the computer's, until both
/// have read everything. The steps are in `core/` (Rust).
public enum PeerSyncEngine {
    /// A new ledger for this iPhone, as JSON, with a random epoch: a computer that read an older
    /// ledger reads this one from the start.
    public static func newLedger(device: String) -> String {
        peerSyncNewLedger(device: device, epoch: UUID().uuidString.lowercased())
    }

    /// `ledger` without what it knew of `computer`, after this iPhone removed it.
    public static func forget(_ computer: String, in ledger: String) -> String? {
        peerSyncForget(ledger: ledger, computer: computer)
    }

    public static func refresh(ledger: String, id: String, local: some PeerSyncLocal) async throws {
        let device = Phone(local: local, send: { _ in throw PeerProblem.failed })
        do {
            try await peerSyncRefresh(device: device, ledger: ledger, id: id, epoch: UUID().uuidString.lowercased())
        } catch {
            throw await device.failure ?? error
        }
    }

    /// Only the kinds both devices share are sent or taken.
    public static func run(ledger: String, computer: String, phone: PeerHello, kinds: [SyncKind], local: some PeerSyncLocal,
                           send: @escaping @Sendable (Data) async throws -> Data) async throws -> PeerSyncResult {
        let phoneJSON = String(decoding: try JSONEncoder().encode(phone), as: UTF8.self)
        let device = Phone(local: local, send: send)
        do {
            let outcome = try await peerSyncRun(device: device, ledger: ledger, computer: computer, phone: phoneJSON,
                                                kinds: kinds.map(\.bridged))
            let hello = outcome.computer.flatMap { try? JSONDecoder().decode(PeerHello.self, from: Data($0.utf8)) }
            return PeerSyncResult(applied: outcome.applied, done: outcome.done, computer: hello)
        } catch {
            // The bridge only says that a step failed. The step's own error is the one to report.
            throw await device.failure ?? error
        }
    }
}

/// This iPhone as the shared steps call it.
private actor Phone: PeerSyncDevice {
    private let local: any PeerSyncLocal
    private let sendBody: @Sendable (Data) async throws -> Data
    private var history = Set<String>()
    private var expired: [String] = []
    /// The error of the step that stopped the sync.
    private(set) var failure: (any Error)?

    init(local: any PeerSyncLocal, send: @escaping @Sendable (Data) async throws -> Data) {
        self.local = local
        sendBody = send
    }

    private func step<T: Sendable>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() } catch {
            failure = error
            throw SyncFailure.Failed
        }
    }

    func send(body: String) async throws -> String {
        try await step { String(decoding: try await sendBody(Data(body.utf8)), as: UTF8.self) }
    }

    func saveLedger(ledger: String) async throws {
        try await step { try await local.savePeerLedger(ledger, forgotten: expired) }
        expired = []
    }

    func expiredDictations() async throws -> [String] {
        expired = try await step { try await local.expiredForPeers().filter { !history.contains($0) } }
        return expired
    }

    func versions(kind: SyncItemKind) async throws -> [SyncItemVersion] {
        let versions = try await step { try await local.versions(SyncKind(kind)).map { SyncItemVersion(id: $0.id, version: $0.version) } }
        if SyncKind(kind) == .dictation { history = Set(versions.map(\.id)) }
        return versions
    }

    func payloads(kind: SyncItemKind, ids: [String]) async throws -> [SyncOutgoingItem] {
        try await step {
            try await local.payloads(SyncKind(kind), ids: ids).map { SyncOutgoingItem(id: $0.id, version: $0.version, payload: $0.payload.json) }
        }
    }

    func apply(kind: SyncItemKind, incoming: [SyncIncomingItem], removed: [String]) async throws -> SyncAppliedItems {
        try await step {
            let applied = try await local.apply(SyncKind(kind), incoming: incoming.map { SyncIncoming(id: $0.id, payload: JSONValue(json: $0.payload)) },
                                                removed: removed)
            return SyncAppliedItems(stored: applied.stored.map { SyncItemVersion(id: $0.id, version: $0.version) }, losers: applied.losers)
        }
    }
}

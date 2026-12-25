/// One item as it is sent, with the version it was read at.
public struct SyncOutgoing: Sendable {
    public let id: String
    public let version: String
    public let payload: JSONValue

    public init(id: String, payload: JSONValue) {
        self.id = id
        self.payload = payload
        version = SyncMerge.version(of: payload)
    }
}

/// One item as it arrives from a paired device.
public struct SyncIncoming: Sendable {
    public let id: String
    public let payload: JSONValue

    public init(id: String, payload: JSONValue) {
        self.id = id
        self.payload = payload
    }
}

/// What became of items taken from a paired device.
public struct SyncApplied: Sendable {
    /// Each stored item's id and the version it now has here.
    public var stored: [SyncVersion]
    /// IDs removed here after a name conflict, to be removed on peers too.
    public var losers: [String]

    public init(stored: [SyncVersion] = [], losers: [String] = []) {
        self.stored = stored
        self.losers = losers
    }
}

/// This device's items of every kind.
public protocol SyncLocal: Sendable {
    /// Every item, in the order to send them.
    func versions(_ kind: SyncKind) async throws -> [SyncVersion]
    /// The listed items as they are sent. Ones that no longer exist are left out.
    func payloads(_ kind: SyncKind, ids: [String]) async throws -> [SyncOutgoing]
    /// Stores other devices' items and removes the ones they deleted.
    func apply(_ kind: SyncKind, incoming: [SyncIncoming], removed: [String]) async throws -> SyncApplied
}

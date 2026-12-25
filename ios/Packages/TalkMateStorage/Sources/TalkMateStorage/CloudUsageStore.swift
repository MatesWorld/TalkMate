import Foundation
import TalkMateCore

/// Shared by the keyboard and app, outside history and sync. Open a short-lived
/// connection per operation so the keyboard can finish a write before suspension.
public struct CloudUsageStore: Sendable {
    private let url: URL
    public init(url: URL) { self.url = url }

    private func open() throws -> Connection {
        let db = try Connection(url: url)
        try db.execute("CREATE TABLE IF NOT EXISTS cloud_usage (created REAL NOT NULL, payload BLOB NOT NULL)")
        try db.execute("CREATE INDEX IF NOT EXISTS usage_time ON cloud_usage(created)")
        return db
    }

    // Include the longest calendar window across a daylight saving change.
    private static let retention: TimeInterval = 91 * 86400

    public func append(_ request: CloudUsage) throws {
        let db = try open()
        let time = request.date.timeIntervalSince1970
        try db.execute("INSERT INTO cloud_usage VALUES (?, ?)", [.number(time), .data(try JSONEncoder().encode(request))])
        try db.execute("DELETE FROM cloud_usage WHERE created < ?", [.number(time - Self.retention)])
    }

    public func recent(now: Date = Date()) throws -> [CloudUsage] {
        let db = try open()
        let decoder = JSONDecoder()
        return try db.blobs("SELECT payload FROM cloud_usage WHERE created >= ? ORDER BY created",
                            [.number(now.timeIntervalSince1970 - Self.retention)]).map { try decoder.decode(CloudUsage.self, from: $0) }
    }
}

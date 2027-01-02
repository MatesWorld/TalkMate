import Foundation
import CSQLite
import TalkMateCore

public enum StorageError: Error { case sqlite(Int32), invalidData, unavailable }

/// Each process owns a connection. SQLite transactions keep each change whole.
public actor TransportStore {
    let connection: Connection
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    var peerSession: UUID?
    /// The stored bytes of a synced item with the version read from them, or nil when it is not sent.
    typealias ReadVersion = (payload: Data, version: SyncVersion?)
    /// By row id. A version is used only while the row's bytes are still the same.
    var readVersions: [SyncKind: [String: ReadVersion]] = [:]

    public init(url: URL) throws {
        connection = try Connection(url: url)
        try connection.execute("PRAGMA journal_mode=WAL")
        try connection.execute("PRAGMA synchronous=FULL")
        // Deleted dictation text is overwritten rather than left in free pages.
        try connection.execute("PRAGMA secure_delete=ON")
        try connection.execute("PRAGMA user_version=1")
        try connection.execute("CREATE TABLE IF NOT EXISTS records (key TEXT PRIMARY KEY, payload BLOB NOT NULL, expires REAL NOT NULL)")
        // What microphone sessions in TalkMate left behind, with their results and recovery text;
        // dictation runs in the keyboard now, which saves straight to History.
        // The old account tables held only sync positions, versions and expiry markers.
        for table in ["commands", "deliveries", "cancelled", "interrupted", "synced", "sync_meta", "expired_history"] {
            try connection.execute("DROP TABLE IF EXISTS \(table)")
        }
        try connection.execute("DELETE FROM records WHERE key IN ('session', 'recovery') OR key LIKE 'result:%'")
        try connection.execute("CREATE TABLE IF NOT EXISTS history (id TEXT PRIMARY KEY, created REAL NOT NULL, payload BLOB NOT NULL, expires REAL NOT NULL)")
        try connection.execute("CREATE TABLE IF NOT EXISTS notes (id TEXT PRIMARY KEY, payload BLOB NOT NULL)")
        try connection.execute("CREATE TABLE IF NOT EXISTS peer_expired (id TEXT PRIMARY KEY) WITHOUT ROWID")
    }

    // MARK: History and shared settings

    /// A failed attempt can add a recording to History, but never erase words already saved.
    public func saveHistory(_ entry: HistoryEntry) throws {
        let hasText = entry.hasTranscript
        guard hasText || (entry.rawText.isEmpty && entry.finalText.isEmpty) else { return }
        let conflict = hasText ? "REPLACE" : "IGNORE"
        try connection.execute("INSERT OR \(conflict) INTO history VALUES (?, ?, ?, ?)", [
            .text(entry.id.uuidString), .number(entry.createdAt.timeIntervalSince1970), .data(try encoder.encode(entry)),
            .number(entry.createdAt.addingTimeInterval(HistoryEntry.retention).timeIntervalSince1970)
        ])
    }

    /// Replaces the text of an entry still in History. One deleted meanwhile, such as on Home
    /// while the keyboard cleans it, stays deleted.
    @discardableResult
    public func updateHistory(_ entry: HistoryEntry) throws -> Bool {
        guard entry.hasTranscript else { return false }
        try connection.execute("UPDATE history SET payload=? WHERE id=?", [.data(try encoder.encode(entry)), .text(entry.id.uuidString)])
        return sqlite3_changes(connection.db) > 0
    }

    /// The newest unexpired entries first.
    public func history(limit: Int, now: Date) throws -> [HistoryEntry] {
        try connection.blobs("SELECT payload FROM history WHERE expires>? ORDER BY created DESC LIMIT ?", [
            .number(now.timeIntervalSince1970), .number(Double(limit))
        ]).compactMap { try? decoder.decode(HistoryEntry.self, from: $0) }
    }

    /// Dictation `id` as History has it, expired or not, or nil.
    public func historyEntry(_ id: UUID) throws -> HistoryEntry? {
        try connection.blobs("SELECT payload FROM history WHERE id=?", [.text(id.uuidString)]).first
            .flatMap { try? decoder.decode(HistoryEntry.self, from: $0) }
    }

    /// The id of every dictation in History, unexpired or not yet pruned, so a dictation's
    /// recording is never taken for one whose dictation is gone while it is still there.
    public func historyIDs() throws -> Set<UUID> {
        Set(try connection.texts("SELECT id FROM history").compactMap { $0.first.flatMap(UUID.init(uuidString:)) })
    }

    /// Hold the recording through both deletions so the keyboard cannot resume a waiting
    /// recording between the History delete and removal of the file.
    public func deleteHistory(_ id: UUID, recordings: DictationRecordings? = nil) throws {
        let access = recordings?.acquire(id)
        guard access != nil || recordings?.contains(id) != true else { throw StorageError.unavailable }
        try withExtendedLifetime(access) {
            try transaction { try removeHistory(id) }
            recordings?.remove(id)
        }
    }

    /// Runs inside the caller's transaction.
    func removeHistory(_ id: UUID) throws {
        try connection.execute("DELETE FROM history WHERE id=?", [.text(id.uuidString)])
    }

    // MARK: Notes

    /// Every note, the most recently changed first.
    public func notes() throws -> [Note] {
        try connection.blobs("SELECT payload FROM notes").compactMap { try? decoder.decode(Note.self, from: $0) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Stores a new note, or a note's new text.
    public func saveNote(_ note: Note) throws {
        try connection.execute("INSERT OR REPLACE INTO notes VALUES (?, ?)", [.text(note.id), .data(try encoder.encode(note))])
    }

    public func deleteNote(_ id: String) throws {
        try connection.execute("DELETE FROM notes WHERE id=?", [.text(id)])
    }

    /// Applies `change` to the saved settings in one transaction. Callers change only the fields
    /// they edited, so the app and the keyboard never overwrite each other's edits. Settings that
    /// cannot be read are left as they are, never replaced with new ones.
    @discardableResult
    public func updateSettings(_ change: @Sendable (inout DictationSettings) throws -> Void) throws -> DictationSettings {
        try transaction {
            var settings = try get(DictationSettings.self, key: "settings", now: Date()) ?? DictationSettings()
            try change(&settings)
            try put(settings, key: "settings", expires: .distantFuture)
            return settings
        }
    }

    public func settings(now: Date) throws -> DictationSettings? {
        try get(DictationSettings.self, key: "settings", now: now)
    }

    public func prune(now: Date) throws {
        try transaction {
            // Expiry is local. Peers must not mistake it for a user deletion.
            try connection.execute("INSERT OR IGNORE INTO peer_expired SELECT lower(id) FROM history WHERE expires<=? AND EXISTS (SELECT 1 FROM records WHERE key='peerLedger')",
                                   [.number(now.timeIntervalSince1970)])
            for table in ["records", "history"] {
                try connection.execute("DELETE FROM \(table) WHERE expires<=?", [.number(now.timeIntervalSince1970)])
            }
        }
    }

    func put<T: Encodable>(_ value: T, key: String, expires: Date) throws {
        try connection.execute("INSERT OR REPLACE INTO records VALUES (?, ?, ?)", [
            .text(key), .data(try encoder.encode(value)), .number(expires.timeIntervalSince1970)
        ])
    }
    func get<T: Decodable>(_ type: T.Type, key: String, now: Date) throws -> T? {
        guard let data = try connection.blobs("SELECT payload FROM records WHERE key=? AND expires>?", [
            .text(key), .number(now.timeIntervalSince1970)
        ]).first else { return nil }
        return try decoder.decode(type, from: data)
    }
    func transaction<T>(_ work: () throws -> T) throws -> T {
        try connection.execute("BEGIN IMMEDIATE")
        do {
            let value = try work()
            try connection.execute("COMMIT")
            return value
        } catch {
            try? connection.execute("ROLLBACK")
            throw error
        }
    }
}

enum Binding { case text(String), data(Data), number(Double) }

final class Connection {
    let db: OpaquePointer
    init(url: URL) throws {
        var pointer: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw StorageError.sqlite(code)
        }
        db = pointer
        sqlite3_busy_timeout(db, 1000)
    }
    deinit { sqlite3_close(db) }
    func statement(_ sql: String, _ bindings: [Binding]) throws -> OpaquePointer {
        var pointer: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &pointer, nil)
        guard code == SQLITE_OK, let pointer else { throw StorageError.sqlite(code) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let bound: Int32
            switch binding {
            case .text(let text): bound = sqlite3_bind_text(pointer, index, text, -1, transient)
            case .number(let number): bound = sqlite3_bind_double(pointer, index, number)
            case .data(let data): bound = data.withUnsafeBytes { sqlite3_bind_blob(pointer, index, $0.baseAddress, Int32($0.count), transient) }
            }
            if bound != SQLITE_OK { sqlite3_finalize(pointer); throw StorageError.sqlite(bound) }
        }
        return pointer
    }
    func execute(_ sql: String, _ bindings: [Binding] = []) throws {
        let stmt = try statement(sql, bindings)
        defer { sqlite3_finalize(stmt) }
        var code = sqlite3_step(stmt)
        while code == SQLITE_ROW { code = sqlite3_step(stmt) }
        guard code == SQLITE_DONE else { throw StorageError.sqlite(code) }
    }
    func blobs(_ sql: String, _ bindings: [Binding] = []) throws -> [Data] {
        try read(sql, bindings) { Self.blob($0, 0) }
    }
    /// Each row's id with its payload.
    func rows(_ sql: String) throws -> [(id: String, payload: Data)] {
        try read(sql, []) { (sqlite3_column_text($0, 0).map { String(cString: $0) } ?? "", Self.blob($0, 1)) }
    }
    private static func blob(_ stmt: OpaquePointer, _ column: Int32) -> Data {
        // SQLite also returns nil for a zero-length blob. Keep the row for decoding.
        sqlite3_column_blob(stmt, column).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(stmt, column))) } ?? Data()
    }
    private func read<Row>(_ sql: String, _ bindings: [Binding], _ row: (OpaquePointer) -> Row) throws -> [Row] {
        let stmt = try statement(sql, bindings)
        defer { sqlite3_finalize(stmt) }
        var rows: [Row] = []
        var code = sqlite3_step(stmt)
        while code == SQLITE_ROW {
            rows.append(row(stmt))
            code = sqlite3_step(stmt)
        }
        guard code == SQLITE_DONE else { throw StorageError.sqlite(code) }
        return rows
    }
    /// Each row's columns as text.
    func texts(_ sql: String, _ bindings: [Binding] = []) throws -> [[String]] {
        let stmt = try statement(sql, bindings)
        defer { sqlite3_finalize(stmt) }
        var rows: [[String]] = []
        var code = sqlite3_step(stmt)
        while code == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(stmt)).map { sqlite3_column_text(stmt, $0).map { String(cString: $0) } ?? "" })
            code = sqlite3_step(stmt)
        }
        guard code == SQLITE_DONE else { throw StorageError.sqlite(code) }
        return rows
    }
}

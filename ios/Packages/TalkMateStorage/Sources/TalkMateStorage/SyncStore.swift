import Foundation
import TalkMateCore

extension TransportStore: PeerSyncLocal {
    /// A suspended process must not hold a lock across a network request.
    /// The next app or keyboard connection takes over. A late reply from the
    /// previous connection cannot commit items or advance the shared ledger.
    public func beginPeerSync() throws {
        let session = UUID()
        try put(session, key: "peerSession", expires: .distantFuture)
        peerSession = session
    }

    public func checkPeerSync() throws {
        if let peerSession, try get(UUID.self, key: "peerSession", now: Date()) != peerSession {
            throw CancellationError()
        }
    }

    private func peerTransaction<T>(_ work: () throws -> T) throws -> T {
        try transaction {
            try checkPeerSync()
            return try work()
        }
    }

    public func peerLedger() throws -> String {
        try get(String.self, key: "peerLedger", now: Date()) ?? ""
    }

    public func expiredForPeers() throws -> [String] {
        try connection.texts("SELECT id FROM peer_expired").compactMap(\.first)
    }

    public func savePeerLedger(_ ledger: String, forgotten: [String]) throws {
        try peerTransaction {
            try put(ledger, key: "peerLedger", expires: .distantFuture)
            for id in forgotten { try connection.execute("DELETE FROM peer_expired WHERE id=?", [.text(id)]) }
        }
    }

    /// Invalidate in-flight exchanges and reset progress in one write lock.
    /// No keyboard can take ownership between reading and saving the ledger.
    public func forgetPeer(_ id: String, last: Bool) throws {
        try transaction {
            try beginPeerSync()
            if last {
                forgetVersions()
                try connection.execute("DELETE FROM records WHERE key='peerLedger'")
                try connection.execute("DELETE FROM peer_expired")
            } else if let updated = PeerSyncEngine.forget(id, in: try peerLedger()) {
                try put(updated, key: "peerLedger", expires: .distantFuture)
            }
        }
    }

    // MARK: This device's items

    /// A note or dictation is read again only when its stored bytes changed, whoever wrote them. The
    /// keyboard syncs only the lists, so it never holds these copies.
    public func versions(_ kind: SyncKind) throws -> [SyncVersion] {
        if let items = try listed(kind) { return items.map { SyncVersion(id: $0.id, version: $0.version) } }
        let rows = try connection.rows(kind == .note ? "SELECT id, payload FROM notes" : "SELECT id, payload FROM history ORDER BY created")
        let known = readVersions[kind] ?? [:]
        // Only the rows still stored, so deleted text is not kept.
        var current: [String: ReadVersion] = [:]
        current.reserveCapacity(rows.count)
        let versions = try rows.compactMap { row in
            let version: SyncVersion?
            if let read = known[row.id], read.payload == row.payload {
                version = read.version
            } else {
                // Display reads can skip a damaged row. Sync would send its absence as a deletion.
                version = try (kind == .note ? outgoing(note: row.payload) : outgoing(dictation: row.payload))
                    .map { SyncVersion(id: $0.id, version: $0.version) }
            }
            current[row.id] = (row.payload, version)
            return version
        }
        readVersions[kind] = current
        return versions
    }

    /// Frees what `versions` remembers, other than for `kinds`. The next read works it out again.
    public func forgetVersions(except kinds: Set<SyncKind> = []) {
        readVersions = readVersions.filter { kinds.contains($0.key) }
    }

    public func payloads(_ kind: SyncKind, ids: [String]) throws -> [SyncOutgoing] {
        let wanted = Set(ids)
        if let items = try listed(kind) { return items.filter { wanted.contains($0.id) } }
        if kind == .note {
            return try connection.blobs("SELECT payload FROM notes")
                .map { try decoder.decode(Note.self, from: $0) }
                .filter { wanted.contains($0.id) }
                .map { SyncOutgoing(id: $0.id, payload: $0.syncPayload) }
        }
        return try wanted.compactMap { id in
            // History files a dictation under its id in uppercase.
            try connection.blobs("SELECT payload FROM history WHERE id=?", [.text(id.uppercased())]).first.flatMap(outgoing(dictation:))
        }.filter { wanted.contains($0.id) }
    }

    private func outgoing(note payload: Data) throws -> SyncOutgoing? {
        let note = try decoder.decode(Note.self, from: payload)
        return SyncOutgoing(id: note.id, payload: note.syncPayload)
    }

    /// As on desktop, recordings stay on this device. Send the dictation once it has words.
    private func outgoing(dictation payload: Data) throws -> SyncOutgoing? {
        let entry = try decoder.decode(HistoryEntry.self, from: payload)
        return entry.hasTranscript ? SyncOutgoing(id: entry.syncID, payload: entry.syncPayload) : nil
    }

    /// The items kept together as one saved list. Nil for notes and dictations, which have a row each.
    private func listed(_ kind: SyncKind) throws -> [SyncOutgoing]? {
        switch kind {
        case .shortcut: try savedSettings().shortcuts.map { SyncOutgoing(id: $0.id, payload: $0.syncPayload) }
        case .vocabulary: try savedSettings().vocabulary.map { SyncOutgoing(id: $0.id, payload: $0.syncPayload) }
        case .clipboard: try clipboard().map { SyncOutgoing(id: $0.syncID, payload: $0.syncPayload) }
        case .note, .dictation: nil
        }
    }

    /// The saved settings, or new ones when none were saved yet. Settings that cannot be read stop
    /// the sync: read as empty, the lists would be sent to every device as deleted.
    private func savedSettings() throws -> DictationSettings {
        try get(DictationSettings.self, key: "settings", now: Date()) ?? DictationSettings()
    }

    public func apply(_ kind: SyncKind, incoming: [SyncIncoming], removed: [String]) throws -> SyncApplied {
        switch kind {
        case .shortcut: try apply(incoming, removed, to: \.shortcuts)
        case .vocabulary: try apply(incoming, removed, to: \.vocabulary)
        case .note: try applyNotes(incoming, removed)
        case .dictation: try applyDictations(incoming, removed)
        case .clipboard: try applyClipboard(incoming, removed)
        }
    }

    /// The app and the keyboard edit one list under the same SQLite write lock.
    public func clipboard() throws -> [ClipboardEntry] {
        try get([ClipboardEntry].self, key: "clipboard", now: Date()) ?? []
    }

    @discardableResult
    public func editClipboard(_ edit: @Sendable ([ClipboardEntry]) -> [ClipboardEntry]) throws -> [ClipboardEntry] {
        try transaction {
            let current = try clipboard()
            let entries = Array(edit(current).prefix(ClipboardHistory.limit))
            if entries != current { try put(entries, key: "clipboard", expires: .distantFuture) }
            return entries
        }
    }

    /// Older keyboards kept no timestamps. Use the migration time and preserve
    /// the keyboard's order so a full remote list cannot erase the entire import.
    public func migrateClipboard(_ legacy: [ClipboardEntry]) throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try editClipboard { current in
            var result: [ClipboardEntry] = []
            for (index, item) in legacy.enumerated() where ClipboardHistory.keeps(item.text) {
                if !current.contains(where: { $0.text == item.text || $0.id == item.id }) {
                    result.append(ClipboardEntry(text: item.text, id: item.id, copiedAt: now - Int64(index)))
                }
            }
            return result + current
        }
    }

    private func applyClipboard(_ incoming: [SyncIncoming], _ removed: [String]) throws -> SyncApplied {
        try peerTransaction {
            var entries = try clipboard().filter { !removed.contains($0.syncID) }
            let merged = SyncMerge.deduplicate(incoming: incoming.compactMap { ClipboardEntry($0) },
                                               local: entries, id: \.syncID, name: \.text)
            var losers = merged.losers
            entries.removeAll { item in losers.contains(item.syncID) || merged.keep.contains { $0.id == item.id } }
            entries += merged.keep
            entries.sort { left, right in
                if left.copiedAt == right.copiedAt { return left.syncID < right.syncID }
                return (left.copiedAt ?? 0) > (right.copiedAt ?? 0)
            }
            losers += entries.dropFirst(ClipboardHistory.limit).map(\.syncID)
            try put(Array(entries.prefix(ClipboardHistory.limit)), key: "clipboard", expires: .distantFuture)
            let stored = merged.keep.filter { !losers.contains($0.syncID) }
            return SyncApplied(stored: stored.map { SyncVersion(id: $0.syncID, version: SyncMerge.version(of: $0.syncPayload)) },
                               losers: losers)
        }
    }

    /// Stores other devices' entries as they are and drops the `removed` ones. A name can exist
    /// once: when an incoming entry shares its name with another, the smaller id survives, on every
    /// device. The list stays in the order the entries were added, as on the desktop.
    private func apply<T: SyncedEntry>(_ incoming: [SyncIncoming], _ removed: [String],
                                       to list: WritableKeyPath<DictationSettings, [T]>) throws -> SyncApplied {
        try peerTransaction {
            var settings = try savedSettings()
            var entries = settings[keyPath: list].filter { !removed.contains($0.id) }
            let merged = SyncMerge.deduplicate(incoming: incoming.compactMap { T(syncID: $0.id, payload: $0.payload) },
                                               local: entries, id: \.id, name: \.syncName)
            entries.removeAll { entry in merged.losers.contains(entry.id) || merged.keep.contains { $0.id == entry.id } }
            entries += merged.keep
            settings[keyPath: list] = entries.sorted { $0.createdAt < $1.createdAt }
            try put(settings, key: "settings", expires: .distantFuture)
            return SyncApplied(stored: merged.keep.map { SyncVersion(id: $0.id, version: SyncMerge.version(of: $0.syncPayload)) },
                               losers: merged.losers)
        }
    }

    /// Stores other devices' notes as they are and deletes the `removed` ones.
    private func applyNotes(_ incoming: [SyncIncoming], _ removed: [String]) throws -> SyncApplied {
        try peerTransaction {
            for id in removed { try deleteNote(id) }
            let notes = incoming.compactMap { Note(syncID: $0.id, payload: $0.payload) }
            for note in notes { try saveNote(note) }
            return SyncApplied(stored: notes.map { SyncVersion(id: $0.id, version: SyncMerge.version(of: $0.syncPayload)) })
        }
    }

    /// Stores other devices' dictations and deletes the `removed` ones. A new dictation older than
    /// History keeps is skipped here.
    private func applyDictations(_ incoming: [SyncIncoming], _ removed: [String]) throws -> SyncApplied {
        try peerTransaction {
            let now = Date()
            for id in removed.compactMap(UUID.init(uuidString:)) { try removeHistory(id) }
            var stored: [SyncVersion] = []
            for item in incoming {
                guard let id = UUID(uuidString: item.id) else { continue }
                let existing = try connection.blobs("SELECT payload FROM history WHERE id=?", [.text(id.uuidString)]).first
                    .map { try decoder.decode(HistoryEntry.self, from: $0) }
                guard let entry = HistoryEntry(syncID: item.id, payload: item.payload, replacing: existing),
                      entry.hasTranscript,
                      existing != nil || entry.createdAt.addingTimeInterval(HistoryEntry.retention) > now else { continue }
                try saveHistory(entry)
                stored.append(SyncVersion(id: entry.syncID, version: SyncMerge.version(of: entry.syncPayload)))
            }
            return SyncApplied(stored: stored)
        }
    }
}

import Darwin
import Foundation

/// How long a dictation's recording is kept, as on the desktop (`RecordingRetention` in
/// `src-tauri/src/settings.rs`), with its names, so the two read the same. The desktop's Forever
/// is not offered: History keeps a dictation 30 days on iPhone, and a recording goes with it. A
/// saved "forever" reads as 30 days. Text is not affected.
public enum RecordingRetention: CaseIterable, Codable, Sendable, RawRepresentable {
    case oneDay, threeDays, sevenDays, thirtyDays

    /// As on the desktop.
    public static let standard = RecordingRetention.threeDays

    public init?(rawValue: String) {
        switch rawValue {
        case "one_day": self = .oneDay
        case "three_days": self = .threeDays
        case "seven_days": self = .sevenDays
        case "thirty_days", "forever": self = .thirtyDays
        default: return nil
        }
    }

    public var rawValue: String {
        switch self {
        case .oneDay: "one_day"
        case .threeDays: "three_days"
        case .sevenDays: "seven_days"
        case .thirtyDays: "thirty_days"
        }
    }

    /// The age at which a recording goes.
    public var maxAge: TimeInterval {
        let day: TimeInterval = 24 * 60 * 60
        switch self {
        case .oneDay: return day
        case .threeDays: return 3 * day
        case .sevenDays: return 7 * day
        case .thirtyDays: return 30 * day
        }
    }
}

/// Every dictation's recording, kept on this device as the desktop keeps its own: each is
/// `<id>.wav`, the 16 kHz mono 16-bit WAV the keyboard records, named after its dictation's History
/// entry. The keyboard records straight into it, so nothing is copied or converted at Stop.
///
/// A `<id>.waiting` mark tells the keyboard to try again when it next appears. Saving words or
/// confirming silence clears the mark. Both keep the recording for manual Re-transcribe until
/// `RecordingRetention` is over.
public struct DictationRecordings: Sendable {
    public struct Waiting: Equatable, Sendable {
        public let id: UUID
        /// When the recording began, which History dates the dictation by.
        public let createdAt: Date
    }

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// The recording of dictation `id`.
    public func recording(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).wav") }
    private func mark(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).waiting") }

    /// The app and keyboard use separate processes. Lock the WAV itself so a crash or
    /// termination releases the lock, and a different recording can still be used.
    public final class Access: Sendable {
        private let descriptor: Int32
        fileprivate init(_ descriptor: Int32) { self.descriptor = descriptor }
        deinit { Darwin.close(descriptor) }
    }

    public func acquire(_ id: UUID) -> Access? {
        let fd = Darwin.open(recording(id).path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
        return fd < 0 ? nil : Access(fd)
    }

    public func isWaiting(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: mark(id).path) }

    /// A short trip away from the keyboard may also replace its process. Only the recording
    /// hidden mid-dictation may reopen the mic. Other waiting audio is for History alone.
    public struct Hidden: Codable, Equatable, Sendable {
        public let id: UUID
        public let document: UUID?
        public let hiddenAt: Date

        /// Match the microphone's existing allowance for an audio interruption.
        public static let window: TimeInterval = 15

        public func canResume(at now: Date) -> Bool {
            (0..<Self.window).contains(now.timeIntervalSince(hiddenAt))
        }
    }

    private var hiddenURL: URL { directory.appendingPathComponent("hidden-dictation") }

    public func hide(_ id: UUID, document: UUID?, now: Date = Date()) -> Hidden {
        let hidden = Hidden(id: id, document: document, hiddenAt: now)
        try? JSONEncoder().encode(hidden).write(to: hiddenURL, options: .atomic)
        return hidden
    }

    private var hidden: Hidden? {
        guard let data = try? Data(contentsOf: hiddenURL) else { return nil }
        return try? JSONDecoder().decode(Hidden.self, from: data)
    }

    /// Reading does not claim the recording. Storage may still be opening, or the old
    /// keyboard may still hold the lock as iOS replaces it.
    public func hiddenRecording(now: Date = Date()) -> Hidden? {
        guard let hidden, hidden.canResume(at: now), isWaiting(hidden.id) else { return nil }
        return hidden
    }

    public func discardHidden(_ expected: Hidden) {
        guard hidden == expected else { return }
        try? FileManager.default.removeItem(at: hiddenURL)
    }

    public func reopen(_ expected: Hidden, now: Date = Date()) -> (KeyboardPCMFile, Access)? {
        guard expected.canResume(at: now), let access = acquire(expected.id),
              hiddenRecording(now: now) == expected,
              let file = try? KeyboardPCMFile(continuing: recording(expected.id)) else { return nil }
        discardHidden(expected)
        return (file, access)
    }

    /// Readable only once the device has been unlocked after a restart, as the keyboard's
    /// recordings always were: a dictation can still be finishing when the device locks.
    public static let protection = FileProtectionType.completeUntilFirstUserAuthentication

    /// Gets dictation `id`'s recording ready to be made, at `recording(id)`, and marks it waiting
    /// for its text. The mark comes first, so no recording is ever without it until its text is saved.
    public func begin(_ id: UUID) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            #if os(iOS)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: Self.protection])
            #else
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            #endif
            // Recordings are this device's alone, and go within days.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var folder = directory
            try? folder.setResourceValues(values)
        }
        guard fm.createFile(atPath: mark(id).path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Stops automatic retries after a transcript or confirmed silence. The audio stays.
    public func textSaved(_ id: UUID) {
        try? FileManager.default.removeItem(at: mark(id))
    }

    /// Deletes dictation `id`'s recording, such as on Cancel or when its History entry is deleted.
    public func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: mark(id))
        try? FileManager.default.removeItem(at: recording(id))
    }

    /// Whether dictation `id` still has its recording.
    public func contains(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: recording(id).path) }

    /// The dictations that still have their recording.
    public func ids() -> Set<UUID> {
        Set(files().compactMap { $0.pathExtension == "wav" ? Self.id(of: $0) : nil })
    }

    /// The recordings that wait for their text, oldest first.
    public func waiting() -> [Waiting] {
        let fm = FileManager.default
        return files().compactMap { file -> Waiting? in
            guard file.pathExtension == "waiting", let id = Self.id(of: file), fm.fileExists(atPath: recording(id).path) else { return nil }
            return Waiting(id: id, createdAt: Self.created(recording(id)) ?? Date())
        }
        .sorted { $0.createdAt < $1.createdAt }
    }

    /// How long a recording is left to be finished, or to have its History entry saved, before a
    /// sweep may take it for one left behind.
    public static let grace: TimeInterval = 10 * 60

    /// The one rule that removes recordings. A recording goes once it is older than `retention`,
    /// waiting for its text or not, as on the desktop. When `history` is given, the ids of every
    /// dictation in History, a recording whose dictation is no longer there goes too: deleted on
    /// another device, or past History's own time. One still waiting for its text is kept. Files
    /// newer than `grace` are left alone, as a dictation may be saving them right now.
    public func prune(now: Date, retention: RecordingRetention, history: Set<UUID>? = nil) {
        let fm = FileManager.default
        for file in files() {
            guard let id = Self.id(of: file) else { continue }
            let age = now.timeIntervalSince(Self.created(file) ?? now)
            switch file.pathExtension {
            case "wav":
                let expired = age >= retention.maxAge
                let deleted = age >= Self.grace && history?.contains(id) == false && !isWaiting(id)
                guard expired || deleted, let access = acquire(id) else { continue }
                withExtendedLifetime(access) { remove(id) }
            case "waiting":
                // A mark whose recording never began.
                if age >= Self.grace, !fm.fileExists(atPath: recording(id).path) { try? fm.removeItem(at: file) }
            default:
                break
            }
        }
    }

    private func files() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
    }

    private static func id(of file: URL) -> UUID? { UUID(uuidString: file.deletingPathExtension().lastPathComponent) }

    private static func created(_ file: URL) -> Date? {
        try? file.resourceValues(forKeys: [.creationDateKey]).creationDate
    }
}

import Foundation
import Testing
@testable import TalkMateCore

@Suite struct DictationRecordingsTests {
    private func store() -> DictationRecordings {
        DictationRecordings(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("talkmate-recordings-test-\(UUID().uuidString)", isDirectory: true))
    }

    /// Records dictation `id` as the keyboard does, made at `made`.
    @discardableResult
    private func record(_ id: UUID, in recordings: DictationRecordings, made: Date = Date(), samples: [Float] = [0.1, 0.2, 0.3]) throws -> KeyboardPCMFile {
        try recordings.begin(id)
        let file = try KeyboardPCMFile(url: recordings.recording(id))
        try file.append(samples)
        try file.finalize()
        try age(recordings.recording(id), made: made)
        return file
    }

    private func age(_ file: URL, made: Date) throws {
        try FileManager.default.setAttributes([.creationDate: made], ofItemAtPath: file.path)
    }

    @Test func onlyOneReaderCanWorkOnARecordingUntilItIsReleased() throws {
        let keyboard = store()
        defer { try? FileManager.default.removeItem(at: keyboard.directory) }
        let app = DictationRecordings(directory: keyboard.directory)
        let id = UUID(), other = UUID()
        try record(id, in: keyboard, made: Date().addingTimeInterval(-2 * 86_400))
        try record(other, in: keyboard)
        do {
            let access = try #require(keyboard.acquire(id))
            defer { withExtendedLifetime(access) {} }
            #expect(app.acquire(id) == nil)
            #expect(app.acquire(other) != nil)
            app.prune(now: Date(), retention: .oneDay)
            #expect(app.contains(id))
        }
        #expect(app.acquire(id) != nil)
        app.prune(now: Date(), retention: .oneDay)
        #expect(!app.contains(id))
        #expect(keyboard.acquire(id) == nil)
    }

    @Test func retentionMatchesTheDesktop() {
        #expect(RecordingRetention.standard == .threeDays)
        #expect(RecordingRetention.allCases.map(\.rawValue) == ["one_day", "three_days", "seven_days", "thirty_days"])
        #expect(RecordingRetention.threeDays.maxAge == TimeInterval(3 * 86_400))
        // iPhone History keeps a dictation 30 days, so the desktop's Forever reads as that.
        #expect(RecordingRetention(rawValue: "forever") == .thirtyDays)
        #expect(RecordingRetention(rawValue: "never") == nil)
        let decoded = try? JSONDecoder().decode([RecordingRetention].self, from: Data(#"["forever","one_day"]"#.utf8))
        #expect(decoded == [.thirtyDays, .oneDay])
    }

    @Test func aRecordingWaitsForItsTextThenStays() throws {
        let recordings = store()
        defer { try? FileManager.default.removeItem(at: recordings.directory) }
        let id = UUID(), made = Date(timeIntervalSince1970: 1_000_000)
        let samples: [Float] = (0..<4_000).map { sin(Float($0) * 0.01) * 0.5 }
        try record(id, in: recordings, made: made, samples: samples)

        #expect(recordings.waiting() == [DictationRecordings.Waiting(id: id, createdAt: made)])
        let reopened = try KeyboardPCMFile(reading: recordings.recording(id))
        #expect(reopened.sampleCount == samples.count)
        let read = try reopened.readAllSamples()
        try #require(read.count == 4_000)
        #expect(zip(read, samples).allSatisfy { abs($0 - $1) < 1.0 / 16_000 })

        recordings.textSaved(id)
        #expect(recordings.waiting().isEmpty)
        #expect(recordings.contains(id))
        #expect(recordings.ids() == [id])

        recordings.remove(id)
        #expect(!recordings.contains(id))
        #expect(recordings.ids().isEmpty)
    }

    @Test func aRecordingCutOffBeforeItsHeaderWasFinishedStillReads() throws {
        let recordings = store()
        defer { try? FileManager.default.removeItem(at: recordings.directory) }
        let id = UUID()
        try recordings.begin(id)
        let file = try KeyboardPCMFile(url: recordings.recording(id))
        try file.append([Float](repeating: 0.25, count: 1_600))
        // Not finalized, as when iOS ends the keyboard mid-recording.
        #expect(recordings.waiting().map(\.id) == [id])
        let reopened = try KeyboardPCMFile(reading: recordings.recording(id))
        #expect(reopened.sampleCount == 1_600)
        let read = try reopened.readSamples(from: 1_000, count: 10)
        try #require(read.count == 10)
        #expect(read.allSatisfy { abs($0 - 0.25) < 0.001 })
    }

    @Test func aReplacementKeyboardContinuesOneUnfinishedRecording() throws {
        let first = store()
        defer { try? FileManager.default.removeItem(at: first.directory) }
        let id = UUID(), document = UUID(), now = Date()
        try first.begin(id)
        do {
            let file = try KeyboardPCMFile(url: first.recording(id))
            try file.append([0.5, -0.25])
            _ = first.hide(id, document: document, now: now)
            // iOS ended the process before it could finalize the WAV.
        }
        let next = DictationRecordings(directory: first.directory)
        let hidden = try #require(next.hiddenRecording(now: now + 2))
        #expect(hidden.document == document)
        // Dismiss again while opening storage, then race the old keyboard's lock.
        let replacement = DictationRecordings(directory: first.directory)
        do {
            let busy = try #require(first.acquire(id))
            defer { withExtendedLifetime(busy) {} }
            #expect(replacement.reopen(hidden, now: now + 3) == nil)
        }
        #expect(replacement.hiddenRecording(now: now + 4) == hidden)
        let (file, access) = try #require(replacement.reopen(hidden, now: now + 4))
        #expect(next.hiddenRecording(now: now + 4) == nil)
        defer { withExtendedLifetime(access) {} }
        #expect(first.acquire(id) == nil)
        try file.append([0.125, -0.5])
        try file.finalize()
        #expect(next.waiting().map(\.id) == [id])
        #expect(try KeyboardPCMFile(reading: file.url).readAllSamples() == [0.5, -0.25, 0.125, -0.5])
        let wav = try Data(contentsOf: file.url)
        #expect(Array(wav[40..<44]) == [8, 0, 0, 0])
    }

    @Test func aReplacementKeyboardCanResumeBeforeTheFirstSample() throws {
        let first = store()
        defer { try? FileManager.default.removeItem(at: first.directory) }
        let id = UUID(), now = Date()
        try first.begin(id)
        let url = first.recording(id)
        _ = try KeyboardPCMFile(url: url)
        let hidden = first.hide(id, document: UUID(), now: now)
        let next = DictationRecordings(directory: first.directory)
        let (file, access) = try #require(next.reopen(hidden, now: now + 1))
        defer { withExtendedLifetime(access) {} }
        #expect(file.sampleCount == 0)
        try file.append([0.25])
        try file.finalize()
        #expect(try KeyboardPCMFile(reading: url).readAllSamples() == [0.25])
        #expect(next.hiddenRecording(now: now + 2) == nil)

        let bad = UUID()
        try first.begin(bad)
        try Data(repeating: 0, count: KeyboardPCMFile.wavHeaderBytes).write(to: first.recording(bad))
        let invalid = first.hide(bad, document: nil, now: now)
        #expect(next.reopen(invalid, now: now + 1) == nil)
    }

    @Test func aStaleKeyboardCannotClaimOrDiscardANewerInterruption() throws {
        let recordings = store()
        defer { try? FileManager.default.removeItem(at: recordings.directory) }
        let id = UUID(), now = Date()
        try record(id, in: recordings)
        let first = recordings.hide(id, document: UUID(), now: now)
        let second = recordings.hide(id, document: UUID(), now: now + 1)
        recordings.discardHidden(first)
        #expect(recordings.reopen(first, now: now + 2) == nil)
        #expect(recordings.hiddenRecording(now: now + 2) == second)
        recordings.discardHidden(second)
        #expect(recordings.reopen(second, now: now + 2) == nil)
        #expect(recordings.isWaiting(id))
    }

    @Test func onlyRecentInterruptedAudioCanReopenTheMicrophone() throws {
        let recordings = store()
        defer { try? FileManager.default.removeItem(at: recordings.directory) }
        let id = UUID(), now = Date()
        try record(id, in: recordings)
        #expect(recordings.hiddenRecording() == nil)
        let hidden = recordings.hide(id, document: nil, now: now)
        #expect(!hidden.canResume(at: now - 1))
        #expect(recordings.hiddenRecording(now: now + 15) == nil)
        #expect(recordings.reopen(hidden, now: now + 15) == nil)
        #expect(recordings.isWaiting(id))
        do {
            let access = try #require(recordings.acquire(id))
            defer { withExtendedLifetime(access) {} }
            #expect(recordings.reopen(hidden, now: now) == nil)
        }
        recordings.textSaved(id)
        #expect(recordings.reopen(hidden, now: now) == nil)
        #expect(recordings.contains(id))
        recordings.remove(id)
        #expect(recordings.reopen(hidden, now: now) == nil)
    }

    @Test func waitingIsOldestFirst() throws {
        let recordings = store()
        defer { try? FileManager.default.removeItem(at: recordings.directory) }
        let newer = UUID(), older = UUID(), saved = UUID()
        try record(newer, in: recordings, made: Date(timeIntervalSince1970: 2_000))
        try record(older, in: recordings, made: Date(timeIntervalSince1970: 1_000))
        try record(saved, in: recordings, made: Date(timeIntervalSince1970: 500))
        recordings.textSaved(saved)
        #expect(recordings.waiting().map(\.id) == [older, newer])
    }

    @Test func recordingsGoOnceOlderThanTheRetentionWaitingOrNot() throws {
        let recordings = store()
        defer { try? FileManager.default.removeItem(at: recordings.directory) }
        let now = Date(timeIntervalSince1970: 10_000_000)
        let day: TimeInterval = 86_400
        let old = UUID(), oldWaiting = UUID(), recent = UUID()
        try record(old, in: recordings, made: now - 3 * day)
        try record(oldWaiting, in: recordings, made: now - 3 * day - 1)
        try record(recent, in: recordings, made: now - 3 * day + 60)
        recordings.textSaved(old)
        recordings.textSaved(recent)

        recordings.prune(now: now, retention: .threeDays)
        #expect(recordings.ids() == [recent])
        #expect(recordings.waiting().isEmpty)
        // 30 days keeps it a month.
        recordings.prune(now: now + 20 * day, retention: .thirtyDays)
        #expect(recordings.ids() == [recent])
        // A shorter retention takes effect at once.
        recordings.prune(now: now, retention: .oneDay)
        #expect(recordings.ids().isEmpty)
    }

    @Test func aRecordingWhoseDictationLeftHistoryGoesUnlessItWaits() throws {
        let recordings = store()
        defer { try? FileManager.default.removeItem(at: recordings.directory) }
        let now = Date(timeIntervalSince1970: 10_000_000)
        let inHistory = UUID(), deleted = UUID(), waiting = UUID(), justSaved = UUID()
        for id in [inHistory, deleted, waiting] { try record(id, in: recordings, made: now - 3_600) }
        try record(justSaved, in: recordings, made: now - 60)
        recordings.textSaved(inHistory)
        recordings.textSaved(deleted)
        recordings.textSaved(justSaved)

        // `justSaved` is in History a moment from now; the sweep leaves it alone meanwhile.
        recordings.prune(now: now, retention: .threeDays, history: [inHistory])
        #expect(recordings.ids() == [inHistory, waiting, justSaved])
        #expect(recordings.waiting().map(\.id) == [waiting])
    }

    @Test func aMarkWhoseRecordingNeverBeganGoes() throws {
        let recordings = store()
        defer { try? FileManager.default.removeItem(at: recordings.directory) }
        let now = Date(timeIntervalSince1970: 10_000_000)
        let id = UUID()
        try recordings.begin(id)
        let mark = recordings.directory.appendingPathComponent("\(id.uuidString).waiting")
        try age(mark, made: now - 3_600)
        #expect(recordings.waiting().isEmpty)
        recordings.prune(now: now, retention: .threeDays)
        #expect(!FileManager.default.fileExists(atPath: mark.path))
    }
}

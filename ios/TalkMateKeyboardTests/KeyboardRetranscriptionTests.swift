import Foundation
import TalkMateCore
import TalkMateStorage
import Testing
import UIKit

@Test func cancelledProviderRequestsLeaveTheSettingsErrorAlone() async {
    let previous = PersonalAPI.lastFailure
    await #expect(throws: CancellationError.self) {
        try await PersonalAPI.noting { () async throws -> String in throw URLError(.cancelled) }
    }
    let cleanup = Task {
        try await PersonalAPI.noting { () async throws -> String in
            withUnsafeCurrentTask { $0?.cancel() }
            throw APIFailure.failed
        }
    }
    await #expect(throws: CancellationError.self) { try await cleanup.value }
    #expect(PersonalAPI.lastFailure == previous)
}

@MainActor
struct KeyboardRetranscriptionTests {
    private let original = HistoryEntry(id: UUID(), createdAt: Date(), rawText: "old words", finalText: "Old words.", outcome: .cleaned)
    private var updated: HistoryEntry {
        HistoryEntry(id: original.id, createdAt: original.createdAt, rawText: "new words", finalText: "New words.", outcome: .cleaned)
    }

    /// Use a real recording and History store. Only the model's answer is supplied by the test.
    private func withRecording(_ test: (DictationRecordings, TransportStore) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TransportStore(url: directory.appendingPathComponent("history.sqlite"))
        try await store.saveHistory(original)
        let recordings = DictationRecordings(directory: directory)
        let file = try KeyboardPCMFile(url: recordings.recording(original.id))
        try file.append([0.1, 0.3, -0.2])
        try file.finalize()
        try await test(recordings, store)
    }

    @Test func updatesTheSameRowOnceWithoutInsertingOrResettingSearch() async throws {
        try await withRecording { recordings, store in
            let model = OptionsScreenModel()
            model.open(.recents)
            model.load(history: [original], recorded: [], clipboard: [], shortcuts: [])
            model.type("words")
            model.rawShown.insert(original.id)
            let list = model.listID
            var runs = 0
            model.onInsert = { _ in Issue.record("Re-transcribe inserted text") }
            model.onRetranscribe = { entry in
                runs += 1
                return try await KeyboardDictation.replaceTranscript(entry, recordings: recordings, store: store) { file in
                    #expect(file.sampleCount == 3)
                    return updated
                }
            }
            model.retranscribe(original)
            #expect(model.retranscribing == nil)
            model.recorded = recordings.ids()
            model.retranscribe(original)
            model.retranscribe(original)
            #expect(model.retranscribing == original.id)
            await model.retranscription?.value
            #expect(runs == 1)
            #expect(model.retranscribing == nil)
            #expect(model.firstText == updated.finalText)
            #expect(model.query == "words" && model.listID == list)
            #expect(model.history == [updated])
            let saved = try await store.history(limit: 50, now: Date())
            #expect(saved == [updated])
            #expect(recordings.contains(original.id))
        }
    }

    @Test func recordingWithoutWordsCannotInsertAndACompletedRetryStopsAutomaticRetries() async throws {
        try await withRecording { recordings, store in
            let entry = HistoryEntry.noTranscript(id: original.id, createdAt: original.createdAt)
            try await store.deleteHistory(original.id)
            try await store.saveHistory(entry)
            try recordings.begin(entry.id)
            let model = OptionsScreenModel()
            model.open(.recents)
            model.load(history: [entry], recorded: recordings.ids(), clipboard: [], shortcuts: [])
            #expect(model.shownHistory == [entry])
            #expect(!model.returnEnabled)
            #expect(model.firstText == nil)
            model.onRetranscribe = { entry in
                try await KeyboardDictation.replaceTranscript(entry, recordings: recordings, store: store) { _ in
                    #expect(recordings.acquire(entry.id) == nil)
                    return updated
                }
            }
            do {
                let access = try #require(recordings.acquire(entry.id))
                defer { withExtendedLifetime(access) {} }
                model.retranscribe(entry)
                await model.retranscription?.value
                #expect(model.notice?.text == "This recording is already in use")
                #expect(recordings.isWaiting(entry.id))
                #expect(try await store.historyEntry(entry.id) == entry)
            }
            model.retranscribe(entry)
            await model.retranscription?.value
            #expect(model.history == [updated])
            #expect(model.firstText == updated.finalText)
            #expect(!recordings.isWaiting(entry.id))
            #expect(recordings.contains(entry.id))
        }
    }

    @Test func noSpeechOrMissingAudioKeepsTheOriginal() async throws {
        try await withRecording { recordings, store in
            let model = OptionsScreenModel()
            model.open(.recents)
            model.load(history: [original], recorded: recordings.ids(), clipboard: [], shortcuts: [])
            model.onRetranscribe = { entry in
                try await KeyboardDictation.replaceTranscript(entry, recordings: recordings, store: store) { _ in nil }
            }
            model.retranscribe(original)
            await model.retranscription?.value
            #expect(model.notice?.text == "No speech detected")
            #expect(recordings.contains(original.id))
            recordings.remove(original.id)
            model.retranscribe(original)
            await model.retranscription?.value
            #expect(model.notice?.text == "This recording isn't available")
            #expect(!model.recorded.contains(original.id))
            #expect(model.history == [original])
            let saved = try await store.historyEntry(original.id)
            #expect(saved == original)
        }
    }

    @Test func dismissingRecentsDiscardsALateResult() async throws {
        try await withRecording { recordings, store in
            let model = OptionsScreenModel()
            model.open(.recents)
            model.load(history: [original], recorded: recordings.ids(), clipboard: [], shortcuts: [])
            model.onRetranscribe = { [weak model] entry in
                try await KeyboardDictation.replaceTranscript(entry, recordings: recordings, store: store) { _ in
                    model?.close()
                    return updated
                }
            }
            model.retranscribe(original)
            await model.retranscription?.value
            #expect(model.page == nil && model.retranscribing == nil && model.notice == nil)
            let saved = try await store.historyEntry(original.id)
            #expect(saved == original)
            #expect(recordings.contains(original.id))
        }
    }

    @Test func cancelDiscardsTheRecordingAndItsHistoryEvenAfterTheFirstSave() async throws {
        try await withRecording { recordings, store in
            try recordings.begin(original.id)
            await KeyboardDictation.discardIfNew(original.id, isRetry: false, store: store, recordings: recordings)
            #expect(!recordings.contains(original.id))
            #expect(!recordings.isWaiting(original.id))
            #expect(try await store.historyEntry(original.id) == nil)
        }
    }

    @Test func cancellingRetryKeepsTheFailedDictationAndItsWaitingRecording() async throws {
        try await withRecording { recordings, store in
            let failed = HistoryEntry.noTranscript(id: original.id, createdAt: original.createdAt)
            try await store.deleteHistory(original.id)
            try await store.saveHistory(failed)
            try recordings.begin(original.id)
            await KeyboardDictation.discardIfNew(original.id, isRetry: true, store: store, recordings: recordings)
            #expect(recordings.contains(original.id))
            #expect(recordings.isWaiting(original.id))
            #expect(try await store.historyEntry(original.id) == failed)
        }
    }

    @Test func deletingAWaitingRecordingRequiresExclusiveAccess() async throws {
        try await withRecording { recordings, store in
            try recordings.begin(original.id)
            do {
                let access = try #require(recordings.acquire(original.id))
                defer { withExtendedLifetime(access) {} }
                await #expect(throws: StorageError.self) { try await store.deleteHistory(original.id, recordings: recordings) }
                #expect(try await store.historyEntry(original.id) == original)
                #expect(recordings.isWaiting(original.id))
            }
            try await store.deleteHistory(original.id, recordings: recordings)
            #expect(try await store.historyEntry(original.id) == nil)
            #expect(!recordings.isWaiting(original.id))
            #expect(!recordings.contains(original.id))
        }
    }

    @Test func deletionDuringTranscriptionStaysDeleted() async throws {
        try await withRecording { recordings, store in
            let model = OptionsScreenModel()
            model.open(.recents)
            model.load(history: [original], recorded: recordings.ids(), clipboard: [], shortcuts: [])
            model.onRetranscribe = { entry in
                try await KeyboardDictation.replaceTranscript(entry, recordings: recordings, store: store) { _ in
                    try await store.deleteHistory(entry.id)
                    return updated
                }
            }
            model.retranscribe(original)
            await model.retranscription?.value
            #expect(model.history.isEmpty)
            let saved = try await store.historyEntry(original.id)
            #expect(saved == nil)
        }
    }

    @Test func toggleAIEditsSwitchesShownTextAndUpdatesKeys() {
        let model = OptionsScreenModel()
        model.open(.recents)
        model.load(history: [original], recorded: [], clipboard: [], shortcuts: [])
        var keyChanges = 0
        model.onKeysChange = { keyChanges += 1 }

        #expect(model.text(for: original) == original.finalText)
        #expect(model.firstText == original.finalText)

        model.toggleAIEdits(for: original)
        #expect(model.text(for: original) == original.rawText)
        #expect(model.firstText == original.rawText)
        #expect(keyChanges == 1)

        model.toggleAIEdits(for: original)
        #expect(model.text(for: original) == original.finalText)
        #expect(keyChanges == 2)
    }

    @Test func undoKeepsTheStoredTranscriptAndRecordingUntilDeletionCommits() async throws {
        try await withRecording { recordings, store in
            let model = OptionsScreenModel()
            model.open(.recents)
            model.load(history: [original], recorded: recordings.ids(), clipboard: [], shortcuts: [])
            var deletion: Task<Void, Error>?
            model.onDeleteHistory = { id in
                deletion = Task {
                    try await store.deleteHistory(id, recordings: recordings)
                }
            }
            model.toggleAIEdits(for: original)
            model.deleteHistory(original)
            #expect(model.firstText == nil && !model.returnEnabled)
            model.undoLast()
            #expect(deletion == nil)
            #expect(model.firstText == original.rawText)
            #expect(try await store.historyEntry(original.id) == original)
            #expect(recordings.contains(original.id))

            model.deleteHistory(original)
            model.close()
            try await #require(deletion).value
            #expect(try await store.historyEntry(original.id) == nil)
            #expect(!recordings.contains(original.id))
        }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SpeechPreviewTests {
    @Test func onlyProseFieldsCanPreview() {
        func allows(_ keyboard: UIKeyboardType = .default, _ content: UITextContentType? = nil,
                    returnKey: UIReturnKeyType = .default, secure: Bool = false) -> Bool {
            KeyboardViewController.allowsDraft(keyboard: keyboard, returnKey: returnKey, content: content, secure: secure)
        }
        #expect(allows())
        #expect(!allows(secure: true))
        #expect(!allows(returnKey: .search))
        for keyboard: UIKeyboardType in [.namePhonePad, .numbersAndPunctuation, .URL, .emailAddress, .webSearch] {
            #expect(!allows(keyboard))
        }
        for type: UITextContentType in [.creditCardSecurityCode, .creditCardExpiration, .creditCardName,
                                        .cellularEID, .cellularIMEI, .oneTimeCode, .password, .telephoneNumber] {
            #expect(!allows(.default, type))
        }
    }

    @Test func stopBeforeTheFirstQueuedChunkSkipsPreview() async throws {
        let speech = SpeechRecognizer()
        let id = UUID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(SpeechModel.cohereNano.folder)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try KeyboardPCMFile(url: url)
        let samples = [Float](repeating: 0.25, count: SpeechWindow.sampleRate)
        try file.append(samples)
        try file.finalize()
        await speech.stopPreview(id: id)
        await speech.transcribeAhead(samples, from: 0, id: id, directory: directory, page: { _ in
            Issue.record("Late chunk started a decode")
            return "stale"
        }, preview: { _ in Issue.record("Late preview") })
        let result = try await speech.transcribePage(pcmFile: file, directory: directory, id: id) { _ in "finished" }
        #expect(result.text == "finished")
    }

    @Test func stopCancelsTheUnfinishedPassAndKeepsAllAudio() async throws {
        let speech = SpeechRecognizer()
        let id = UUID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(SpeechModel.cohereNano.folder)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try KeyboardPCMFile(url: url)
        let samples = [Float](repeating: 0.25, count: SpeechWindow.sampleRate)
        try file.append(samples)
        try file.append(samples)
        try file.finalize()

        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let page: SpeechRecognizer.WindowHearer = { audio in
            if SpeechRecognizer.previewID != nil {
                signal.yield(())
                try await Task.sleep(for: .seconds(2))
                Issue.record("The unfinished pass ran to completion")
                return "early guess"
            }
            #expect(audio.count == samples.count * 2)
            return "finished words"
        }
        await speech.transcribeAhead(samples, from: 0, id: id, directory: directory, page: page,
                                     preview: { _ in Issue.record("Late preview") })
        for await _ in started { break }
        let result = try await speech.transcribePage(pcmFile: file, directory: directory, id: id, page: page)
        #expect(result.text == "finished words")
    }

    @Test func stoppingDuringACompletedWindowKeepsItAndSkipsThePreview() async throws {
        let speech = SpeechRecognizer()
        let id = UUID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(SpeechModel.cohereNano.folder)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try KeyboardPCMFile(url: url)
        let samples = [Float](repeating: 0.25, count: SpeechWindow.cohere.maxSamples + 16_000)
        try file.append(samples)
        try file.finalize()
        let cut = try #require(SpeechWindow.cut(samples[...], bounds: .cohere))
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        await speech.transcribeAhead(samples, from: 0, id: id, directory: directory, page: { _ in
            await speech.stopPreview(id: id)
            signal.yield(())
            try Task.checkCancellation()
            #expect(SpeechRecognizer.previewID == nil)
            return "first"
        }, preview: { _ in Issue.record("A preview started after Stop") })
        for await _ in started { break }
        let result = try await speech.transcribePage(pcmFile: file, directory: directory, id: id) { audio in
            #expect(audio.count == samples.count - cut)
            return "last"
        }
        #expect(result.text == "first last")
    }
}

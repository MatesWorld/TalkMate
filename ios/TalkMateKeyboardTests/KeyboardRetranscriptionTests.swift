import Foundation
import SQLite3
import TalkMateCore
import TalkMateStorage
import Testing
import UIKit
import WebKit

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

    @Test func microphoneFollowsTheKeyboardAndStopsAtTheHiddenDeadline() async throws {
        let first = UIView(), second = UIView()
        let microphone = KeyboardMicrophone(host: first)
        defer { microphone.tearDown() }
        let page = try #require(first.subviews.compactMap { $0 as? WKWebView }.first)
        // Starting WebKit on a cold simulator can take longer than the microphone test itself.
        // Wait for each message independently and install the synthetic input only after navigation.
        func waitFor(_ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(120)
            while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(ready())
        }
        try await waitFor { !page.isLoading }
        // Drive the recording page with a synthetic input so the test never opens a real mic.
        try await page.evaluateJavaScript("""
            window.track = { readyState: "live", getSettings: () => ({}), stop() { this.readyState = "ended"; } };
            Object.defineProperty(navigator, "mediaDevices", { value: {
              getUserMedia: async () => ({ getAudioTracks: () => [track], getTracks: () => [track] })
            }});
            window.AudioContext = class {
              state = "running"; sampleRate = 16000;
              async resume() {} async close() {}
              createMediaStreamSource() { return { connect() {}, disconnect() {} }; }
              createScriptProcessor() { return { connect() {}, disconnect() {} }; }
            };
            function sample() { node.onaudioprocess({ inputBuffer: { getChannelData: () => [0.5] } }); }
            true;
            """)
        var started = false, interrupted = false
        var currentBuffers: [Bool] = []
        microphone.onEvent = {
            switch $0 {
            case .started: started = true
            case .samples(_, let current): currentBuffers.append(current)
            case .interrupted: interrupted = true
            case .failed: Issue.record("Could not start the test input")
            }
        }
        microphone.start(preferredName: nil, builtInFallback: false)
        try await waitFor { started }
        try await page.evaluateJavaScript("sample()")
        try await waitFor { currentBuffers.count == 1 }
        microphone.setHiddenDeadline(Date() + 15)
        try await page.evaluateJavaScript("sample(); window.queued = appearance; true")
        try await waitFor { currentBuffers.count == 2 }
        microphone.attach(to: second)
        microphone.setHiddenDeadline(nil)
        // An old message arriving after reattachment still contributes audio, but it must
        // not cancel the check for a fresh buffer from the visible page.
        try await page.evaluateJavaScript("""
            post({ type: "pcm", appearance: queued, data: "AEA=" });
            sample();
            """)
        try await waitFor { currentBuffers.count == 4 }
        #expect(page.superview === second)
        microphone.setHiddenDeadline(Date() - 1)
        try await page.evaluateJavaScript("if (node) sample()")
        try await waitFor { interrupted }
        #expect(currentBuffers == [true, true, false, true])
        let state = try await page.evaluateJavaScript("track.readyState") as? String
        #expect(state == "ended")
    }

    @Test func anUnreadableRecordingWaitsButAnEmptyOneGoes() async throws {
        try await withRecording { recordings, store in
            let unreadable = UUID(), empty = UUID()
            try recordings.begin(unreadable)
            let url = recordings.recording(unreadable)
            let shortHeader = Data([1, 2, 3])
            try shortHeader.write(to: url)
            try recordings.begin(empty)
            try KeyboardPCMFile(url: recordings.recording(empty)).finalize()
            await KeyboardDictation.resume(recordings.waiting(), recordings: recordings, store: store, begin: { _ in true }) { _, _, _ in
                Issue.record("No complete samples to transcribe")
            }
            #expect(try Data(contentsOf: url) == shortHeader)
            #expect(recordings.isWaiting(unreadable))
            #expect(!recordings.contains(empty))
            #expect(!recordings.isWaiting(empty))

            let restored = try KeyboardPCMFile(url: url)
            try restored.append([0.25])
            try restored.finalize()
            await KeyboardDictation.resume(recordings.waiting(), recordings: recordings, store: store, begin: { _ in true }) { entry, file, _ in
                let samples = try file.readAllSamples()
                #expect(samples == [0.25])
                recordings.textSaved(entry.id)
            }
            #expect(!recordings.isWaiting(unreadable))
            #expect(recordings.contains(unreadable))
        }
    }

    @Test func failedAndBusyRecordingsDoNotBlockNewerOnes() async throws {
        try await withRecording { recordings, store in
            let ids = [UUID(), UUID(), UUID(), UUID()]
            for id in ids {
                try recordings.begin(id)
                let file = try KeyboardPCMFile(url: recordings.recording(id))
                try file.append([0.25])
                try file.finalize()
            }
            let waiting = recordings.waiting()
            try #require(waiting.count == 4)
            let busy = try #require(recordings.acquire(waiting[1].id))
            defer { withExtendedLifetime(busy) {} }
            var attempted: [UUID] = []
            await KeyboardDictation.resume(waiting, recordings: recordings, store: store, begin: { id in
                guard attempted.count < 2 else { return false }
                attempted.append(id)
                return true
            }) { entry, _, _ in
                #expect(recordings.acquire(entry.id) == nil)
                if entry == waiting[0] { throw SpeechNotHeard() }
                try await store.saveHistory(.init(id: entry.id, createdAt: entry.createdAt, rawText: "ok", finalText: "OK", outcome: .raw))
                recordings.textSaved(entry.id)
            }
            #expect(attempted == [waiting[0].id, waiting[2].id])
            #expect(try await store.historyEntry(waiting[2].id)?.finalText == "OK")
            #expect(!recordings.isWaiting(waiting[2].id))
            for index in [0, 1, 3] {
                #expect(recordings.isWaiting(waiting[index].id))
                #expect(recordings.contains(waiting[index].id))
            }
        }
    }

    @Test func failedWritesCheckTheAudioOnDisk() async throws {
        try await withRecording { recordings, _ in
            let id = UUID()
            try recordings.begin(id)
            let file = try KeyboardPCMFile(url: recordings.recording(id))
            try file.finalize()
            let empty = KeyboardDictation.writeAudio(file) { try $0.append([0.25]) }
            #expect(empty == .empty)
            // Simulate a short write before the first batch's sample count was committed.
            let handle = try FileHandle(forWritingTo: file.url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([0, 32]))
            try handle.close()
            #expect(file.sampleCount == 0)
            let partial = KeyboardDictation.writeAudio(file) { try $0.append([0.5]) }
            #expect(partial == .saved)
            #expect(recordings.isWaiting(id))
            #expect(try KeyboardPCMFile(reading: file.url).readAllSamples() == [0.25])

            let other = UUID()
            try recordings.begin(other)
            let audio = try KeyboardPCMFile(url: recordings.recording(other))
            let failure = KeyboardDictation.writeAudio(audio) { file in
                try file.append([0.5])
                try file.finalize()
                throw CocoaError(.fileWriteUnknown)
            }
            #expect(failure == .saved)
            #expect(recordings.isWaiting(other))
            #expect(try KeyboardPCMFile(reading: audio.url).readAllSamples() == [0.5])
        }
    }

    @Test func appleSpeechOnlyReportsSilenceWhenAnalysisFinished() async throws {
        let timeout = await AppleSpeechRecognizer.recognize(seconds: 0.01) {
            try await Task.sleep(for: .seconds(5))
            return "late"
        }
        let unavailable = await AppleSpeechRecognizer.recognize(seconds: 1) { nil }
        let failed = await AppleSpeechRecognizer.recognize(seconds: 1) { throw CocoaError(.fileReadUnknown) }
        let silent = await AppleSpeechRecognizer.recognize(seconds: 1) { "" }
        let words = await AppleSpeechRecognizer.recognize(seconds: 1) { "words" }
        #expect(timeout == nil)
        #expect(unavailable == nil)
        #expect(failed == nil)
        #expect(silent == "")
        #expect(words == "words")
        for result in [timeout, unavailable, failed] {
            #expect(throws: SpeechNotHeard.self) {
                try KeyboardDictation.confirmSilence(appleText: result, heardByOtherEngine: false, modelAvailable: true)
            }
            try KeyboardDictation.confirmSilence(appleText: result, heardByOtherEngine: true, modelAvailable: true)
        }
        try KeyboardDictation.confirmSilence(appleText: silent, heardByOtherEngine: false, modelAvailable: true)
    }

    @Test func failedInsertRetriesWithFinalTextAndNeverClaimsAnUnsuccessfulSave() async throws {
        try await withRecording { recordings, store in
            try await store.deleteHistory(original.id)
            try recordings.begin(original.id)
            var connection: OpaquePointer?
            let path = recordings.directory.appendingPathComponent("history.sqlite").path
            let opened = sqlite3_open(path, &connection)
            defer { sqlite3_close(connection) }
            try #require(opened == SQLITE_OK)
            let fail = "CREATE TRIGGER fail BEFORE INSERT ON history BEGIN SELECT RAISE(ABORT, 'unavailable'); END"
            try #require(sqlite3_exec(connection, fail, nil, nil, nil) == SQLITE_OK)
            let save = KeyboardDictation.TranscriptSave(store: store, recordings: recordings, isRetry: false)
            await save.first(original, storageLow: true)
            #expect(try await store.historyEntry(original.id) == nil)
            save.spoken = "double zero one two"
            guard case .text(let text, let spoken, _, false, let saved) = await save.finish(updated) else {
                Issue.record("The text should still be available for insertion")
                return
            }
            #expect(text == updated.finalText)
            #expect(spoken == "double zero one two")
            #expect(KeyboardViewController.historyMessage(saved) == "Couldn't save to History")
            #expect(recordings.isWaiting(original.id))
            #expect(recordings.contains(original.id))
            try #require(sqlite3_exec(connection, "DROP TRIGGER fail", nil, nil, nil) == SQLITE_OK)
            guard case .text(_, _, _, false, true) = await save.finish(updated) else {
                Issue.record("The final save did not recover")
                return
            }
            #expect(try await store.historyEntry(original.id) == updated)
            #expect(!recordings.isWaiting(original.id))
        }
    }

    @Test(arguments: [false, true])
    func aDeleteAfterTheFirstSaveOrDuringRetryIsFinal(isRetry: Bool) async throws {
        try await withRecording { recordings, store in
            try recordings.begin(original.id)
            let save = KeyboardDictation.TranscriptSave(store: store, recordings: recordings, isRetry: isRetry)
            if !isRetry {
                try await store.deleteHistory(original.id)
                await save.first(original, storageLow: false)
                #expect(try await store.historyEntry(original.id) == original)
            }
            try await store.deleteHistory(original.id)
            guard case .text(_, _, _, _, false) = await save.finish(updated) else {
                Issue.record("A deleted entry was reported as saved")
                return
            }
            #expect(try await store.historyEntry(original.id) == nil)
            #expect(!recordings.isWaiting(original.id))
        }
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

    @Test func gpuPagePreviewsSubSecondChunksCatchUpAndSkipProlongedSilence() async throws {
        let speech = SpeechRecognizer()
        let id = UUID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(SpeechModel.cohereNano.folder)
        let chunk = SpeechWindow.sampleRate / 10 // 0.1 s (1,600 samples)
        let voice = [Float](repeating: 0.25, count: chunk)
        let silence = [Float](repeating: 0, count: chunk)

        actor Recorder {
            var calls: [(samples: Int, key: String?)] = []
            func record(samples: Int, key: String?) { calls.append((samples, key)) }
        }
        let recorder = Recorder()
        let (done, signal) = AsyncStream.makeStream(of: Int.self)
        let page: SpeechRecognizer.WindowHearer = { audio in
            let key = SpeechRecognizer.previewSessionKey
            await recorder.record(samples: audio.count, key: key)
            signal.yield(audio.count)
            return "words \(audio.count)"
        }

        // First 0.3 s of speech crosses the 0.25 s floor and starts Pass 1 immediately.
        for i in 0..<3 {
            await speech.transcribeAhead(voice, from: i * chunk, id: id, directory: directory, page: page, preview: { _ in })
        }
        for await count in done where count >= 3 * chunk { break }

        // Next 0.1 s of speech triggers another preview with the same window session key.
        await speech.transcribeAhead(voice, from: 3 * chunk, id: id, directory: directory, page: page, preview: { _ in })
        for await count in done where count >= 4 * chunk { break }

        // 1.0 s of trailing silence runs only enough passes to cover 0.4 s of settle time, then stops.
        for i in 4..<14 {
            await speech.transcribeAhead(silence, from: i * chunk, id: id, directory: directory, page: page, preview: { _ in })
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(50))
        let afterSilence = await recorder.calls
        #expect(afterSilence.count >= 3)
        #expect(afterSilence.count < 10)
        let expectedKey = "\(id.uuidString):0"
        #expect(afterSilence.allSatisfy { $0.key == expectedKey })

        // Resuming speech wakes previews immediately.
        await speech.transcribeAhead(voice, from: 14 * chunk, id: id, directory: directory, page: page, preview: { _ in })
        for await count in done where count >= 15 * chunk { break }
        await speech.discardAhead(id: id)
    }

    @Test func quietSpeechAfterLoudBumpStillRunsLivePreviews() async throws {
        let speech = SpeechRecognizer()
        let id = UUID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(SpeechModel.cohereNano.folder)
        let chunk = SpeechWindow.sampleRate / 10 // 0.1 s
        let bump = [Float](repeating: 0.5, count: chunk)
        let quietVoice = [Float](repeating: 0.02, count: chunk)
        let silence = [Float](repeating: 0, count: chunk)

        let (done, signal) = AsyncStream.makeStream(of: Int.self)
        let page: SpeechRecognizer.WindowHearer = { audio in
            signal.yield(audio.count)
            return "words \(audio.count)"
        }

        // Start with a 0.3 s loud mic bump (0.5 RMS).
        for i in 0..<3 {
            await speech.transcribeAhead(bump, from: i * chunk, id: id, directory: directory, page: page, preview: { _ in })
        }
        for await count in done where count >= 3 * chunk { break }

        // Pause past the 0.4 s trailing settle window so previews stop on silence.
        for i in 3..<10 {
            await speech.transcribeAhead(silence, from: i * chunk, id: id, directory: directory, page: page, preview: { _ in })
            try await Task.sleep(for: .milliseconds(15))
        }

        // Normal quiet speech at 0.02 RMS must still wake previews instead of staying suppressed.
        for i in 10..<13 {
            await speech.transcribeAhead(quietVoice, from: i * chunk, id: id, directory: directory, page: page, preview: { _ in })
        }
        for await count in done where count >= 11 * chunk { break }
        await speech.discardAhead(id: id)
    }

    @Test func sustainedLeadingSilenceSkipsDecodingAndClearingPreviewStopsSpeculation() async throws {
        let speech = SpeechRecognizer()
        let id = UUID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(SpeechModel.cohereNano.folder)
        let chunk = SpeechWindow.sampleRate / 10 // 0.1 s
        let silence = [Float](repeating: 0, count: chunk)
        let voice = [Float](repeating: 0.2, count: chunk)

        actor Counter {
            var counts: [Int] = []
            func add(_ n: Int) { counts.append(n) }
        }
        let counter = Counter()
        let (done, signal) = AsyncStream.makeStream(of: Int.self)
        let page: SpeechRecognizer.WindowHearer = { audio in
            await counter.add(audio.count)
            signal.yield(audio.count)
            return "words \(audio.count)"
        }

        // 2.5 s of leading silence should never invoke the page model.
        for i in 0..<25 {
            await speech.transcribeAhead(silence, from: i * chunk, id: id, directory: directory, page: page, preview: { _ in })
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await counter.counts.isEmpty)

        // Speech after sustained leading silence wakes previews immediately.
        await speech.transcribeAhead(voice, from: 25 * chunk, id: id, directory: directory, page: page, preview: { _ in })
        for await count in done where count >= 26 * chunk { break }
        let afterFirstVoice = await counter.counts.count
        #expect(afterFirstVoice == 1)

        // Losing draft ownership (preview: nil) must stop all further speculative page calls.
        for i in 26..<32 {
            await speech.transcribeAhead(voice, from: i * chunk, id: id, directory: directory, page: page, preview: nil)
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(await counter.counts.count == afterFirstVoice)
        await speech.discardAhead(id: id)
    }
}

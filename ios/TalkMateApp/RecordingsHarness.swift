#if DEBUG
import Foundation
import TalkMateCore
import TalkMateStorage

/// Development only: runs kept recordings and Re-transcribe on a phone, through the store, the
/// App Group and `DictationCoordinator` that TalkMate uses, with a bench clip as the dictation.
/// Launch with `-benchmarkWebGPU recordings`; writes `recordings.log` in the bench folder. Its
/// test dictations are deleted at the end, and sync stays off, so none reaches a paired device.
@MainActor
enum RecordingsHarness {
    private static let logName = "recordings.log"

    static func run(status: @escaping (String) -> Void) async {
        WebGPUBenchmark.resetLog(logName)
        let log: (String) -> Void = { status($0); WebGPUBenchmark.appendLog(logName, $0) }
        func check(_ name: String, _ passed: Bool, _ detail: String = "") {
            log("CHECK \(passed ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : ": \(detail)")")
        }
        defer { log("RECORDINGS DONE") }
        guard let recordings = DictationRecordings.shared, let store = try? SharedContainer.open() else {
            return log("ERROR: no App Group")
        }
        guard let clip = WebGPUBenchmark.parityClips().first(where: { $0.0 == "5s" }) ?? WebGPUBenchmark.parityClips().first(where: { $0.1.count > 48_000 }) else {
            return log("ERROR: no bench clip")
        }
        /// Which of the chosen cleanup model's files are in `Models`, by name only.
        func cleanupFiles(_ model: CleanupModel) -> String {
            guard let root = try? SharedModels.root() else { return "no Models folder" }
            return [model.file, "cleanup/LICENSE", "cleanup/README.md"].map { path in
                let size = (try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path))?[.size] as? Int
                return "\(path) \(size.map { "\($0) bytes" } ?? "missing")"
            }.joined(separator: ", ")
        }
        log("before TalkMate opens: shared cleanup \(SharedModels.cleanup?.rawValue ?? "none"), \(cleanupFiles(.precise))")
        let gpu = KeyboardGPUEngine()
        gpu.log = { WebGPUBenchmark.appendLog(logName, $0) }
        check("a missing model manifest entry is never installed", !ModelInstaller.installed([], in: FileManager.default.temporaryDirectory))
        // Exercise a coordinator whose storage never opened, without touching shared data.
        let unopened = DictationCoordinator(gpu: gpu)
        if let draft = unopened.saveNote(html: "<p>Draft</p>") {
            let deleted = await unopened.deleteNote(draft.id)
            check("a draft stays when deletion cannot reach storage", !deleted && unopened.notes == [draft])
        } else { check("a draft is available before storage opens", false) }
        let original = unopened.settings
        do {
            try await unopened.saveSettings { $0.fullStop.toggle() }
            check("settings require storage", false)
        } catch { check("settings stay unchanged when saving fails", unopened.settings == original) }

        let coordinator = DictationCoordinator(gpu: gpu)
        coordinator.syncs = false
        await coordinator.prepare()
        let settings = coordinator.settings
        log("after: shared cleanup \(SharedModels.cleanup?.rawValue ?? "none"), \(cleanupFiles(.precise))")
        check("the chosen cleanup model counts as installed", coordinator.cleanupInUse == settings.cleanupModel,
              "chosen \(settings.cleanupModel.rawValue), in use \(coordinator.cleanupInUse?.rawValue ?? "none")")
        log("clip \(clip.0), speech \(settings.speechModel.rawValue), cleanup \(settings.cleanup ? "on" : "off") with \(settings.cleanupModel.rawValue) (\(coordinator.cleanupInUse == nil ? "not installed" : "installed")), installed \(coordinator.installed.map { "\($0)" }.sorted()), keep \(RecordingRetention.current.rawValue)")

        var made: [UUID] = []
        defer {
            for id in made { recordings.remove(id) }
            Task { for id in made { try? await store.deleteHistory(id) } }
        }
        /// A dictation as the keyboard records it.
        func record(_ id: UUID) throws {
            made.append(id)
            try recordings.begin(id)
            let file = try KeyboardPCMFile(url: recordings.recording(id))
            try file.append(clip.1)
            try file.finalize()
        }
        func age(_ id: UUID, by seconds: TimeInterval) {
            try? FileManager.default.setAttributes([.creationDate: Date().addingTimeInterval(-seconds)], ofItemAtPath: recordings.recording(id).path)
        }

        do {
            // Recorded, waiting for its text, then saved: the recording stays.
            let id = UUID()
            try record(id)
            let stat = try FileManager.default.attributesOfItem(atPath: recordings.recording(id).path)
            check("a recording waits for its text", recordings.waiting().contains { $0.id == id },
                  "\(stat[.size] as? Int ?? 0) bytes for \(String(format: "%.1f", Double(clip.1.count) / 16_000)) s, protection \(stat[.protectionKey] as? String ?? "?")")
            let placeholder = HistoryEntry(id: id, createdAt: Date(), rawText: "placeholder", finalText: "placeholder", outcome: .cleaned)
            try await store.saveHistory(placeholder)
            recordings.textSaved(id)
            check("its text saved, it stays and waits no more", recordings.contains(id) && !recordings.waiting().contains { $0.id == id })
            check("Home offers Re-transcribe for it", coordinator.recordingIDs().contains(id))

            // Interrupt the first local page load. Closing the page must not start a native
            // fallback or replace History. The next run should still work.
            if ComputerStore.active == nil, settings.speechModel == .cohereNano, gpu.speechUsable {
                var interrupted = false
                gpu.onChange = { [weak gpu, weak coordinator] in
                    guard gpu?.speech == .loading else { return }
                    gpu?.onChange = nil
                    interrupted = true
                    coordinator?.interruptRetranscription()
                }
                let failure = await coordinator.retranscribe(placeholder)
                gpu.onChange = nil
                let kept = try await store.historyEntry(id)
                check("interruption preserves History and releases the models",
                      interrupted && failure != nil && kept == placeholder && !coordinator.holdsRetranscriptionModels)
            }

            // Re-transcribe with the AI Text Cleanup setting of now, then with it off and on.
            for cleanup in [nil, false, true] as [Bool?] {
                try await store.saveHistory(placeholder)
                let label = cleanup.map { $0 ? "cleanup on" : "cleanup off" } ?? "the settings of now"
                var loaded = ModelPlacement.native
                gpu.onChange = { [weak gpu] in
                    if gpu?.speech == .loaded { loaded.speechInPage = true }
                    if gpu?.cleanup == .loaded { loaded.cleanupInPage = true }
                }
                let started = ContinuousClock.now
                let failure = await coordinator.retranscribe(placeholder, cleanup: cleanup)
                gpu.onChange = nil
                let entry = try await store.historyEntry(id)
                let elapsed = started.duration(to: .now)
                let on = cleanup ?? settings.cleanup
                let expected: CleanupOutcome = on && coordinator.cleanupInUse != nil ? .cleaned : .raw
                let outcome = entry?.outcome.rawValue ?? "missing"
                check("models released after \(label)", !coordinator.holdsRetranscriptionModels)
                if ComputerStore.active == nil, gpu.usable {
                    check("GPU page loads only the models needed for \(label)",
                          loaded.speechInPage == (settings.speechModel == .cohereNano && gpu.speechUsable)
                          && loaded.cleanupInPage == (on && coordinator.cleanupInUse.map { gpu.cleanupUsable($0.file) } == true))
                }
                check("Re-transcribe with \(label)", failure == nil && entry?.hasTranscript == true
                      && entry?.finalText != placeholder.finalText && entry?.createdAt == placeholder.createdAt && entry?.outcome == expected,
                      "\(failure ?? "ok") in \(elapsed), outcome \(outcome) (expected \(expected.rawValue)): \(entry?.finalText ?? "")")
            }

            // Interrupt the actual page call. Only the coordinator can retry it natively.
            func checkFallback(during method: String, cleanup: Bool) async throws {
                try await store.saveHistory(placeholder)
                var ended = false
                gpu.onCall = { [weak gpu] call in
                    guard call == method else { return }
                    ended = true
                    gpu?.simulatePageEnded()
                }
                let failure = await coordinator.retranscribe(placeholder, cleanup: cleanup)
                gpu.onCall = nil
                let entry = try await store.historyEntry(id)
                check("native fallback after page loss during \(method)", ended && failure == nil
                      && entry?.outcome == (cleanup ? .cleaned : .raw) && entry?.hasTranscript == true
                      && entry?.finalText != placeholder.finalText && !coordinator.holdsRetranscriptionModels,
                      "page ended \(ended), \(failure ?? "ok"), outcome \(entry?.outcome.rawValue ?? "missing")")
            }
            if ComputerStore.active == nil, gpu.support == .supported {
                if settings.speechModel == .cohereNano, gpu.speechUsable {
                    try await checkFallback(during: "transcribe", cleanup: false)
                }
                if let model = coordinator.cleanupInUse, !model.isCustom, gpu.cleanupUsable(model.file) {
                    try await checkFallback(during: "complete", cleanup: true)
                }
            }

            // One rule removes recordings.
            let gone = UUID(), waiting = UUID(), old = UUID()
            try record(gone)
            recordings.textSaved(gone)
            age(gone, by: 3_600)
            try record(waiting)
            age(waiting, by: 3_600)
            try record(old)
            recordings.textSaved(old)
            try await store.saveHistory(HistoryEntry(id: old, createdAt: Date(), rawText: "old", finalText: "old", outcome: .raw))
            age(old, by: RecordingRetention.current.maxAge + 60)
            let revision = coordinator.historyRevision
            await coordinator.pruneRecordings()
            check("Home learns that recordings expired", coordinator.historyRevision > revision && !coordinator.recordingIDs().contains(old))
            check("a recording whose dictation left History goes", !recordings.contains(gone))
            check("a recording waiting for its text stays", recordings.contains(waiting))
            check("a recording older than Keep recordings goes", !recordings.contains(old))
            check("one in History and within Keep recordings stays", recordings.contains(id))

            // Deleting a dictation deletes its recording.
            let deleted = await coordinator.deleteHistory(id)
            let left = try await store.historyEntry(id)
            check("deleting a dictation deletes its recording", deleted && !recordings.contains(id) && left == nil)
        } catch {
            log("ERROR: \(error)")
        }
    }
}
#endif

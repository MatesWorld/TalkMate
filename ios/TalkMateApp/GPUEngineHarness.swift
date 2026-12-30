#if DEBUG
import SwiftUI
import TalkMateCore
import UIKit

/// Development only: runs the keyboard's product path for its GPU page against the native path on
/// a phone, through the same pieces the keyboard uses: `KeyboardGPUEngine` with the shipped engine
/// files and its 8-bit speech decoder, `SpeechRecognizer.transcribePage` with Swift's windows, and
/// `TextCleaner`'s page backend with core's prompts and rules. Launch with
/// `-benchmarkWebGPU product`. Reads the bench's clips and `cases.json` from the App Group's
/// `Library/Caches/webgpu-bench`, and writes `product-parity.json` and `product.log` there.
@MainActor
enum GPUEngineHarness {
    struct Speech: Codable {
        var label: String
        var seconds: Double
        var native = ""
        var page = ""
        var nativeMS = 0.0
        var pageMS = 0.0
        var same: Bool { native == page }
    }

    struct Cleanup: Codable {
        var model: String
        var id: String
        var native = ""
        var nativeOutcome = ""
        var page = ""
        var pageOutcome = ""
        var nativeMS = 0.0
        var pageMS = 0.0
        var same: Bool { native == page && nativeOutcome == pageOutcome }
    }

    struct Combination: Codable {
        var clip: String
        var speech: String
        var cleanup: String
        var text = ""
        var outcome = ""
        var ms = 0.0
    }

    struct Check: Codable {
        var name: String
        var passed: Bool
        var detail: String
    }

    struct Report: Codable {
        var timestamp: String
        var support = ""
        var tierModel = ""
        var nativeSpeechLoadMS = 0.0
        var pageSpeechLoadMS = 0.0
        var speech: [Speech] = []
        var cleanup: [Cleanup] = []
        var combinations: [Combination] = []
        var checks: [Check] = []
        var errors: [String] = []
    }

    private static let logName = "product.log"

    static func run(host: UIView, status: @escaping (String) -> Void) async {
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        WebGPUBenchmark.resetLog(logName)
        let log: (String) -> Void = { status($0); WebGPUBenchmark.appendLog(logName, $0) }
        var report = Report(timestamp: ISO8601DateFormatter().string(from: Date()))
        func fail(_ message: String) { report.errors.append(message); log("ERROR: \(message)") }
        func check(_ name: String, _ passed: Bool, _ detail: String) {
            report.checks.append(Check(name: name, passed: passed, detail: detail))
            log("CHECK \(passed ? "PASS" : "FAIL") \(name): \(detail)")
        }
        func save() {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(report) {
                try? data.write(to: WebGPUBenchmark.benchDir().appendingPathComponent("product-parity.json"))
            }
        }
        KeyboardPreferences.store?.set(false, forKey: KeyboardGPUEngine.forceNativeKey)

        guard let root = try? SharedModels.root() else { fail("no models folder"); save(); return }
        let directory = SpeechRecognizer.directory(in: root, for: .cohereNano)
        let tier = CleanupModel.defaultModel()
        report.tierModel = tier.rawValue
        let engine = KeyboardGPUEngine()
        engine.log = { WebGPUBenchmark.appendLog(logName, $0) }
        engine.appeared(in: host)
        let hearOnPage: SpeechRecognizer.WindowHearer = { [engine] in try await engine.transcribe($0) }
        let speech = SpeechRecognizer()

        // Speech: every clip through Swift's windows, natively and on the page.
        do {
            let t0 = ContinuousClock.now
            try await whileOnScreen(logName: logName) { try await engine.loadSpeech() }
            report.pageSpeechLoadMS = milliseconds(since: t0)
            report.support = engine.support.rawValue
            let t1 = ContinuousClock.now
            try await speech.prewarm(directory: directory)
            report.nativeSpeechLoadMS = milliseconds(since: t1)
            log(String(format: "speech loaded: page %.0f ms, native %.0f ms", report.pageSpeechLoadMS, report.nativeSpeechLoadMS))
        } catch {
            fail("speech load: \(error)")
            save()
            return
        }
        let clips = WebGPUBenchmark.parityClips()
        var heard: [String: String] = [:]
        for (label, samples) in clips {
            var item = Speech(label: label, seconds: Double(samples.count) / 16_000)
            do {
                let file = try pcmFile(samples)
                defer { file.remove() }
                let n0 = ContinuousClock.now
                item.native = try await speech.transcribe(pcmFile: file, directory: directory).text
                item.nativeMS = milliseconds(since: n0)
                let p0 = ContinuousClock.now
                item.page = try await whileOnScreen(logName: logName) { try await speech.transcribePage(pcmFile: file, directory: directory, page: hearOnPage).text }
                item.pageMS = milliseconds(since: p0)
            } catch {
                fail("speech \(label): \(error)")
            }
            heard[label] = item.native
            log(String(format: "speech %@ (%.1f s): native %.0f ms, page %.0f ms, %@", label, item.seconds, item.nativeMS, item.pageMS,
                       item.same ? "same" : "DIFFERENT\n  native: \(item.native)\n  page:   \(item.page)"))
            report.speech.append(item)
            save()
        }

        // Cleanup: the bench's cases, the speech texts, and cases through the whole of core's
        // pipeline (vocabulary, shortcuts, document context, format and style), on every model.
        let cases = (try? JSONDecoder().decode([WebGPUBenchmark.BenchCase].self,
                                               from: Data(contentsOf: WebGPUBenchmark.benchDir().appendingPathComponent("cases.json")))) ?? []
        if cases.isEmpty { fail("cases.json is missing") }
        var jobs = cases.map { Job(id: $0.id, text: $0.text) }
        for label in ["5s", "20s", "30s"] { if let text = heard[label], !text.isEmpty { jobs.append(Job(id: "e2e-\(label)", text: text)) } }
        jobs += pipelineJobs
        let cleaner = TextCleaner()
        for model in CleanupModel.allCases {
            let url = root.appendingPathComponent(model.file)
            guard FileManager.default.fileExists(atPath: url.path) else { fail("\(model.rawValue) is not installed"); continue }
            for job in jobs {
                var item = Cleanup(model: model.rawValue, id: job.id)
                var settings = job.settings
                settings.cleanupModel = model
                do {
                    try await cleaner.prepare(modelURL: url, model: model, style: settings.style)
                    let n0 = ContinuousClock.now
                    let native = try await cleaner.clean(job.text, settings: settings, context: job.context, modelURL: url)
                    item.nativeMS = milliseconds(since: n0)
                    (item.native, item.nativeOutcome) = (native.0, native.1.rawValue)
                    try await whileOnScreen(logName: logName) { try await engine.loadCleanup(file: model.file, prefix: CleanupPrompt.prefix(style: settings.style, model: model)) }
                    let p0 = ContinuousClock.now
                    let page = try await whileOnScreen(logName: logName) { try await cleaner.clean(job.text, settings: settings, context: job.context, runner: engine) }
                    item.pageMS = milliseconds(since: p0)
                    (item.page, item.pageOutcome) = (page.0, page.1.rawValue)
                } catch {
                    fail("cleanup \(model.rawValue) \(job.id): \(error)")
                }
                log(String(format: "cleanup %@ %@: native %.0f ms [%@], page %.0f ms [%@], %@", model.rawValue, job.id,
                           item.nativeMS, item.nativeOutcome, item.pageMS, item.pageOutcome,
                           item.same ? "same" : "DIFFERENT\n  native: \(item.native)\n  page:   \(item.page)"))
                if !item.same {
                    // Each page turn as it came back, to tell a model difference from a host one.
                    let recorder = TurnRecorder(engine: engine)
                    _ = try? await cleaner.clean(job.text, settings: settings, context: job.context, runner: recorder)
                    for line in await recorder.lines { log("  page turn: \(line)") }
                }
                report.cleanup.append(item)
                save()
            }
            await cleaner.unload()
        }

        // The four places the two models can run, end to end, with this phone's cleanup model.
        let tierURL = root.appendingPathComponent(tier.file)
        var settings = DictationSettings()
        settings.cleanupModel = tier
        for label in ["5s", "22s", "30s"] {
            guard let samples = clips.first(where: { $0.0 == label })?.1, !samples.isEmpty else {
                check("combinations \(label) agree", false, "missing clip")
                continue
            }
            for (speechOnPage, cleanupOnPage) in [(true, true), (false, true), (true, false), (false, false)] {
                var item = Combination(clip: label, speech: speechOnPage ? "page" : "native", cleanup: cleanupOnPage ? "page" : "native")
                do {
                    let file = try pcmFile(samples)
                    defer { file.remove() }
                    let t0 = ContinuousClock.now
                    let raw = speechOnPage
                        ? try await whileOnScreen(logName: logName) { try await speech.transcribePage(pcmFile: file, directory: directory, page: hearOnPage).text }
                        : try await speech.transcribe(pcmFile: file, directory: directory).text
                    guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        fail("combination \(label): no speech")
                        continue
                    }
                    if cleanupOnPage {
                        try await whileOnScreen(logName: logName) { try await engine.loadCleanup(file: tier.file, prefix: CleanupPrompt.prefix(style: settings.style, model: tier)) }
                    }
                    let (text, outcome) = cleanupOnPage
                        ? try await whileOnScreen(logName: logName) { try await cleaner.clean(raw, settings: settings, context: nil, runner: engine) }
                        : try await cleaner.clean(raw, settings: settings, context: nil, modelURL: tierURL)
                    (item.text, item.outcome, item.ms) = (text, outcome.rawValue, milliseconds(since: t0))
                } catch {
                    fail("combination \(label) \(item.speech)+\(item.cleanup): \(error)")
                }
                log(String(format: "combination %@ speech %@ + cleanup %@: %.0f ms [%@] %@", label, item.speech, item.cleanup,
                           item.ms, item.outcome, item.text))
                report.combinations.append(item)
            }
            let successes = report.combinations.filter {
                $0.clip == label && $0.outcome == CleanupOutcome.cleaned.rawValue && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let texts = Set(successes.map(\.text))
            check("combinations \(label) agree", successes.count == 4 && texts.count == 1,
                  "\(successes.count) of 4 succeeded, \(texts.count) distinct texts")
            save()
        }
        await cleaner.unload()

        engine.release(because: "harness")

        // Lifecycle and fallback.
        guard let probe = clips.first(where: { $0.0 == "22s" }),
              let expected = report.speech.first(where: { $0.label == probe.0 })?.native,
              !expected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            fail("lifecycle checks need a transcribed 22s clip")
            await speech.unload()
            save()
            return
        }
        func pageText() async throws -> String {
            let file = try pcmFile(probe.1)
            defer { file.remove() }
            return try await speech.transcribePage(pcmFile: file, directory: directory, page: hearOnPage).text
        }

        func interruptNextCall(_ method: String, _ interrupt: @escaping () -> Void) {
            engine.onCall = { call in
                guard call == method else { return }
                engine.onCall = nil
                interrupt()
            }
        }

        // A load while hidden waits for the keyboard to appear.
        engine.release(because: "harness")
        engine.hidden()
        var hiddenError: GPUEngineError?
        do { try await engine.loadSpeech() } catch { hiddenError = error as? GPUEngineError }
        check("a load while hidden is deferred", hiddenError == .interrupted && engine.speech == .none && !engine.holdsModels,
              "error \(String(describing: hiddenError)), state \(engine.speech), page open \(engine.holdsModels)")
        engine.appeared(in: host)
        for _ in 0..<600 where engine.speech != .loaded { try? await Task.sleep(for: .milliseconds(100)) }
        check("the deferred load runs on appearing", engine.speech == .loaded, "state \(engine.speech)")

        // Hidden briefly during a call: nothing it did is kept, and it runs again on screen, with
        // the right text and no native load.
        func brieflyHide<T>(during method: String, work: @MainActor () async throws -> T) async -> T? {
            var reappear: Task<Void, Never>?
            var retried = false
            interruptNextCall(method) {
                engine.hidden()
                engine.onRetry = { if $0 == method { retried = true } }
                reappear = Task {
                    try? await Task.sleep(for: .seconds(1))
                    engine.appeared(in: host)
                }
            }
            let result = try? await work()
            engine.onCall = nil
            engine.onRetry = nil
            await reappear?.value
            return retried ? result : nil
        }
        let hiddenResult = await brieflyHide(during: "transcribe") { try await pageText() }
        check("hidden briefly during a call runs again on screen", hiddenResult == expected,
              "result \(hiddenResult ?? "no successful transcription retry")")

        // The same for a cleanup turn: it runs again on screen, and gives the page's own text.
        if let job = jobs.first(where: { $0.id == "pipeline-email" }) ?? jobs.first,
           let pageBefore = report.cleanup.first(where: { $0.model == tier.rawValue && $0.id == job.id })?.page {
            var settings = job.settings
            settings.cleanupModel = tier
            do {
                try await whileOnScreen(logName: logName) { try await engine.loadCleanup(file: tier.file, prefix: CleanupPrompt.prefix(style: settings.style, model: tier)) }
                let cleaned = await brieflyHide(during: "complete") {
                    try await cleaner.clean(job.text, settings: settings, context: job.context, runner: engine)
                }
                check("cleanup hidden briefly during a turn runs again on screen",
                      !pageBefore.isEmpty && cleaned?.0 == pageBefore && cleaned?.1 == .cleaned,
                      "result \(cleaned?.0 ?? "no successful cleanup retry")")
            } catch {
                fail("cleanup retry check: \(error)")
            }
            await cleaner.unload()
        }

        // Hidden past the wait: the call is interrupted, for native to hear it, and the next call is right.
        engine.interruptionWait = .seconds(1)
        interruptNextCall("transcribe") { engine.hidden() }
        let longHideResult = await Task { try await pageText() }.result
        let wasHidden = !engine.visible
        engine.onCall = nil
        engine.appeared(in: host)
        engine.interruptionWait = .seconds(10)
        let afterHide = try? await pageText()
        switch longHideResult {
        case .success:
            check("hidden past the wait", false, "the call completed without interruption")
        case .failure(let error):
            check("hidden past the wait", wasHidden && error as? GPUEngineError == .interrupted && afterHide == expected,
                  "error \(error); next call \(afterHide == expected ? "same" : "different: \(afterHide ?? "nil")")")
        }

        // A recording with no speech: the page and native both hear no words, which is what lets
        // the keyboard trust the page's "no words" without loading native.
        let quiet: [(String, [Float])] = [
            ("silence", [Float](repeating: 0, count: 33_600)),
            ("room noise", (0..<33_600).map { _ in Float.random(in: -0.003...0.003) }),
        ]
        for (label, samples) in quiet {
            if let file = try? pcmFile(samples) {
                let page = try? await whileOnScreen(logName: logName) { try await speech.transcribePage(pcmFile: file, directory: directory, page: hearOnPage).text }
                let native = try? await speech.transcribe(pcmFile: file, directory: directory).text
                file.remove()
                check("2.1 s of \(label): page and native hear no words", page == "" && native == "",
                      "page \(page.map { $0.isEmpty ? "no words" : "\"\($0)\"" } ?? "failed"), native \(native.map { $0.isEmpty ? "no words" : "\"\($0)\"" } ?? "failed")")
            } else {
                check("2.1 s of \(label)", false, "could not prepare audio")
            }
        }

        // Release and reload.
        engine.release(because: "harness")
        let reloaded = try? await pageText()
        check("release and reload", reloaded == expected && engine.speech == .loaded, "after reload \(reloaded == expected ? "same" : "different: \(reloaded ?? "nil")")")

        // Test engine failure and recovery here. RecordingsHarness tests the coordinator's
        // automatic native fallback for both speech and cleanup.
        interruptNextCall("transcribe") { engine.simulatePageEnded() }
        let dyingResult = await Task { try await pageText() }.result
        let ended = engine.onCall == nil
        engine.onCall = nil
        let reopened = try? await pageText()
        check("speech: page loss fails the call and the page reopens",
              ended && (try? dyingResult.get()) == nil && reopened == expected, "page call \(dyingResult)")

        if let job = jobs.first(where: { $0.id == "long" }) ?? jobs.first {
            var settings = job.settings
            settings.cleanupModel = tier
            do {
                try await engine.loadCleanup(file: tier.file, prefix: CleanupPrompt.prefix(style: settings.style, model: tier))
                interruptNextCall("complete") { engine.simulatePageEnded() }
                let cleaned = try? await cleaner.clean(job.text, settings: settings, context: job.context, runner: engine)
                let ended = engine.onCall == nil
                engine.onCall = nil
                check("cleanup: page loss fails the turn", ended && cleaned == nil, "page ended \(ended)")
            } catch {
                fail("cleanup did not load for the page loss check: \(error)")
            }
            await cleaner.unload()
        }

        // Loads asked for one after another with different prompts all end, the last one loaded.
        do {
            let styles: [CleanupStyle] = [.formal, .semiCasual, .semiFormal]
            let loads = styles.map { style in
                Task { try await engine.loadCleanup(file: tier.file, prefix: CleanupPrompt.prefix(style: style, model: tier)) }
            }
            var ended = 0
            for load in loads where (try? await load.value) != nil { ended += 1 }
            let last = try? await engine.tokenCount("ok")
            check("overlapping cleanup loads all end", ended == styles.count && engine.cleanup == .loaded && last != nil,
                  "\(ended) of \(styles.count) ended, state \(engine.cleanup)")
        }

        // A dictation waits for a load under way only so long; the load goes on for the next one.
        engine.release(because: "harness")
        var shortWait: GPUEngineError?
        do { try await engine.loadSpeech(waitingAtMost: .milliseconds(50)) } catch { shortWait = error as? GPUEngineError }
        for _ in 0..<300 where engine.speech != .loaded { try? await Task.sleep(for: .milliseconds(100)) }
        check("a dictation waits for a page load only so long", shortWait == .notLoaded && engine.speech == .loaded,
              "wait \(String(describing: shortWait)), then \(engine.speech)")

        // A cancelled call lets go at once, and the next call is right.
        let cancelled = Task { try await pageText() }
        var cancelledAt: ContinuousClock.Instant?
        interruptNextCall("transcribe") {
            cancelledAt = .now
            cancelled.cancel()
        }
        let cancelResult = await cancelled.result
        engine.onCall = nil
        let cancelMS = cancelledAt.map { milliseconds(since: $0) } ?? .infinity
        let wasCancelled: Bool
        switch cancelResult {
        case .failure(let error): wasCancelled = error is CancellationError
        case .success: wasCancelled = false
        }
        let afterCancel = try? await pageText()
        check("a cancelled call lets go at once", wasCancelled && cancelMS < 300 && afterCancel == expected,
              String(format: "%.0f ms, %@; next call %@", cancelMS, "\(cancelResult)", afterCancel == expected ? "same" : "different"))

        // iOS ending the page while the keyboard is away is not the page's fault: it does not count.
        engine.hidden()
        engine.simulatePageEnded()
        engine.appeared(in: host)
        _ = try? await engine.loadSpeech()
        engine.hidden()
        engine.simulatePageEnded()
        engine.appeared(in: host)
        let afterHiddenEnds = try? await pageText()
        check("the page ending while hidden does not count", engine.usable && afterHiddenEnds == expected,
              "usable \(engine.usable), next call \(afterHiddenEnds == expected ? "same" : "different")")
        // Past the moment the GPU takes to come back, so an end now counts.
        try? await Task.sleep(for: .seconds(1.2))

        // Twice with nothing through in between, and the page stays closed in this process.
        _ = try? await pageText()
        engine.simulatePageEnded()
        try? await engine.loadSpeech()
        engine.simulatePageEnded()
        var closedError: GPUEngineError?
        do { try await engine.loadSpeech() } catch { closedError = error as? GPUEngineError }
        check("a page ending twice in a row stays closed", !engine.usable && closedError == .unsupported && !engine.holdsModels,
              "usable \(engine.usable), next load \(String(describing: closedError))")

        // The development override sends everything native.
        KeyboardPreferences.store?.set(true, forKey: KeyboardGPUEngine.forceNativeKey)
        check("the development override turns the page off", !KeyboardGPUEngine().usable, "override on")
        KeyboardPreferences.store?.set(false, forKey: KeyboardGPUEngine.forceNativeKey)

        engine.release(because: "harness done")
        await speech.unload()
        let differences = report.speech.filter { !$0.same }.count + report.cleanup.filter { !$0.same }.count
        log("PRODUCT PARITY DONE: \(differences) differences, \(report.checks.filter { !$0.passed }.count) failed checks, \(report.errors.count) errors")
        save()
    }

    /// Passes turns to the page and notes what each one returned.
    private actor TurnRecorder: CleanupTurnRunner {
        let engine: KeyboardGPUEngine
        var lines: [String] = []
        init(engine: KeyboardGPUEngine) { self.engine = engine }

        func tokenCount(_ text: String) async throws -> Int {
            let count = try await engine.tokenCount(text)
            lines.append("reply source \(count) tokens, limit \(CleanupPipeline.replyTokenLimit(count))")
            return count
        }

        func complete(prompt: String, draftSource: String, replyLimit: Int) async throws -> CleanupTurnOutput {
            let turn = try await engine.complete(prompt: prompt, draftSource: draftSource, replyLimit: replyLimit)
            let text = String(decoding: turn.pieces.flatMap { $0 }, as: UTF8.self)
            lines.append("\(turn.pieces.count) tokens, end of generation \(turn.endedByModel), remaining \(turn.remaining): \(text.debugDescription)")
            return turn
        }
    }

    private struct Job {
        var id: String
        var text: String
        var settings = DictationSettings()
        var context: CleanupContext?
    }

    /// Cases through the whole of core's pipeline: Vocabulary and Shortcuts in the
    /// prompt, the text around the cursor, the email format, and each style.
    private static var pipelineJobs: [Job] {
        var vocabulary = DictationSettings()
        vocabulary.vocabulary = [VocabularyTerm("Priya", aliases: ["pria"]), VocabularyTerm("TalkMate", aliases: ["talk mate"])]
        vocabulary.shortcuts = [VoiceShortcut(phrase: "team address", replacement: "team@example.com")]
        var email = DictationSettings()
        email.format = .email
        var formal = DictationSettings()
        formal.style = .formal
        var casual = DictationSettings()
        casual.style = .semiCasual
        let context = ContextualCleanup.window(DocumentContext(before: "Thanks for the notes from yesterday. ",
                                                               after: " Let me know if Friday still works."))
        return [
            Job(id: "pipeline-vocabulary", text: "um so pria said the talk mate build is ready, send it to the team address when you can", settings: vocabulary),
            Job(id: "pipeline-context", text: "uh i looked at the draft and i think we should cut the second section", context: context),
            Job(id: "pipeline-context-short", text: "sounds good", context: context),
            Job(id: "pipeline-email", text: "hi mark just checking in on the invoice from last week uh can you confirm it went out thanks anna", settings: email),
            Job(id: "pipeline-formal", text: "so yeah the server went down at like two and we got it back up by three", settings: formal),
            Job(id: "pipeline-casual", text: "We will need to reschedule the meeting because the room is not available.", settings: casual),
            Job(id: "pipeline-tiny", text: "ok"),
        ]
    }

    private static func pcmFile(_ samples: [Float]) throws -> KeyboardPCMFile {
        let file = try KeyboardPCMFile(url: FileManager.default.temporaryDirectory.appendingPathComponent("harness-\(UUID().uuidString).wav"))
        try file.append(samples)
        try file.finalize()
        return file
    }
}

/// Runs `work` again while the phone hides TalkMate, such as when it locks: the page keeps
/// nothing from a hidden run, which is what the keyboard relies on, and the run goes on once
/// TalkMate is back. Up to ten minutes.
@MainActor
func whileOnScreen<T>(logName: String, _ work: () async throws -> T) async throws -> T {
    for _ in 0..<300 {
        do { return try await work() } catch GPUEngineError.interrupted {
            WebGPUBenchmark.appendLog(logName, "interrupted: TalkMate was hidden, trying again")
            try await Task.sleep(for: .seconds(2))
        }
    }
    throw GPUEngineError.interrupted
}

/// A small on-screen view for the GPU page, which runs GPU work only in a window.
struct GPUEngineHarnessView: UIViewRepresentable {
    let run: @MainActor (UIView, @escaping (String) -> Void) async -> Void
    let onStatus: (String) -> Void

    func makeUIView(context: Context) -> UIView {
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 4, height: 4))
        Task { @MainActor in
            // Once the view is in the window.
            try? await Task.sleep(for: .milliseconds(500))
            await run(host, onStatus)
        }
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
#endif

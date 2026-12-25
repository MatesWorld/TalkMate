#if DEBUG
import SwiftUI
import TalkMateCore
import UIKit

/// Development only: what the keyboard's GPU page path holds on to over many uses, and how long
/// Stop takes before the page runs, through the pieces the keyboard uses: `KeyboardGPUEngine`,
/// `SpeechRecognizer`'s windows ahead and at Stop, `TextCleaner` on the page, and `ComputerLink`.
/// Launch with `-benchmarkWebGPU loops`; writes `loops.log` in the bench folder.
@MainActor
enum LoopsHarness {
    private static let logName = "loops.log"
    /// Growth per cycle above this fails. A kept 30 s window is 1.9 MB as samples and 2.6 MB as
    /// the text the page is sent.
    private static let growthLimitMB = 0.5

    static func run(host: UIView, status: @escaping (String) -> Void) async {
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        WebGPUBenchmark.resetLog(logName)
        let log: (String) -> Void = { status($0); WebGPUBenchmark.appendLog(logName, $0) }
        var failed = 0
        func check(_ name: String, _ passed: Bool, _ detail: String) {
            if !passed { failed += 1 }
            log("CHECK \(passed ? "PASS" : "FAIL") \(name): \(detail)")
        }
        defer { log("LOOPS DONE: \(failed) failed checks") }
        guard let root = try? SharedModels.root() else { return log("ERROR: no models folder") }
        let clips = WebGPUBenchmark.parityClips()
        guard let long = clips.first(where: { $0.0 == "30s" }), let short = clips.first(where: { $0.0 == "5s" }) else {
            return log("ERROR: the 5 s and 30 s bench clips are missing")
        }
        let directory = SpeechRecognizer.directory(in: root, for: .cohereNano)
        let tier = CleanupModel.defaultModel()
        var settings = DictationSettings()
        settings.cleanupModel = tier
        let prefix = CleanupPrompt.prefix(style: settings.style, model: tier)
        let engine = KeyboardGPUEngine()
        engine.log = { WebGPUBenchmark.appendLog(logName, $0) }
        engine.appeared(in: host)
        let hear: SpeechRecognizer.WindowHearer = { [engine] in try await engine.transcribe($0) }
        let speech = SpeechRecognizer()
        let cleaner = TextCleaner()

        /// One dictation as the keyboard runs it: the audio is handed over a second at a time while
        /// it records, as `transcribeAhead` does, then Stop asks the computer and transcribes on the
        /// page, then the page cleans. Returns the step times in milliseconds.
        func dictate(_ samples: [Float], cleans: Bool) async throws -> (computer: Double, speech: Double, cleanup: Double) {
            let id = UUID()
            let file = try KeyboardPCMFile(url: FileManager.default.temporaryDirectory.appendingPathComponent("loops-\(id).wav"))
            defer { file.remove() }
            var offset = 0
            while offset < samples.count {
                let chunk = Array(samples[offset..<min(offset + 16_000, samples.count)])
                try file.append(chunk)
                await speech.transcribeAhead(chunk, from: offset, id: id, directory: directory, page: hear)
                offset += chunk.count
            }
            try file.finalize()
            let t0 = ContinuousClock.now
            _ = await ComputerLink.shared.reached()
            let t1 = ContinuousClock.now
            let raw = try await onScreen { try await speech.transcribePage(pcmFile: file, directory: directory, id: id, page: hear).text }
            let t2 = ContinuousClock.now
            if cleans {
                try await onScreen { try await engine.loadCleanup(file: tier.file, prefix: prefix) }
                _ = try await onScreen { try await cleaner.clean(raw, settings: settings, context: nil, runner: engine) }
            }
            return (ms(t0, t1), ms(t1, t2), ms(t2, .now))
        }

        // Stop, after the paired computer's minute away is over, as in the keyboard's log: the
        // keyboard asks it at Stop. Its away time is put back afterwards.
        do {
            try await onScreen { try await engine.loadSpeech() }
            let inUse = ComputerStore.active != nil
            let away = ComputerStore.awayUntil
            log("stop: computer \(inUse ? "paired, away until \(away == .distantPast ? "answered last" : away.formatted(date: .omitted, time: .standard))" : "not in use")")
            var computerTimes: [Double] = []
            for (label, samples) in [short, long, short, long] {
                if inUse { ComputerStore.awayUntil = Date().addingTimeInterval(-1) }
                let steps = try await dictate(samples, cleans: false)
                computerTimes.append(steps.computer)
                log(String(format: "stop %@: computer %.0f ms, speech %.0f ms", label, steps.computer, steps.speech))
                // A question the computer is still asked in the background ends before the next.
                try? await Task.sleep(for: .seconds(2))
            }
            if inUse {
                ComputerStore.awayUntil = away
                check("Stop does not wait for a computer that was away", computerTimes.allSatisfy { $0 < 100 },
                      computerTimes.map { String(format: "%.0f", $0) }.joined(separator: ", ") + " ms")
            }
        } catch {
            log("ERROR: stop: \(error)")
        }

        // Open, load both models, dictate and clean, release: as the keyboard does each time it
        // comes back after five minutes away.
        var cycles: [Double] = []
        for cycle in 1...8 {
            do {
                try await onScreen { try await engine.loadSpeech() }
                try await onScreen { try await engine.loadCleanup(file: tier.file, prefix: prefix) }
                _ = try await dictate(long.1, cleans: true)
            } catch {
                log("ERROR: cycle \(cycle): \(error)")
            }
            engine.hidden()
            engine.release(because: "harness cycle")
            engine.appeared(in: host)
            try? await Task.sleep(for: .seconds(1))
            cycles.append(FootprintSampler.currentMB())
            log(String(format: "cycle %d: footprint %.1f MB, page closed %@", cycle, cycles.last!, engine.holdsModels ? "no" : "yes"))
        }
        check("open, load both, dictate, release: memory stays flat", growth(cycles) < growthLimitMB,
              String(format: "%.2f MB a cycle from the third (%@)", growth(cycles), cycles.map { String(format: "%.1f", $0) }.joined(separator: " ")))

        // Many dictations on one page.
        var dictations: [Double] = []
        do {
            try await onScreen { try await engine.loadSpeech() }
            for n in 1...15 {
                _ = try await dictate(long.1, cleans: true)
                try? await Task.sleep(for: .milliseconds(500))
                dictations.append(FootprintSampler.currentMB())
                log(String(format: "dictation %d: footprint %.1f MB", n, dictations.last!))
            }
        } catch {
            log("ERROR: dictations: \(error)")
        }
        check("dictations on one page: memory stays flat", dictations.count == 15 && growth(dictations) < growthLimitMB,
              String(format: "%.2f MB a dictation from the third (%@)", growth(dictations), dictations.map { String(format: "%.1f", $0) }.joined(separator: " ")))

        engine.release(because: "harness done")
        await cleaner.unload()
    }

    /// Average growth per step from the third on: the first two warm up caches.
    private static func growth(_ footprints: [Double]) -> Double {
        guard footprints.count > 3 else { return .infinity }
        return (footprints.last! - footprints[2]) / Double(footprints.count - 3)
    }

    /// Runs `work` again while TalkMate is hidden, such as when the phone locks.
    private static func onScreen<T>(_ work: () async throws -> T) async throws -> T {
        for _ in 0..<300 {
            do { return try await work() } catch GPUEngineError.interrupted {
                WebGPUBenchmark.appendLog(logName, "interrupted: TalkMate was hidden, trying again")
                try await Task.sleep(for: .seconds(2))
            }
        }
        throw GPUEngineError.interrupted
    }

    private static func ms(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Double {
        from.duration(to: to) / .milliseconds(1)
    }
}

/// A small on-screen view for the GPU page, which runs GPU work only in a window.
struct LoopsHarnessView: UIViewRepresentable {
    let onStatus: (String) -> Void

    func makeUIView(context: Context) -> UIView {
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 4, height: 4))
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            await LoopsHarness.run(host: host, status: onStatus)
        }
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
#endif

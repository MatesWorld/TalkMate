#if DEBUG
import Accelerate
import AVFoundation
@preconcurrency import CoreML
import Darwin
import FluidAudio
import Foundation
import llama
import os
import SwiftUI
import TalkMateCore
import WebKit

/// Development-only measurement of model preparation on a phone. Launch with
/// `-benchmarkModels`; add the environment `GGML_METAL_DEVICES=1` and `-benchmarkSequential` to
/// reproduce the earlier behavior. It replays a dictation with synthetic audio and a fixed sample
/// transcript, so no microphone or user text is involved, and writes Documents/model-benchmark-<mode>.json.
/// Timing starts at Stop after both preparations finish, so it does not cover a Stop during preparation.
/// Add `-benchmarkIdle` to measure dictation after the models sit idle instead (see `runIdle`).
@MainActor
enum ModelBenchmark {
    /// The first installed speech model, as the picker lists them.
    private static func installedSpeechDirectory(in root: URL) -> URL {
        let model = SpeechModel.allCases.first { FileManager.default.fileExists(atPath: root.appendingPathComponent($0.folder).path) } ?? .cohereNano
        return SpeechRecognizer.directory(in: root, for: model)
    }

    /// The first installed cleanup model.
    private static func installedCleanupModel(in root: URL) -> CleanupModel {
        CleanupModel.allCases.first { FileManager.default.fileExists(atPath: root.appendingPathComponent($0.file).path) } ?? CleanupModel.defaultModel()
    }

    struct Iteration: Codable {
        var speechPrepareMS = 0.0
        var cleanupPrepareMS = 0.0
        var transcribeMS = 0.0
        var cleanMS = 0.0
        var stopToResultMS = 0.0
        var peakRecordingMB = 0.0
        var peakAfterStopMB = 0.0
        var outcome = ""
    }
    struct Report: Codable {
        var mode = ""
        var metalDevices = ""
        var baselineMB = 0.0
        var iterations: [Iteration] = []
        var error: String?
    }

    static func run(status: @escaping (String) -> Void) async {
        if ProcessInfo.processInfo.arguments.contains("-benchmarkIdle") { return await runIdle(status: status) }
        let parallel = !ProcessInfo.processInfo.arguments.contains("-benchmarkSequential")
        var report = Report(mode: parallel ? "parallel" : "sequential",
                            metalDevices: ProcessInfo.processInfo.environment["GGML_METAL_DEVICES"] ?? "0 (default)")
        do {
            let root = try SharedModels.root()
            let speechDirectory = installedSpeechDirectory(in: root)
            let checkpoint = installedCleanupModel(in: root)
            let cleanupModel = root.appendingPathComponent(checkpoint.file)
            let speech = SpeechRecognizer()
            let cleaner = TextCleaner()
            let sampler = FootprintSampler()
            defer { sampler.stop() }
            report.baselineMB = FootprintSampler.currentMB()
            // Four seconds of quiet noise stand in for speech; the transcript below drives cleanup.
            let samples = (0..<64_000).map { _ in Float.random(in: -0.01...0.01) }
            let transcript = "um so i think we should move the meeting to thursday at three because uh john can't make it on wednesday and we also need to send the budget numbers to sarah before then"
            for index in 1...3 {
                status("Iteration \(index) of 3")
                var iteration = Iteration()
                sampler.reset()
                let recording = ContinuousClock.now
                async let speechReady: Double = timed { try await speech.prewarm(directory: speechDirectory) }
                async let cleanupReady: Double = parallel ? timed { try await cleaner.prepare(modelURL: cleanupModel, model: checkpoint, style: .semiFormal) } : 0
                // A four-second recording; preparation overlaps it.
                try await Task.sleep(until: recording.advanced(by: .seconds(4)), clock: .continuous)
                iteration.speechPrepareMS = try await speechReady
                iteration.cleanupPrepareMS = try await cleanupReady
                iteration.peakRecordingMB = sampler.peakMB
                sampler.reset()
                let stop = ContinuousClock.now
                iteration.transcribeMS = try await timed { _ = try await speech.transcribe(samples: samples, directory: speechDirectory) }
                // The earlier behavior released recognition before cleanup loaded.
                if !parallel { await speech.unload() }
                let cleanStarted = ContinuousClock.now
                var settings = DictationSettings()
                settings.cleanupModel = checkpoint
                settings.cleanup = true
                let (_, outcome) = try await cleaner.clean(transcript, settings: settings, context: nil, modelURL: cleanupModel)
                iteration.cleanMS = milliseconds(since: cleanStarted)
                iteration.stopToResultMS = milliseconds(since: stop)
                iteration.peakAfterStopMB = sampler.peakMB
                iteration.outcome = outcome.rawValue
                report.iterations.append(iteration)
                // Each iteration prepares from scratch.
                if parallel { await speech.unload() }
                await cleaner.unload()
            }
            status("Done")
        } catch {
            report.error = String(describing: error)
            status("Failed: \(error)")
        }
        save(report, as: "model-benchmark-\(report.mode).json")
    }

    struct IdleRound: Codable {
        var idleSeconds = 0
        var background = false
        var locked = false
        var wakeMS = 0.0
        var wakePageins = 0
        var transcribeMS = 0.0
        var transcribePageins = 0
        var cleanMS = 0.0
        var footprintMB = 0.0
        var residentMB = 0.0
    }
    struct IdleReport: Codable {
        var baselineMB = 0.0
        var speechLoadedMB = 0.0
        var bothLoadedMB = 0.0
        /// Memory in RAM, including the model files iOS maps in and may drop again under pressure.
        var bothLoadedResidentMB = 0.0
        var rounds: [IdleRound] = []
        var error: String?
    }

    /// Whether dictation slows down once the models sit idle, as the desktop's did after about 30 s.
    /// Both models load once, as in a session, then the same dictation runs after longer and longer
    /// pauses. Silence plays throughout, as in a session, so the run carries on with TalkMate in the
    /// background. With `-benchmarkLocked`, the pauses wait until the phone is locked. Writes
    /// Documents/model-benchmark-idle.json after every round.
    private static func runIdle(status: @escaping (String) -> Void) async {
        var report = IdleReport()
        let silence = AVAudioEngine()
        UIApplication.shared.isIdleTimerDisabled = true
        defer { silence.stop(); UIApplication.shared.isIdleTimerDisabled = false }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            let format = silence.mainMixerNode.outputFormat(forBus: 0)
            let source = AVAudioSourceNode(format: format) { @Sendable _, _, _, buffers in
                for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
                return noErr
            }
            silence.attach(source)
            silence.connect(source, to: silence.mainMixerNode, format: format)
            try silence.start()
            let root = try SharedModels.root()
            let speechDirectory = installedSpeechDirectory(in: root)
            let checkpoint = installedCleanupModel(in: root)
            let cleanupModel = root.appendingPathComponent(checkpoint.file)
            let speech = SpeechRecognizer()
            let cleaner = TextCleaner()
            let samples = (0..<64_000).map { _ in Float.random(in: -0.01...0.01) }
            let transcript = "um so i think we should move the meeting to thursday at three because uh john can't make it on wednesday and we also need to send the budget numbers to sarah before then"
            var settings = DictationSettings()
            settings.cleanupModel = checkpoint
            settings.cleanup = true
            report.baselineMB = FootprintSampler.currentMB()
            try await speech.prewarm(directory: speechDirectory)
            report.speechLoadedMB = FootprintSampler.currentMB()
            try await cleaner.prepare(modelURL: cleanupModel, model: checkpoint, style: settings.style)
            report.bothLoadedMB = FootprintSampler.currentMB()
            report.bothLoadedResidentMB = FootprintSampler.residentMB()
            let pauses = [0, 0, 30, 60, 180]
            for (index, pause) in pauses.enumerated() {
                if pause > 0, ProcessInfo.processInfo.arguments.contains("-benchmarkLocked") {
                    status("Lock your iPhone to continue")
                    for _ in 0..<600 where UIApplication.shared.isProtectedDataAvailable { try await Task.sleep(for: .seconds(1)) }
                }
                status("Round \(index + 1) of \(pauses.count), after \(pause) s idle")
                try await Task.sleep(for: .seconds(pause))
                var round = IdleRound(idleSeconds: pause, background: UIApplication.shared.applicationState == .background,
                                      locked: !UIApplication.shared.isProtectedDataAvailable, footprintMB: FootprintSampler.currentMB(), residentMB: FootprintSampler.residentMB())
                // As at Talk: the wake-up runs first, so transcription shows what is left after it.
                var pageins = FootprintSampler.pageins()
                round.wakeMS = try await timed { await speech.wake() }
                round.wakePageins = FootprintSampler.pageins() - pageins
                pageins = FootprintSampler.pageins()
                round.transcribeMS = try await timed { _ = try await speech.transcribe(samples: samples, directory: speechDirectory) }
                round.transcribePageins = FootprintSampler.pageins() - pageins
                round.cleanMS = try await timed { _ = try await cleaner.clean(transcript, settings: settings, context: nil, modelURL: cleanupModel) }
                report.rounds.append(round)
                save(report, as: "model-benchmark-idle.json")
            }
            status("Done")
        } catch {
            report.error = String(describing: error)
            status("Failed: \(error)")
        }
        save(report, as: "model-benchmark-idle.json")
    }

    private static func save(_ report: some Encodable, as name: String) {
        if let documents = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true),
           let data = try? JSONEncoder().encode(report) {
            try? data.write(to: documents.appendingPathComponent(name))
        }
    }

    private static func timed(_ work: () async throws -> Void) async throws -> Double {
        let started = ContinuousClock.now
        try await work()
        return milliseconds(since: started)
    }
    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now)
        return Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }
}

/// Samples the process's physical footprint, the figure iOS uses for memory limits.
final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peak = 0.0
    private var timer: DispatchSourceTimer?
    init() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            let value = Self.currentMB()
            self?.lock.withLock { if value > self?.peak ?? 0 { self?.peak = value } }
        }
        timer.resume()
        self.timer = timer
    }
    var peakMB: Double { lock.withLock { peak } }
    func reset() { lock.withLock { peak = Self.currentMB() } }
    func stop() { timer?.cancel(); timer = nil }
    static func currentMB() -> Double { info().map { Double($0.phys_footprint) / 1_048_576 } ?? 0 }
    /// Everything in RAM, including mapped model files, which the footprint leaves out.
    static func residentMB() -> Double { info().map { Double($0.resident_size) / 1_048_576 } ?? 0 }
    /// Pages read back from storage so far, such as model files iOS dropped from memory.
    static func pageins() -> Int {
        var events = task_events_info()
        var count = mach_msg_type_number_t(MemoryLayout<task_events_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &events) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_EVENTS_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(events.pageins) : 0
    }
    private static func info() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info : nil
    }
}

struct ModelBenchmarkView: View {
    @State private var status = "Starting"
    var body: some View {
        Text(status).padding()
            .task { await ModelBenchmark.run { status = $0 } }
    }
}

// MARK: - WebGPU Performance Research Benchmark Harness (DEBUG only)

@MainActor
enum WebGPUBenchmark {
    nonisolated static let benchSubdir = "Library/Caches/webgpu-bench"

    nonisolated static func benchDir() -> URL {
        let base = (try? SharedContainer.root())
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent(benchSubdir, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func appendLog(_ file: String, _ line: String) {
        let url = benchDir().appendingPathComponent(file)
        let ts = ISO8601DateFormatter().string(from: Date())
        let fp = String(format: "%.1f", FootprintSampler.currentMB())
        let avail = String(format: "%.1f", Double(os_proc_available_memory()) / 1_048_576.0)
        let full = "\(ts) [fp=\(fp)MB avail=\(avail)MB] \(line)\n"
        if let data = full.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }

    static func resetLog(_ file: String) {
        let url = benchDir().appendingPathComponent(file)
        try? "".write(to: url, atomically: true, encoding: .utf8)
    }

    static func loadPCM16(_ url: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: url), data.count >= 2 else { return nil }
        let count = data.count / 2
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<count { out[i] = Float(ptr[i]) / 32768.0 }
        }
        return out
    }

    static func loadWAV16k(_ url: URL) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let frames = AVAudioFrameCount(file.length)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: file.processingFormat.sampleRate, channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        do {
            try file.read(into: buf)
            guard let ch = buf.floatChannelData?[0] else { return nil }
            return Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength)))
        } catch {
            return nil
        }
    }

    /// What native TalkMate does on this phone, for the WebGPU page to match: the speech text and
    /// times per clip, and for each cleanup case the exact prompts core sends the model, the final
    /// text and times. The page reads it as `native-parity.json`.
    struct NativeParity: Codable {
        struct Speech: Codable {
            var label: String
            var seconds: Double
            var text: String
            var runsMS: [Double]
            var encoderMS: [Double] = []
            var decoderMS: [Double] = []
            var tokenIds: [Int] = []
            var onDevice = true
        }
        struct Turn: Codable {
            var prompt: String
            var draftSource: String
            var replySource: String
        }
        struct Case: Codable {
            var id: String
            var style: String
            var input: String
            var turns: [Turn]
            var output: String
            var outcome: String
            var runsMS: [Double]
        }
        struct Model: Codable {
            var key: String
            var model: String
            var prepareMS: Double
            var peakMB: Double
            var cases: [Case]
        }
        var timestamp: String
        var endMarker = CleanupPrompt.endMarker
        /// `replyLimits[n]` is the most reply tokens core allows for `n` tokens of text to clean.
        var replyLimits = (0...4096).map(CleanupPipeline.replyTokenLimit)
        var computerLinkSpeechModel: String?
        var cohereDecoderVariant: String?
        var cohereFiles: [String] = []
        var speechLoadMS = 0.0
        var speechLoadedMB = 0.0
        var speech: [Speech] = []
        var cleanup: [Model] = []
        var errors: [String] = []
    }

    struct BenchCase: Codable {
        var id: String
        var text: String
    }

    struct ClipManifestItem: Codable {
        var label: String
        var file: String
    }

    private static let coreSpeechLabels: Set<String> = ["0s", "0.2s", "5s", "20s", "22s", "30s"]

    /// Clips under 0.5 s are padded with trailing zeros to 0.5 s, matching `SpeechRecognizer.padded`.
    static func padSpeechSamples(_ samples: [Float]) -> [Float] {
        guard samples.count < 8_000 else { return samples }
        return samples + [Float](repeating: 0, count: 8_000 - samples.count)
    }

    /// The clips both sides transcribe, read from the same files the page reads.
    static func parityClips() -> [(String, [Float])] {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let probe = (try? SharedContainer.root())?.appendingPathComponent("Library/Caches/webprobe")
        let s5 = probe.flatMap { loadPCM16($0.appendingPathComponent("s5.pcm")) }
        let s22 = loadWAV16k(benchDir().appendingPathComponent("sample_22s.wav"))
            ?? loadWAV16k(docs.appendingPathComponent("sample_22s.wav"))
        let s30 = probe.flatMap { loadPCM16($0.appendingPathComponent("s30.pcm")) }
        var clips: [(String, [Float])] = [("0s", [])]
        if let s5 {
            clips.append(("0.2s", Array(s5.prefix(3_200))))
            clips.append(("5s", s5))
        }
        if let s22 {
            clips.append(("20s", Array(s22.prefix(20 * 16_000))))
            clips.append(("22s", s22))
        }
        if let s30 { clips.append(("30s", s30)) }
        let manifestURL = benchDir().appendingPathComponent("clips-manifest.json")
        if let data = try? Data(contentsOf: manifestURL),
           let items = try? JSONDecoder().decode([ClipManifestItem].self, from: data) {
            for item in items {
                if let wav = loadWAV16k(benchDir().appendingPathComponent(item.file)) {
                    clips.append((item.label, wav))
                } else {
                    appendLog("native.log", "WARN: failed to load clip \(item.label) at \(item.file)")
                }
            }
        }
        return clips
    }

    /// The prompts core sends the model to clean `text`. The model's turn is answered with its own
    /// source, so core takes the text as cleaned and asks for nothing more.
    static func capturedTurns(_ text: String, settings: DictationSettings) -> [NativeParity.Turn] {
        var turns: [NativeParity.Turn] = []
        _ = try? CleanupPipeline.clean(text, settings: settings, context: nil) { prompt, draft, reply, _ in
            turns.append(.init(prompt: prompt, draftSource: draft, replySource: reply))
            return .finished(draft)
        }
        return turns
    }

    static func runNativeParity(status: @escaping (String) -> Void) async {
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        resetLog("native.log")
        let log: (String) -> Void = { msg in
            status(msg)
            appendLog("native.log", msg)
        }
        var report = NativeParity(timestamp: ISO8601DateFormatter().string(from: Date()))
        let fail: (String) -> Void = { msg in
            report.errors.append(msg)
            log("ERROR: \(msg)")
        }
        log("Starting strict on-device native parity run")
        let computerSpeechModel = await ComputerLink.shared.reached()?.status.speechModel
        report.computerLinkSpeechModel = computerSpeechModel
        if let computerSpeechModel {
            log("ComputerLink ACTIVE (speechModel=\(computerSpeechModel)) — bypassing it for strict on-device CoherePipeline")
        } else {
            log("ComputerLink inactive")
        }

        let cases: [BenchCase]
        do {
            cases = try JSONDecoder().decode([BenchCase].self,
                                             from: Data(contentsOf: benchDir().appendingPathComponent("cases.json")))
        } catch {
            fail("cases.json: \(error)")
            cases = []
        }
        let sampler = FootprintSampler()
        defer { sampler.stop() }
        let modelsRoot = try? SharedModels.root()

        // 1. Speech: strict on-device Cohere Transcribe Nano on every clip (no ComputerLink).
        if let modelsRoot {
            let cohereDir = SpeechRecognizer.directory(in: modelsRoot, for: .cohereNano)
            report.cohereFiles = (try? FileManager.default.contentsOfDirectory(atPath: cohereDir.path).sorted()) ?? []
            log("Cohere dir entries: \(report.cohereFiles.joined(separator: ", "))")
            do {
                let t0 = ContinuousClock.now
                let models = try await CoherePipeline.loadModels(
                    encoderDir: cohereDir,
                    decoderDir: cohereDir,
                    vocabDir: cohereDir,
                    model: .transcribe2Nano,
                    computeUnits: .cpuAndNeuralEngine,
                    wordTimestamps: false
                )
                let pipeline = CoherePipeline()
                // 1s silence wakeup matches SpeechRecognizer.prewarm
                _ = try? await pipeline.transcribe(audio: [Float](repeating: 0, count: 16_000), models: models, language: nil)
                report.cohereDecoderVariant = "\(models.decoderVariant)"
                report.speechLoadMS = ms(since: t0)
                report.speechLoadedMB = FootprintSampler.currentMB()
                log(String(format: "Native Cohere prewarm (on-device, variant=%@, cache=%d): %.1f ms (fp=%.1f MB)",
                           report.cohereDecoderVariant ?? "?", models.cacheLength, report.speechLoadMS, report.speechLoadedMB))

                for (label, samples) in parityClips() {
                    let seconds = Double(samples.count) / 16_000
                    let padded = padSpeechSamples(samples)
                    let repeatCount = coreSpeechLabels.contains(label) ? 3 : 1
                    var result = NativeParity.Speech(label: label, seconds: seconds, text: "", runsMS: [], onDevice: true)
                    for run in 1...repeatCount {
                        let s0 = ContinuousClock.now
                        let out = try await pipeline.transcribe(audio: padded, models: models, language: nil)
                        let elapsedMS = ms(since: s0)
                        let trimmed = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        result.runsMS.append(elapsedMS)
                        result.encoderMS.append(out.encoderSeconds * 1000.0)
                        result.decoderMS.append(out.decoderSeconds * 1000.0)
                        if run > 1, trimmed != result.text { fail("speech \(label) run \(run) differs: \(trimmed)") }
                        result.text = trimmed
                        result.tokenIds = out.tokenIds
                        log(String(format: "Native speech %@ (%.2fs) run %d: %.1f ms (enc=%.1f dec=%.1f toks=%d) | %@",
                                   label, seconds, run, elapsedMS, out.encoderSeconds * 1000.0, out.decoderSeconds * 1000.0,
                                   out.tokenIds.count, trimmed))
                    }
                    report.speech.append(result)
                }
            } catch {
                fail("speech: \(error)")
            }
        } else {
            fail("no models folder")
        }

        // 2. Cleanup: every case on both models, the alternate style on S1, then the speech text.
        var jobs = cases.map { (id: $0.id, text: $0.text, style: CleanupStyle.semiFormal) }
        for clip in report.speech where ["5s", "20s", "30s"].contains(clip.label) {
            jobs.append((id: "e2e-\(clip.label)", text: clip.text, style: .semiFormal))
        }
        for (key, model) in [("emberon", CleanupModel.lite), ("s1", CleanupModel.precise)] {
            guard let url = modelsRoot?.appendingPathComponent(model.file),
                  FileManager.default.fileExists(atPath: url.path) else {
                fail("cleanup model \(key) is not installed")
                continue
            }
            var modelJobs = jobs
            if model == .precise, let digits = cases.first(where: { $0.id == "digits" }) {
                modelJobs.append((id: "digits-formal", text: digits.text, style: .formal))
            }
            let cleaner = TextCleaner()
            var result = NativeParity.Model(key: key, model: model.rawValue, prepareMS: 0, peakMB: 0, cases: [])
            do {
                sampler.reset()
                let t0 = ContinuousClock.now
                try await cleaner.prepare(modelURL: url, model: model, style: .semiFormal)
                result.prepareMS = ms(since: t0)
                log(String(format: "Native %@ prepare: %.1f ms", key, result.prepareMS))
                for job in modelJobs {
                    var settings = DictationSettings()
                    settings.cleanupModel = model
                    settings.cleanup = true
                    settings.style = job.style
                    var item = NativeParity.Case(id: job.id, style: job.style.rawValue, input: job.text,
                                                 turns: capturedTurns(job.text, settings: settings),
                                                 output: "", outcome: "", runsMS: [])
                    for run in 1...3 {
                        let s0 = ContinuousClock.now
                        let (text, outcome) = try await cleaner.clean(job.text, settings: settings, context: nil, modelURL: url)
                        item.runsMS.append(ms(since: s0))
                        if run > 1, text != item.output { fail("\(key) \(job.id) run \(run) differs: \(text)") }
                        item.output = text
                        item.outcome = outcome.rawValue
                        log(String(format: "Native %@ %@ run %d: %.1f ms [%@] | %@", key, job.id, run,
                                   item.runsMS.last!, outcome.rawValue, text))
                    }
                    result.cases.append(item)
                }
            } catch {
                fail("\(key): \(error)")
            }
            result.peakMB = sampler.peakMB
            await cleaner.unload()
            report.cleanup.append(result)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report) {
            try? data.write(to: benchDir().appendingPathComponent("native-parity.json"))
        }
        log("NATIVE PARITY DONE (\(report.errors.count) errors)")
    }

    private static func ms(since start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now)
        return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }

    // MARK: - Tensor-level Diagnostics (DEBUG only)

    private struct TopCandidate: Codable {
        var id: Int
        var logit: Float
        var piece: String
    }

    private struct DecodeStepDiag: Codable {
        var step: Int
        var inputToken: Int
        var chosenToken: Int
        var margin: Float
        var top5: [TopCandidate]
    }

    private struct SpeechDiagSummary: Codable {
        var label: String
        var rawSamples: Int
        var paddedSamples: Int
        var validFrames: Int
        var encT: Int
        var decoderVariant: String
        var prompt: [Int]
        var tokens: [Int]
        var text: String
        var pipelineText: String
        var steps: [DecodeStepDiag]
    }

    private struct S1ConfigDiag: Codable {
        var name: String
        var kvType: String
        var flashAttention: Bool
        var nCtx: Int
        var text: String
        var outputTokens: [Int]
        var steps: [DecodeStepDiag]
    }

    private struct S1DiagReport: Codable {
        var prompt: String
        var promptTokens: [Int]
        var textCleanerRefText: String
        var configs: [S1ConfigDiag]
    }

    private static func diagDir() -> URL {
        let dir = benchDir().appendingPathComponent("diag", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func writeFloat32File(_ floats: [Float], to url: URL) throws {
        let data = floats.withUnsafeBytes { Data($0) }
        try data.write(to: url, options: .atomic)
    }

    private static func readFloat32File(_ url: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: url), data.count % 4 == 0 else { return nil }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    private static func diffFloatSummary(_ a: [Float], _ b: [Float], cols: Int) -> String {
        let n = min(a.count, b.count)
        guard n > 0 else { return "empty" }
        var maxAbs: Float = 0
        var sumSq: Double = 0
        var dot: Double = 0, na: Double = 0, nb: Double = 0
        var worstIdx = 0
        for i in 0..<n {
            let av = Double(a[i]), bv = Double(b[i])
            let d = abs(a[i] - b[i])
            if d > maxAbs { maxAbs = d; worstIdx = i }
            let dd = av - bv
            sumSq += dd * dd
            dot += av * bv
            na += av * av
            nb += bv * bv
        }
        let rms = sqrt(sumSq / Double(n))
        let cos = (na > 0 && nb > 0) ? dot / sqrt(na * nb) : 0
        return String(format: "maxAbs=%.3e rms=%.3e cos=%.6f worst=(t=%d,d=%d) %.4f vs %.4f",
                      maxAbs, rms, cos, worstIdx / cols, worstIdx % cols, a[worstIdx], b[worstIdx])
    }

    private static func float32ToFloat16Bits(_ value: Float) -> UInt16 {
        var v = value
        var dst: UInt16 = 0
        var srcBuf = vImage_Buffer(data: &v, height: 1, width: 1, rowBytes: 4)
        var dstBuf = vImage_Buffer(data: &dst, height: 1, width: 1, rowBytes: 2)
        vImageConvert_PlanarFtoPlanar16F(&srcBuf, &dstBuf, 0)
        return dst
    }

    private static func fillMultiArray(_ array: MLMultiArray, range: Range<Int>, value: Float) {
        guard !range.isEmpty else { return }
        switch array.dataType {
        case .float32:
            let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
            for i in range { ptr[i] = value }
        case .float16:
            let ptr = array.dataPointer.bindMemory(to: UInt16.self, capacity: array.count)
            let bits = float32ToFloat16Bits(value)
            for i in range { ptr[i] = bits }
        default:
            for i in range { array[i] = NSNumber(value: value) }
        }
    }

    private static func extractFloats(_ array: MLMultiArray, rows: Int, cols: Int) -> [Float] {
        let total = rows * cols
        var out = [Float](repeating: 0, count: total)
        guard total > 0 else { return out }
        let strides = array.strides.map(\.intValue)
        let contiguous = strides.count == 3 && strides[2] == 1 && strides[1] == cols
        if contiguous, array.dataType == .float32 {
            let src = array.dataPointer.bindMemory(to: Float.self, capacity: total)
            out.withUnsafeMutableBufferPointer { _ = memcpy($0.baseAddress, src, total * MemoryLayout<Float>.size) }
            return out
        }
        if contiguous, array.dataType == .float16 {
            let src = array.dataPointer.bindMemory(to: UInt16.self, capacity: total)
            out.withUnsafeMutableBufferPointer { dst in
                var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src), height: 1, width: vImagePixelCount(total), rowBytes: total * 2)
                var dstBuf = vImage_Buffer(data: dst.baseAddress, height: 1, width: vImagePixelCount(total), rowBytes: total * 4)
                vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, 0)
            }
            return out
        }
        for r in 0..<rows {
            for c in 0..<cols {
                out[r * cols + c] = array[[0, NSNumber(value: r), NSNumber(value: c)]].floatValue
            }
        }
        return out
    }

    private static func extract1DFloats(_ array: MLMultiArray) -> [Float] {
        let count = array.count
        var out = [Float](repeating: 0, count: count)
        guard count > 0 else { return out }
        switch array.dataType {
        case .float32:
            let src = array.dataPointer.bindMemory(to: Float.self, capacity: count)
            out.withUnsafeMutableBufferPointer { _ = memcpy($0.baseAddress, src, count * 4) }
        case .float16:
            let src = array.dataPointer.bindMemory(to: UInt16.self, capacity: count)
            out.withUnsafeMutableBufferPointer { dst in
                var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src), height: 1, width: vImagePixelCount(count), rowBytes: count * 2)
                var dstBuf = vImage_Buffer(data: dst.baseAddress, height: 1, width: vImagePixelCount(count), rowBytes: count * 4)
                vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, 0)
            }
        default:
            for i in 0..<count { out[i] = array[i].floatValue }
        }
        return out
    }

    private static func topKCandidates(_ logits: UnsafePointer<Float>, count: Int, k: Int = 5, pieceFor: (Int) -> String) -> [TopCandidate] {
        var best: [(Int, Float)] = []
        best.reserveCapacity(k + 1)
        for i in 0..<count {
            let v = logits[i]
            if best.count < k || v > best.last!.1 {
                best.append((i, v))
                best.sort { $0.1 > $1.1 }
                if best.count > k { best.removeLast() }
            }
        }
        return best.map { TopCandidate(id: $0.0, logit: $0.1, piece: pieceFor($0.0)) }
    }

    static func runDiagSpeech(
        computeUnits: MLComputeUnits = .cpuAndNeuralEngine,
        logName: String = "diag-speech.log",
        filePrefix: String = "native",
        clipsOverride: [String]? = nil,
        compareAgainstANE: Bool = false,
        status: @escaping (String) -> Void
    ) async {
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        resetLog(logName)
        let log: (String) -> Void = { msg in
            status(msg)
            appendLog(logName, msg)
        }
        log("Starting Cohere tensor-level diagnostics computeUnits=\(computeUnits.rawValue) prefix=\(filePrefix)")
        let targetFile = benchDir().appendingPathComponent("diag-clips.txt")
        let wanted: [String]
        if let clipsOverride {
            wanted = clipsOverride
        } else if let raw = try? String(contentsOf: targetFile, encoding: .utf8) {
            wanted = raw.split { $0 == "," || $0.isNewline }.map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        } else {
            wanted = ["0s", "0.2s", "5s", "20s", "30s", "offline_dictation", "sil_2s", "short_0.15s"]
        }

        guard let modelsRoot = try? SharedModels.root() else {
            log("ERROR: no SharedModels.root()")
            return
        }
        let cohereDir = SpeechRecognizer.directory(in: modelsRoot, for: .cohereNano)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: cohereDir.path).sorted()) ?? []
        log("Cohere dir: \(cohereDir.path) files=\(files)")

        do {
            let models = try await CoherePipeline.loadModels(
                encoderDir: cohereDir,
                decoderDir: cohereDir,
                vocabDir: cohereDir,
                model: .transcribe2Nano,
                computeUnits: computeUnits,
                wordTimestamps: false
            )
            let pipeline = CoherePipeline()
            _ = try? await pipeline.transcribe(audio: [Float](repeating: 0, count: 16_000), models: models, language: nil)
            let prompt = try models.model.promptSequence(language: nil, mode: .verbatim)
            let melSpec = CohereMelSpectrogram()
            let allClips = Dictionary(parityClips().map { ($0.0, $0.1) }, uniquingKeysWith: { a, _ in a })

            for label in wanted {
                guard let rawSamples = allClips[label] else {
                    log("SKIP missing clip \(label)")
                    continue
                }
                let padded = padSpeechSamples(rawSamples)
                let melOut = melSpec.compute(audio: padded)
                let (paddedMel, featureLength) = CohereMelSpectrogram.padOrTruncate(mel: melOut.mel, validFrames: melOut.validFrames, fixedFrames: 3_500)

                if filePrefix == "native" {
                    // Dump [validFrames, 128] row-major Float32 to match computeCohereMel layout in JS
                    var melRowMajor = [Float](repeating: 0, count: melOut.validFrames * 128)
                    for f in 0..<melOut.validFrames {
                        for m in 0..<128 {
                            melRowMajor[f * 128 + m] = melOut.mel[m][f]
                        }
                    }
                    try writeFloat32File(melRowMajor, to: diagDir().appendingPathComponent("native_mel_\(label).f32"))
                }

                // Run encoder directly
                let melArr = try MLMultiArray(shape: [1, 128, 3_500], dataType: .float32)
                let melPtr = melArr.dataPointer.bindMemory(to: Float.self, capacity: 128 * 3_500)
                for m in 0..<128 {
                    let row = paddedMel[m]
                    for f in 0..<3_500 { melPtr[m * 3_500 + f] = row[f] }
                }
                let featLenArr = try MLMultiArray(shape: [1], dataType: .int32)
                featLenArr[0] = NSNumber(value: featureLength)
                let encIn = try MLDictionaryFeatureProvider(dictionary: [
                    "input_features": MLFeatureValue(multiArray: melArr),
                    "feature_length": MLFeatureValue(multiArray: featLenArr),
                ])
                let encOut = try await models.encoder.prediction(from: encIn)
                guard let hidden = encOut.featureValue(for: "hidden_states")?.multiArrayValue else {
                    log("ERROR: missing hidden_states for \(label)")
                    continue
                }
                let encSeqLen = hidden.shape[1].intValue
                let encT = models.model.encoderValidFrames(featureLength: featureLength, encoderSeqLen: encSeqLen)
                let encFloats = extractFloats(hidden, rows: encT, cols: 1024)
                try writeFloat32File(encFloats, to: diagDir().appendingPathComponent("\(filePrefix)_enc_\(label).f32"))
                if compareAgainstANE {
                    if let aneEnc = readFloat32File(diagDir().appendingPathComponent("native_enc_\(label).f32")) {
                        log("ANE vs CPU \(label) (encDtype=\(hidden.dataType.rawValue) cacheDtype=\(models.cacheDataType.rawValue)): \(diffFloatSummary(aneEnc, encFloats, cols: 1024))")
                    } else {
                        log("ANE vs CPU \(label): missing native_enc_\(label).f32")
                    }
                }

                // Manual step-by-step decoder with top-5 logits at each emitted token
                let dtype = models.cacheDataType
                let cacheLen = models.cacheLength
                let numLayers = models.numDecoderLayers
                let kvHeads = models.numKVHeads
                let headDim = models.headDim
                let useStatic = models.decoderVariant.usesStaticSelfMask
                let cacheShape: [NSNumber] = [1, NSNumber(value: kvHeads), NSNumber(value: cacheLen), NSNumber(value: headDim)]

                let crossMask = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: encSeqLen)], dataType: dtype)
                fillMultiArray(crossMask, range: 0..<encSeqLen, value: 0)
                if encT < encSeqLen { fillMultiArray(crossMask, range: encT..<encSeqLen, value: -1.0e4) }

                let staticSelfMask: MLMultiArray? = useStatic ? try MLMultiArray(shape: [1, 1, 1, NSNumber(value: cacheLen)], dataType: dtype) : nil
                if let staticSelfMask { fillMultiArray(staticSelfMask, range: 0..<cacheLen, value: -1.0e4) }

                var kCaches: [MLMultiArray] = []
                var vCaches: [MLMultiArray] = []
                for _ in 0..<numLayers {
                    let k = try MLMultiArray(shape: cacheShape, dataType: dtype)
                    let v = try MLMultiArray(shape: cacheShape, dataType: dtype)
                    fillMultiArray(k, range: 0..<k.count, value: 0)
                    fillMultiArray(v, range: 0..<v.count, value: 0)
                    kCaches.append(k); vCaches.append(v)
                }

                let inputId = try MLMultiArray(shape: [1, 1], dataType: .int32)
                let posId = try MLMultiArray(shape: [1, 1], dataType: .int32)
                var currentToken = prompt[0]
                var outTokens: [Int] = []
                var steps: [DecodeStepDiag] = []

                for step in 0..<cacheLen {
                    if step < prompt.count { currentToken = prompt[step] }
                    inputId[0] = NSNumber(value: currentToken)
                    posId[0] = NSNumber(value: step)
                    let (nextTok, stepDiag): (Int, DecodeStepDiag?) = try await Task { @MainActor in
                        let selfMask: MLMultiArray
                        if let staticSelfMask {
                            fillMultiArray(staticSelfMask, range: step..<(step + 1), value: 0)
                            selfMask = staticSelfMask
                        } else {
                            let dyn = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: step + 1)], dataType: dtype)
                            fillMultiArray(dyn, range: 0..<(step + 1), value: 0)
                            selfMask = dyn
                        }
                        var dict: [String: MLFeatureValue] = [
                            "input_id": MLFeatureValue(multiArray: inputId),
                            "position_id": MLFeatureValue(multiArray: posId),
                            "encoder_hidden_states": MLFeatureValue(multiArray: hidden),
                            "cross_attention_mask": MLFeatureValue(multiArray: crossMask),
                            "attention_mask": MLFeatureValue(multiArray: selfMask),
                        ]
                        for l in 0..<numLayers {
                            dict["k_cache_\(l)"] = MLFeatureValue(multiArray: kCaches[l])
                            dict["v_cache_\(l)"] = MLFeatureValue(multiArray: vCaches[l])
                        }
                        let decOut = try await models.decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: dict))
                        for l in 0..<numLayers {
                            kCaches[l] = decOut.featureValue(for: "k_cache_\(l)_out")!.multiArrayValue!
                            vCaches[l] = decOut.featureValue(for: "v_cache_\(l)_out")!.multiArrayValue!
                        }
                        if step < prompt.count - 1 {
                            return (prompt[step + 1], nil)
                        }
                        let logitsArr = decOut.featureValue(for: "logits")!.multiArrayValue!
                        let logits = extract1DFloats(logitsArr)
                        let top5 = logits.withUnsafeBufferPointer { buf in
                            topKCandidates(buf.baseAddress!, count: buf.count, k: 5) { models.vocabulary[$0] ?? "?\($0)" }
                        }
                        let chosen = top5[0].id
                        let margin = top5.count >= 2 ? (top5[0].logit - top5[1].logit) : 0
                        return (chosen, DecodeStepDiag(step: step, inputToken: currentToken, chosenToken: chosen, margin: margin, top5: top5))
                    }.value
                    if let stepDiag {
                        steps.append(stepDiag)
                        if nextTok == CohereAsrConfig.SpecialTokens.eosToken { break }
                        outTokens.append(nextTok)
                    }
                    currentToken = nextTok
                }

                let pipeRes = try await pipeline.transcribe(audio: padded, models: models, language: nil)
                let pipeText = pipeRes.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let pieceText = outTokens.compactMap { id -> String? in
                    if id <= 4 || id == CohereAsrConfig.SpecialTokens.eosToken { return nil }
                    guard let p = models.vocabulary[id], !p.hasPrefix("<|") else { return nil }
                    return p
                }.joined().replacingOccurrences(of: "\u{2581}", with: " ").trimmingCharacters(in: .whitespaces)

                let summary = SpeechDiagSummary(
                    label: label,
                    rawSamples: rawSamples.count,
                    paddedSamples: padded.count,
                    validFrames: melOut.validFrames,
                    encT: encT,
                    decoderVariant: "\(models.decoderVariant)",
                    prompt: prompt,
                    tokens: outTokens,
                    text: pieceText,
                    pipelineText: pipeText,
                    steps: steps
                )
                let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let d = try? enc.encode(summary) {
                    try d.write(to: diagDir().appendingPathComponent("\(filePrefix)_dec_\(label).json"), options: .atomic)
                }
                if label == "names_tech_1", let s38 = steps.first(where: { $0.step == 38 }) {
                    let t3 = s38.top5.prefix(3).map { "\($0.piece)(\($0.id))=\(String(format: "%.3f", $0.logit))" }.joined(separator: ", ")
                    log("  \(filePrefix) names_tech_1 step38: [\(t3)]")
                }
                log("DIAG-SPEECH \(label): frames=\(melOut.validFrames) encT=\(encT) matchPipe=\(outTokens == pipeRes.tokenIds) minMargin=\(steps.map(\.margin).min() ?? 0) | \(pipeText)")
            }
            log("DIAG-SPEECH DONE")
        } catch {
            log("ERROR diag-speech: \(error)")
        }
    }

    static func runDiagS1(status: @escaping (String) -> Void) async {
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        resetLog("diag-s1.log")
        let log: (String) -> Void = { msg in
            status(msg)
            appendLog("diag-s1.log", msg)
        }
        log("Starting S1-mini long-case diagnostics")
        guard let modelsRoot = try? SharedModels.root() else {
            log("ERROR: no modelsRoot"); return
        }
        let s1URL = modelsRoot.appendingPathComponent(CleanupModel.precise.file)
        guard FileManager.default.fileExists(atPath: s1URL.path) else {
            log("ERROR: missing \(s1URL.path)"); return
        }
        guard let data = try? Data(contentsOf: benchDir().appendingPathComponent("cases.json")),
              let cases = try? JSONDecoder().decode([BenchCase].self, from: data),
              let longCase = cases.first(where: { $0.id == "long" }) else {
            log("ERROR: missing long case in cases.json"); return
        }
        var settings = DictationSettings()
        settings.cleanupModel = .precise
        settings.cleanup = true
        settings.style = .semiFormal
        guard let turn = capturedTurns(longCase.text, settings: settings).first else {
            log("ERROR: no capturedTurn for long"); return
        }

        // Reference run via TextCleaner
        var refText = ""
        do {
            let cleaner = TextCleaner()
            try await cleaner.prepare(modelURL: s1URL, model: .precise, style: .semiFormal)
            let (out, _) = try await cleaner.clean(longCase.text, settings: settings, context: nil, modelURL: s1URL)
            refText = out
            await cleaner.unload()
            log("TextCleaner ref (\(refText.count)c): \(refText)")
        } catch {
            log("TextCleaner ref error: \(error)")
        }

        setenv("GGML_METAL_DEVICES", "0", 0)
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()

        var mparams = llama_model_default_params()
        mparams.n_gpu_layers = 0
        mparams.use_extra_bufts = false
        guard let lmodel = llama_model_load_from_file(s1URL.path, mparams) else {
            log("ERROR: llama_model_load_from_file failed"); return
        }
        defer { llama_model_free(lmodel) }
        let vocab = llama_model_get_vocab(lmodel)
        let nVocab = Int(llama_vocab_n_tokens(vocab))

        let utf8Count = turn.prompt.utf8.count
        let needed = -llama_tokenize(vocab, turn.prompt, Int32(utf8Count), nil, 0, false, true)
        var promptTokens = [llama_token](repeating: 0, count: Int(needed))
        _ = llama_tokenize(vocab, turn.prompt, Int32(utf8Count), &promptTokens, Int32(promptTokens.count), false, true)

        let srcStr = turn.replySource + CleanupPrompt.endMarker
        let srcNeeded = -llama_tokenize(vocab, srcStr, Int32(srcStr.utf8.count), nil, 0, false, true)
        var srcTokens = [llama_token](repeating: 0, count: Int(srcNeeded))
        _ = llama_tokenize(vocab, srcStr, Int32(srcStr.utf8.count), &srcTokens, Int32(srcTokens.count), false, true)
        let maxOut = CleanupPipeline.replyTokenLimit(srcTokens.count)
        log("Prompt tokens=\(promptTokens.count), replyLimit=\(maxOut)")

        func pieceBytes(_ tok: llama_token) -> [UInt8] {
            var buf = [CChar](repeating: 0, count: 256)
            var len = llama_token_to_piece(vocab, tok, &buf, Int32(buf.count), 0, true)
            if len < 0 {
                buf = [CChar](repeating: 0, count: Int(-len))
                len = llama_token_to_piece(vocab, tok, &buf, Int32(buf.count), 0, true)
            }
            guard len >= 0 else { return [] }
            return buf.prefix(Int(len)).map { UInt8(bitPattern: $0) }
        }
        func pieceStr(_ tok: Int) -> String {
            String(decoding: pieceBytes(llama_token(tok)), as: UTF8.self)
        }

        let configs: [(name: String, kvName: String, kvType: ggml_type, fa: llama_flash_attn_type)] = [
            ("q8_fa", "Q8_0", GGML_TYPE_Q8_0, LLAMA_FLASH_ATTN_TYPE_ENABLED),
            ("f16_fa", "F16", GGML_TYPE_F16, LLAMA_FLASH_ATTN_TYPE_ENABLED),
            ("f16_nofa", "F16", GGML_TYPE_F16, LLAMA_FLASH_ATTN_TYPE_DISABLED),
        ]

        var results: [S1ConfigDiag] = []
        let endMarker = CleanupPrompt.endMarker
        for cfg in configs {
            var cparams = llama_context_default_params()
            cparams.n_ctx = 1024
            cparams.n_batch = 16
            cparams.n_ubatch = 16
            cparams.n_outputs_max = 1
            cparams.n_rs_seq = 1
            cparams.type_k = cfg.kvType
            cparams.type_v = cfg.kvType
            cparams.flash_attn_type = cfg.fa
            let threads = Int32(max(2, min(8, ProcessInfo.processInfo.processorCount / 2)))
            cparams.n_threads = threads
            cparams.n_threads_batch = threads
            cparams.offload_kqv = false
            cparams.op_offload = false
            guard let ctx = llama_init_from_model(lmodel, cparams) else {
                log("ERROR: init ctx \(cfg.name)"); continue
            }
            defer { llama_free(ctx) }
            var batch = llama_batch_init(16, 0, 1)
            defer { llama_batch_free(batch) }

            // Prefill prompt in chunks of 16, requesting logits on final token
            for start in stride(from: 0, to: promptTokens.count, by: 16) {
                let end = min(start + 16, promptTokens.count)
                let cnt = end - start
                batch.n_tokens = Int32(cnt)
                for j in 0..<cnt {
                    batch.token[j] = promptTokens[start + j]
                    batch.pos[j] = Int32(start + j)
                    batch.n_seq_id[j] = 1
                    batch.seq_id[j]![0] = 0
                    batch.logits[j] = (start + j == promptTokens.count - 1) ? 1 : 0
                }
                _ = llama_decode(ctx, batch)
            }

            var outToks: [Int] = []
            var stepDiags: [DecodeStepDiag] = []
            var outBytes: [UInt8] = []
            var pos = promptTokens.count
            var lastLogitIdx = Int32((promptTokens.count - 1) % 16)
            var prevTok = Int(promptTokens.last!)

            for step in 0...maxOut {
                guard let lptr = llama_get_logits_ith(ctx, lastLogitIdx) else { break }
                let top5 = topKCandidates(lptr, count: nVocab, k: 5, pieceFor: pieceStr)
                let chosen = top5[0].id
                let margin = top5.count >= 2 ? (top5[0].logit - top5[1].logit) : 0
                stepDiags.append(DecodeStepDiag(step: step, inputToken: prevTok, chosenToken: chosen, margin: margin, top5: top5))
                if llama_vocab_is_eog(vocab, llama_token(chosen)) { break }
                outToks.append(chosen)
                outBytes += pieceBytes(llama_token(chosen))
                let textNow = String(decoding: outBytes, as: UTF8.self)
                if let r = textNow.range(of: endMarker) {
                    _ = r
                    break
                }
                batch.n_tokens = 1
                batch.token[0] = llama_token(chosen)
                batch.pos[0] = Int32(pos)
                batch.n_seq_id[0] = 1
                batch.seq_id[0]![0] = 0
                batch.logits[0] = 1
                _ = llama_decode(ctx, batch)
                lastLogitIdx = 0
                prevTok = chosen
                pos += 1
            }

            var cleanStr = String(decoding: outBytes, as: UTF8.self)
            if let r = cleanStr.range(of: endMarker) { cleanStr = String(cleanStr[..<r.lowerBound]) }
            cleanStr = cleanStr.trimmingCharacters(in: .whitespacesAndNewlines)
            log("S1 \(cfg.name) matchesRef=\(cleanStr == refText) toks=\(outToks.count): \(cleanStr)")
            let narrow = stepDiags.filter { $0.margin < 0.5 }.prefix(10)
            for s in narrow {
                let topStr = s.top5.prefix(3).map { "\($0.piece)(\($0.id))=\(String(format: "%.3f", $0.logit))" }.joined(separator: ", ")
                log("  narrow step=\(s.step) margin=\(String(format: "%.4f", s.margin)) | \(topStr)")
            }
            results.append(S1ConfigDiag(name: cfg.name, kvType: cfg.kvName, flashAttention: cfg.fa == LLAMA_FLASH_ATTN_TYPE_ENABLED,
                                        nCtx: 1024, text: cleanStr, outputTokens: outToks, steps: stepDiags))
        }

        let report = S1DiagReport(prompt: turn.prompt, promptTokens: promptTokens.map(Int.init), textCleanerRefText: refText, configs: results)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(report) {
            try? d.write(to: diagDir().appendingPathComponent("native_s1_long.json"), options: .atomic)
        }
        log("DIAG-S1 DONE")
    }
}

/// Hosts the research bench page (`Scripts/webgpu-bench/index.html`, deployed to the App Group).
/// It runs the engine files the keyboard ships, served as the keyboard's page serves them.
@MainActor
final class WebGPUBenchHost: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private(set) var webView: WKWebView!
    var onStatus: ((String) -> Void)?
    private let files = GPUEngineFiles(resolve: WebGPUBenchHost.benchFile)

    override init() {
        super.init()
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(self, name: "bench")
        config.setURLSchemeHandler(files, forURLScheme: GPUEngineFiles.scheme)
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: config)
        webView.navigationDelegate = self
        webView.isUserInteractionEnabled = false
        webView.alpha = 0.02
    }

    func start(query: String) {
        UIApplication.shared.isIdleTimerDisabled = true
        WebGPUBenchmark.resetLog("webgpu.log")
        WebGPUBenchmark.appendLog("webgpu.log", "host: starting WKWebView query=\(query)")
        let urlString = query.isEmpty ? "talkmate-gpu://app/index.html" : "talkmate-gpu://app/index.html?\(query)"
        webView.load(URLRequest(url: URL(string: urlString)!))
    }

    /// The bench page's files: the keyboard's engine files by name, models in place, and the bench's
    /// own files and inputs from the App Group.
    nonisolated static func benchFile(_ path: String) -> GPUEngineFiles.Location? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        func under(_ folder: URL, _ dropped: Int) -> GPUEngineFiles.Location {
            GPUEngineFiles.Location(file: folder.appendingPathComponent(String(path.dropFirst(dropped))), inside: folder)
        }
        if parts.count == 1, path.hasSuffix(".js") {
            return GPUEngineFiles.product(path)
        } else if path.hasPrefix("app-models/") {
            return (try? SharedModels.root()).map { under($0, 11) }
        } else if path.hasPrefix("doc-models/") {
            return under(docs.appendingPathComponent("bench-models"), 11)
        } else if path.hasPrefix("docs/") {
            return under(docs, 5)
        } else if path.hasPrefix("webprobe/") {
            return (try? SharedContainer.root()).map { under($0.appendingPathComponent("Library/Caches/webprobe"), 9) }
        }
        return under(WebGPUBenchmark.benchDir(), 0)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        end("nav failed: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        end("load failed: \(error.localizedDescription)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        end("iOS ended the page")
    }

    /// Ends the run for any reason other than finishing: answers nothing more and says why.
    private func end(_ reason: String) {
        files.cancelAll()
        WebGPUBenchmark.appendLog("webgpu.log", "host: RUN ENDED: \(reason)")
        onStatus?("Ended: \(reason)")
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else {
            if let s = message.body as? String {
                WebGPUBenchmark.appendLog("webgpu.log", s)
                onStatus?(s)
            }
            return
        }
        switch type {
        case "log":
            let text = body["text"] as? String ?? ""
            WebGPUBenchmark.appendLog("webgpu.log", text)
            onStatus?(text)
        case "result":
            let name = body["name"] as? String ?? "result.json"
            let json = body["json"] as? String ?? "{}"
            try? json.write(to: WebGPUBenchmark.benchDir().appendingPathComponent((name as NSString).lastPathComponent),
                            atomically: true, encoding: .utf8)
            WebGPUBenchmark.appendLog("webgpu.log", "host: saved \(name) (\(json.count) chars)")
        case "fatal":
            end("FATAL: \(body["text"] as? String ?? "")")
        case "done":
            WebGPUBenchmark.appendLog("webgpu.log", "host: BENCH DONE")
            onStatus?("Done")
            UIApplication.shared.isIdleTimerDisabled = false
        default: break
        }
    }
}

private struct WebGPUBenchHostView: UIViewRepresentable {
    let query: String
    let onStatus: (String) -> Void
    func makeCoordinator() -> WebGPUBenchHost { WebGPUBenchHost() }
    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        let host = context.coordinator
        host.onStatus = onStatus
        container.addSubview(host.webView)
        host.start(query: query)
        return container
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// `-benchmarkWebGPU native` runs native TalkMate only, `parity` runs native and then the page
/// against it, `product` the keyboard's product path against native (`GPUEngineHarness`),
/// `recordings` kept recordings and Re-transcribe (`RecordingsHarness`), `loops` memory over many
/// uses and the time at Stop (`LoopsHarness`), and anything else is the page's query (`webgpu` for none).
struct WebGPUBenchmarkView: View {
    @State private var status = "Starting WebGPU Benchmark"
    @State private var pageQuery: String?
    @State private var product = false
    @State private var loops = false
    private static var modeArg: String {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-benchmarkWebGPU"), args.indices.contains(idx + 1) {
            return args[idx + 1]
        }
        return "native"
    }
    var body: some View {
        VStack(spacing: 12) {
            Text("TalkMate WebGPU Bench (\(Self.modeArg))").font(.headline)
            Text(status).font(.caption).multilineTextAlignment(.center).padding()
            if let pageQuery {
                WebGPUBenchHostView(query: pageQuery) { status = $0 }
                    .frame(width: 4, height: 4)
            }
            if product {
                GPUEngineHarnessView { status = $0 }
                    .frame(width: 4, height: 4)
            }
            if loops {
                LoopsHarnessView { status = $0 }
                    .frame(width: 4, height: 4)
            }
        }
        .padding()
        .task {
            switch Self.modeArg {
            case "native":
                await WebGPUBenchmark.runNativeParity { status = $0 }
            case "diag-speech":
                await WebGPUBenchmark.runDiagSpeech { status = $0 }
            case "diag-speech-cpu":
                await WebGPUBenchmark.runDiagSpeech(
                    computeUnits: .cpuOnly,
                    logName: "diag-speech-cpu.log",
                    filePrefix: "native_cpu",
                    clipsOverride: ["5s", "names_tech_1"],
                    compareAgainstANE: true
                ) { status = $0 }
            case "diag-s1":
                await WebGPUBenchmark.runDiagS1 { status = $0 }
            case "parity":
                await WebGPUBenchmark.runNativeParity { status = $0 }
                pageQuery = "native=native-parity.json"
            case "webgpu":
                pageQuery = ""
            case "product":
                product = true
            case "recordings":
                await RecordingsHarness.run { status = $0 }
            case "loops":
                loops = true
            default:
                pageQuery = Self.modeArg
            }
        }
    }
}

#endif

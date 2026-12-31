import FluidAudio
@preconcurrency import CoreML
import Foundation
import os
import TalkMateCore

struct TranscriptionOutput: Sendable {
    let text: String
}

/// Owns the chosen local speech model (see `SpeechModel`). A recording is transcribed one
/// `SpeechWindow` at a time; while the person is still talking, each finished window is transcribed
/// ahead, so Stop leaves only the last one. Each window but the last is also transcribed with the
/// speech after its cut, which settles its punctuation and casing (see `SpeechSeams`). A one-word recording is decoded after `RecentSpeech`
/// instead of alone; that speech is saved on the device so it outlasts a restart. Vocabulary is applied to the
/// transcript afterwards by `VocabularyMatcher`, so recognition needs no second model. Cohere
/// Transcribe 2 runs without its alignment head on iOS to stay within keyboard memory, so with it
/// a one-word recording is decoded alone.
///
/// While the Connected Computer answers, its speech model transcribes each window instead of this
/// device's (see `hear`). The windows, their seams and recent speech stay as they are here. The
/// keyboard's GPU page can transcribe each window too (`WindowHearer`), with the same windows.
actor SpeechRecognizer {
    /// Transcribes one window as it is, outside this actor's own models, such as on the keyboard's
    /// GPU page.
    typealias WindowHearer = @Sendable ([Float]) async throws -> String
    typealias Preview = @MainActor @Sendable (String) -> Void

    /// Where `model` is installed under `Models`.
    static func directory(in root: URL, for model: SpeechModel) -> URL { root.appendingPathComponent(model.folder) }

    private var speechManager: SpeechEngine?
    private var loadedDirectory: URL?
    private let loadedDirectoryLock = OSAllocatedUnfairLock<URL?>(initialState: nil)
    /// The load under way, which whoever else needs that model joins, so it never loads twice.
    private var loading: (directory: URL, id: UUID, task: Task<SpeechEngine, Error>)?
    /// Incremented whenever loads are cancelled or unloaded, catching warnings during `beforeLoad`.
    private var loadGeneration: UInt64 = 0
    private var ahead: Ahead?
    // Stop can reach the actor before the first queued audio chunk.
    private var stoppedPreviewID: UUID?
    /// Whether this device's model heard any of the recording being transcribed.
    private var heardOnDevice = false
    /// Maximum concurrent chunks inside FluidAudio's Parakeet pipeline (1 in keyboard extension).
    private let parallelChunkConcurrency: Int
    /// Asked just before this device's model loads; it throws to refuse the load, such as in a
    /// keyboard without room for it.
    private let beforeLoad: @Sendable (URL) async throws -> Void

    init(
        parallelChunkConcurrency: Int = 4,
        beforeLoad: @escaping @Sendable (URL) async throws -> Void = { _ in }
    ) {
        self.parallelChunkConcurrency = max(1, parallelChunkConcurrency)
        self.beforeLoad = beforeLoad
    }
    /// Read from the saved file on first use.
    private lazy var recentSpeech = Self.loadRecentSpeech()
    /// The latest save of recent speech, so saves land in order.
    private var savingRecentSpeech: Task<Void, Never>?

    /// A recording being transcribed ahead of Stop.
    private struct Ahead {
        let id: UUID
        /// What hears its windows instead of this device's model, if anything.
        let page: WindowHearer?
        /// Every window finished and transcribed so far, in order.
        var spans: [SpeechSeams.Span] = []
        /// Audio received after the last finished window.
        var pending: [Float] = []
        /// Samples received in all, including those already transcribed.
        var received = 0
        var task: Task<Void, Never>?
        var preview: Preview?
        var lastPreviewReceived = 0
        var lastPreviewDuration: Double = 0
        var lastPreviewTranscribed = -1
        var referenceLevel: Float = 0
        var everSpoke = false
        var lastSpeechReceived = 0
        var previewing = false
        var stopped = false
        var failed = false
        var transcribed: Int { received - pending.count }
    }

    /// Identifies just the speculative page call, including across actor hops.
    @TaskLocal static var previewID: String?
    /// Identifies the unfinished window across preview passes so the GPU page can
    /// append only new audio and reuse the previous pass's tokens as draft guesses.
    @TaskLocal static var previewSessionKey: String?

    /// Finished spans are reused by the final pass. Only the unfinished
    /// preview can be cancelled, even if Stop arrives during a span.
    func stopPreview(id: UUID) {
        stoppedPreviewID = id
        guard ahead?.id == id else { return }
        ahead?.stopped = true
        if ahead?.previewing == true { ahead?.task?.cancel() }
    }

    /// Adds the audio of recording `id` that starts at sample `offset`, and transcribes in the
    /// background any window it finishes. A new `id` starts a new recording. Audio that does not
    /// follow on from what came before stops transcribing ahead, and Stop transcribes it all.
    /// `page` hears the windows instead of this device's model; it must stay the same throughout.
    func transcribeAhead(_ samples: [Float], from offset: Int, id: UUID, directory: URL, page: WindowHearer? = nil, preview: Preview? = nil) {
        guard id != stoppedPreviewID else { return }
        if ahead?.id != id {
            guard offset == 0 else { return }
            ahead = Ahead(id: id, page: page, preview: preview)
            heardOnDevice = false
        }
        guard ahead?.stopped == false else { return }
        guard ahead?.received == offset, (ahead?.page != nil) == (page != nil) else { ahead?.failed = true; return }
        ahead?.pending += samples
        ahead?.received += samples.count
        ahead?.preview = preview
        if preview == nil, ahead?.previewing == true { ahead?.task?.cancel() }
        guard ahead?.task == nil else { return }
        ahead?.task = Task { await finishWindows(id: id, directory: directory) }
    }

    /// Window bounds for the local speech model in `directory`. Cohere Transcribe 2 natively
    /// encodes 35 s windows; Parakeet and Connected Computer keep 15 s windows.
    private static func windowBounds(for directory: URL) -> SpeechWindow.Bounds {
        SpeechWindow.bounds(for: SpeechModel.installed(in: directory))
    }

    /// Peak 20 ms frame RMS across `samples`, matching cohere-metal's speech/silence check.
    private static func peakFrameRMS(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        let frame = SpeechWindow.sampleRate / 50 // 20 ms
        var peak: Float = 0
        var i = samples.startIndex
        while i < samples.endIndex {
            let end = min(i + frame, samples.endIndex)
            var sum: Float = 0
            for v in samples[i..<end] { sum += v * v }
            let rms = (sum / Float(end - i)).squareRoot()
            if rms > peak { peak = rms }
            i = end
        }
        return peak
    }

    /// Minimum new samples before the next GPU page preview pass: 0.1 s when fast,
    /// self-pacing to the last pass duration (capped at 1 s) so the GPU stays responsive.
    private static func pagePreviewStep(lastDuration: Double) -> Int {
        min(
            SpeechWindow.sampleRate,
            max(SpeechWindow.sampleRate / 10, Int(lastDuration * Double(SpeechWindow.sampleRate)))
        )
    }

    /// Never loads the model: after a release under memory pressure, Stop transcribes it all instead.
    private func finishWindows(id: UUID, directory: URL) async {
        // The page hears with this device's model's windows.
        let onComputer = ahead?.page == nil ? await ComputerLink.shared.reached()?.status.speechModel != nil : false
        let bounds = onComputer ? SpeechWindow.parakeet : Self.windowBounds(for: directory)
        defer {
            if ahead?.id == id {
                ahead?.previewing = false
                ahead?.task = nil
            }
        }
        while let current = ahead, current.id == id, !current.failed, !Task.isCancelled {
            var completedWindow = false
            while let state = ahead, state.id == id, !state.failed,
                  let cut = SpeechWindow.cut(state.pending[...], bounds: bounds) {
                do {
                    let span = if let page = state.page {
                        try await pageSpan(state.pending[...], cut: cut, page: page)
                    } else {
                        try await decodeSpan(state.pending[...], cut: cut, directory: directory, loads: false)
                    }
                    guard ahead?.id == id else { return }
                    ahead?.spans.append(span)
                    ahead?.pending.removeFirst(cut)
                    completedWindow = true
                } catch {
                    // Stop transcribes the whole recording instead.
                    if ahead?.id == id { ahead?.failed = true }
                }
            }
            guard let state = ahead, state.id == id, !state.failed else { return }
            guard state.preview != nil, !state.stopped, !Task.isCancelled else {
                if SpeechWindow.cut(state.pending[...], bounds: bounds) != nil { continue }
                return
            }
            // Re-read only the unfinished window on an already loaded device model.
            // No speculative network calls and no changes to the cached final spans.
            let needsTail = !onComputer && !state.pending.isEmpty
            let newSamples = state.received - state.lastPreviewReceived
            let windowMoved = state.transcribed != state.lastPreviewTranscribed
            let tailReady: Bool
            if !needsTail {
                tailReady = false
            } else if state.page != nil {
                let minStep = Self.pagePreviewStep(lastDuration: state.lastPreviewDuration)
                let minWindow = SpeechWindow.sampleRate / 4 // 0.25 s
                tailReady = state.pending.count >= minWindow && (windowMoved || newSamples >= minStep)
            } else {
                // Core ML can only yield between predictions. Space out expensive
                // re-reads as the unfinished window grows, without delaying the
                // first two passes needed to show stable words.
                let earlyStep = max(
                    SpeechWindow.sampleRate / 2,
                    Int(state.lastPreviewDuration * 1.5 * Double(SpeechWindow.sampleRate))
                )
                tailReady = state.pending.count <= 5 * SpeechWindow.sampleRate
                    ? (state.pending.count >= SpeechWindow.sampleRate / 2 && (windowMoved || newSamples >= earlyStep))
                    : newSamples >= 3 * SpeechWindow.sampleRate
            }

            var tail: String?
            var ranTail = false
            if tailReady {
                let checkedCount = windowMoved ? state.pending.count : min(state.pending.count, max(newSamples, 0))
                let level = Self.peakFrameRMS(state.pending.suffix(checkedCount))
                let elapsedSeconds = Double(max(checkedCount, 0)) / Double(SpeechWindow.sampleRate)
                let decay = Float(pow(0.5, elapsedSeconds / 2.0))
                let reference = min(Float(0.1875), max(level, state.referenceLevel * decay))
                ahead?.referenceLevel = reference
                let quiet = max(Float(1e-3), 0.08 * reference)
                let hasSpeech = level >= quiet
                if hasSpeech {
                    ahead?.everSpoke = true
                    ahead?.lastSpeechReceived = state.received
                }
                let everSpoke = ahead?.everSpoke ?? false
                let lastSpeech = ahead?.lastSpeechReceived ?? 0
                // Skip pure silence before speech starts, and stop re-reading once
                // 0.4 s of trailing silence has passed (enough for the 0.3 s filter to settle).
                let trailingSettle = SpeechWindow.sampleRate * 4 / 10
                let shouldDecode = hasSpeech || (everSpoke && state.lastPreviewReceived < lastSpeech + trailingSettle)
                if shouldDecode {
                    ranTail = true
                    ahead?.previewing = true
                    let audioEnd = state.received
                    let windowStart = state.transcribed
                    let started = ContinuousClock.now
                    if let page = state.page {
                        // Pass unpadded pending samples so delta appends stay exact;
                        // cohere.js pads audio under 0.5 s internally.
                        let audio = state.pending
                        let sessionKey = "\(id.uuidString):\(windowStart)"
                        tail = try? await Self.$previewID.withValue(UUID().uuidString) {
                            try await Self.$previewSessionKey.withValue(sessionKey) {
                                try await page(audio)
                            }
                        }
                    } else if let speechManager, loadedDirectory == directory {
                        let audio = Self.padded(state.pending)
                        tail = try? await speechManager.transcribe(audio, tokenTimes: false).text
                    }
                    if ahead?.id == id {
                        ahead?.previewing = false
                        ahead?.lastPreviewReceived = audioEnd
                        ahead?.lastPreviewTranscribed = windowStart
                        let elapsed = started.duration(to: .now)
                        ahead?.lastPreviewDuration = Double(elapsed.components.seconds)
                            + Double(elapsed.components.attoseconds) / 1e18
                    }
                } else {
                    ahead?.lastPreviewReceived = state.received
                    ahead?.lastPreviewTranscribed = state.transcribed
                }
            }
            if let after = ahead, after.id == id, !after.stopped, !Task.isCancelled,
               let livePreview = after.preview,
               let text = DictationDraft.reading(windows: after.spans, completedWindow: completedWindow,
                                                 needsTail: needsTail, tail: tail) {
                await livePreview(text)
            }

            // Catch up if another window cut or enough new audio arrived during the pass.
            guard let latest = ahead, latest.id == id, !latest.failed, !Task.isCancelled else { return }
            if SpeechWindow.cut(latest.pending[...], bounds: bounds) != nil { continue }
            guard ranTail, !latest.stopped, latest.preview != nil, latest.page != nil else { return }
            let nextStep = Self.pagePreviewStep(lastDuration: latest.lastPreviewDuration)
            if latest.received - latest.lastPreviewReceived >= nextStep { continue }
            return
        }
    }

    /// Benchmarks supply the whole recording in memory.
    func transcribe(samples: [Float], directory: URL) async throws -> TranscriptionOutput {
        heardOnDevice = false
        // The Connected Computer's model needs none of this device's.
        let onComputer = await ComputerLink.shared.reached()?.status.speechModel != nil
        if !onComputer { _ = try await speechManager(for: directory) }
        let bounds = onComputer ? SpeechWindow.parakeet : Self.windowBounds(for: directory)
        var spans: [SpeechSeams.Span] = []
        ahead = nil
        var rest = samples[...]
        while let cut = SpeechWindow.cut(rest, bounds: bounds) {
            spans.append(try await decodeSpan(rest, cut: cut, directory: directory))
            rest = rest[cut...]
        }
        spans.append(SpeechSeams.Span(text: try await decode(Array(rest), directory: directory)))
        return TranscriptionOutput(text: SpeechSeams.join(spans))
    }

    /// Transcribes a disk-backed recording strictly through the Connected Computer.
    /// Returns `nil` without loading or awaiting this device's model if the computer is unreachable
    /// or fails mid-recording, so the caller can fall back according to `SpeechEngineChoice`.
    func transcribeOnComputer(
        _ computer: ReachedComputer,
        pcmFile: KeyboardPCMFile,
        id: UUID? = nil,
        vocabulary: [VocabularyTerm] = [],
        instructions: String? = nil
    ) async throws -> TranscriptionOutput? {
        // The API provider the computer uses: the whole recording at once, as the desktop
        // sends it. A refusal or a provider's failure is not the computer being away.
        if let provider = computer.status.paidSpeech {
            do {
                let samples = try pcmFile.readSamples(from: 0, count: pcmFile.sampleCount)
                let text = try await computer.transcribePaid(samples, provider: provider,
                                                             keywords: vocabulary.map(\.term),
                                                             instructions: instructions)
                return TranscriptionOutput(text: text)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                return nil
            }
        }
        guard let model = computer.status.speechModel else { return nil }
        do {
            return try await transcribeFile(
                pcmFile: pcmFile,
                id: id,
                vocabulary: vocabulary,
                expectOnDevice: false,
                supportsRecentSpeech: computer.status.speechModelTimesTokens,
                bounds: .parakeet
            ) { audio, tokenTimes in
                let heard = try await computer.transcribe(audio, model: model, tokenTimes: tokenTimes)
                return Heard(text: heard.text, tokens: heard.timedTokens)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            await ComputerLink.shared.wentAway()
            return nil
        }
    }

    /// Transcribes a disk-backed recording with `page` hearing each window, with the windows of the
    /// model in `directory`. Windows `page` transcribed ahead are reused.
    func transcribePage(
        pcmFile: KeyboardPCMFile,
        directory: URL,
        id: UUID? = nil,
        vocabulary: [VocabularyTerm] = [],
        page: @escaping WindowHearer
    ) async throws -> TranscriptionOutput {
        try await transcribeFile(
            pcmFile: pcmFile,
            id: id,
            vocabulary: vocabulary,
            expectOnDevice: true,
            viaPage: true,
            supportsRecentSpeech: false,
            bounds: Self.windowBounds(for: directory)
        ) { audio, _ in
            Heard(text: try await page(audio))
        }
    }

    /// Transcribes a disk-backed recording strictly with the already-loaded local model in `directory`.
    /// Never awaits an in-flight load and never starts a new load; returns `nil` if the model is not loaded.
    func transcribeLoaded(
        pcmFile: KeyboardPCMFile,
        directory: URL,
        id: UUID? = nil,
        vocabulary: [VocabularyTerm] = []
    ) async throws -> TranscriptionOutput? {
        guard let manager = speechManager, loadedDirectory == directory else {
            return nil
        }
        return try await transcribeLocal(manager, pcmFile: pcmFile, directory: directory, id: id, vocabulary: vocabulary)
    }

    /// Transcribes a disk-backed recording with the local model in `directory`, awaiting or
    /// starting a load if needed. Used only as a fallback when Apple Speech could not transcribe.
    func transcribe(
        pcmFile: KeyboardPCMFile,
        directory: URL,
        id: UUID? = nil,
        vocabulary: [VocabularyTerm] = []
    ) async throws -> TranscriptionOutput {
        let manager = try await speechManager(for: directory)
        return try await transcribeLocal(manager, pcmFile: pcmFile, directory: directory, id: id, vocabulary: vocabulary)
    }

    private func transcribeLocal(
        _ manager: SpeechEngine, pcmFile: KeyboardPCMFile, directory: URL, id: UUID?, vocabulary: [VocabularyTerm]
    ) async throws -> TranscriptionOutput {
        let supportsRecentSpeech = SpeechModel.installed(in: directory)?.isCohere != true
        return try await transcribeFile(
            pcmFile: pcmFile,
            id: id,
            vocabulary: vocabulary,
            expectOnDevice: true,
            supportsRecentSpeech: supportsRecentSpeech,
            bounds: Self.windowBounds(for: directory)
        ) { audio, tokenTimes in
            try await manager.transcribe(audio, tokenTimes: tokenTimes)
        }
    }

    /// Window-by-window transcription over a disk-backed PCM file using an explicit backend closure.
    private func transcribeFile(
        pcmFile: KeyboardPCMFile,
        id: UUID?,
        vocabulary: [VocabularyTerm],
        expectOnDevice: Bool,
        viaPage: Bool = false,
        supportsRecentSpeech: Bool,
        bounds: SpeechWindow.Bounds,
        hearWindow: ([Float], Bool) async throws -> Heard
    ) async throws -> TranscriptionOutput {
        let totalSamples = pcmFile.sampleCount
        var spans: [SpeechSeams.Span] = []
        var start = 0
        if let id, let current = ahead, current.id == id {
            stopPreview(id: id)
            await current.task?.value
            // Only windows the same model heard ahead are reused.
            if let done = ahead, done.id == id, !done.failed, (done.page != nil) == viaPage,
               viaPage || heardOnDevice == expectOnDevice, done.transcribed <= totalSamples {
                spans = done.spans
                start = done.transcribed
            }
        }
        ahead = nil
        if id != nil, start == 0, supportsRecentSpeech,
           totalSamples <= RecentSpeech.shortRecordingSamples,
           let leadIn = recentSpeech.leadIn() {
            let samples = try pcmFile.readSamples(from: 0, count: totalSamples)
            if let heard = try? await hearWindow(Self.padded(leadIn.audio + samples), true) {
                let kept = RecentSpeech.keptText(tokens: heard.tokens, from: leadIn.keepFrom)
                if !kept.isEmpty {
                    spans.append(SpeechSeams.Span(text: RecentSpeech.standalone(kept, vocabulary: vocabulary)))
                }
            }
            if spans.isEmpty {
                let text = try await hearWindow(Self.padded(samples), false).text
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                spans.append(SpeechSeams.Span(text: text))
            }
        } else {
            var cursor = start
            while cursor < totalSamples || spans.isEmpty {
                try Task.checkCancellation()
                let remaining = totalSamples - cursor
                let readCount = min(remaining, bounds.maxSamples + SpeechWindow.sampleRate)
                let chunk = try pcmFile.readSamples(from: cursor, count: readCount)
                if let cut = SpeechWindow.cut(chunk[...], bounds: bounds) {
                    let text = try await hearWindow(Self.padded(Array(chunk[..<cut])), false).text
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let lookahead = try? await hearWindow(
                        Self.padded(Array(SpeechWindow.lookahead(chunk[...], cut: cut)), silence: SpeechWindow.trailingSilenceSamples),
                        false
                    ).text.trimmingCharacters(in: .whitespacesAndNewlines)
                    spans.append(SpeechSeams.Span(text: text, lookahead: lookahead))
                    cursor += cut
                } else {
                    let text = try await hearWindow(Self.padded(chunk), false).text
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    spans.append(SpeechSeams.Span(text: text))
                    break
                }
            }
        }
        let text = SpeechSeams.join(spans)
        if id != nil, !text.isEmpty, totalSamples > 0 {
            let tailCount = min(totalSamples, SpeechWindow.sampleRate * 8)
            if let tail = try? pcmFile.readSamples(from: totalSamples - tailCount, count: tailCount) {
                rememberRecentSpeech(tail)
            }
        }
        return TranscriptionOutput(text: text)
    }

    /// Loads the model ahead of the first dictation and runs a second of silence through it, since
    /// loading leaves Core ML's first-use work to the first prediction. A loaded model is left as is.
    /// Saved recent speech is read here too, so the first dictation does not wait for it.
    func prewarm(directory: URL) async throws {
        _ = recentSpeech
        if speechManager != nil, loadedDirectory == directory { return }
        await wake(try await speechManager(for: directory))
    }

    /// Wakes the loaded model while the person is still speaking. iOS drops an idle model from memory,
    /// and the first decode then reads it back, so a second of silence pays for that before Stop, as
    /// on the desktop. Never loads the model.
    func wake() async {
        guard let speechManager else { return }
        await wake(speechManager)
    }

    private func wake(_ manager: SpeechEngine) async {
        _ = try? await manager.transcribe([Float](repeating: 0, count: SpeechWindow.sampleRate), tokenTimes: false)
    }

    /// Non-blocking check for whether `directory` is currently loaded, without awaiting actor hops
    /// or any in-flight load task.
    nonisolated func isLoadedSync(_ directory: URL) -> Bool {
        loadedDirectoryLock.withLock { $0 == directory }
    }

    /// Cancels an in-flight model load promptly, such as on a memory warning.
    func cancelLoad() {
        loadGeneration &+= 1
        loading?.task.cancel()
        loading = nil
    }

    /// Drops a recording that will not be transcribed, such as a cancelled one.
    func discardAhead(id: UUID) {
        guard ahead?.id == id else { return }
        ahead?.task?.cancel()
        ahead = nil
    }

    func unload() async {
        cancelLoad()
        // Windows the page hears ahead never needed this model.
        if ahead?.page == nil { ahead = nil }
        let previous = speechManager
        speechManager = nil
        loadedDirectory = nil
        loadedDirectoryLock.withLock { $0 = nil }
        await previous?.cleanup()
    }

    /// The first window of `samples`, which ends at `cut`: transcribed on its own for its words, and
    /// with the speech after the cut for its punctuation. A lookahead that fails is left out.
    private func decodeSpan(_ samples: ArraySlice<Float>, cut: Int, directory: URL, loads: Bool = true) async throws -> SpeechSeams.Span {
        let text = try await decode(Array(samples[..<cut]), directory: directory, loads: loads)
        let lookahead = try? await decode(Array(SpeechWindow.lookahead(samples, cut: cut)), directory: directory,
                                          silence: SpeechWindow.trailingSilenceSamples, loads: loads)
        return SpeechSeams.Span(text: text, lookahead: lookahead)
    }

    /// As `decodeSpan`, with `page` hearing both.
    private func pageSpan(_ samples: ArraySlice<Float>, cut: Int, page: WindowHearer) async throws -> SpeechSeams.Span {
        let text = try await page(Self.padded(Array(samples[..<cut]))).trimmingCharacters(in: .whitespacesAndNewlines)
        let lookahead = try? await page(Self.padded(Array(SpeechWindow.lookahead(samples, cut: cut)),
                                                    silence: SpeechWindow.trailingSilenceSamples))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return SpeechSeams.Span(text: text, lookahead: lookahead)
    }

    /// One window, transcribed on its own, with `silence` samples of silence after it.
    private func decode(_ samples: [Float], directory: URL, silence: Int = 0, loads: Bool = true) async throws -> String {
        try await hear(Self.padded(samples, silence: silence), directory: directory, loads: loads).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// FluidAudio rejects audio under 0.3 seconds, so a shorter last window is padded with silence.
    private static func padded(_ samples: [Float], silence: Int = 0) -> [Float] {
        samples + [Float](repeating: 0, count: max(silence, SpeechWindow.sampleRate / 2 - samples.count))
    }

    /// What a speech model heard in one window: its text and, when asked for, each token with the
    /// second it starts at.
    private struct Heard {
        let text: String
        var tokens: [(text: String, start: TimeInterval)] = []
    }

    /// Transcribes `audio` as it is. The Connected Computer's speech model does it while the
    /// computer answers; when it fails, it is left alone for a minute and this device's model does
    /// it, here and for the windows that follow. `loads` lets this device's model load first.
    private func hear(_ audio: [Float], directory: URL, loads: Bool = true) async throws -> Heard {
        if let computer = await ComputerLink.shared.reached(), let model = computer.status.speechModel {
            do {
                let heard = try await computer.transcribe(audio, model: model, tokenTimes: false)
                return Heard(text: heard.text)
            } catch {
                try Task.checkCancellation()
                await ComputerLink.shared.wentAway()
            }
        }
        let manager: SpeechEngine?
        if loads {
            manager = try await speechManager(for: directory)
        } else if let speechManager, loadedDirectory == directory {
            manager = speechManager
        } else {
            manager = nil
        }
        guard let manager else {
            throw CancellationError()
        }
        let heard = try await manager.transcribe(audio, tokenTimes: false)
        heardOnDevice = true
        return heard
    }

    /// Raw Float32 samples in Caches, which is never backed up and never shown to the person; if iOS
    /// clears it, the next one-word dictation decodes alone. Readable after the first unlock, since
    /// dictation runs in the background while the phone may be locked.
    private static var recentSpeechURL: URL? {
        try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("RecentSpeech.f32")
    }

    /// Saved recent speech, or none when the file is missing or damaged.
    private static func loadRecentSpeech() -> RecentSpeech {
        guard let url = recentSpeechURL, let data = try? Data(contentsOf: url),
              data.count.isMultiple(of: 4), data.count <= SpeechWindow.sampleRate * 6 * 4 else { return RecentSpeech() }
        var samples = [Float](repeating: 0, count: data.count / 4)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return RecentSpeech(samples: samples)
    }

    /// Adds a live dictation to recent speech and saves it in the background. A failed save is ignored.
    private func rememberRecentSpeech(_ samples: [Float]) {
        recentSpeech.remember(samples)
        let saved = recentSpeech.samples
        let previous = savingRecentSpeech
        savingRecentSpeech = Task.detached(priority: .utility) {
            await previous?.value
            guard let url = Self.recentSpeechURL else { return }
            try? saved.withUnsafeBytes {
                try Data($0).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
    }

    /// The model in `directory` once loaded, waiting for a load already under way. Never starts one.
    private func loadedOrLoading(_ directory: URL) async throws -> SpeechEngine? {
        if let speechManager, loadedDirectory == directory { return speechManager }
        if let loading, loading.directory == directory { return try await loading.task.value }
        return nil
    }

    private func speechManager(for directory: URL) async throws -> SpeechEngine {
        if let manager = try await loadedOrLoading(directory) { return manager }
        let generation = loadGeneration
        try await beforeLoad(directory)
        try Task.checkCancellation()
        guard generation == loadGeneration else { throw CancellationError() }
        // Another caller may have started the load while this one was checked.
        if let manager = try await loadedOrLoading(directory) { return manager }
        let id = UUID()
        let task = Task { try await self.load(directory, generation: generation) }
        loading = (directory, id, task)
        defer { if loading?.id == id { loading = nil } }
        return try await task.value
    }

    private func load(_ directory: URL, generation: UInt64) async throws -> SpeechEngine {
        try Task.checkCancellation()
        guard generation == loadGeneration else { throw CancellationError() }
        // Frees the model it replaces, but keeps what was transcribed ahead: a dictation may be
        // under way, such as one the Connected Computer stopped answering for.
        let previous = speechManager
        speechManager = nil
        loadedDirectory = nil
        loadedDirectoryLock.withLock { $0 = nil }
        await previous?.cleanup()
        try Task.checkCancellation()
        // Downloads and installation checks belong to setup, not dictation, and FluidAudio must
        // never fetch a different model in place of a missing file.
        ModelHub.offlineMode = true
        // The Neural Engine. On the CPU, Fluid Speech Mini's compiled copy unpacked to 1.1 GB on disk
        // that iOS drops while idle, and reading it back took about 3 s on an iPhone 15 Pro. On the
        // Neural Engine, Fluid Speech Pro holds about 665 MB there and wakes from idle in about 0.2 s.
        // Cohere's encoder too: off it, its weights would count against the keyboard's memory.
        let loaded: SpeechEngine
        if let model = SpeechModel.installed(in: directory), model.isCohere {
            try Task.checkCancellation()
            let models = try await CoherePipeline.loadModels(
                encoderDir: directory, decoderDir: directory, vocabDir: directory,
                model: model == .cohere ? .transcribe2 : .transcribe2Nano, computeUnits: .cpuAndNeuralEngine,
                wordTimestamps: false)
            loaded = .cohere(CoherePipeline(), models)
        } else {
            try Task.checkCancellation()
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuAndNeuralEngine
            let models: AsrModels
            if SpeechModel.installed(in: directory)?.isCustom == true {
                models = try AsrModels.loadLocal(from: directory, version: .v3, configuration: configuration)
            } else {
                models = try await AsrModels.load(from: directory, configuration: configuration, version: .v3)
            }
            try Task.checkCancellation()
            let manager = AsrManager(config: ASRConfig(parallelChunkConcurrency: parallelChunkConcurrency))
            try await manager.loadModels(models)
            loaded = .parakeet(manager)
        }
        if Task.isCancelled || generation != loadGeneration {
            await loaded.cleanup()
            throw CancellationError()
        }
        speechManager = loaded
        loadedDirectory = directory
        loadedDirectoryLock.withLock { $0 = directory }
        return loaded
    }

    /// A loaded speech model: Parakeet, for Fluid Speech, or Cohere Transcribe 2.
    private enum SpeechEngine: Sendable {
        case parakeet(AsrManager)
        case cohere(CoherePipeline, CoherePipeline.LoadedModels)

        /// One window as it is. Cohere runs with `wordTimestamps: false`, so it returns no token times.
        func transcribe(_ audio: [Float], tokenTimes: Bool) async throws -> Heard {
            switch self {
            case .parakeet(let manager):
                var state = TdtDecoderState.make()
                let result = try await manager.transcribe(audio, decoderState: &state)
                return Heard(text: result.text, tokens: tokenTimes ? (result.tokenTimings ?? []).map { ($0.token, $0.startTime) } : [])
            case .cohere(let pipeline, let models):
                // No language, as TalkMate on iOS has no language setting: Cohere detects it, as
                // the desktop's does when no language is chosen.
                return Heard(text: try await pipeline.transcribe(audio: audio, models: models, language: nil).text)
            }
        }

        func cleanup() async {
            if case .parakeet(let manager) = self { await manager.cleanup() }
        }
    }
}

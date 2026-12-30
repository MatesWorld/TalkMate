import AVFAudio
import Foundation
import os
import Speech

/// On-device iOS 26 `SpeechAnalyzer` adapter used by the keyboard while TalkMate's own Core ML
/// model loads in the background (or when memory/duration caps skip the local model).
///
/// Never calls `SFSpeechRecognizer.requestAuthorization`, so iOS shows no Speech permission prompt.
enum AppleSpeechRecognizer {
    private enum SelectedModule: Sendable {
        case speech(SpeechTranscriber, Locale)
        case dictation(DictationTranscriber, Locale)

        var speechModule: any SpeechModule {
            switch self {
            case .speech(let transcriber, _): transcriber
            case .dictation(let transcriber, _): transcriber
            }
        }

        var label: String {
            switch self {
            case .speech(_, let locale): "SpeechTranscriber \(locale.identifier(.bcp47))"
            case .dictation(_, let locale): "DictationTranscriber \(locale.identifier(.bcp47))"
            }
        }

        func finalText() async throws -> String {
            var segments: [String] = []
            switch self {
            case .speech(let transcriber, _):
                for try await result in transcriber.results where result.isFinal {
                    segments.append(String(result.text.characters))
                }
            case .dictation(let transcriber, _):
                for try await result in transcriber.results where result.isFinal {
                    segments.append(String(result.text.characters))
                }
            }
            return AppleSpeechRecognizer.joinSegments(segments)
        }
    }

    private static let installedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// Cached availability of an installed on-device Apple Speech language pack.
    /// Starts `false` until verified asynchronously by `refreshAvailability()` so missing assets
    /// never hide local blockers or Connected Computer routing.
    static var isInstalled: Bool {
        installedLock.withLock { $0 }
    }

    /// Checks whether an on-device Apple Speech asset is already installed and updates `isInstalled`.
    @discardableResult
    static func refreshAvailability() async -> Bool {
        let available = await resolveInstalledModule() != nil
        installedLock.withLock { $0 = available }
        return available
    }

    /// Timeout scaled to audio duration so short recordings recover promptly and long 5-minute
    /// recordings have room to finish.
    static func timeout(forAudioSeconds audioSeconds: Double) -> TimeInterval {
        max(15, audioSeconds * 0.25)
    }

    /// Transcribes a finalized WAV file using an already-installed iOS 26 Speech asset.
    /// An empty string means the analyzer finished without words. Nil means it failed.
    static func transcribe(
        wavURL: URL,
        hints: [String] = [],
        audioSeconds: Double = 0,
        timeout: TimeInterval? = nil
    ) async -> String? {
        await recognize(seconds: timeout ?? Self.timeout(forAudioSeconds: audioSeconds)) {
            try await transcribeFile(wavURL: wavURL, hints: hints)
        }
    }

    static func recognize(seconds: TimeInterval, operation: @escaping @Sendable () async throws -> String?) async -> String? {
        do {
            return try await runWithTimeout(seconds: seconds, operation: operation)
        } catch is CancellationError {
            return nil
        } catch {
            KeyboardDictationLog.write("apple-speech: failed (\(error.localizedDescription))")
            return nil
        }
    }

    private static func transcribeFile(wavURL: URL, hints: [String]) async throws -> String? {
        guard let selected = await resolveInstalledModule() else {
            installedLock.withLock { $0 = false }
            KeyboardDictationLog.write("apple-speech: no installed locale asset")
            return nil
        }
        installedLock.withLock { $0 = true }
        try Task.checkCancellation()
        KeyboardDictationLog.write("apple-speech: using \(selected.label)")

        let analyzer = SpeechAnalyzer(
            modules: [selected.speechModule],
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse)
        )
        let file = try AVAudioFile(forReading: wavURL)
        // A recording interrupted before its WAV header was patched can still have PCM samples.
        guard file.length > 0 else { return nil }
        if !hints.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = hints
            try? await analyzer.setContext(context)
        }

        return try await withTaskCancellationHandler {
            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
            return try await selected.finalText()
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    /// Resolves an installed `SpeechTranscriber` or `DictationTranscriber` module for the device's
    /// preferred locale chain (`Locale.current` -> `Locale.preferredLanguages` -> `en-US`).
    /// Only picks assets already reported as `.installed` so transcription never stalls on a download.
    private static func resolveInstalledModule() async -> SelectedModule? {
        let candidates = candidateLocales()
        let speechAvailable = SpeechTranscriber.isAvailable
        let speechInstalled = speechAvailable ? await SpeechTranscriber.installedLocales : []
        let dictationInstalled = await DictationTranscriber.installedLocales

        let speechKeys = Set(speechInstalled.map { $0.identifier(.bcp47).lowercased() })
        let dictationKeys = Set(dictationInstalled.map { $0.identifier(.bcp47).lowercased() })

        for candidate in candidates {
            if speechAvailable,
               let match = await SpeechTranscriber.supportedLocale(equivalentTo: candidate),
               speechKeys.contains(match.identifier(.bcp47).lowercased()) {
                let transcriber = SpeechTranscriber(locale: match, preset: .transcription)
                if await AssetInventory.status(forModules: [transcriber]) == .installed {
                    return .speech(transcriber, match)
                }
            }
            if let match = await DictationTranscriber.supportedLocale(equivalentTo: candidate),
               dictationKeys.contains(match.identifier(.bcp47).lowercased()) {
                let transcriber = DictationTranscriber(locale: match, preset: .longDictation)
                if await AssetInventory.status(forModules: [transcriber]) == .installed {
                    return .dictation(transcriber, match)
                }
            }
        }

        for candidate in candidates {
            guard let code = candidate.language.languageCode?.identifier.lowercased() else { continue }
            if speechAvailable,
               let match = speechInstalled.first(where: { $0.language.languageCode?.identifier.lowercased() == code }) {
                let transcriber = SpeechTranscriber(locale: match, preset: .transcription)
                if await AssetInventory.status(forModules: [transcriber]) == .installed {
                    return .speech(transcriber, match)
                }
            }
            if let match = dictationInstalled.first(where: { $0.language.languageCode?.identifier.lowercased() == code }) {
                let transcriber = DictationTranscriber(locale: match, preset: .longDictation)
                if await AssetInventory.status(forModules: [transcriber]) == .installed {
                    return .dictation(transcriber, match)
                }
            }
        }

        return nil
    }

    private static func candidateLocales() -> [Locale] {
        var locales: [Locale] = []
        var seen = Set<String>()
        let raw = [Locale.current] + Locale.preferredLanguages.map(Locale.init(identifier:)) + [Locale(identifier: "en-US")]
        for locale in raw {
            let key = locale.identifier(.bcp47).lowercased()
            if seen.insert(key).inserted {
                locales.append(locale)
            }
        }
        return locales
    }

    /// Races `operation` against `seconds` without waiting on a stalled daemon task after timeout.
    private static func runWithTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T?
    ) async throws -> T? {
        let settled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let work = Task.detached(priority: .userInitiated) {
            try await operation()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T?, Error>) in
                let finish: @Sendable (Result<T?, Error>) -> Void = { result in
                    let shouldResume = settled.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    guard shouldResume else { return }
                    continuation.resume(with: result)
                }
                let timer = Task.detached {
                    try? await Task.sleep(for: .seconds(seconds))
                    guard !Task.isCancelled else { return }
                    KeyboardDictationLog.write("apple-speech: timed out after \(Int(seconds)) s")
                    finish(.success(nil))
                    work.cancel()
                }
                Task.detached {
                    do {
                        let value = try await work.value
                        timer.cancel()
                        finish(.success(value))
                    } catch {
                        timer.cancel()
                        finish(.failure(error))
                    }
                }
            }
        } onCancel: {
            work.cancel()
        }
    }

    /// Joins final `SpeechAnalyzer` segments, inserting a pause comma between adjacent unpunctuated
    /// Chinese/Japanese clauses as Apple's `DictationTranscriber` does.
    private static func joinSegments(_ segments: [String]) -> String {
        var transcript = ""
        for segment in segments {
            if let last = transcript.last(where: { !$0.isWhitespace }),
               let first = segment.first(where: { !$0.isWhitespace }),
               isCJKCharacter(last), isCJKCharacter(first) {
                transcript = String(transcript.reversed().drop(while: \.isWhitespace).reversed())
                let hasKana = (transcript + segment).contains(where: isKana)
                transcript += hasKana ? "、" : "，"
                transcript += String(segment.drop(while: \.isWhitespace))
            } else {
                transcript += segment
            }
        }
        return transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isCJKCharacter(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value else { return false }
        return (0x3041...0x30FF).contains(scalar) && scalar != 0x30FB
            || (0x3400...0x4DBF).contains(scalar)
            || (0x4E00...0x9FFF).contains(scalar)
            || (0xF900...0xFAFF).contains(scalar)
            || (0x20000...0x3134F).contains(scalar)
    }

    private static func isKana(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value else { return false }
        return (0x3041...0x30FA).contains(scalar)
    }
}

import Foundation

/// Speech recognition backends available to the keyboard extension, ordered by preference.
public enum SpeechEngineRoute: Sendable, Equatable {
    case connectedComputer
    /// The provider of an API key saved on this device (`PersonalAPIChoice`), only while no
    /// Connected Computer does the work. When it fails, this device's own models follow, never
    /// another paid provider.
    case personalAPI
    /// The keyboard's GPU page runs the speech model outside the keyboard's memory. When it fails,
    /// the routes after it run as they would without it.
    case gpuPage
    case localModel
    case appleSpeech
    /// Load or wait for the chosen model. Live dictation tries Apple Speech first.
    case localModelFallback
}

/// Snapshot of runtime conditions used to pick an ordered list of speech engines for a recording.
public struct SpeechRoutingInput: Sendable, Equatable {
    public let computerAvailable: Bool
    public let localModelLoaded: Bool
    public let localModelLoading: Bool
    public let localModelAllowedByMemory: Bool
    public let localModelOnDisk: Bool
    public let audioSeconds: Double
    public let maxLocalAudioSeconds: Double
    public let appleSpeechAvailable: Bool
    /// Whether the keyboard's GPU page can transcribe this recording, loaded or loading.
    public let pageAvailable: Bool
    /// Whether speech is chosen from an API key saved on this device, with the key there.
    public let personalAPIAvailable: Bool

    public init(
        computerAvailable: Bool,
        localModelLoaded: Bool,
        localModelLoading: Bool,
        localModelAllowedByMemory: Bool,
        localModelOnDisk: Bool = true,
        audioSeconds: Double,
        maxLocalAudioSeconds: Double,
        appleSpeechAvailable: Bool,
        pageAvailable: Bool = false,
        personalAPIAvailable: Bool = false
    ) {
        self.computerAvailable = computerAvailable
        self.localModelLoaded = localModelLoaded
        self.localModelLoading = localModelLoading
        self.localModelAllowedByMemory = localModelAllowedByMemory
        self.localModelOnDisk = localModelOnDisk
        self.audioSeconds = audioSeconds
        self.maxLocalAudioSeconds = maxLocalAudioSeconds
        self.appleSpeechAvailable = appleSpeechAvailable
        self.pageAvailable = pageAvailable
        self.personalAPIAvailable = personalAPIAvailable
    }
}

/// Pure routing policy for instant dictation: prefer Connected Computer, then the keyboard's GPU
/// page, then an already-loaded local model within memory and duration limits, then Apple Speech without waiting on an in-flight
/// load, and finally a local-model fallback when Apple Speech is unavailable or yields no text.
public enum SpeechEngineChoice {
    /// Maximum audio duration (in seconds) that a keyboard-hosted Core ML model may transcribe
    /// before handing off to Apple Speech to stay within memory and model window caps.
    public static func maxLocalAudioSeconds(for model: SpeechModel) -> Double {
        model.isCohere ? 35.0 : 90.0
    }

    /// Ordered fallback chain for transcribing a completed recording.
    /// Re-transcribe can wait for the chosen model to load within the keyboard's limits.
    /// Live dictation tries Apple Speech first when the chosen model is still loading.
    public static func orderedRoutes(for input: SpeechRoutingInput, retranscribing: Bool = false) -> [SpeechEngineRoute] {
        var routes: [SpeechEngineRoute] = []
        // The computer and the device's own API key never both run: a recording the computer
        // could not transcribe goes to this device's own models, not to a second paid provider.
        if input.computerAvailable {
            routes.append(.connectedComputer)
        } else if input.personalAPIAvailable {
            routes.append(.personalAPI)
        }
        // Waits for a page load under way: the page has no keyboard memory to wait out, and Apple
        // Speech or a native load follow should it fail. Any length: the windows are this side's.
        if input.pageAvailable {
            routes.append(.gpuPage)
        }
        let ranLoadedLocal = input.localModelLoaded
            && input.localModelAllowedByMemory
            && input.audioSeconds <= input.maxLocalAudioSeconds
        if ranLoadedLocal {
            routes.append(.localModel)
        }
        let canLoad = !ranLoadedLocal && input.localModelOnDisk && input.localModelAllowedByMemory
        let waitForModel = retranscribing && input.audioSeconds <= input.maxLocalAudioSeconds
        if canLoad && waitForModel { routes.append(.localModelFallback) }
        if input.appleSpeechAvailable { routes.append(.appleSpeech) }
        if canLoad && !waitForModel { routes.append(.localModelFallback) }
        return routes
    }

    /// Whether incremental `transcribeAhead` chunks should be dispatched while the user speaks.
    /// Never runs while the local model is still loading, because `SpeechRecognizer.transcribeAhead`
    /// would wait on the in-flight load task. The same holds for the GPU page's speech model.
    public static func shouldStartTranscribeAhead(
        computerAvailable: Bool,
        localModelLoaded: Bool,
        pageLoaded: Bool = false
    ) -> Bool {
        computerAvailable || localModelLoaded || pageLoaded
    }

    /// Whether the Talk Button should display a loading spinner while the local model loads.
    /// Always `false` when Apple Speech can handle dictation immediately in the meantime.
    public static func shouldShowLoadingState(
        localModelLoading: Bool,
        appleSpeechAvailable: Bool
    ) -> Bool {
        localModelLoading && !appleSpeechAvailable
    }
}

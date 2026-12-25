import Testing
@testable import TalkMateCore

@Test func connectedComputerTakesPriorityOverLocalModelAndAppleSpeech() {
    let allReady = SpeechRoutingInput(
        computerAvailable: true,
        localModelLoaded: true,
        localModelLoading: false,
        localModelAllowedByMemory: true,
        audioSeconds: 5,
        maxLocalAudioSeconds: SpeechEngineChoice.maxLocalAudioSeconds(for: .cohereNano),
        appleSpeechAvailable: true
    )
    #expect(SpeechEngineChoice.orderedRoutes(for: allReady) == [.connectedComputer, .localModel, .appleSpeech])

    let loadingLocal = SpeechRoutingInput(
        computerAvailable: true,
        localModelLoaded: false,
        localModelLoading: true,
        localModelAllowedByMemory: true,
        audioSeconds: 5,
        maxLocalAudioSeconds: SpeechEngineChoice.maxLocalAudioSeconds(for: .cohereNano),
        appleSpeechAvailable: true
    )
    #expect(SpeechEngineChoice.orderedRoutes(for: loadingLocal) == [.connectedComputer, .appleSpeech, .localModelFallback])
    #expect(SpeechEngineChoice.orderedRoutes(for: loadingLocal, retranscribing: true) == [.connectedComputer, .localModelFallback, .appleSpeech])
}

@Test func loadedLocalModelWithinBudgetTakesPriorityWithAppleSpeechFallback() {
    let input = SpeechRoutingInput(
        computerAvailable: false,
        localModelLoaded: true,
        localModelLoading: false,
        localModelAllowedByMemory: true,
        audioSeconds: 12,
        maxLocalAudioSeconds: SpeechEngineChoice.maxLocalAudioSeconds(for: .cohereNano),
        appleSpeechAvailable: true
    )
    #expect(SpeechEngineChoice.orderedRoutes(for: input) == [.localModel, .appleSpeech])
}

@Test func loadingLocalModelRoutesDirectlyToAppleSpeechAndSkipsTranscribeAhead() {
    let input = SpeechRoutingInput(
        computerAvailable: false,
        localModelLoaded: false,
        localModelLoading: true,
        localModelAllowedByMemory: true,
        audioSeconds: 6,
        maxLocalAudioSeconds: SpeechEngineChoice.maxLocalAudioSeconds(for: .cohereNano),
        appleSpeechAvailable: true
    )
    #expect(SpeechEngineChoice.orderedRoutes(for: input) == [.appleSpeech, .localModelFallback])
    #expect(!SpeechEngineChoice.shouldStartTranscribeAhead(computerAvailable: false, localModelLoaded: false))
    #expect(SpeechEngineChoice.shouldStartTranscribeAhead(computerAvailable: true, localModelLoaded: false))
    #expect(SpeechEngineChoice.shouldStartTranscribeAhead(computerAvailable: false, localModelLoaded: true))
}

@Test func overDurationOrLowMemorySkipsLocalModelAndRoutesToAppleSpeech() {
    #expect(SpeechEngineChoice.maxLocalAudioSeconds(for: .cohereNano) == 35.0)
    #expect(SpeechEngineChoice.maxLocalAudioSeconds(for: .cohere) == 35.0)
    #expect(SpeechEngineChoice.maxLocalAudioSeconds(for: .balanced) == 90.0)

    let cohereOverCap = SpeechRoutingInput(
        computerAvailable: false,
        localModelLoaded: true,
        localModelLoading: false,
        localModelAllowedByMemory: true,
        audioSeconds: 40,
        maxLocalAudioSeconds: SpeechEngineChoice.maxLocalAudioSeconds(for: .cohereNano),
        appleSpeechAvailable: true
    )
    #expect(SpeechEngineChoice.orderedRoutes(for: cohereOverCap) == [.appleSpeech, .localModelFallback])
    #expect(SpeechEngineChoice.orderedRoutes(for: cohereOverCap, retranscribing: true) == [.appleSpeech, .localModelFallback])

    let cohereAtCap = SpeechRoutingInput(
        computerAvailable: false,
        localModelLoaded: true,
        localModelLoading: false,
        localModelAllowedByMemory: true,
        audioSeconds: 35,
        maxLocalAudioSeconds: SpeechEngineChoice.maxLocalAudioSeconds(for: .cohereNano),
        appleSpeechAvailable: true
    )
    #expect(SpeechEngineChoice.orderedRoutes(for: cohereAtCap) == [.localModel, .appleSpeech])

    let fluidOverCap = SpeechRoutingInput(
        computerAvailable: false,
        localModelLoaded: true,
        localModelLoading: false,
        localModelAllowedByMemory: true,
        audioSeconds: 100,
        maxLocalAudioSeconds: SpeechEngineChoice.maxLocalAudioSeconds(for: .balanced),
        appleSpeechAvailable: true
    )
    #expect(SpeechEngineChoice.orderedRoutes(for: fluidOverCap) == [.appleSpeech, .localModelFallback])

    let lowMemory = SpeechRoutingInput(
        computerAvailable: false,
        localModelLoaded: true,
        localModelLoading: false,
        localModelAllowedByMemory: false,
        audioSeconds: 4,
        maxLocalAudioSeconds: SpeechEngineChoice.maxLocalAudioSeconds(for: .balanced),
        appleSpeechAvailable: true
    )
    #expect(SpeechEngineChoice.orderedRoutes(for: lowMemory) == [.appleSpeech])
    #expect(SpeechEngineChoice.orderedRoutes(for: lowMemory, retranscribing: true) == [.appleSpeech])
}

@Test func loadingStateIsHiddenWhenAppleSpeechIsAvailable() {
    #expect(!SpeechEngineChoice.shouldShowLoadingState(localModelLoading: true, appleSpeechAvailable: true))
    #expect(!SpeechEngineChoice.shouldShowLoadingState(localModelLoading: false, appleSpeechAvailable: true))
    #expect(!SpeechEngineChoice.shouldShowLoadingState(localModelLoading: false, appleSpeechAvailable: false))
    #expect(SpeechEngineChoice.shouldShowLoadingState(localModelLoading: true, appleSpeechAvailable: false))
}

@Test func gpuPageComesAfterTheComputerAndBeforeEveryNativeRoute() {
    func routes(computer: Bool = false, loaded: Bool = false, page: Bool, apple: Bool = true, seconds: Double = 5) -> [SpeechEngineRoute] {
        SpeechEngineChoice.orderedRoutes(for: SpeechRoutingInput(
            computerAvailable: computer,
            localModelLoaded: loaded,
            localModelLoading: false,
            localModelAllowedByMemory: true,
            audioSeconds: seconds,
            maxLocalAudioSeconds: SpeechEngineChoice.maxLocalAudioSeconds(for: .cohereNano),
            appleSpeechAvailable: apple,
            pageAvailable: page
        ))
    }
    #expect(routes(page: true) == [.gpuPage, .appleSpeech, .localModelFallback])
    #expect(routes(computer: true, page: true) == [.connectedComputer, .gpuPage, .appleSpeech, .localModelFallback])
    #expect(routes(loaded: true, page: true) == [.gpuPage, .localModel, .appleSpeech])
    // The page takes any length: Swift cuts the windows. The native routes after it keep their caps.
    #expect(routes(page: true, apple: false, seconds: 200) == [.gpuPage, .localModelFallback])
    // Without the page, the routes are those of before.
    #expect(routes(page: false) == [.appleSpeech, .localModelFallback])
    #expect(routes(loaded: true, page: false) == [.localModel, .appleSpeech])
}

@Test func transcribeAheadStartsOnceThePageHasItsSpeechModel() {
    #expect(SpeechEngineChoice.shouldStartTranscribeAhead(computerAvailable: false, localModelLoaded: false, pageLoaded: true))
    #expect(!SpeechEngineChoice.shouldStartTranscribeAhead(computerAvailable: false, localModelLoaded: false, pageLoaded: false))
}

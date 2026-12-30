import Testing
@testable import TalkMateCore

private func routingInput(computer: Bool = false, loaded: Bool = true, loading: Bool = false,
                          memory: Bool = true, seconds: Double = 5, model: SpeechModel = .cohereNano,
                          apple: Bool = true, page: Bool = false) -> SpeechRoutingInput {
    SpeechRoutingInput(
        computerAvailable: computer,
        localModelLoaded: loaded,
        localModelLoading: loading,
        localModelAllowedByMemory: memory,
        audioSeconds: seconds,
        maxLocalAudioSeconds: SpeechEngineChoice.maxLocalAudioSeconds(for: model),
        appleSpeechAvailable: apple,
        pageAvailable: page
    )
}

@Test func connectedComputerTakesPriorityOverLocalModelAndAppleSpeech() {
    let allReady = routingInput(computer: true)
    #expect(SpeechEngineChoice.orderedRoutes(for: allReady) == [.connectedComputer, .localModel, .appleSpeech])

    let loadingLocal = routingInput(computer: true, loaded: false, loading: true)
    #expect(SpeechEngineChoice.orderedRoutes(for: loadingLocal) == [.connectedComputer, .appleSpeech, .localModelFallback])
    #expect(SpeechEngineChoice.orderedRoutes(for: loadingLocal, retranscribing: true) == [.connectedComputer, .localModelFallback, .appleSpeech])
}

@Test func loadedLocalModelWithinBudgetTakesPriorityWithAppleSpeechFallback() {
    let input = routingInput(seconds: 12)
    #expect(SpeechEngineChoice.orderedRoutes(for: input) == [.localModel, .appleSpeech])
}

@Test func loadingLocalModelRoutesDirectlyToAppleSpeechAndSkipsTranscribeAhead() {
    let input = routingInput(loaded: false, loading: true, seconds: 6)
    #expect(SpeechEngineChoice.orderedRoutes(for: input) == [.appleSpeech, .localModelFallback])
    #expect(!SpeechEngineChoice.shouldStartTranscribeAhead(computerAvailable: false, localModelLoaded: false))
    #expect(SpeechEngineChoice.shouldStartTranscribeAhead(computerAvailable: true, localModelLoaded: false))
    #expect(SpeechEngineChoice.shouldStartTranscribeAhead(computerAvailable: false, localModelLoaded: true))
}

@Test func overDurationOrLowMemorySkipsLocalModelAndRoutesToAppleSpeech() {
    #expect(SpeechEngineChoice.maxLocalAudioSeconds(for: .cohereNano) == 35.0)
    #expect(SpeechEngineChoice.maxLocalAudioSeconds(for: .cohere) == 35.0)
    #expect(SpeechEngineChoice.maxLocalAudioSeconds(for: .balanced) == 90.0)

    let cohereOverCap = routingInput(seconds: 40)
    #expect(SpeechEngineChoice.orderedRoutes(for: cohereOverCap) == [.appleSpeech, .localModelFallback])
    #expect(SpeechEngineChoice.orderedRoutes(for: cohereOverCap, retranscribing: true) == [.appleSpeech, .localModelFallback])

    let cohereAtCap = routingInput(seconds: 35)
    #expect(SpeechEngineChoice.orderedRoutes(for: cohereAtCap) == [.localModel, .appleSpeech])

    let fluidOverCap = routingInput(seconds: 100, model: .balanced)
    #expect(SpeechEngineChoice.orderedRoutes(for: fluidOverCap) == [.appleSpeech, .localModelFallback])

    let lowMemory = routingInput(memory: false, seconds: 4, model: .balanced)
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
        SpeechEngineChoice.orderedRoutes(for: routingInput(computer: computer, loaded: loaded, seconds: seconds,
                                                         apple: apple, page: page))
    }
    #expect(routes(page: true) == [.gpuPage, .appleSpeech, .localModelFallback])
    #expect(routes(computer: true, page: true) == [.connectedComputer, .gpuPage, .appleSpeech, .localModelFallback])
    #expect(routes(loaded: true, page: true) == [.gpuPage, .localModel, .appleSpeech])
    // The page takes any length: Swift cuts the windows. The native routes after it keep their caps.
    #expect(routes(page: true, apple: false, seconds: 200) == [.gpuPage, .localModelFallback])
    // Without the page, the routes are those of before.
    #expect(routes(page: false) == [.appleSpeech, .localModelFallback])
}

@Test func transcribeAheadStartsOnceThePageHasItsSpeechModel() {
    #expect(SpeechEngineChoice.shouldStartTranscribeAhead(computerAvailable: false, localModelLoaded: false, pageLoaded: true))
    #expect(!SpeechEngineChoice.shouldStartTranscribeAhead(computerAvailable: false, localModelLoaded: false, pageLoaded: false))
}

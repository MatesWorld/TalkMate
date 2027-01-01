import Foundation
import Testing
@testable import TalkMateCore

// API keys on this device, and the API provider the Connected Computer uses.

private func routes(computer: Bool, api: Bool, local: Bool = true, apple: Bool = true, retranscribing: Bool = false) -> [SpeechEngineRoute] {
    SpeechEngineChoice.orderedRoutes(for: SpeechRoutingInput(
        computerAvailable: computer, localModelLoaded: local, localModelLoading: false, localModelAllowedByMemory: true,
        audioSeconds: 5, maxLocalAudioSeconds: 35, appleSpeechAvailable: apple, personalAPIAvailable: api
    ), retranscribing: retranscribing)
}

@Test func anAPIKeyTranscribesOnlyWithoutAComputerAndNeverBeforeAnotherPaidProvider() {
    // Nothing chosen: as before.
    #expect(routes(computer: false, api: false) == [.localModel, .appleSpeech])
    // Chosen: the provider first, then this device's own models.
    #expect(routes(computer: false, api: true) == [.personalAPI, .localModel, .appleSpeech])
    #expect(routes(computer: false, api: true, local: false, apple: false) == [.personalAPI, .localModelFallback])
    // Re-transcribe and Retry route the same way.
    #expect(routes(computer: false, api: true, retranscribing: true) == [.personalAPI, .localModel, .appleSpeech])
    // The computer does the work while Use computer is on and it is ready: the device's key is
    // never a second paid try after it.
    #expect(routes(computer: true, api: true) == [.connectedComputer, .localModel, .appleSpeech])
    #expect(!routes(computer: true, api: true, local: false, apple: false).contains(.personalAPI))
}

@Test func cleanupWithAnAPIKeyIsOnlyForADictationThisDeviceTranscribed() {
    #expect(CleanupPlace(cleanupOn: true, transcribedOnComputer: false, computerCleans: true, personalAPI: true) == .personalAPI)
    #expect(CleanupPlace(cleanupOn: true, transcribedOnComputer: false, computerCleans: false, personalAPI: false) == .device)
    // The computer transcribed it: the computer's choice cleans, never this device's key.
    #expect(CleanupPlace(cleanupOn: true, transcribedOnComputer: true, computerCleans: true, personalAPI: true) == .computer)
    #expect(CleanupPlace(cleanupOn: true, transcribedOnComputer: true, computerCleans: false, personalAPI: true) == .none)
    #expect(CleanupPlace(cleanupOn: false, transcribedOnComputer: false, computerCleans: false, personalAPI: true) == .none)
}

@Test func aChoiceWithoutItsKeyIsThisDevicesOwnModelsNotAnotherProvider() throws {
    var choice = PersonalAPIChoice(speech: .gemini, live: false, cleanup: .claude)
    #expect(choice.usable { _ in true } == choice)
    let noGemini = choice.usable { $0 != .gemini }
    #expect(noGemini.speech == nil)
    #expect(noGemini.cleanup == .claude)
    #expect(choice.usable { _ in false } == PersonalAPIChoice(speech: nil, live: false, cleanup: nil))
    // Claude does not transcribe.
    #expect(PersonalAPIChoice(speech: .claude).usable { _ in true }.speech == nil)
    // A model choice per provider, with the provider's default otherwise.
    #expect(choice.cleanupModel(for: .claude).id == "claude-haiku-5-5")
    choice.cleanupModels[APIProvider.claude.rawValue] = "claude-opus-5-5"
    #expect(choice.cleanupModel(for: .claude).id == "claude-opus-5-5")
    choice.cleanupModels[APIProvider.claude.rawValue] = "retired"
    #expect(choice.cleanupModel(for: .claude).id == "claude-haiku-5-5")
    // Saved on this device and read back; nothing saved is this device's own models.
    let store = try #require(UserDefaults(suiteName: "PersonalAPITests.\(UUID())"))
    #expect(PersonalAPIChoice.load(from: store) == PersonalAPIChoice())
    choice.save(to: store)
    #expect(PersonalAPIChoice.load(from: store) == choice)
    #expect(APIProvider(serverID: "openai_api") == .openai)
    #expect(APIProvider(serverID: "codex") == nil)
}

@Test func eachModelPickerOffersTheProvidersThatDoItsJob() {
    #expect(APIProvider.offering(.speech) == [.openai, .gemini])
    #expect(APIProvider.offering(.cleanup) == [.openai, .gemini, .claude])
}

@Test func aKeySavedInAPickerIsUsedForThatJobOnly() {
    let before = PersonalAPIChoice(speech: .openai, live: false)
    let cleanup = before.keySaved(.gemini, hadKey: false, for: .cleanup)
    #expect(cleanup == PersonalAPIChoice(speech: .openai, live: false, cleanup: .gemini))
    let speech = before.keySaved(.gemini, hadKey: false, for: .speech)
    #expect(speech == PersonalAPIChoice(speech: .gemini, live: false))
}

@Test func aKeySavedInAPIKeysIsUsedForNothing() {
    #expect(PersonalAPIChoice().keySaved(.claude, hadKey: false, for: nil) == PersonalAPIChoice())
    // What another key does stays, and so does what a replaced key did.
    let both = PersonalAPIChoice(speech: .openai, cleanup: .claude)
    #expect(both.keySaved(.gemini, hadKey: false, for: nil) == both)
    #expect(both.keySaved(.claude, hadKey: true, for: nil) == both)
    // A choice left from a key that is gone, such as on a new device, does not come back with a new key.
    #expect(both.keySaved(.claude, hadKey: false, for: nil) == PersonalAPIChoice(speech: .openai))
    let gemini = PersonalAPIChoice(speech: .gemini, cleanup: .gemini)
    #expect(gemini.keySaved(.gemini, hadKey: false, for: .speech) == PersonalAPIChoice(speech: .gemini))
}

@Test func goingBackToThisDevicesModelChangesOneJobAndKeepsTheRest() {
    var choice = PersonalAPIChoice(speech: .gemini, live: false, cleanup: .gemini)
    choice.cleanupModels[APIProvider.gemini.rawValue] = "gemini-3.5-flash-lite"
    #expect(choice.uses(of: .gemini) == [.speech, .cleanup])
    choice[.speech] = nil
    #expect(choice.speech == nil && choice.cleanup == .gemini)
    #expect(choice.uses(of: .gemini) == [.cleanup])
    // Live and the provider's model are there for when it is chosen again.
    choice[.cleanup] = nil
    choice[.cleanup] = .gemini
    #expect(!choice.live)
    #expect(choice.cleanupModel(for: .gemini).id == "gemini-3.5-flash-lite")
    // A removed key stops only what used it.
    let removed = PersonalAPIChoice(speech: .gemini, cleanup: .claude).keyRemoved(.gemini)
    #expect(removed == PersonalAPIChoice(cleanup: .claude))
}

@Test func settingsNamesTheProviderOrModelInUse() {
    var choice = PersonalAPIChoice()
    #expect(choice.title(for: .speech) == nil && choice.title(for: .cleanup) == nil)
    choice = PersonalAPIChoice(speech: .openai, cleanup: .claude)
    #expect(choice.title(for: .speech) == "OpenAI API")
    #expect(choice.title(for: .cleanup) == "Claude Haiku 5.5")
    choice.cleanup = .gemini
    #expect(choice.title(for: .cleanup) == "Gemini 3.8 Flash")
    choice.cleanup = .openai
    choice.cleanupModels[APIProvider.openai.rawValue] = "gpt-6.2-sol"
    #expect(choice.title(for: .cleanup) == "GPT-6.2 Sol")
}

@Test func geminiDefaultsToSmartAndRestoresTheSavedCleanupChoice() throws {
    let legacy = Data(#"{"speech":"gemini","cleanup":"claude","cleanupModels":{},"live":false}"#.utf8)
    var choice = try JSONDecoder().decode(PersonalAPIChoice.self, from: legacy)
    #expect(choice.usesSmart && !choice.live)
    #expect(!SettingsSummary.followsStyle(api: choice, model: .miniDictate))
    for enabled in [false, true] {
        #expect(CleanupPlace(cleanupOn: enabled, engine: .personalAPI, api: choice, computer: nil) == .included)
    }
    #expect(CleanupPlace(cleanupOn: true, engine: .localModel, api: choice, computer: nil) == .device)
    choice.geminiMode = .verbatim
    choice = try JSONDecoder().decode(PersonalAPIChoice.self, from: JSONEncoder().encode(choice))
    #expect(!choice.usesSmart && choice.cleanup == .claude)
    #expect(CleanupPlace(cleanupOn: true, engine: .personalAPI, api: choice, computer: nil) == .personalAPI)
    choice.geminiMode = .smart
    choice.speech = .openai
    #expect(!choice.usesSmart)
    #expect(CleanupPlace(cleanupOn: true, engine: .personalAPI, api: choice, computer: nil) == .personalAPI)
}

@Test func openaiRealtimeCombinesSpeechAndCleanupWhileKeepingWritingStyle() throws {
    let legacy = Data(#"{"speech":"openai","cleanup":"claude","cleanupModels":{},"live":false}"#.utf8)
    var choice = try JSONDecoder().decode(PersonalAPIChoice.self, from: legacy)
    #expect(!choice.openaiRealtime && !choice.usesRealtime)
    choice.openaiRealtime = true
    choice = try JSONDecoder().decode(PersonalAPIChoice.self, from: JSONEncoder().encode(choice))
    #expect(choice.usesRealtime && choice.usesCombined)
    #expect(choice.title(for: .speech) == "GPT-Realtime-2.1")
    #expect(choice.title(for: .cleanup) == "GPT-Realtime-2.1")
    #expect(SettingsSummary.followsStyle(api: choice, model: .lite))
    for enabled in [false, true] {
        #expect(CleanupPlace(cleanupOn: enabled, engine: .personalAPI, api: choice, computer: nil) == .included)
    }
    // A local fallback after GPT-Realtime-2.1 fails must not spend a hidden cleanup key.
    #expect(CleanupPlace(cleanupOn: true, engine: .localModel, api: choice, computer: nil) == .device)
    choice.speech = .gemini
    #expect(!choice.usesRealtime)
}

@Test func openaiSpellingHintsAndRealtimeProtocolFramesMatchOpenAISchema() throws {
    let request = try APIRequest.transcription(
        .openai,
        wav: WAV.pcm16([0]),
        key: "sk-test",
        keywords: ["TalkMate", "Siobhan\n<bad>", "talkmate"],
        languages: ["EN", "de", "en", "invalid!"]
    )
    let multipart = String(decoding: request.body, as: UTF8.self)
    #expect(multipart.contains("name=\"keywords[]\"\r\n\r\nTalkMate\r\n"))
    #expect(multipart.contains("name=\"keywords[]\"\r\n\r\nSiobhan bad\r\n"))
    #expect(!multipart.contains("<bad>"))
    #expect(multipart.contains("name=\"languages[]\"\r\n\r\nen\r\n"))
    #expect(multipart.contains("name=\"languages[]\"\r\n\r\nde\r\n"))
    #expect(!multipart.contains("invalid!"))

    let transcribeSetup = try #require(
        JSONSerialization.jsonObject(with: Data(LiveTranscription.setup(
            .openai,
            keywords: ["TalkMate", "Anshy"],
            languages: ["fr", "EN"]
        ).utf8)) as? NSDictionary
    )
    #expect(transcribeSetup.value(forKeyPath: "session.type") as? String == "transcription")
    #expect(transcribeSetup.value(forKeyPath: "session.audio.input.transcription.keywords") as? [String] == ["TalkMate", "Anshy"])
    #expect(transcribeSetup.value(forKeyPath: "session.audio.input.transcription.languages") as? [String] == ["fr", "en"])

    #expect(LiveTranscription.url(.openai, realtime: true)?.absoluteString == "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1")
    let realtimeSetup = try #require(
        JSONSerialization.jsonObject(with: Data(LiveTranscription.setup(
            .openai,
            realtime: true,
            keywords: ["TalkMate"],
            languages: ["en", "es"],
            instructions: "Clean up dictation.",
            preview: true
        ).utf8)) as? NSDictionary
    )
    #expect(realtimeSetup.value(forKeyPath: "session.type") as? String == "realtime")
    #expect(realtimeSetup.value(forKeyPath: "session.output_modalities") as? [String] == ["text"])
    #expect(realtimeSetup.value(forKeyPath: "session.reasoning.effort") as? String == "low")
    #expect(realtimeSetup.value(forKeyPath: "session.instructions") as? String
            == #"Clean up dictation. Expected spoken language(s) (ISO codes): ["en","es"]. Transcribe in the spoken language without translating."#)
    #expect(realtimeSetup.value(forKeyPath: "session.audio.input.transcription.model") as? String == "gpt-live-transcribe")
    #expect(realtimeSetup.value(forKeyPath: "session.audio.input.transcription.keywords") as? [String] == ["TalkMate"])
    #expect(realtimeSetup.value(forKeyPath: "session.audio.input.transcription.languages") as? [String] == ["en", "es"])

    let endEvents = LiveTranscription.endEvents(.openai, realtime: true, instructions: "Final rules", languages: ["YUE", "en"])
    #expect(endEvents.count == 2)
    let responseCreate = try #require(JSONSerialization.jsonObject(with: Data(endEvents[1].utf8)) as? NSDictionary)
    #expect(responseCreate["type"] as? String == "response.create")
    #expect(responseCreate.value(forKeyPath: "response.output_modalities") as? [String] == ["text"])
    #expect(responseCreate.value(forKeyPath: "response.instructions") as? String
            == #"Final rules Expected spoken language(s) (ISO codes): ["yue","en"]. Transcribe in the spoken language without translating."#)

    var transcript = LiveTranscript(realtime: true)
    #expect(try transcript.update(["type": "conversation.item.input_audio_transcription.delta", "delta": "um hi"], provider: .openai, ended: false) == false)
    #expect(transcript.preview == "um hi")
    // Preview failure with an OpenAI error payload must not fail the main Realtime turn.
    let previewFailed: [String: Any] = [
        "type": "conversation.item.input_audio_transcription.failed",
        "error": ["type": "invalid_request_error", "message": "preview failed"],
    ]
    #expect(try transcript.update(previewFailed, provider: .openai, ended: false) == nil)
    // Non-realtime transcription failure remains fatal.
    var transcribeOnly = LiveTranscript(realtime: false)
    #expect(throws: APIFailure.failed) {
        try transcribeOnly.update(previewFailed, provider: .openai, ended: false)
    }
    #expect(try transcript.update(["type": "response.output_text.delta", "delta": "Hi"], provider: .openai, ended: true) == false)
    #expect(try transcript.update(["type": "response.output_text.delta", "delta": " there."], provider: .openai, ended: true) == false)
    let done: [String: Any] = [
        "type": "response.done",
        "response": [
            "status": "completed",
            "usage": [
                "input_tokens": 1000,
                "output_tokens": 40,
                "input_token_details": [
                    "audio_tokens": 600,
                    "cached_tokens": 200,
                    "cached_tokens_details": ["audio_tokens": 50],
                ],
            ],
        ],
    ]
    #expect(try transcript.update(done, provider: .openai, ended: true) == true)
    #expect(transcript.text == "Hi there.")
    #expect(transcript.usage == SpeechTokens(audio: 550, text: CloudTokens(input: 450, cached: 200, output: 40)))
}

@Test func geminiUsesTheChosenModeForRecordingsAndLiveSpeech() throws {
    for mode in GeminiTranscription.allCases {
        let request = try APIRequest.transcription(.gemini, wav: WAV.pcm16([0]), key: "test", mode: mode)
        let batch = try #require(JSONSerialization.jsonObject(with: request.body) as? NSDictionary)
        #expect(batch.value(forKeyPath: "generation_config.transcription_config.mode.type") as? String == mode.rawValue)
        let setup = Data(LiveTranscription.setup(.gemini, mode: mode).utf8)
        let live = try #require(JSONSerialization.jsonObject(with: setup) as? NSDictionary)
        #expect(live.value(forKeyPath: "setup.inputAudioTranscription.mode") as? String == mode.rawValue.uppercased())
    }
}

@Test func smartLiveRevisionsReplaceEarlierTextIncludingDeletions() throws {
    var transcript = LiveTranscript(mode: .smart)
    for text in ["Tuesday", "Wednesday", "", "Wednesday at three."] {
        let event = ["serverContent": ["inputTranscription": ["text": text]]]
        #expect(try transcript.update(event, provider: .gemini, ended: false) == false)
        #expect(transcript.text == text)
    }
    #expect(try transcript.update(["serverContent": ["generationComplete": true]], provider: .gemini, ended: true) == true)
    #expect(transcript.text == "Wednesday at three.")
}

@Test func requestsCarryTheKeyInAHeaderOnly() throws {
    let key = "sk-test-not-real"
    let wav = WAV.pcm16([0, 0.5, -0.5])
    for provider in [APIProvider.openai, .gemini] {
        let request = try APIRequest.transcription(provider, wav: wav, key: key)
        #expect(request.url.scheme == "https")
        #expect(!request.url.absoluteString.contains(key))
        #expect(request.headers.values.contains { $0.contains(key) })
    }
    #expect(throws: APIFailure.failed) { try APIRequest.transcription(.claude, wav: wav, key: key) }
    #expect(throws: APIFailure.tooLong) { try APIRequest.transcription(.openai, wav: Data(count: 25_000_001), key: key) }
    let gemini = try APIRequest.transcription(.gemini, wav: wav, key: key)
    let body = try #require(JSONSerialization.jsonObject(with: gemini.body) as? [String: Any])
    #expect(body["store"] as? Bool == false)
    let openai = try APIRequest.transcription(.openai, wav: wav, key: key)
    #expect(String(decoding: openai.body, as: UTF8.self).contains("gpt-transcribe"))
    for provider in APIProvider.allCases {
        let request = APIRequest.cleanup(provider, model: provider.cleanupModels[0], instructions: "Clean", input: "hello", key: key)
        #expect(!request.url.absoluteString.contains(key))
        #expect(!String(decoding: request.body, as: UTF8.self).contains(key))
        let text = String(decoding: request.body, as: UTF8.self)
        #expect(text.contains("hello") && text.contains("Clean"))
    }
}

@Test func cleanupThinksAtLowOnEveryProvider() throws {
    for provider in APIProvider.allCases {
        let model = provider.cleanupModels[0]
        let request = APIRequest.cleanup(provider, model: model, instructions: "Clean", input: "Hello", key: "test")
        let body = try #require(JSONSerialization.jsonObject(with: request.body) as? NSDictionary)
        switch provider {
        case .openai:
            #expect(body.value(forKeyPath: "reasoning.effort") as? String == "low")
        case .claude:
            #expect(body["thinking"] == nil)
            #expect(body.value(forKeyPath: "output_config.effort") as? String == "low")
        case .gemini:
            #expect(body.value(forKeyPath: "generationConfig.thinkingConfig.thinkingLevel") as? String == "LOW")
        }
    }
}

@Test func cleanupIsFastWhereTheModelOffersIt() throws {
    func body(_ provider: APIProvider, _ model: APIModel) throws -> NSDictionary {
        let request = APIRequest.cleanup(provider, model: model, instructions: "Clean", input: "Hello", key: "test")
        return try #require(JSONSerialization.jsonObject(with: request.body) as? NSDictionary)
    }
    for model in APIProvider.openai.cleanupModels { #expect(try body(.openai, model)["service_tier"] as? String == "fast") }
    #expect(try body(.openai, APIModel("m", "M"))["service_tier"] as? String == "default")
    // The API refuses a speed for the other Claude models.
    let fast = try APIProvider.claude.cleanupModels.filter { try body(.claude, $0)["speed"] as? String == "fast" }
    #expect(fast.map(\.id) == ["claude-opus-5-5", "claude-fable-5-2"])
    #expect(try body(.claude, APIProvider.claude.cleanupModels[0])["speed"] == nil)
    // A list saved before models said so still reads.
    #expect(try JSONDecoder().decode(APIModel.self, from: Data(#"{"id":"m","name":"M"}"#.utf8)) == APIModel("m", "M"))
}

@Test func setupUsesTheBestAConnectionOffers() {
    let none = PersonalAPIChoice()
    #expect(none.connected == nil)
    // OpenAI and Gemini keys do speech and cleanup in one request.
    let openai = none.setUp(with: .openai)
    #expect(openai.speech == .openai && openai.cleanup == .openai && openai.usesRealtime && openai.live)
    let gemini = none.setUp(with: .gemini)
    #expect(gemini.speech == .gemini && gemini.cleanup == .gemini && gemini.usesSmart && gemini.live)
    // Claude and the ChatGPT subscription clean what this device hears.
    let claude = none.setUp(with: .claude)
    #expect(claude.speech == nil && claude.cloudCleanup == .api(.claude))
    let chatGPT = none.setUp(with: .openai, subscription: true)
    #expect(chatGPT.speech == nil && chatGPT.cloudCleanup == .chatGPT)
    // The last one connected is the one used.
    #expect(openai.setUp(with: .claude).cloudCleanup == .api(.claude) && !openai.setUp(with: .claude).usesCombined)
    #expect(gemini.setUp(with: .openai, subscription: true).speech == nil)
    #expect(chatGPT.setUp(with: .gemini).cloudCleanup == .api(.gemini))
    #expect([openai, gemini, claude, chatGPT].map(\.connected) == [.openai, .gemini, .claude, .openai])
}

@Test func aKeyIsCheckedWithAFreeRequestThatCarriesItInAHeaderOnly() {
    let key = "sk-test-not-real"
    for provider in APIProvider.allCases {
        let request = APIRequest.keyCheck(provider, key: key)
        #expect(request.method == "GET")
        #expect(request.url.scheme == "https")
        #expect(request.url.path.hasSuffix("/models"))
        #expect(!request.url.absoluteString.contains(key))
        #expect(request.body.isEmpty)
        #expect(request.headers.values.contains { $0.contains(key) })
        #expect(request.timeout <= 10)
    }
    #expect(APIRequest.cleanup(.openai, model: APIModel("m", "M"), instructions: "i", input: "x", key: key).method == "POST")
}

@Test func aKeyIsCheckedForItsFormFirstAndItsProvidersAnswerNamesTheCause() {
    #expect(KeyCheckFailure.isWellFormed("sk-test-not-real"))
    #expect(!KeyCheckFailure.isWellFormed("short"))
    #expect(!KeyCheckFailure.isWellFormed("sk-test with-space"))
    #expect(!KeyCheckFailure.isWellFormed("sk-test-\u{0}hidden"))
    #expect(!KeyCheckFailure.isWellFormed("sk-test-\u{e9}t\u{e9}-0000"))
    #expect(!KeyCheckFailure.isWellFormed(String(repeating: "a", count: 2049)))
    for provider in APIProvider.allCases {
        #expect(KeyCheckFailure(provider, status: 200) == nil)
        #expect(KeyCheckFailure(provider, status: 401) == .rejected)
        #expect(KeyCheckFailure(provider, status: 403) == .restricted)
        for status in [302, 404, 408, 429, 500, 503] {
            #expect(KeyCheckFailure(provider, status: status) == .unchecked)
        }
    }
    #expect(KeyCheckFailure(.gemini, status: 400) == .rejected)
    #expect(KeyCheckFailure(.openai, status: 400) == .unchecked)
    #expect(KeyCheckFailure(.claude, status: 400) == .unchecked)
    #expect(KeyCheckFailure.rejected.message(.claude) == "Claude did not accept this key. Check it and try again.")
}

@Test func repliesKeepOnlyTheAnswerAndFailuresNameTheirCause() throws {
    func data(_ json: String) -> Data { Data(json.utf8) }
    #expect(try APIReply.transcript(.openai, status: 200, body: data(#"{"text":"Hello."}"#)) == "Hello.")
    #expect(try APIReply.transcript(.gemini, status: 200, body: data(
        #"{"steps":[{"type":"thinking"},{"type":"model_output","content":[{"text":"Hi"},{"text":" there","thought":false}]}]}"#)) == "Hi there")
    #expect(try APIReply.cleanup(.claude, status: 200, body: data(
        #"{"stop_reason":"end_turn","content":[{"type":"thinking","text":"x"},{"type":"text","text":"Done."}]}"#)) == "Done.")
    #expect(try APIReply.cleanup(.openai, status: 200, body: data(
        #"{"status":"completed","output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":"OK"}]}]}"#)) == "OK")
    #expect(try APIReply.cleanup(.gemini, status: 200, body: data(
        #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"private","thought":true},{"text":"Yes"}]}}]}"#)) == "Yes")
    // A cut-off answer is no answer.
    #expect(throws: APIFailure.failed) {
        try APIReply.cleanup(.claude, status: 200, body: data(#"{"stop_reason":"max_tokens","content":[{"type":"text","text":"Do"}]}"#))
    }
    #expect(throws: APIFailure.failed) { try APIReply.transcript(.openai, status: 200, body: data(#"{"text":7}"#)) }
    #expect(throws: APIFailure.key) { try APIReply.transcript(.openai, status: 401, body: Data()) }
    #expect(throws: APIFailure.credits) { try APIReply.cleanup(.gemini, status: 429, body: Data()) }
    #expect(throws: APIFailure.credits) { try APIReply.cleanup(.claude, status: 402, body: Data()) }
    #expect(throws: APIFailure.failed) { try APIReply.cleanup(.openai, status: 500, body: Data()) }
}

@Test func aWAVFileHoldsTheSamplesAs16Bit() {
    let wav = WAV.pcm16([0, 1, -1, 2])
    #expect(wav.count == 44 + 8)
    #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
    #expect(wav[44..<52] == Data([0, 0, 0xFF, 0x7F, 0x01, 0x80, 0xFF, 0x7F]))
}

@Test func liveAudioIsResampledTheSameHoweverItIsCut() {
    let pcm = (0..<16000).reduce(into: Data()) { data, value in
        withUnsafeBytes(of: Int16(value % 3000 - 1500).littleEndian) { data.append(contentsOf: $0) }
    }
    var whole = LiveResampler()
    let expected = whole.push(pcm)
    #expect(expected.count == 48000)
    var pieces = LiveResampler()
    var output = Data()
    var index = 0
    while index < pcm.count {
        let end = min(index + 74, pcm.count)
        output.append(pieces.push(pcm.subdata(in: index..<end)))
        index = end
    }
    #expect(output == expected)
}

@Test func liveTranscriptsFinishOnlyAfterStop() throws {
    var openai = LiveTranscript()
    #expect(try openai.update(["type": "conversation.item.input_audio_transcription.delta", "delta": "a"], provider: .openai, ended: false) == false)
    // A completed turn before Stop does not end the session.
    #expect(try openai.update(["type": "conversation.item.input_audio_transcription.completed", "transcript": "A"], provider: .openai, ended: false) == nil)
    #expect(try openai.update(["type": "conversation.item.input_audio_transcription.completed", "transcript": "A."], provider: .openai, ended: true) == true)
    #expect(openai.text == "A.")
    #expect(throws: APIFailure.failed) { try openai.update(["error": ["message": "no"]], provider: .openai, ended: true) }

    var gemini = LiveTranscript(mode: .verbatim)
    for piece in ["one ", "two"] {
        #expect(try gemini.update(["serverContent": ["inputTranscription": ["text": piece]]], provider: .gemini, ended: false) == false)
    }
    #expect(try gemini.update(["serverContent": ["turnComplete": true]], provider: .gemini, ended: true) == true)
    #expect(gemini.text == "one two")
    #expect(try gemini.update(["other": 1], provider: .gemini, ended: false) == nil)
    #expect(LiveTranscription.isReady(["setupComplete": [:]]))
    #expect(LiveTranscription.isReady(["type": "session.updated"]))
    #expect(LiveTranscription.keyHeader(.gemini, key: "k") == ("x-goog-api-key", "k"))
    for provider in [APIProvider.openai, .gemini] {
        #expect(try JSONSerialization.jsonObject(with: Data(LiveTranscription.setup(provider).utf8)) is [String: Any])
        var resampler = LiveResampler()
        #expect(try JSONSerialization.jsonObject(with: Data(LiveTranscription.audio(provider, pcm16: Data([1, 0]), resampler: &resampler).utf8)) is [String: Any])
        #expect(try JSONSerialization.jsonObject(with: Data(LiveTranscription.end(provider).utf8)) is [String: Any])
    }
}

// The API provider the Connected Computer uses, which only its owner chooses.

private func computerStatus(cloud: String = "null", speech: String = "cohere_transcribe_2_nano",
                            cleanup: String = "null", text: String = "[]", ownerAPI: String = "null") throws -> ComputerStatus {
    let json = """
    {"api":2,"id":"abc","speech":"\(speech)","cleanup":\(cleanup),"cloud":\(cloud),"text":\(text),"owner_api":\(ownerAPI),
     "models":[{"id":"cohere_transcribe_2_nano","name":"Nano","kind":"speech","installed":true},
               {"id":"qwen3_asr","name":"Qwen","kind":"speech","installed":true},
               {"id":"rumble_3","name":"Rumble 3","kind":"speech","installed":false,"replaces":["cohere_transcribe_2"],"downloading":0.5},
               {"id":"minidictate_01","name":"MiniDictate 01","kind":"text","installed":true},
               {"id":"gemma_9","name":"Gemma","kind":"text","installed":true}]}
    """
    return try JSONDecoder().decode(ComputerStatus.self, from: Data(json.utf8))
}

@Test func writingOnAComputerUsesItsPermittedModelsEvenWithCombinedSpeech() throws {
    let cloud = #"{"speech":"gemini_api","stored":["gemini_api"],"smart":true}"#
    let plan = try computerStatus(cloud: cloud,
        cleanup: #"{"provider":"codex","kind":"chat","model":"large","ready":true}"#,
        text: #"[{"id":"codex","name":"ChatGPT","kind":"chat","ready":true,"models":[{"id":"large"},{"id":"gpt-6.1-terra"}]}]"#)
    #expect(plan.cleanupChoice == nil)
    #expect(plan.writingChoice?.models == ["gpt-6.1-terra", "large"])
    let key = try computerStatus(cloud: cloud,
        cleanup: #"{"provider":"gemini_api","kind":"chat","model":"owner-choice","ready":true}"#)
    #expect(key.writingChoice?.models == ["owner-choice"])
    let unavailable = try computerStatus(cloud: cloud, cleanup: #"{"provider":"codex","kind":"chat","ready":false}"#)
    #expect(unavailable.hasWritingAccount && unavailable.writingChoice == nil)
    let local = try computerStatus(cloud: cloud)
    #expect(!local.hasWritingAccount && local.writingChoice == nil)
}

@Test func theComputersGeminiModeOnlyAppliesWhenItTranscribedTheRecording() throws {
    let unavailable = #"{"provider":"local","kind":"completion","model":"s1_mini","ready":false}"#
    let smart = try computerStatus(cloud: #"{"speech":"gemini_api","stored":["gemini_api"],"smart":true}"#, cleanup: unavailable)
    #expect(smart.geminiMode == .smart && ComputerState(smart) == .ready)
    #expect(CleanupPlace(cleanupOn: true, engine: .connectedComputer, api: .init(), computer: smart) == .included)
    #expect(CleanupPlace(cleanupOn: true, engine: .appleSpeech, api: .init(), computer: smart) == .device)
    let verbatim = try computerStatus(cloud: #"{"speech":"gemini_api","stored":["gemini_api"],"smart":false}"#,
                                      cleanup: #"{"provider":"local","kind":"completion","model":"s1_mini","ready":true}"#)
    #expect(verbatim.geminiMode == .verbatim)
    #expect(CleanupPlace(cleanupOn: true, engine: .connectedComputer, api: .init(), computer: verbatim) == .computer)
    let other = try computerStatus(cloud: #"{"speech":"openai_api","stored":["openai_api"],"smart":true}"#)
    #expect(other.geminiMode == nil)
    #expect(!other.openaiRealtime)

    let realtime = try computerStatus(
        cloud: #"{"speech":"openai_api","stored":["openai_api"],"openai_realtime":true}"#,
        cleanup: unavailable
    )
    #expect(realtime.openaiRealtime && realtime.usesCombinedSpeech && ComputerState(realtime) == .ready)
    #expect(realtime.cleanupChoice == nil)
    #expect(CleanupPlace(cleanupOn: true, engine: .connectedComputer, api: .init(), computer: realtime) == .included)
    #expect(CleanupPlace(cleanupOn: true, engine: .appleSpeech, api: .init(), computer: realtime) == .device)
}

@Test func theComputersAPISpeechRunsForThisDeviceWhenTheComputerSaysSo() throws {
    // What an older computer tells a device it keeps its API provider from: its own model runs.
    let blocked = try computerStatus(cloud: #"{"speech":null,"stored":[]}"#)
    #expect(blocked.paidSpeech == nil)
    #expect(blocked.speechModel == "cohere_transcribe_2_nano")
    #expect(ComputerState(blocked) == .ready)
    // Otherwise the recording goes to the computer's API route, not to a speech model there.
    let used = try computerStatus(cloud: #"{"speech":"openai_api","stored":["openai_api"]}"#)
    #expect(used.paidSpeech == "openai_api")
    #expect(used.speechModel == nil)
    #expect(ComputerState(used) == .ready)
    // A route without its key on the computer is no route.
    #expect(try computerStatus(cloud: #"{"speech":"gemini_api","stored":["openai_api"]}"#).paidSpeech == nil)
    // A subscription route is not paid speech this device can use.
    #expect(try computerStatus(cloud: #"{"speech":"codex","stored":[]}"#).paidSpeech == nil)
}

@Test func aLiveRecordingNeverSwitchesAccountsAndAutomaticRecoveryNeverSpendsCredits() throws {
    let speech = try computerStatus(cloud: #"{"speech":"openai_api","stored":["openai_api"]}"#)
    let cleanup = try computerStatus(cleanup: #"{"provider":"claude_api","kind":"chat","ready":true}"#)
    let local = try computerStatus()
    let personal = PersonalAPIChoice(speech: .gemini, cleanup: .claude)
    let live = DictationProviders(computer: speech, choice: personal, live: .gemini)
    #expect(!live.useComputer)
    #expect(live.personal == personal)
    let changed = DictationProviders(computer: speech, choice: personal, live: .openai)
    #expect(!changed.useComputer)
    #expect(changed.personal == .init())
    for computer in [speech, cleanup, nil] {
        let pending = DictationProviders(computer: computer, choice: personal, resuming: true)
        #expect(!pending.useComputer)
        #expect(pending.personal == .init())
    }
    #expect(DictationProviders(computer: local, choice: personal, resuming: true).useComputer)
    #expect(DictationProviders(computer: speech, choice: personal).useComputer)
    #expect(DictationProviders(computer: nil, choice: personal).personal == personal)
    let noDownload = SpeechRoutingInput(computerAvailable: false, localModelLoaded: false, localModelLoading: false,
                                        localModelAllowedByMemory: true, localModelOnDisk: false, audioSeconds: 2,
                                        maxLocalAudioSeconds: 35, appleSpeechAvailable: false, personalAPIAvailable: true)
    #expect(SpeechEngineChoice.orderedRoutes(for: noDownload) == [.personalAPI])
}

@Test func settingsComputerListsTalkMatesModelsAndOnlyTheAPIProviderInUse() throws {
    let text = #"[{"id":"chatgpt","name":"ChatGPT","kind":"chat","ready":true},{"id":"codex","name":"Codex","kind":"chat","ready":false},{"id":"local","name":"Local","kind":"completion","ready":true},{"id":"claude_api","name":"Claude","kind":"chat","ready":true},{"id":"openai_api","name":"ChatGPT","kind":"chat","ready":true}]"#
    // An older computer can list every provider it has a key for. None is offered here.
    let local = try computerStatus(cloud: #"{"speech":null,"stored":["openai_api","claude_api"]}"#, text: text)
    // TalkMate's models, those newer than one of them, and the one in use; never a model only
    // the computer's own page offers.
    #expect(local.speechChoices.map(\.id) == ["cohere_transcribe_2_nano", "rumble_3"])
    #expect(local.speechChoices.first { $0.id == "rumble_3" }?.usable == false)
    #expect(try computerStatus(speech: "qwen3_asr").speechChoices.map(\.id).contains("qwen3_asr"))
    #expect(local.cleanupChoices.map(\.id) == ["", "minidictate_01", "chatgpt"])
    #expect(local.speechChosen == "cohere_transcribe_2_nano")
    #expect(local.cleanupChosen == "")
    // The provider in use shows by name, as the current choice.
    let paid = try computerStatus(cloud: #"{"speech":"openai_api","stored":["openai_api","claude_api"]}"#,
                                  cleanup: #"{"provider":"claude_api","kind":"chat","model":null,"ready":true}"#, text: text)
    #expect(paid.speechChoices.map(\.id) == ["cohere_transcribe_2_nano", "rumble_3", "openai_api"])
    #expect(paid.speechChoices.last?.kind == .api)
    #expect(paid.speechChoices.last?.name == "OpenAI API")
    #expect(paid.speechChosen == "openai_api")
    #expect(paid.cleanupChoices.map(\.id) == ["", "minidictate_01", "chatgpt", "claude_api"])
    #expect(paid.cleanupChosen == "claude_api")
    let hidden = try computerStatus(ownerAPI: #"{"speech":true,"cleanup":true}"#)
    #expect(hidden.speechChosen == ComputerStatus.ownerAPIModel)
    #expect(hidden.cleanupChosen == ComputerStatus.ownerAPIModel)
    #expect(!hidden.speechChoices.contains { $0.id == ComputerStatus.ownerAPIModel })
    #expect(!hidden.cleanupChoices.contains { $0.id == ComputerStatus.ownerAPIModel })
    #expect(hidden.speechModel == "cohere_transcribe_2_nano")
    #expect(hidden.paidSpeech == nil && hidden.cleanupChoice == nil)
    let chosen = try computerStatus(cleanup: #"{"provider":"local","kind":"completion","model":"minidictate_01","ready":true}"#)
    #expect(chosen.cleanupChosen == "minidictate_01")
}

@Test func choosingForTheComputerSendsWhatTheServerTakesFromADevice() throws {
    func body(_ data: Data) throws -> NSDictionary { try #require(JSONSerialization.jsonObject(with: data) as? NSDictionary) }
    let model = ComputerChoice(id: "cohere_transcribe_2", name: "Cohere", kind: .model, installed: true, downloading: nil, bytes: nil)
    let none = ComputerChoice(id: "", name: "None", kind: .none, installed: true, downloading: nil, bytes: nil)
    let plan = ComputerChoice(id: "chatgpt", name: "ChatGPT", kind: .plan, installed: true, downloading: nil, bytes: nil)
    // A model also takes the computer off API speech, which any device may do.
    #expect(try body(ComputerRequest.choose(speech: model)) == ["speech_model": "cohere_transcribe_2", "cloud": ["speech": "local"]])
    #expect(try body(ComputerRequest.choose(cleanup: none)) == ["cleanup_provider": ""])
    #expect(try body(ComputerRequest.choose(cleanup: plan)) == ["cleanup_provider": "chatgpt"])
    let local = ComputerChoice(id: "s1_mini", name: "S1", kind: .model, installed: true, downloading: nil, bytes: nil)
    #expect(try body(ComputerRequest.choose(cleanup: local)) == ["cleanup_provider": "local", "cleanup_model": "s1_mini"])
    // The device sends audio, never a key.
    let dictate = try body(ComputerRequest.paidSpeech(samples: [0, 0.5], mode: .smart))
    #expect(dictate["smart"] as? Bool == true)
    #expect(try body(ComputerRequest.paidSpeech(samples: [], mode: nil))["smart"] as? Bool == false)
    #expect(Set(dictate.allKeys as? [String] ?? []) == ["audio", "smart"])

    let realtime = try body(ComputerRequest.paidSpeech(
        samples: [0, 0.5],
        mode: nil,
        realtime: true,
        keywords: ["TalkMate"],
        languages: ["EN", "es"],
        instructions: "Clean up."
    ))
    #expect(realtime["realtime"] as? Bool == true)
    #expect(realtime["keywords"] as? [String] == ["TalkMate"])
    #expect(realtime["languages"] as? [String] == ["en", "es"])
    #expect(realtime["instructions"] as? String == "Clean up.")
}

@Test func cleanupConnectionsOnlyPrepareTheChosenService() throws {
    let now = ContinuousClock.now
    var connections = CleanupConnections()
    #expect(connections.prepare(.init(), enabled: true) == nil)
    #expect(connections.prepare(.init(cleanup: .claude), enabled: false) == nil)
    #expect(connections.prepare(.init(speech: .gemini, cleanup: .claude), enabled: true) == nil)
    var realtime = PersonalAPIChoice(speech: .openai, cleanup: .claude)
    realtime.openaiRealtime = true
    #expect(connections.prepare(realtime, enabled: true) == nil)
    for provider in APIProvider.allCases {
        let choice = PersonalAPIChoice(speech: .openai, live: false, cleanup: provider)
        let prepared = connections.prepare(choice, enabled: true, now: now)
        let request = try #require(prepared)
        let final = APIRequest.cleanup(provider, model: APIModel("model", "Model"), instructions: "rules", input: "private", key: "key")
        #expect(request.url?.host == final.url.host)
        #expect(request.url?.scheme == "https" && request.url?.query == nil)
        #expect(request.httpMethod == "HEAD" && request.httpBody == nil)
        #expect(request.allHTTPHeaderFields?.isEmpty != false)
        #expect(!request.httpShouldHandleCookies)
        #expect(connections.prepare(choice, enabled: true, now: now + .seconds(29)) == nil)
    }
    var plan = PersonalAPIChoice()
    plan.chatGPT = true
    #expect(connections.prepare(plan, enabled: true, now: now) == nil)
    #expect(connections.prepare(plan, enabled: true, now: now + .seconds(30))?.url == ChatGPTPlan.modelList)
    let warm = ComputerRequest.warm(provider: "gemini_api", model: "model")
    let body = try #require(JSONSerialization.jsonObject(with: warm) as? NSDictionary)
    #expect(body == ["provider": "gemini_api", "model": "model", "preconnect": true] as NSDictionary)
}

@Test func liveCleanupUsesOnlyMatchingTokensAndTheFinalTurnKeepsCorrections() throws {
    var transcript = LiveTranscript()
    let live = LiveCleanup()
    let delta = "conversation.item.input_audio_transcription.delta"
    let heard = "Please book a table for the team on Tuesday"
    _ = try transcript.update(["type": delta, "delta": heard], provider: .openai, ended: false)
    #expect(live.marked(transcript.preview) == nil)
    _ = try transcript.update(["type": delta, "delta": " at five"], provider: .openai, ended: false)
    let marked = try #require(live.marked(transcript.preview))
    var settings = DictationSettings()
    settings.cleanupModel = .miniDictate
    let early = try #require(LiveCleanup.prompt(marked, settings: settings, context: nil))
    #expect(!early.contains("Tuesday"))
    let final = heard + ", no, Wednesday at five, but not six."
    _ = try transcript.update(["type": "conversation.item.input_audio_transcription.completed", "transcript": final],
                              provider: .openai, ended: true)
    var calls = 0
    _ = try CleanupPipeline.clean(transcript.text, settings: settings, context: nil) { prompt, _, _, _ in
        calls += 1
        #expect(prompt.hasPrefix(early))
        #expect(prompt.contains("Wednesday at five, but not six"))
        return .finished("Please book a table for the team on Wednesday at five, but not six.")
    }
    #expect(calls == 1)
    #expect(LiveCleanup.prompt(marked, settings: settings, context: .init(preceding: "Hi, ", following: "")) != early)
    settings.vocabulary = [.init("table")]
    #expect(LiveCleanup.prompt(marked, settings: settings, context: nil) != early)
    settings.vocabulary = []
    settings.style = .formal
    #expect(LiveCleanup.prompt(marked, settings: settings, context: nil) != early)
    settings.cleanup = false
    #expect(LiveCleanup.prompt(marked, settings: settings, context: nil) == nil)
}

@MainActor @Test func fieldTimingSharesOneStopAndNeverCountsADraftAsFinal() throws {
    let stop = ContinuousClock.now
    let timing = DictationTiming(stop: stop)
    timing.ready(.live, seconds: 4, at: stop + .milliseconds(85))
    #expect(timing.fieldVisible(.draft, at: stop + .milliseconds(90)) == nil)
    #expect(timing.fieldVisible(.draft, at: stop + .milliseconds(95)) == nil)
    timing.cleaning(at: stop + .milliseconds(100))
    timing.cleaning(at: stop + .milliseconds(200))
    timing.finished(.device, at: stop + .milliseconds(350))
    #expect(timing.finalMS == nil)
    let log = try #require(timing.fieldVisible(.final, at: stop + .milliseconds(370)))
    #expect(log.contains("transcript_ms=85 cleanup_start_ms=100 cleanup_end_ms=350 first=draft first_ms=90 final_ms=370"))
    #expect(timing.fieldVisible(.final, at: stop + .seconds(1)) == nil)
    let live = DictationTiming(stop: stop)
    #expect(live.fieldVisible(.draft, at: stop - .milliseconds(200)) == nil)
    let early = try #require(live.fieldVisible(.final, at: stop + .milliseconds(340)))
    #expect(early.contains("first=draft first_ms=-200 final_ms=340"))
    let combined = DictationTiming(stop: stop)
    combined.ready(.upload, seconds: 75, at: stop + .seconds(2))
    combined.finished(.included, at: stop + .seconds(2))
    let single = try #require(combined.fieldVisible(.final, at: stop + .milliseconds(2010)))
    #expect(single.contains("cleanup_start_ms=- cleanup_end_ms=- first=final first_ms=2010 final_ms=2010"))
}

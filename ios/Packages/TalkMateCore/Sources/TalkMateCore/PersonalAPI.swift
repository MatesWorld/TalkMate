import Foundation

// API Credits: speech and AI Text Cleanup from a provider the user pays with an API key of their
// own, saved on this device. It is a choice beside this device's own models, made in the same model
// pickers, and works with no computer. Everything here is the providers' interface as data, with
// no network or storage, so it can be tested. The requests match ServeMate's (`src/cloud.rs` and
// `src/live_api.rs`), which the desktop uses with its own keys.
//
// A paid request never falls back to another paid provider. When one fails, this device's own
// models do the work, as when no key is set.

/// The two jobs a model is chosen for, each in its own model picker.
public enum ModelKind: String, CaseIterable, Sendable, Identifiable {
    case speech, cleanup

    public var id: String { rawValue }
}

/// A provider the user pays with an API key of their own.
public enum APIProvider: String, CaseIterable, Codable, Sendable, Identifiable {
    case openai, gemini, claude

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .openai: "OpenAI"
        case .gemini: "Gemini"
        case .claude: "Claude"
        }
    }

    /// Whether it transcribes speech. Claude only cleans.
    public var transcribes: Bool { self != .claude }

    /// The providers a model picker offers.
    public static func offering(_ kind: ModelKind) -> [APIProvider] {
        allCases.filter { kind == .cleanup || $0.transcribes }
    }

    /// The name ServeMate gives the same provider on a computer.
    public var serverID: String { "\(rawValue)_api" }

    /// The provider ServeMate names `id`, such as `openai_api`.
    public init?(serverID id: String) {
        guard let provider = Self.allCases.first(where: { $0.serverID == id }) else { return nil }
        self = provider
    }

    /// Where the user makes a key.
    public var keyPage: URL {
        switch self {
        case .openai: URL(string: "https://platform.openai.com/api-keys")!
        case .gemini: URL(string: "https://aistudio.google.com/apikey")!
        case .claude: URL(string: "https://platform.claude.com/settings/keys")!
        }
    }

    /// The cleanup models a picker offers, in its order: the built-in ones, or those of a newer
    /// signed model list (`CloudModels`).
    public var cleanupModels: [APIModel] { CloudModels.current(self).models }

    /// The speech model for a recording sent after it ends, and the one that listens live.
    public var speechModel: (afterRecording: String, live: String)? {
        switch self {
        case .openai: ("gpt-transcribe", "gpt-live-transcribe")
        case .gemini: ("gemini-transcribe-1", "gemini-transcribe-live-1")
        case .claude: nil
        }
    }

    /// The longest recording one request takes, in seconds: OpenAI's file limit after the
    /// recording, and each provider's live session limit.
    public func longestRecording(live: Bool) -> Double {
        switch (self, live) {
        case (.openai, false): 25_000_000 / 32_000 - 1
        case (.openai, true): 20 * 60
        default: 10 * 60
        }
    }
}

public struct APIModel: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    /// Whether the provider also runs it faster, for a higher price. TalkMate then always asks for that.
    public let fast: Bool
    public init(_ id: String, _ name: String, fast: Bool = false) { (self.id, self.name, self.fast) = (id, name, fast) }

    /// A saved list may be older than `fast`.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(try values.decode(String.self, forKey: .id), try values.decode(String.self, forKey: .name),
                  fast: try values.decodeIfPresent(Bool.self, forKey: .fast) ?? false)
    }
}

public enum GeminiTranscription: String, Codable, CaseIterable, Sendable {
    case smart, verbatim
}

/// What cleans a dictation in place of this device's own model: the provider of a saved key, or
/// the plan of the ChatGPT account the user signed in to (`ChatGPTPlan`).
public enum CloudCleanup: Equatable, Sendable {
    case api(APIProvider)
    case chatGPT

    /// Whose it is, as a model card says what it stands behind: "Used if ChatGPT fails".
    public var name: String {
        switch self {
        case .api(let provider): provider.name
        case .chatGPT: "ChatGPT"
        }
    }

    /// What the keyboard's log calls it.
    public var title: String {
        switch self {
        case .api(let provider): "\(provider.name) API"
        case .chatGPT: ChatGPTPlan.name
        }
    }
}

/// What this device uses its API keys and its ChatGPT plan for, chosen in the model pickers. Saved
/// on this device only, never synced, as the keys are. Nil means this device's own models.
public struct PersonalAPIChoice: Codable, Equatable, Sendable {
    public static let key = "personalAPI.choice"

    public var speech: APIProvider?
    /// Live: the provider hears the recording while the person speaks, so the text is ready at
    /// Stop. Off, the recording is sent once it ends.
    public var live = true
    // Older choices have no mode. Keep the selection when switching providers.
    private var savedGeminiMode: GeminiTranscription?
    public var geminiMode: GeminiTranscription {
        get { savedGeminiMode ?? .smart }
        set { savedGeminiMode = newValue }
    }
    // Older choices have no Realtime option. Keep the selection when switching providers.
    private var savedOpenAIRealtime: Bool?
    public var openaiRealtime: Bool {
        get { savedOpenAIRealtime ?? false }
        set { savedOpenAIRealtime = newValue ? true : nil }
    }
    public var usesSmart: Bool { speech == .gemini && geminiMode == .smart }
    public var usesRealtime: Bool { speech == .openai && openaiRealtime }
    public var usesCombined: Bool { usesSmart || usesRealtime }

    /// The provider whose key cleans. Choosing one stops using the ChatGPT plan.
    public var cleanup: APIProvider? {
        didSet { if cleanup != nil { savedChatGPT = nil } }
    }
    /// Each provider's chosen cleanup model, by provider.
    public var cleanupModels: [String: String] = [:]
    // Older choices have neither of these.
    private var savedChatGPT: Bool?
    /// Whether the ChatGPT plan cleans, in place of a key's provider.
    public var chatGPT: Bool {
        get { savedChatGPT ?? false }
        set {
            savedChatGPT = newValue ? true : nil
            if newValue { cleanup = nil }
        }
    }
    /// The plan's chosen model, by OpenAI's name for it. Nil is the standard one (`ChatGPTModels`).
    public var chatGPTModel: String?

    /// What cleans in place of this device's own model, if anything does.
    public var cloudCleanup: CloudCleanup? { chatGPT ? .chatGPT : cleanup.map(CloudCleanup.api) }

    /// Whose model does one job in place of this device's own, such as "OpenAI". Nil for none.
    public func provider(of kind: ModelKind) -> String? {
        kind == .speech ? speech?.name : cloudCleanup?.name
    }

    public init(speech: APIProvider? = nil, live: Bool = true, cleanup: APIProvider? = nil) {
        (self.speech, self.live, self.cleanup) = (speech, live, cleanup)
    }

    /// The chosen cleanup model of `provider`, or its default.
    public func cleanupModel(for provider: APIProvider) -> APIModel {
        CloudModels.current(provider).model(cleanupModels[provider.rawValue])
    }

    /// The provider chosen for one job. Setting cleanup's, to a provider or to none, stops using
    /// the ChatGPT plan: none is this device's own model.
    public subscript(kind: ModelKind) -> APIProvider? {
        get { kind == .speech ? speech : cleanup }
        set {
            if kind == .speech { speech = newValue } else { (cleanup, savedChatGPT) = (newValue, nil) }
        }
    }

    /// The jobs `provider` is chosen for.
    public func uses(of provider: APIProvider) -> [ModelKind] { ModelKind.allCases.filter { self[$0] == provider } }

    /// What Settings names as in use for one job, such as "OpenAI API" or "Claude Haiku 5.5". Nil
    /// for this device's own models.
    public func title(for kind: ModelKind) -> String? {
        if usesRealtime { return "GPT-Realtime-2.1" }
        if kind == .cleanup, chatGPT { return ChatGPTPlan.name }
        guard let provider = self[kind] else { return nil }
        guard kind == .cleanup else { return "\(provider.name) API" }
        let model = cleanupModel(for: provider).name
        // The other providers' model names already say whose they are.
        return provider == .claude ? "Claude \(model)" : model
    }

    /// The choice once `provider`'s key is gone: what used it goes back to this device's own models.
    public func keyRemoved(_ provider: APIProvider) -> PersonalAPIChoice {
        var choice = self
        for kind in uses(of: provider) { choice[kind] = nil }
        return choice
    }

    /// The choice once a key for `provider` is saved: used for `kind`, or for nothing new without
    /// one. Without `hadKey`, an old choice of `provider` was left from a key that went some other
    /// way, such as on a new device. A new key never turns that back on.
    public func keySaved(_ provider: APIProvider, hadKey: Bool, for kind: ModelKind?) -> PersonalAPIChoice {
        var choice = hadKey ? self : keyRemoved(provider)
        if let kind { choice[kind] = provider }
        return choice
    }

    /// The choice once setup connects `provider`, by its key or, for OpenAI, by the user's ChatGPT
    /// subscription: the best that connection offers, with nothing to choose. A key that can
    /// transcribe does speech and cleanup in one request. Anything else only cleans, after this
    /// device's own speech model. The last one connected takes the place of any before it.
    public func setUp(with provider: APIProvider, subscription: Bool = false) -> PersonalAPIChoice {
        var choice = self
        choice.speech = provider.transcribes && !subscription ? provider : nil
        choice.live = true
        if choice.speech == .openai { choice.openaiRealtime = true }
        if choice.speech == .gemini { choice.geminiMode = .smart }
        if subscription { choice.chatGPT = true } else { choice.cleanup = provider }
        return choice
    }

    /// The provider setup shows as connected.
    public var connected: APIProvider? { chatGPT ? .openai : cleanup }

    /// What is chosen now, with only the providers that have a key (`hasKey`) and the ChatGPT plan
    /// only while this device is signed in to it (`chatGPT`). A choice whose key or sign-in is
    /// gone reads as this device's own models: no paid provider takes its place.
    public func usable(chatGPT connected: Bool = false, hasKey: (APIProvider) -> Bool) -> PersonalAPIChoice {
        var usable = self
        if let speech, !speech.transcribes || !hasKey(speech) { usable.speech = nil }
        if let cleanup, !hasKey(cleanup) { usable.cleanup = nil }
        if !connected { usable.chatGPT = false }
        return usable
    }

    public static func load(from store: UserDefaults?) -> PersonalAPIChoice {
        guard let data = store?.data(forKey: key), let choice = try? JSONDecoder().decode(Self.self, from: data) else { return .init() }
        return choice
    }

    public func save(to store: UserDefaults?) {
        store?.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }
}

/// Keeps one recording on one account. A waiting recording can be resumed many times
/// without a tap, so only a user action may send it to a paid API.
public struct DictationProviders: Sendable {
    public let useComputer: Bool
    public let personal: PersonalAPIChoice

    public init(computer: ComputerStatus?, choice: PersonalAPIChoice, live: APIProvider? = nil, resuming: Bool = false) {
        if resuming {
            let paidCleanup: Bool
            if case .chat(let provider, _) = computer?.cleanupChoice {
                paidCleanup = APIProvider(serverID: provider) != nil
            } else {
                paidCleanup = false
            }
            useComputer = ComputerState(computer) == .ready && computer?.paidSpeech == nil && !paidCleanup
            personal = .init()
        } else if let live {
            useComputer = false
            // If the key was removed or the selection changed, fall back locally.
            personal = choice.speech == live ? choice : .init()
        } else {
            useComputer = ComputerState(computer) == .ready
            personal = useComputer ? .init() : choice
        }
    }
}

/// Why a provider refused or failed a request. None of these is retried with another provider.
public enum APIFailure: Error, Equatable, Sendable {
    /// The key is missing, wrong or revoked.
    case key
    /// The account is out of credits, or over its rate limit.
    case credits
    /// The recording is longer than the provider takes.
    case tooLong
    case timedOut
    case failed

    /// The failure an HTTP status means, or nil for success.
    public init?(status: Int) {
        switch status {
        case 200..<300: return nil
        case 401, 403: self = .key
        case 402, 429: self = .credits
        case 408, 504: self = .timedOut
        default: self = .failed
        }
    }

    /// What Settings › API keys says after the last request failed.
    public var message: String {
        switch self {
        case .key: "The key did not work. Check it, or add a new one."
        case .credits: "Out of API credits or over the rate limit."
        case .tooLong: "The recording was too long for this provider."
        case .timedOut: "The provider took too long to answer."
        case .failed: "The provider did not answer as expected."
        }
    }
}

/// Why a new API key was not saved. Its form is checked first, on this device, and then its
/// provider is asked (`APIRequest.keyCheck`).
public enum KeyCheckFailure: Error, Equatable, Sendable {
    /// Not a key: too short, too long, or with spaces or other letters than ASCII.
    case format
    /// The provider does not know the key, or it no longer works.
    case rejected
    /// The provider denied access to its model list.
    case restricted
    /// The provider could not be reached in time.
    case unreachable
    /// The provider could not check the key now.
    case unchecked

    public static func isWellFormed(_ key: String) -> Bool {
        (8...2048).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    /// What the provider's answer to `APIRequest.keyCheck` means, or nil when it accepted the key.
    public init?(_ provider: APIProvider, status: Int) {
        switch status {
        case 200..<300: return nil
        case 401: self = .rejected
        // Gemini answers a key it does not know with 400 `API_KEY_INVALID`.
        case 400 where provider == .gemini: self = .rejected
        case 403: self = .restricted
        default: self = .unchecked
        }
    }

    /// What the Add key page says.
    public func message(_ provider: APIProvider) -> String {
        switch self {
        case .format: "This is not a valid API key. Check it and try again."
        case .rejected: "\(provider.name) did not accept this key. Check it and try again."
        case .restricted: "\(provider.name) denied access to its model list. Check the key’s permissions."
        case .unreachable: "Could not reach \(provider.name) to check the key. Check your connection and try again."
        case .unchecked: "\(provider.name) could not check the key right now. Try again in a moment."
        }
    }
}

/// Only a selected, separate cleanup service gets a connection. HEAD opens
/// the same origin as the final request without credentials or model input.
public struct CleanupConnections: Sendable {
    private var last: [URL: ContinuousClock.Instant] = [:]

    public init() {}

    public mutating func prepare(_ choice: PersonalAPIChoice, enabled: Bool,
                                 now: ContinuousClock.Instant = .now) -> URLRequest? {
        guard enabled, !choice.usesCombined, let cleanup = choice.cloudCleanup else { return nil }
        let url = switch cleanup {
        case .chatGPT, .api(.openai): ChatGPTPlan.modelList
        case .api(.gemini): URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!
        case .api(.claude): URL(string: "https://api.anthropic.com/v1/models")!
        }
        if let previous = last[url], previous.duration(to: now) < .seconds(30) { return nil }
        last[url] = now
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.httpMethod = "HEAD"
        request.httpShouldHandleCookies = false
        return request
    }
}

/// A request to a provider, as data: where it goes, its headers and its body. The key goes in a
/// header only, never in the address.
public struct APIRequest: Equatable, Sendable {
    public let url: URL
    public let headers: [String: String]
    public let body: Data
    public let timeout: TimeInterval
    public var method = "POST"

    /// Checks a new key before it is saved: it lists the provider's models, which sends none of
    /// the person's words and costs nothing.
    public static func keyCheck(_ provider: APIProvider, key: String) -> APIRequest {
        switch provider {
        case .openai:
            APIRequest(url: URL(string: "https://api.openai.com/v1/models")!,
                       headers: ["Authorization": "Bearer \(key)"], body: Data(), timeout: 10, method: "GET")
        case .gemini:
            APIRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")!,
                       headers: ["x-goog-api-key": key], body: Data(), timeout: 10, method: "GET")
        case .claude:
            APIRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1")!,
                       headers: ["x-api-key": key, "anthropic-version": "2026-10-21"], body: Data(), timeout: 10, method: "GET")
        }
    }

    /// After the recording: the whole of it as a WAV file.
    public static func transcription(_ provider: APIProvider, wav: Data, key: String, mode: GeminiTranscription = .smart,
                                     keywords: [String] = [], languages: [String] = []) throws -> APIRequest {
        switch provider {
        case .openai:
            guard wav.count <= 25_000_000 else { throw APIFailure.tooLong }
            let boundary = "talkmate-\(UUID().uuidString)"
            var body = Data()
            func field(_ name: String, _ value: String) {
                body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
            }
            field("model", "gpt-transcribe")
            for keyword in VocabularyMatcher.speechKeywords(keywords) {
                field("keywords[]", keyword)
            }
            for language in VocabularyMatcher.speechLanguages(languages) {
                field("languages[]", language)
            }
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
            body.append(wav)
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            return APIRequest(url: URL(string: "https://api.openai.com/v1/audio/transcriptions")!,
                              headers: ["Authorization": "Bearer \(key)", "Content-Type": "multipart/form-data; boundary=\(boundary)"],
                              body: body, timeout: 120)
        case .gemini:
            return APIRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!,
                              headers: ["x-goog-api-key": key, "Content-Type": "application/json"],
                              body: json(["model": "gemini-transcribe-1", "store": false,
                                          "input": [["type": "audio", "mime_type": "audio/wav", "data": wav.base64EncodedString()]],
                                          "generation_config": ["transcription_config": ["mode": ["type": mode.rawValue]]]]),
                              timeout: 120)
        case .claude:
            throw APIFailure.failed
        }
    }

    /// One AI Text Cleanup turn: `input` under `instructions`, at low effort and Fast where the
    /// model offers it, as ServeMate asks.
    public static func cleanup(_ provider: APIProvider, model: APIModel, instructions: String, input: String,
                               key: String) -> APIRequest {
        switch provider {
        case .openai:
            return APIRequest(url: URL(string: "https://api.openai.com/v1/responses")!,
                              headers: ["Authorization": "Bearer \(key)", "Content-Type": "application/json"],
                              body: json(["model": model.id, "instructions": instructions, "input": input, "store": false,
                                          "service_tier": model.fast ? "fast" : "default", "reasoning": ["effort": "low"]]),
                              timeout: 55)
        case .claude:
            var body: [String: Any] = ["model": model.id, "max_tokens": 16384, "system": instructions,
                                       "messages": [["role": "user", "content": input]],
                                       "output_config": ["effort": "low"]]
            if model.fast { body["speed"] = "fast" }
            return APIRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!,
                              headers: ["x-api-key": key, "anthropic-version": "2026-10-21", "Content-Type": "application/json"],
                              body: json(body), timeout: 55)
        case .gemini:
            return APIRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model.id):generateContent")!,
                              headers: ["x-goog-api-key": key, "Content-Type": "application/json"],
                              body: json(["systemInstruction": ["parts": [["text": instructions]]],
                                          "contents": [["role": "user", "parts": [["text": input]]]],
                                          "generationConfig": ["thinkingConfig": ["thinkingLevel": "LOW"]]]),
                              timeout: 55)
        }
    }

    private static func json(_ body: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }
}

/// The text of a provider's reply. Only the answer's text: a model's thinking is never kept.
public enum APIReply {
    public static func modelUnavailable(status: Int, body: Data) -> Bool {
        guard [400, 403, 404, 503].contains(status),
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = object["error"] as? [String: Any] else { return false }
        if ["model_not_found", "model_not_available", "model_unavailable", "unsupported_model"].contains(error["code"] as? String ?? "") {
            return true
        }
        if (status == 400 || status == 404) && error["param"] as? String == "model" { return true }
        guard status == 404, let message = error["message"] as? String else { return false }
        return (error["status"] as? String == "NOT_FOUND" && message.hasPrefix("models/")) ||
            (error["type"] as? String == "not_found_error" && message.hasPrefix("model:"))
    }

    public static func transcript(_ provider: APIProvider, status: Int, body: Data) throws -> String {
        try transcriptReply(provider, status: status, body: body).text
    }

    /// The transcript, and what Gemini counted for the recording, which its price needs.
    public static func transcriptReply(_ provider: APIProvider, status: Int, body: Data) throws -> (text: String, usage: SpeechTokens?) {
        if let failure = APIFailure(status: status) { throw failure }
        let reply = try object(body)
        switch provider {
        case .openai:
            guard let text = reply["text"] as? String else { throw APIFailure.failed }
            return (text, nil)
        case .gemini:
            guard let steps = reply["steps"] as? [[String: Any]],
                  let output = steps.last(where: { $0["type"] as? String == "model_output" }) else { throw APIFailure.failed }
            return (try parts(output["content"], kind: nil), SpeechTokens.recording(reply))
        case .claude:
            throw APIFailure.failed
        }
    }

    public static func cleanup(_ provider: APIProvider, status: Int, body: Data) throws -> String {
        try cleanupReply(provider, status: status, body: body).text
    }

    public static func cleanupReply(_ provider: APIProvider, status: Int, body: Data) throws -> (text: String, usage: CloudTokens?) {
        if let failure = APIFailure(status: status) { throw failure }
        let reply = try object(body)
        let text: String
        switch provider {
        case .openai:
            guard reply["status"] as? String == "completed",
                  let message = (reply["output"] as? [[String: Any]])?.first(where: { $0["type"] as? String == "message" })
            else { throw APIFailure.failed }
            text = try parts(message["content"], kind: "output_text")
        case .claude:
            guard reply["stop_reason"] as? String == "end_turn" else { throw APIFailure.failed }
            text = try parts(reply["content"], kind: "text")
        case .gemini:
            guard let candidate = (reply["candidates"] as? [[String: Any]])?.first,
                  candidate["finishReason"] as? String == "STOP" else { throw APIFailure.failed }
            text = try parts((candidate["content"] as? [String: Any])?["parts"], kind: nil)
        }
        return (text, CloudTokens.reported(provider, reply: reply))
    }

    private static func object(_ body: Data) throws -> [String: Any] {
        guard let reply = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw APIFailure.failed }
        return reply
    }

    private static func parts(_ items: Any?, kind: String?) throws -> String {
        guard let items = items as? [[String: Any]] else { throw APIFailure.failed }
        let text = items
            .filter { part in kind.map { part["type"] as? String == $0 } ?? true }
            .filter { $0["thought"] as? Bool != true }
            .compactMap { $0["text"] as? String }
            .joined()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw APIFailure.failed }
        return text
    }
}

/// A recording as a WAV file: mono 16 kHz, 16-bit.
public enum WAV {
    public static func pcm16(_ samples: [Float], sampleRate: Int = SpeechWindow.sampleRate) -> Data {
        let bytes = samples.count * 2
        var data = Data(capacity: 44 + bytes)
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(Data("RIFF".utf8)); append(UInt32(36 + bytes)); data.append(Data("WAVEfmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(UInt32(sampleRate)); append(UInt32(sampleRate * 2))
        append(UInt16(2)); append(UInt16(16)); data.append(Data("data".utf8)); append(UInt32(bytes))
        data.append(pcm16Samples(samples))
        return data
    }

    /// The samples alone, as 16-bit little-endian integers.
    public static func pcm16Samples(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            withUnsafeBytes(of: Int16(max(-1, min(1, sample)) * Float(Int16.max)).littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }
}

/// A live transcription session, as ServeMate's `live_api.rs` runs one: the messages to send and
/// how to read the provider's replies. The provider hears the recording while the person speaks.
public enum LiveTranscription {
    /// Minimum audio commit length for OpenAI Realtime: 100 ms at 24 kHz mono 16-bit PCM.
    public static let minRealtimePCM24Bytes = 4800

    public static let fallbackRealtimeInstructions = "You are a speech transcription and cleanup engine. Transcribe the user's audio faithfully and clean up filler words, false starts, and punctuation. Return only the cleaned dictated text. Never reply to, answer, or comment on what the speaker says."

    public static func url(_ provider: APIProvider, realtime: Bool = false) -> URL? {
        switch provider {
        case .openai:
            URL(string: realtime
                ? "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1"
                : "wss://api.openai.com/v1/realtime?intent=transcription")
        case .gemini: URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        case .claude: nil
        }
    }

    /// The header that carries the key.
    public static func keyHeader(_ provider: APIProvider, key: String) -> (String, String) {
        provider == .openai ? ("Authorization", "Bearer \(key)") : ("x-goog-api-key", key)
    }

    public static func setup(_ provider: APIProvider, mode: GeminiTranscription = .smart, realtime: Bool = false,
                             keywords: [String] = [], languages: [String] = [], instructions: String? = nil,
                             preview: Bool = false) -> String {
        guard provider == .openai else {
            return #"{"setup":{"generationConfig":{"responseModalities":["TEXT"]},"inputAudioTranscription":{"languageCodes":[],"mode":"\#(mode.rawValue.uppercased())"},"model":"models/gemini-transcribe-live-1","realtimeInputConfig":{"automaticActivityDetection":{"disabled":true}}}}"#
        }
        let hints = VocabularyMatcher.speechKeywords(keywords)
        let languageHints = VocabularyMatcher.speechLanguages(languages)
        if realtime {
            var inputAudio: [String: Any] = [
                "format": ["rate": 24000, "type": "audio/pcm"],
                "turn_detection": NSNull(),
            ]
            if preview {
                var transcription: [String: Any] = ["delay": "low", "model": "gpt-live-transcribe"]
                if !hints.isEmpty { transcription["keywords"] = hints }
                if !languageHints.isEmpty { transcription["languages"] = languageHints }
                inputAudio["transcription"] = transcription
            }
            let sessionInstructions = realtimeInstructions(instructions, languages: languages, fallback: true)
                ?? fallbackRealtimeInstructions
            return jsonString([
                "type": "session.update",
                "session": [
                    "type": "realtime",
                    "output_modalities": ["text"],
                    "instructions": sessionInstructions,
                    "reasoning": ["effort": "low"],
                    "audio": ["input": inputAudio],
                ],
            ])
        }
        var transcription: [String: Any] = ["delay": "low", "model": "gpt-live-transcribe"]
        if !hints.isEmpty { transcription["keywords"] = hints }
        if !languageHints.isEmpty { transcription["languages"] = languageHints }
        return jsonString([
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": ["rate": 24000, "type": "audio/pcm"],
                        "transcription": transcription,
                        "turn_detection": NSNull(),
                    ],
                ],
            ],
        ])
    }

    /// Whether `event` says the session is ready for audio.
    public static func isReady(_ event: [String: Any]) -> Bool {
        event["type"] as? String == "session.updated" || event["setupComplete"] != nil
    }

    /// What Gemini needs once ready, before the audio.
    public static let geminiStart = #"{"realtimeInput":{"activityStart":{}}}"#

    /// One piece of already-resampled 24 kHz 16-bit PCM audio for OpenAI Realtime.
    public static func openAIAudio24k(_ pcm24: Data) -> String {
        #"{"audio":""# + pcm24.base64EncodedString() + #"","type":"input_audio_buffer.append"}"#
    }

    /// One piece of audio: 16 kHz 16-bit samples, which OpenAI takes at 24 kHz.
    public static func audio(_ provider: APIProvider, pcm16: Data, resampler: inout LiveResampler) -> String {
        if provider == .openai {
            return openAIAudio24k(resampler.push(pcm16))
        }
        return #"{"realtimeInput":{"audio":{"data":""# + pcm16.base64EncodedString() + #"","mimeType":"audio/pcm;rate=16000"}}}"#
    }

    /// Sent at Stop: the recording is over.
    public static func end(_ provider: APIProvider) -> String {
        provider == .openai ? #"{"type":"input_audio_buffer.commit"}"# : #"{"realtimeInput":{"activityEnd":{}}}"#
    }

    /// Sent at Stop: commits the recording, and for GPT-Realtime-2.1 requests a text-only cleaned response.
    public static func endEvents(_ provider: APIProvider, realtime: Bool = false, instructions: String? = nil,
                                 languages: [String] = []) -> [String] {
        guard provider == .openai, realtime else { return [end(provider)] }
        var response: [String: Any] = [
            "output_modalities": ["text"],
            "reasoning": ["effort": "low"],
        ]
        if let prompt = realtimeInstructions(instructions, languages: languages, fallback: false) {
            response["instructions"] = prompt
        }
        return [
            #"{"type":"input_audio_buffer.commit"}"#,
            jsonString(["type": "response.create", "response": response]),
        ]
    }

    private static func realtimeInstructions(_ instructions: String?, languages: [String], fallback: Bool) -> String? {
        let trimmed = instructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = (trimmed?.isEmpty == false) ? trimmed : (fallback ? fallbackRealtimeInstructions : nil)
        guard let base else { return nil }
        let languageHints = VocabularyMatcher.speechLanguages(languages)
        guard !languageHints.isEmpty, !base.contains("Expected spoken language") else { return base }
        let encoded = (try? JSONSerialization.data(withJSONObject: languageHints))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        return "\(base) Expected spoken language(s) (ISO codes): \(encoded). Transcribe in the spoken language without translating."
    }

    private static func jsonString(_ body: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}

/// Two 16 kHz samples make three 24 kHz ones. The last sample is kept across pieces, so the result
/// does not depend on how the audio was cut.
public struct LiveResampler: Sendable {
    private var previous: Int32?
    private var even = false

    public init() {}

    public mutating func push(_ input: Data) -> Data {
        var out = Data(capacity: input.count * 3 / 2 + 2)
        func append(_ value: Int32) { withUnsafeBytes(of: Int16(truncatingIfNeeded: value).littleEndian) { out.append(contentsOf: $0) } }
        var index = input.startIndex
        while index + 1 < input.endIndex {
            let n = Int32(Int16(bitPattern: UInt16(input[index]) | UInt16(input[index + 1]) << 8))
            let old = previous ?? n
            append(even ? (old + 2 * n) / 3 : (2 * old + n) / 3)
            if !even { append(n) }
            previous = n
            even.toggle()
            index += 2
        }
        return out
    }
}

/// The text a live session has heard so far, from the provider's events.
public struct LiveTranscript: Sendable {
    public private(set) var text = ""
    /// What the provider has counted for the session so far, which its price needs.
    public private(set) var usage: SpeechTokens?
    private var partial = ""
    private var output = ""
    /// Includes uncommitted deltas for preview and local prompt preparation. Stop still consumes only text.
    public var preview: String { text + partial }

    private let mode: GeminiTranscription
    private let realtime: Bool

    public init(mode: GeminiTranscription = .smart, realtime: Bool = false) {
        self.mode = mode
        self.realtime = realtime
    }

    /// Reads one event. True once the final text is in, after `ended` (Stop); nil for an event
    /// that changes nothing. A provider's error throws.
    public mutating func update(_ event: [String: Any], provider: APIProvider, ended: Bool) throws -> Bool? {
        if provider == .openai, realtime,
           event["type"] as? String == "conversation.item.input_audio_transcription.failed" {
            // Preview transcription is optional; never fail the main Realtime response even when
            // OpenAI attaches an `error` payload to this event.
            return nil
        }
        if event["error"] != nil { throw APIFailure.failed }
        if provider == .openai {
            if realtime {
                switch event["type"] as? String {
                case "conversation.item.input_audio_transcription.delta":
                    guard !ended, let delta = event["delta"] as? String else { return nil }
                    partial += delta
                    return false
                case "conversation.item.input_audio_transcription.completed":
                    guard !ended, let transcript = event["transcript"] as? String else { return nil }
                    (text, partial) = (transcript, "")
                    return false
                case "response.output_text.delta":
                    guard ended, let delta = event["delta"] as? String else { return nil }
                    output += delta
                    return false
                case "response.done" where ended:
                    guard let response = event["response"] as? [String: Any],
                          response["status"] as? String == "completed" else { throw APIFailure.failed }
                    if let counted = SpeechTokens.openaiRealtime(response) { usage = counted }
                    let finalText = output.isEmpty ? Self.realtimeOutputText(response) : output
                    (text, partial, output) = (finalText, "", "")
                    return true
                default: return nil
                }
            }
            switch event["type"] as? String {
            case "conversation.item.input_audio_transcription.delta":
                guard let delta = event["delta"] as? String else { throw APIFailure.failed }
                partial += delta
                return false
            case "conversation.item.input_audio_transcription.completed" where ended:
                guard let transcript = event["transcript"] as? String else { throw APIFailure.failed }
                (text, partial) = (transcript, "")
                return true
            case "conversation.item.input_audio_transcription.failed": throw APIFailure.failed
            default: return nil
            }
        }
        if let counted = (event["usageMetadata"] as? [String: Any]).flatMap(SpeechTokens.live) { usage = counted }
        let content = event["serverContent"] as? [String: Any] ?? [:]
        let done = ended && (content["turnComplete"] as? Bool == true || content["generationComplete"] as? Bool == true)
        if let input = content["inputTranscription"] as? [String: Any] {
            // Smart returns the full revision each time, including an empty edit.
            let revision = input["text"] as? String ?? ""
            if mode == .smart { text = revision } else { text += revision }
            partial = ""
        } else if let interim = (content["interimInputTranscription"] as? [String: Any])?["text"] as? String {
            partial = interim
        } else if !done {
            return nil
        }
        return done
    }

    private static func realtimeOutputText(_ response: [String: Any]) -> String {
        guard let items = response["output"] as? [[String: Any]] else { return "" }
        return items
            .filter { $0["type"] as? String == "message" }
            .flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
            .filter {
                let kind = $0["type"] as? String
                return kind == "output_text" || kind == "text"
            }
            .compactMap { $0["text"] as? String }
            .joined()
    }
}

import Foundation

/// A single model reply. Only these counters cross the boundary into usage storage.
public struct CloudTokens: Codable, Equatable, Sendable {
    public let input: Int
    public let cached: Int
    public let output: Int

    private enum CodingKeys: String, CodingKey {
        case input = "input_tokens", cached = "cached_input_tokens", output = "output_tokens"
    }

    public init(input: Int, cached: Int = 0, output: Int) {
        self.input = max(0, input)
        self.cached = min(max(0, cached), self.input)
        self.output = max(0, output)
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(input: Int(try fields.decode(UInt32.self, forKey: .input)),
                  cached: Int(try fields.decodeIfPresent(UInt32.self, forKey: .cached) ?? 0),
                  output: Int(try fields.decode(UInt32.self, forKey: .output)))
    }

    /// Match ServeMate's counters, including cached input and reasoning exactly once.
    static func reported(_ provider: APIProvider, reply: [String: Any]) -> Self? {
        let key = provider == .gemini ? "usageMetadata" : "usage"
        guard let usage = reply[key] as? [String: Any] else { return nil }
        func count(_ object: [String: Any], _ key: String) -> Int? {
            guard let value = object[key] as? Int, UInt32(exactly: value) != nil else { return nil }
            return value
        }
        switch provider {
        case .openai:
            guard let input = count(usage, "input_tokens"), let output = count(usage, "output_tokens") else { return nil }
            let details = usage["input_tokens_details"] as? [String: Any] ?? [:]
            return .init(input: input, cached: count(details, "cached_tokens") ?? 0, output: output)
        case .claude:
            guard let input = count(usage, "input_tokens"), let output = count(usage, "output_tokens") else { return nil }
            let cached = count(usage, "cache_read_input_tokens") ?? 0
            let written = count(usage, "cache_creation_input_tokens") ?? 0
            return .init(input: input + cached + written, cached: cached, output: output)
        case .gemini:
            guard let input = count(usage, "promptTokenCount"), let output = count(usage, "candidatesTokenCount") else { return nil }
            return .init(input: input, cached: count(usage, "cachedContentTokenCount") ?? 0,
                         output: output + (count(usage, "thoughtsTokenCount") ?? 0))
        }
    }
}

/// What Gemini counted for one recording. Its speech models are priced by these counts, not by
/// the recording's length, so a recording without them has no cost.
public struct SpeechTokens: Equatable, Sendable {
    /// The recording, as tokens.
    public let audio: Int
    /// The text beside it: what Gemini was told and what it wrote.
    public let text: CloudTokens

    public init(audio: Int, text: CloudTokens) { (self.audio, self.text) = (max(0, audio), text) }

    /// From the reply to a whole recording (`APIRequest.transcription`).
    static func recording(_ reply: [String: Any]) -> Self? {
        guard let usage = reply["usage"] as? [String: Any] else { return nil }
        let thought = count(usage["total_thought_tokens"]) ?? count(usage["total_reasoning_tokens"]) ?? 0
        return split(input: count(usage["total_input_tokens"]), parts: usage["input_tokens_by_modality"], key: "tokens",
                     cached: count(usage["total_cached_tokens"]) ?? 0,
                     output: (count(usage["total_output_tokens"]) ?? 0) + thought)
    }

    /// From a live session's `usageMetadata`, which counts the session so far.
    static func live(_ usage: [String: Any]) -> Self? {
        split(input: count(usage["promptTokenCount"]), parts: usage["promptTokensDetails"], key: "tokenCount",
              cached: count(usage["cachedContentTokenCount"]) ?? 0,
              output: (count(usage["responseTokenCount"]) ?? 0) + (count(usage["thoughtsTokenCount"]) ?? 0))
    }

    /// From an OpenAI Realtime `response.done` `response` object. Uncached audio tokens go in
    /// `audio`; text, image and cached tokens stay in `text.input` so nothing is double-counted.
    static func openaiRealtime(_ response: [String: Any]) -> Self? {
        guard let usage = response["usage"] as? [String: Any],
              let totalInput = count(usage["input_tokens"]),
              let output = count(usage["output_tokens"]) else { return nil }
        let details = usage["input_token_details"] as? [String: Any] ?? [:]
        guard let audioTotal = count(details["audio_tokens"]),
              audioTotal > 0, audioTotal <= totalInput else { return nil }
        let cached = min(count(details["cached_tokens"]) ?? 0, totalInput)
        let cachedDetails = details["cached_tokens_details"] as? [String: Any] ?? [:]
        let cachedAudio = min(count(cachedDetails["audio_tokens"]) ?? 0, min(cached, audioTotal))
        let uncachedAudio = min(audioTotal - cachedAudio, totalInput - cached)
        let textInput = totalInput - uncachedAudio
        return Self(audio: uncachedAudio, text: CloudTokens(input: textInput, cached: cached, output: output))
    }

    private static func count(_ value: Any?) -> Int? {
        guard let value = value as? Int, UInt32(exactly: value) != nil else { return nil }
        return value
    }

    /// The audio's share of `input`, which the provider lists by kind. Nil without one.
    private static func split(input: Int?, parts: Any?, key: String, cached: Int, output: Int) -> Self? {
        guard let input, let parts = parts as? [[String: Any]] else { return nil }
        let audio = parts.filter { ($0["modality"] as? String)?.lowercased() == "audio" }
            .compactMap { count($0[key]) }.reduce(0, +)
        guard audio > 0, audio <= input, UInt32(exactly: output) != nil else { return nil }
        return Self(audio: audio, text: CloudTokens(input: input - audio, cached: cached, output: output))
    }
}

public struct CloudUsage: Codable, Equatable, Sendable {
    public let date: Date
    public let provider: String
    public let model: String
    public let seconds: Double?
    public let includesCleanup: Bool
    public let tokens: CloudTokens?
    public let estimated: Bool
    /// A recording as the provider counted it, apart from `tokens`. Nil when it did not say.
    public let audioTokens: Int?

    public static func speech(_ provider: APIProvider, live: Bool, seconds: Double, mode: GeminiTranscription? = nil,
                              realtime: Bool = false, counted: SpeechTokens? = nil, date: Date = Date()) -> Self? {
        guard let models = provider.speechModel, seconds > 0 else { return nil }
        let isRealtime = provider == .openai && realtime
        let model = isRealtime ? "gpt-realtime-2.1" : (live ? models.live : models.afterRecording)
        let includesCleanup = isRealtime || (provider == .gemini && mode == .smart)
        return Self(date: date, provider: provider.serverID, model: model,
                    seconds: seconds, includesCleanup: includesCleanup, tokens: counted?.text,
                    estimated: false, audioTokens: counted?.audio)
    }

    public static func cleanup(provider: String, model: String?, reported: CloudTokens?,
                               instructions: String, input: String, output: String, date: Date = Date()) -> Self? {
        guard !provider.isEmpty, provider != "local" else { return nil }
        let counts = reported ?? CloudTokens(input: (instructions.unicodeScalars.count + input.unicodeScalars.count + 3) / 4,
                                             output: (output.unicodeScalars.count + 3) / 4)
        return Self(date: date, provider: provider, model: model ?? "", seconds: nil, includesCleanup: false, tokens: counts,
                    estimated: reported == nil, audioTokens: nil)
    }

    /// The model a price is looked up by: only a provider the user pays with a key of their own
    /// has one. A plan's models have no price per request.
    public var pricedModel: String? {
        APIProvider(serverID: provider) != nil && !model.isEmpty ? model : nil
    }
}

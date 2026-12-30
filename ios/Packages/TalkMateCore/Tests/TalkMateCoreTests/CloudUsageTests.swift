import Foundation
import Testing
@testable import TalkMateCore

/// LiteLLM's list, as far as these tests need it: USD per token or per second of audio.
private let prices = CloudPrices(document: Data(#"""
{
  "gpt-live-transcribe": {"input_cost_per_second": 0.0003, "litellm_provider": "openai"},
  "gpt-realtime-2.1": {"input_cost_per_token": 4e-06, "cache_read_input_token_cost": 4e-07, "input_cost_per_audio_token": 3.2e-05, "output_cost_per_token": 2.4e-05, "litellm_provider": "openai"},
  "gpt-6.3-astra": {"input_cost_per_token": 8e-06, "cache_read_input_token_cost": 4e-07, "output_cost_per_token": 4e-05, "litellm_provider": "openai"},
  "azure/gpt-6.3-astra": {"input_cost_per_token": 9e-06, "output_cost_per_token": 9e-05, "litellm_provider": "azure"},
  "gemini/gemini-transcribe-live-1": {"input_cost_per_audio_token": 2e-06, "input_cost_per_token": 1e-06, "cache_read_input_token_cost": 2e-07, "output_cost_per_token": 4e-06, "litellm_provider": "gemini"}
}
"""#.utf8))

@Test func providerRepliesCountInputCacheAndReasoningOnce() throws {
    let expected = CloudTokens(input: 10, cached: 4, output: 7)
    let replies: [(APIProvider, String)] = [
        (.openai, #"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Hi"}]}],"usage":{"input_tokens":10,"input_tokens_details":{"cached_tokens":4},"output_tokens":7}}"#),
        (.claude, #"{"stop_reason":"end_turn","content":[{"type":"text","text":"Hi"}],"usage":{"input_tokens":5,"cache_read_input_tokens":4,"cache_creation_input_tokens":1,"output_tokens":7}}"#),
        (.gemini, #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Hi"}]}}],"usageMetadata":{"promptTokenCount":10,"cachedContentTokenCount":4,"candidatesTokenCount":5,"thoughtsTokenCount":2}}"#)
    ]
    for (provider, json) in replies {
        let reply = try APIReply.cleanupReply(provider, status: 200, body: Data(json.utf8))
        #expect(reply.usage == expected)
        #expect(reply.text == "Hi")
    }
    let computer = Data(#"{"text":"Hi","usage":{"input_tokens":10,"cached_input_tokens":4,"output_tokens":7}}"#.utf8)
    #expect(try JSONDecoder().decode(ComputerRequest.Generated.self, from: computer).usage == expected)
    #expect(try JSONDecoder().decode(ComputerRequest.Generated.self, from: computer).speech == nil)
    let heard = Data(#"{"text":"Hi","usage":{"input_tokens":20,"cached_input_tokens":0,"output_tokens":7,"audio_input_tokens":1500}}"#.utf8)
    #expect(try JSONDecoder().decode(ComputerRequest.Generated.self, from: heard).speech == SpeechTokens(audio: 1500, text: .init(input: 20, output: 7)))
    for json in [#"{"text":"Hi"}"#, #"{"text":"Hi","usage":{"input_tokens":-1}}"#] {
        let reply = try JSONDecoder().decode(ComputerRequest.Generated.self, from: Data(json.utf8))
        #expect(reply.text == "Hi")
        #expect(reply.usage == nil)
    }
}

@Test func cloudTotalsSeparateActivityAndExcludeHiddenOrOldRequests() throws {
    let now = Date(timeIntervalSince1970: 1_797_500_000)
    let speech = try #require(CloudUsage.speech(.openai, live: true, seconds: 120, date: now))
    let old = try #require(CloudUsage.speech(.gemini, live: false, seconds: 60, date: now.addingTimeInterval(-8 * 86400)))
    let cleanup = try #require(CloudUsage.cleanup(provider: "codex", model: "gpt-6.3-astra", reported: .init(input: 10, cached: 4, output: 7),
                                                  instructions: "secret", input: "secret", output: "secret", date: now))
    let all = [speech, old, cleanup]
    let week = UsageSummary(all, days: 7, prices: prices, now: now)
    #expect(week.total.requests == 2)
    #expect(week.total.seconds == 120)
    #expect(week.total.input + week.total.output == 17)
    #expect(week.total.priced == 1)
    #expect(abs(week.total.cost - 0.036) < 0.000001)
    // Without a price list, nothing has a cost.
    #expect(UsageSummary(all, days: 7, now: now).total.priced == 0)
    #expect(week.models.count == 2)
    #expect(week.periods.last?.total.requests == 2)
    #expect(UsageSummary(all, days: 30, now: now).total.requests == 3)
    let filtered = UsageSummary(all, days: 1, hidden: ["codex"], now: now)
    #expect(filtered.periods.count == 24)
    #expect(filtered.providers.count == 2)
    #expect(filtered.total.requests == 1)
    // A plan's request has no price, whatever its model.
    #expect(prices?.cost(of: cleanup) == nil)
    #expect(CloudUsage.cleanup(provider: "local", model: nil, reported: nil, instructions: "", input: "", output: "") == nil)
    #expect(CloudUsage.speech(.claude, live: false, seconds: 10) == nil)
    #expect(CloudUsage.speech(.openai, live: false, seconds: 60)?.model == "gpt-transcribe")
    #expect(CloudUsage.speech(.gemini, live: true, seconds: 60)?.model == "gemini-transcribe-live-1")
}

@Test func smartTranscriptionCountsOnceAndStaysSeparateFromVerbatim() throws {
    let now = Date()
    let smart = try #require(CloudUsage.speech(.gemini, live: true, seconds: 60, mode: .smart, date: now))
    let verbatim = try #require(CloudUsage.speech(.gemini, live: true, seconds: 60, mode: .verbatim, date: now))
    let summary = UsageSummary([smart, verbatim], days: 7, prices: prices, now: now)
    #expect(summary.models.count == 2)
    #expect(summary.models.first(where: { $0.key.includesCleanup })?.value.requests == 1)
    #expect(summary.total.requests == 2)
    #expect(summary.total.seconds == 120)
    // Gemini prices speech by tokens, so a recording it did not count has no cost.
    #expect(summary.total.priced == 0)
}

@Test func geminiSpeechIsPricedByTheTokensItCounted() throws {
    let recording = try JSONSerialization.jsonObject(with: Data(#"""
    {"steps":[{"type":"model_output","content":[{"text":"Hi"}]}],
     "usage":{"total_input_tokens":1520,"input_tokens_by_modality":[{"modality":"audio","tokens":1500},{"modality":"text","tokens":20}],
              "total_cached_tokens":12,"total_output_tokens":90,"total_thought_tokens":10}}
    """#.utf8)) as? [String: Any]
    let counted = SpeechTokens(audio: 1500, text: CloudTokens(input: 20, cached: 12, output: 100))
    #expect(SpeechTokens.recording(try #require(recording)) == counted)
    #expect(try APIReply.transcriptReply(.gemini, status: 200, body: Data(#"{"steps":[{"type":"model_output","content":[{"text":"Hi"}]}]}"#.utf8)).usage == nil)

    var live = LiveTranscript(mode: .verbatim)
    let details: [[String: Any]] = [["modality": "AUDIO", "tokenCount": 1500], ["modality": "TEXT", "tokenCount": 20]]
    let counts: [String: Any] = ["promptTokenCount": 1520, "responseTokenCount": 100, "cachedContentTokenCount": 12, "promptTokensDetails": details]
    let event: [String: Any] = ["usageMetadata": counts]
    #expect(try live.update(event, provider: .gemini, ended: false) == nil)
    #expect(live.usage == counted)
    #expect(SpeechTokens.live(counts.merging(["cachedContentTokenCount": 99]) { _, new in new })?.text.cached == 20)
    #expect(SpeechTokens.recording(["usage": ["total_input_tokens": 1520, "total_cached_tokens": 99,
                                              "input_tokens_by_modality": [["modality": "audio", "tokens": 1500]]]])?.text.cached == 20)
    // A count without the audio's share prices nothing.
    #expect(SpeechTokens.live(["promptTokenCount": 1520, "responseTokenCount": 100]) == nil)

    let heard = try #require(CloudUsage.speech(.gemini, live: true, seconds: 60, mode: .verbatim, counted: counted))
    let expected: Double = 1500 * 2e-06 + 8 * 1e-06 + 12 * 2e-07 + 100 * 4e-06
    let cost = try #require(prices?.cost(of: heard))
    #expect(abs(cost - expected) < 1e-12)
    #expect(try JSONDecoder().decode(CloudUsage.self, from: JSONEncoder().encode(heard)) == heard)
    // Rows saved before recordings were counted still read.
    let older = Data(#"{"date":0,"provider":"gemini_api","model":"gemini-transcribe-live-1","seconds":60,"includesCleanup":false,"estimated":false}"#.utf8)
    #expect(try JSONDecoder().decode(CloudUsage.self, from: older).audioTokens == nil)
}

@Test func openaiRealtimeIsRecordedAsCombinedAndPricedByAudioAndTextTokens() throws {
    let response: [String: Any] = [
        "usage": [
            "input_tokens": 1000,
            "output_tokens": 100,
            "input_token_details": [
                "audio_tokens": 600,
                "cached_tokens": 200,
                "cached_tokens_details": ["audio_tokens": 100],
            ],
        ]
    ]
    let tokens = try #require(SpeechTokens.openaiRealtime(response))
    #expect(tokens == SpeechTokens(audio: 500, text: CloudTokens(input: 500, cached: 200, output: 100)))
    #expect(SpeechTokens.openaiRealtime(["usage": ["input_tokens": 100, "output_tokens": 10]]) == nil)
    #expect(SpeechTokens.openaiRealtime(["usage": ["input_tokens": 100, "output_tokens": 10, "input_token_details": ["audio_tokens": 0]]]) == nil)
    let usage = try #require(CloudUsage.speech(.openai, live: true, seconds: 10, realtime: true, counted: tokens))
    #expect(usage.model == "gpt-realtime-2.1")
    #expect(usage.includesCleanup)
    let cost = try #require(prices?.cost(of: usage))
    let expected = 500 * 3.2e-05 + 300 * 4e-06 + 200 * 4e-07 + 100 * 2.4e-05
    #expect(abs(cost - expected) < 1e-12)
    let summary = UsageSummary([usage], days: 7, prices: prices)
    #expect(summary.total.input == 1000)
    #expect(summary.total.cached == 200)
    #expect(summary.total.output == 100)
}

@Test func thePriceListIsKeptADayAndFetchedEarlyOnceForAModelItLacks() {
    let start = Date(timeIntervalSince1970: 1_797_500_000)
    var refresh = PriceRefresh()
    func due(_ unlisted: Set<String> = [], after seconds: TimeInterval) -> Bool {
        refresh.due(unlisted: unlisted, now: start.addingTimeInterval(seconds))
    }
    #expect(due(after: 0))
    refresh.failed(now: start)
    #expect(!due(after: 59))
    #expect(due(after: 60))
    refresh.succeeded(unlisted: ["gpt-next"], now: start)
    #expect(!due(["gpt-next"], after: 3600))
    #expect(due(["gpt-next", "gpt-newer"], after: 3600))
    // A list just downloaded was already looked through.
    #expect(!due(["gpt-newest"], after: 30))
    #expect(!due(["gpt-newest"], after: 3600))
    #expect(!due(after: 86399))
    #expect(due(after: 86400))
    #expect(due(after: -10))
    // What the saved list was searched for is kept with it, so the next start does not download.
    #expect(refresh.searchedFor == ["gpt-next", "gpt-newest"])
    refresh = PriceRefresh(fetched: start, searchedFor: refresh.searchedFor)
    #expect(!due(["gpt-next"], after: 3600))
    #expect(due(["gpt-newer"], after: 3600))

    let listed = CloudUsage.cleanup(provider: "openai_api", model: "gpt-6.3-astra", reported: nil, instructions: "", input: "a", output: "b")
    let new = CloudUsage.cleanup(provider: "openai_api", model: "gpt-next", reported: nil, instructions: "", input: "a", output: "b")
    let plan = CloudUsage.cleanup(provider: "codex", model: "gpt-other", reported: nil, instructions: "", input: "a", output: "b")
    #expect(PriceRefresh.unlisted([listed, new, plan].compactMap { $0 }, in: prices) == ["gpt-next"])
}

@Test func theSavedPricesReadBackAndOnlyTheMakersOwnCount() throws {
    let table = try #require(prices)
    #expect(table.lists("gpt-6.3-astra") && !table.lists("azure/gpt-6.3-astra"))
    let saved = table.saved
    #expect(saved.count < 1000)
    #expect(CloudPrices(document: saved)?.saved == saved)
    #expect(CloudPrices(document: Data("{}".utf8)) == nil)
}

@Test func missingCountsAreEstimatedWithoutRetainingContent() throws {
    let estimate = try #require(CloudUsage.cleanup(provider: "openai_api", model: "gpt-6.3-astra", reported: nil,
                                                   instructions: "secret", input: "hi", output: "done"))
    #expect(estimate.estimated)
    #expect(estimate.tokens == CloudTokens(input: 2, output: 1))
    #expect(abs((prices?.cost(of: estimate) ?? 0) - 0.000056) < 0.0000001)
    let json = String(decoding: try JSONEncoder().encode(estimate), as: UTF8.self)
    #expect(!json.contains("secret") && !json.contains("done"))
}

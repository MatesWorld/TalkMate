import Foundation
import Testing
@testable import TalkMateCore

@Suite struct CloudModelsTests {
    private func list(updated: String = "2999-01-01", _ providers: [String: APIModels]) -> SignedList {
        SignedList(version: 1, modelsUpdated: updated, providers: providers)
    }

    @Test func usesBuiltInModelsWithoutASignedList() {
        for provider in APIProvider.allCases {
            #expect(CloudModels.models(provider, signed: nil) == CloudModels.builtIn(provider))
        }
    }

    @Test func aNewerListAddsModelsAndKeepsTheStandardOne() throws {
        let newer = try #require(APIModels([APIModel("claude-next", "Next"), APIModel("claude-haiku-5-5", "Haiku 5.5")], standard: "claude-next"))
        let signed = list(["claude_api": newer])
        let claude = CloudModels.models(.claude, signed: signed)
        #expect(claude.models.map(\.id) == ["claude-next", "claude-haiku-5-5"])
        #expect(claude.standard.id == "claude-haiku-5-5")
        // A provider the list leaves out keeps its built-in models.
        #expect(CloudModels.models(.openai, signed: signed) == CloudModels.builtIn(.openai))
        // A chosen model stays chosen while it is listed. One that is gone reads as the standard.
        #expect(claude.model("claude-next").id == "claude-next")
        #expect(claude.model("claude-opus-5-5").id == "claude-haiku-5-5")
        #expect(claude.model(nil).id == "claude-haiku-5-5")
    }

    @Test func aListWithoutTheStandardModelBringsItsOwn() throws {
        let newer = try #require(APIModels([APIModel("gemini-4", "Gemini 4"), APIModel("gemini-4-lite", "Gemini 4 Lite")], standard: "gemini-4-lite"))
        #expect(CloudModels.models(.gemini, signed: list(["gemini_api": newer])).standard.id == "gemini-4-lite")
    }

    @Test func anOlderListIsNotUsed() throws {
        let other = try #require(APIModels([APIModel("gpt-old", "Old")], standard: nil))
        for updated in ["2000-01-01", CloudModels.builtInUpdated, ""] {
            #expect(CloudModels.models(.openai, signed: list(updated: updated, ["openai_api": other])) == CloudModels.builtIn(.openai))
        }
    }

    @Test func onlyASignedListIsRead() {
        let json = Data(#"{"version":9,"models":[]}"#.utf8)
        #expect(SignedList(json: json, signature: "") == nil)
        #expect(SignedList(json: json, signature: "dW50cnVzdGVk") == nil)
        #expect(SignedList(saved: Data("{}".utf8)) == nil)
    }

    @Test func sizeLimitsApplyBeforeReadingOrVerifyingAList() {
        let list = Data(count: 1 << 20)
        let signature = String(repeating: "é", count: 8192)
        #expect(SignedList.fitsDownload(json: list, signature: signature))
        #expect(!SignedList.fitsDownload(json: list + Data([0]), signature: signature))
        #expect(!SignedList.fitsDownload(json: list, signature: signature + "a"))
        #expect(SignedList.fitsSavedFile(Data(count: SignedList.largestSaved)))
        #expect(!SignedList.fitsSavedFile(Data(count: SignedList.largestSaved + 1)))
    }

    @Test func looksForANewerListEverySixHours() {
        let start = Date(timeIntervalSince1970: 1_797_500_000)
        #expect(SignedList.checkDue(last: nil, now: start))
        #expect(!SignedList.checkDue(last: start, now: start.addingTimeInterval(6 * 3600 - 1)))
        #expect(SignedList.checkDue(last: start, now: start.addingTimeInterval(6 * 3600)))
        #expect(SignedList.checkDue(last: start, now: start.addingTimeInterval(-1)))
        // A look that found no list to trust is tried again in five minutes, not six hours.
        #expect(!SignedList.checkDue(last: nil, tried: start, now: start.addingTimeInterval(299)))
        #expect(SignedList.checkDue(last: nil, tried: start, now: start.addingTimeInterval(300)))
        #expect(!SignedList.checkDue(last: start, tried: start, now: start.addingTimeInterval(300)))
        let saved = list([:])
        #expect(!saved.replaces(saved))
        #expect(SignedList(version: 2, modelsUpdated: "", providers: [:]).replaces(saved))
        #expect(saved.replaces(nil))
    }
}

import Testing
@testable import TalkMateCore

@Test func cleanupSummaryNamesTheModelAndHowItWrites() {
    #expect(SettingsSummary.cleanup(on: true, model: "MiniDictate 01", style: "Casual", format: .general) == "MiniDictate 01 · Casual")
    #expect(SettingsSummary.cleanup(on: true, model: "Claude Haiku 5.5", style: "Formal.", format: .email) == "Claude Haiku 5.5 · Formal. · Email")
    // Lite follows neither the style nor the format, so neither is named.
    #expect(SettingsSummary.cleanup(on: true, model: "Lite", style: nil, format: .email) == "Lite")
    #expect(SettingsSummary.cleanup(on: true, model: nil, style: "Casual", format: .general) == "Not downloaded")
    #expect(SettingsSummary.cleanup(on: false, model: "MiniDictate 01", style: "Casual", format: .email) == "Off")
}

@Test func localModelsWithTheirOwnFormattingIgnoreTheWritingStyle() {
    let own = PersonalAPIChoice(speech: .openai)
    #expect(SettingsSummary.followsStyle(api: own, model: .miniDictate))
    #expect(SettingsSummary.followsStyle(api: own, model: .precise))
    #expect(!SettingsSummary.followsStyle(api: own, model: .lite))
    #expect(!SettingsSummary.followsStyle(api: own, model: .custom("test")))
    // A provider cleans, so this device's own Lite does not matter.
    #expect(SettingsSummary.followsStyle(api: PersonalAPIChoice(cleanup: .gemini), model: .lite))
    // GPT-Realtime-2.1 follows writing style even when this device's own cleanup model is Lite.
    var realtime = PersonalAPIChoice(speech: .openai)
    realtime.openaiRealtime = true
    #expect(SettingsSummary.followsStyle(api: realtime, model: .lite))
}

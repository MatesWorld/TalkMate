import Testing
@testable import TalkMateCore

@Suite struct ModelReadinessTests {
    private let speech = LocalModel.speech(.cohereNano)
    private let cleanup = LocalModel.cleanup(.miniDictate)

    /// Readiness with `choice` as saved, of which only the providers in `keys` count.
    private func readiness(cleanupOn: Bool = true, choice: PersonalAPIChoice = .init(), keys: Set<APIProvider> = [],
                           installed: Set<LocalModel> = []) -> ModelReadiness {
        var settings = DictationSettings()
        (settings.cleanup, settings.speechModel, settings.cleanupModel) = (cleanupOn, .cohereNano, .miniDictate)
        return ModelReadiness(settings: settings, api: choice.usable(hasKey: keys.contains), installed: installed)
    }

    @Test func withoutAPIKeysBothChosenModelsAreNeeded() {
        #expect(readiness().required == [speech, cleanup] && !readiness().ready)
        #expect(!readiness(installed: [speech]).ready)
        #expect(!readiness(installed: [cleanup]).ready)
        #expect(readiness(installed: [speech, cleanup]).ready)
        // Other installed models do not stand in for the chosen ones.
        #expect(!readiness(installed: [.speech(.balanced), .cleanup(.lite)]).ready)
    }

    @Test func anInstalledImportIsLeftOutOfTheOtherModelsDownload() throws {
        var settings = DictationSettings()
        let hash = String(repeating: "a", count: 64)
        settings.cleanupModel = try #require(CleanupModel(rawValue: "custom-text-" + hash))
        let imported = LocalModel.cleanup(settings.cleanupModel)
        let mixed = ModelReadiness(settings: settings, api: .init(), installed: [imported])
        #expect(mixed.required == [speech, imported])
        #expect(mixed.missing == [speech])
        #expect(!mixed.ready)
        settings.cleanupModel = .miniDictate
        settings.speechModel = try #require(SpeechModel(rawValue: "custom-speech-" + hash))
        let other = ModelReadiness(settings: settings, api: .init(), installed: [.speech(settings.speechModel)])
        #expect(other.missing == [cleanup])
    }

    @Test func providersWithAKeyNeedNoDownload() {
        let covered = readiness(choice: .init(speech: .openai, cleanup: .claude), keys: [.openai, .claude])
        #expect(covered.required.isEmpty && covered.ready)
    }

    @Test func aKeyOrAChoiceAloneCoversNothing() {
        // Keys saved, but no provider chosen.
        #expect(readiness(keys: [.openai, .gemini, .claude]).required == [speech, cleanup])
        // Providers chosen, but their keys are gone.
        #expect(readiness(choice: .init(speech: .openai, cleanup: .openai)).required == [speech, cleanup])
        #expect(readiness(choice: .init(speech: .openai, cleanup: .claude), keys: [.openai]).required == [cleanup])
        // Claude does not transcribe.
        #expect(readiness(choice: .init(speech: .claude), keys: [.claude]).required == [speech, cleanup])
    }

    @Test func mixedSetupsNeedOnlyWhatNoProviderDoes() {
        var spoken = PersonalAPIChoice(speech: .gemini)
        #expect(readiness(choice: spoken, keys: [.gemini]).ready)
        #expect(readiness(choice: spoken).required == [speech, cleanup])
        spoken.geminiMode = .verbatim
        #expect(readiness(choice: spoken, keys: [.gemini]).required == [cleanup])
        #expect(readiness(choice: spoken, keys: [.gemini], installed: [cleanup]).ready)
        let cleaned = PersonalAPIChoice(cleanup: .gemini)
        #expect(readiness(choice: cleaned, keys: [.gemini]).required == [speech])
        #expect(readiness(choice: cleaned, keys: [.gemini], installed: [speech]).ready)
        var realtime = PersonalAPIChoice(speech: .openai)
        realtime.openaiRealtime = true
        #expect(readiness(choice: realtime, keys: [.openai]).required.isEmpty)
        #expect(readiness(choice: realtime, keys: [.openai]).ready)
    }

    @Test func cleanupThatIsOffNeedsNoModel() {
        #expect(readiness(cleanupOn: false).required == [speech])
        #expect(readiness(cleanupOn: false, installed: [speech]).ready)
        #expect(readiness(cleanupOn: false, choice: .init(speech: .openai), keys: [.openai]).ready)
    }

    @Test func keyAndModelChangesMoveReadinessAtOnce() {
        let saved = PersonalAPIChoice().keySaved(.openai, hadKey: false, for: .speech)
        #expect(readiness(choice: saved, keys: [.openai], installed: [cleanup]).ready)
        #expect(readiness(choice: saved.keyRemoved(.openai), installed: [cleanup]).required == [speech, cleanup])
        // Saved from API keys, a key is used for nothing until it is chosen.
        #expect(!readiness(choice: PersonalAPIChoice().keySaved(.openai, hadKey: false, for: nil), keys: [.openai]).ready)
    }

    @Test func onlyAnUpdateBlocksTheLaunch() {
        let missing = readiness(installed: [cleanup])
        // An update replaced the speech model, also for installs from before `wasReady` was kept.
        #expect(missing.needsUpdate(installedBefore: true, wasReady: true))
        #expect(missing.needsUpdate(installedBefore: true, wasReady: nil))
        // The user removed the key that transcribed, or never finished setup.
        #expect(!missing.needsUpdate(installedBefore: true, wasReady: false))
        #expect(!missing.needsUpdate(installedBefore: false, wasReady: nil))
        // Nothing is missing, such as when providers do both jobs.
        let covered = readiness(choice: .init(speech: .openai, cleanup: .openai), keys: [.openai])
        #expect(!covered.needsUpdate(installedBefore: true, wasReady: true))
    }
}

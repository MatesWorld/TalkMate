import Testing
@testable import TalkMateCore

@Suite struct OnboardingTests {
    @Test func stepsPassOverWhatIsAlreadySetUp() {
        func next(_ step: OnboardingStep, keyboard: Bool = true, paste: Bool = true, microphone: Bool = true) -> OnboardingStep {
            step.next(keyboardAdded: keyboard, pasteSettingAvailable: paste, microphoneAllowed: microphone)
        }
        #expect(next(.welcome, keyboard: false, microphone: false) == .keyboard)
        #expect(next(.welcome) == .paste)
        #expect(next(.keyboard) == .paste)
        // iOS has no setting to show until TalkMate has something from another app to read.
        #expect(next(.welcome, paste: false, microphone: false) == .microphone)
        #expect(next(.welcome, paste: false) == .ai)
        #expect(next(.keyboard, paste: false) == .ai)
        #expect(next(.paste, microphone: false) == .microphone)
        #expect(next(.paste) == .ai)
        #expect(next(.microphone, microphone: false) == .ai)
        #expect(next(.ai) == .firstDictation)
    }

    /// Someone part way through setup when TalkMate updates stays on the same screen.
    @Test func aSavedStepKeepsItsScreen() {
        #expect((0...6).map(OnboardingStep.init(rawValue:)) == [.welcome, .keyboard, .microphone, .firstDictation, .done, .ai, .paste])
    }

    @Test func onlyPeopleWithoutAWorkingKeyboardSeeSetup() {
        #expect(OnboardingStep.needed(completed: false, keyboardReady: false))
        #expect(!OnboardingStep.needed(completed: false, keyboardReady: true))
        #expect(!OnboardingStep.needed(completed: true, keyboardReady: false))
    }

    @Test func firstDictationAsksForOneThingAtATime() {
        func phase(shown: Bool = true, ready: Bool = true, progress: Double? = nil) -> FirstDictationPhase {
            FirstDictationPhase(keyboardShown: shown, modelsReady: ready, progress: progress)
        }
        #expect(phase(shown: false, ready: false, progress: 0.5) == .switchKeyboard)
        #expect(phase(ready: false, progress: 0.5) == .downloading(0.5))
        #expect(phase(ready: false) == .downloadFailed)
        // The keyboard dictates by itself once the models are in.
        #expect(phase() == .speak)
    }

    @Test func aDownloadOnlyEstimatesOnceItsPaceIsKnown() {
        #expect(DownloadEstimate.minutesLeft(progress: 0.01, from: nil, elapsed: 60) == nil)
        #expect(DownloadEstimate.minutesLeft(progress: 0.5, from: nil, elapsed: 1) == nil)
        #expect(DownloadEstimate.minutesLeft(progress: 0.5, from: nil, elapsed: 90) == 2)
        #expect(DownloadEstimate.minutesLeft(progress: 0.9, from: nil, elapsed: 90) == 1)
        // Picked up at 25% after a relaunch: the part already done says nothing about the pace.
        #expect(DownloadEstimate.minutesLeft(progress: 0.26, from: 0.25, elapsed: 3) == nil)
        #expect(DownloadEstimate.minutesLeft(progress: 0.27, from: 0.25, elapsed: 3) == 2)
    }

    @Test func theRevealShowsWhatCleanupRemovedAndAdded() throws {
        let reveal = try #require(CleanupReveal(said: "um let's meet at three actually four", written: "Let’s meet at 4."))
        #expect(reveal.changes.map(\.kind) == [.drop, .keep, .keep, .keep, .drop, .drop, .keep])
        // Words removed side by side fall as one phrase; case, punctuation and "four" for "4" are no change.
        #expect(reveal.phrases == ["um", "three actually"])
        let list = try #require(CleanupReveal(said: "eggs and milk", written: "- Eggs\n- Milk"))
        #expect(list.changes.map(\.text) == ["eggs", "and", "milk"] && list.phrases == ["and"])
        // Nothing changed, nothing kept, and text without spaces have nothing to play.
        #expect(CleanupReveal(said: "see you at four", written: "See you at 4.") == nil)
        #expect(CleanupReveal(said: "hello there", written: "Goodbye now") == nil)
        #expect(CleanupReveal(said: "えーと今日は会議が三時からありますよろしくお願いします OK", written: "今日は会議が三時からありますよろしくお願いします。 OK") == nil)
    }
}

@Test func setupShowsOneDownloadThatEndsWhenDictationIsReady() {
    #expect(SetupProgress.downloading(0) == 0)
    #expect(SetupProgress.downloading(1) == 0.9)
}

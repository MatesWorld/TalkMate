import Foundation
import Testing
@testable import TalkMateCore

@Suite struct KeyboardMemoryPolicyTests {
    private let mb = KeyboardMemoryPolicy.megabyte

    @Test func cooldownStaysActiveFor300SecondsAndExpiresAfter() {
        var policy = KeyboardMemoryPolicy()
        let start = Date(timeIntervalSince1970: 1_000)

        #expect(!policy.isInCooldown(now: start))
        #expect(policy.canLoadSpeech(availableMemory: 128 * mb, now: start))
        #expect(policy.canCreateWebView(availableMemory: 64 * mb, now: start))

        policy.recordMemoryWarning(at: start)

        // Immediately after warning, and across repeated checks (e.g. keyboardAppeared()), cooldown holds.
        #expect(policy.isInCooldown(now: start))
        #expect(policy.isInCooldown(now: start.addingTimeInterval(150)))
        #expect(policy.isInCooldown(now: start.addingTimeInterval(299.9)))
        #expect(!policy.canLoadSpeech(availableMemory: 256 * mb, now: start.addingTimeInterval(60)))
        #expect(!policy.canCreateWebView(availableMemory: 256 * mb, now: start.addingTimeInterval(299)))
        #expect(!policy.canPreloadCleanup(speechLoading: false, availableMemory: 256 * mb, now: start.addingTimeInterval(299)))

        // Expires once 300 s have elapsed.
        let afterCooldown = start.addingTimeInterval(KeyboardMemoryPolicy.reloadAfterWarning)
        #expect(!policy.isInCooldown(now: afterCooldown))
        #expect(policy.canLoadSpeech(availableMemory: 128 * mb, now: afterCooldown))
        #expect(policy.canCreateWebView(availableMemory: 32 * mb, now: afterCooldown))
        #expect(policy.canPreloadCleanup(speechLoading: false, availableMemory: 128 * mb, now: afterCooldown))
    }

    @Test func webViewRequires32MiBHeadroom() {
        let policy = KeyboardMemoryPolicy()
        let now = Date(timeIntervalSince1970: 2_000)

        #expect(!policy.canCreateWebView(availableMemory: 32 * mb - 1, now: now))
        #expect(policy.canCreateWebView(availableMemory: 32 * mb, now: now))
        #expect(policy.canCreateWebView(availableMemory: 64 * mb, now: now))
        // 0 means Simulator / no OS limit reported.
        #expect(policy.canCreateWebView(availableMemory: 0, now: now))
    }

    @Test func transcribeHeadroomScalesWithAudioSeconds() {
        #expect(KeyboardMemoryPolicy.transcribeHeadroom(audioSeconds: 0) == 24 * mb)
        #expect(KeyboardMemoryPolicy.transcribeHeadroom(audioSeconds: -5) == 24 * mb)
        #expect(KeyboardMemoryPolicy.transcribeHeadroom(audioSeconds: 8) == 25 * mb)
        #expect(KeyboardMemoryPolicy.transcribeHeadroom(audioSeconds: 80) == 34 * mb)

        let policy = KeyboardMemoryPolicy()
        #expect(!policy.canTranscribe(audioSeconds: 80, availableMemory: 34 * mb - 1))
        #expect(policy.canTranscribe(audioSeconds: 80, availableMemory: 34 * mb))
        #expect(policy.canTranscribe(audioSeconds: 80, availableMemory: 0))
    }

    @Test func cleanupNeverPreloadsConcurrentlyWithSpeechLoad() {
        let policy = KeyboardMemoryPolicy()
        let now = Date(timeIntervalSince1970: 3_000)

        #expect(!policy.canPreloadCleanup(speechLoading: true, availableMemory: 512 * mb, now: now))
        #expect(!policy.canPreloadCleanup(speechLoading: true, availableMemory: 0, now: now))
        #expect(policy.canPreloadCleanup(speechLoading: false, availableMemory: CleanupModel.lite.keyboardRoom, now: now))
        #expect(!policy.canPreloadCleanup(speechLoading: false, availableMemory: CleanupModel.lite.keyboardRoom - 1, now: now))
    }

    @Test func speechPreloadAllowsCohereNanoWithIPhoneHeadroomAndRejectsBelowRoom() {
        let policy = KeyboardMemoryPolicy()
        let now = Date(timeIntervalSince1970: 4_000)
        let room = SpeechModel.cohereNano.keyboardRoom

        #expect(policy.canLoadSpeech(requiredRoom: room, availableMemory: 156 * mb, now: now))
        #expect(policy.canLoadSpeech(requiredRoom: room, availableMemory: 64 * mb, now: now))
        #expect(!policy.canLoadSpeech(requiredRoom: room, availableMemory: 64 * mb - 1, now: now))
        #expect(policy.canLoadSpeech(requiredRoom: room, availableMemory: 0, now: now))
    }

    @Test func speechWinsOverTheCleanupModelsMemory() {
        let room = SpeechModel.cohereNano.keyboardRoom

        // Without room, only memory the cleanup model can unload lets speech load.
        #expect(!KeyboardMemoryPolicy.speechHasRoom(requiredRoom: room, availableMemory: 20 * mb, cleanupUnloadable: false))
        #expect(KeyboardMemoryPolicy.speechHasRoom(requiredRoom: room, availableMemory: 20 * mb, cleanupUnloadable: true))
        #expect(KeyboardMemoryPolicy.speechHasRoom(requiredRoom: room, availableMemory: room, cleanupUnloadable: false))
        #expect(KeyboardMemoryPolicy.speechHasRoom(requiredRoom: room, availableMemory: 0, cleanupUnloadable: false))

        // The cleanup model is unloaded only when speech lacks room and it can be.
        #expect(KeyboardMemoryPolicy.unloadsCleanupForSpeech(requiredRoom: room, availableMemory: room - 1, cleanupUnloadable: true))
        #expect(!KeyboardMemoryPolicy.unloadsCleanupForSpeech(requiredRoom: room, availableMemory: room, cleanupUnloadable: true))
        #expect(!KeyboardMemoryPolicy.unloadsCleanupForSpeech(requiredRoom: room, availableMemory: 0, cleanupUnloadable: true))
        #expect(!KeyboardMemoryPolicy.unloadsCleanupForSpeech(requiredRoom: room, availableMemory: 20 * mb, cleanupUnloadable: false))
    }

    @Test func backgroundSpeechLoadCountsUnloadableCleanupButNotDuringCooldown() {
        var policy = KeyboardMemoryPolicy()
        let now = Date(timeIntervalSince1970: 5_000)
        let room = SpeechModel.cohereNano.keyboardRoom

        #expect(!policy.canLoadSpeech(requiredRoom: room, availableMemory: 20 * mb, now: now))
        #expect(policy.canLoadSpeech(requiredRoom: room, availableMemory: 20 * mb, cleanupUnloadable: true, now: now))

        policy.recordMemoryWarning(at: now)
        #expect(!policy.canLoadSpeech(requiredRoom: room, availableMemory: 20 * mb, cleanupUnloadable: true, now: now))
    }

    @Test func cleanupNeverPreloadsWhileTheNeededSpeechModelIsMissing() {
        let policy = KeyboardMemoryPolicy()
        let now = Date(timeIntervalSince1970: 6_000)
        let room = CleanupModel.precise.keyboardRoom

        #expect(!policy.canPreloadCleanup(speechLoading: false, speechMissing: true, requiredRoom: room, availableMemory: 512 * mb, now: now))
        #expect(!policy.canPreloadCleanup(speechLoading: false, speechMissing: true, requiredRoom: room, availableMemory: 0, now: now))
        #expect(policy.canPreloadCleanup(speechLoading: false, speechMissing: false, requiredRoom: room, availableMemory: room, now: now))
    }

    @Test func cleanupWaitsForASpeechLoadOnlyWithoutRoomForBothPeaks() {
        let cleanup = CleanupModel.precise.keyboardRoom
        let speech = SpeechModel.cohereNano.keyboardRoom
        func waits(loading: Bool = true, loaded: Bool = false, available: Int) -> Bool {
            KeyboardMemoryPolicy.cleanupWaitsForSpeechLoad(speechLoading: loading, cleanupLoaded: loaded, cleanupRoom: cleanup,
                                                           speechRoom: speech, availableMemory: available)
        }

        #expect(waits(available: cleanup + speech - 1))
        #expect(!waits(available: cleanup + speech))
        #expect(!waits(available: 0))
        // No speech load under way, or a cleanup model already loaded: cleanup goes ahead.
        #expect(!waits(loading: false, available: 20 * mb))
        #expect(!waits(loaded: true, available: 20 * mb))
    }

    // Each combination of where the two models run, for the one rule that depends on it: a
    // cleanup model on the page loads without any of the keyboard's checks, and speech on the page
    // never holds native cleanup back.
    @Test func cleanupPreloadsInEachPlacement() {
        let cleanup = CleanupModel.precise.keyboardRoom
        let start = Date(timeIntervalSince1970: 5_000)
        var policy = KeyboardMemoryPolicy()
        for placement in [ModelPlacement.page, ModelPlacement(speechInPage: false, cleanupInPage: true)] {
            #expect(policy.canPreloadCleanup(speechLoading: true, speechMissing: true, requiredRoom: cleanup, availableMemory: 1, placement: placement))
        }
        let speechInPage = ModelPlacement(speechInPage: true, cleanupInPage: false)
        #expect(policy.canPreloadCleanup(speechLoading: true, speechMissing: true, requiredRoom: cleanup,
                                         availableMemory: cleanup, now: start, placement: speechInPage))
        #expect(!policy.canPreloadCleanup(speechLoading: false, requiredRoom: cleanup, availableMemory: cleanup - 1, now: start, placement: speechInPage))
        #expect(!policy.canPreloadCleanup(speechLoading: true, requiredRoom: cleanup, availableMemory: 4 * cleanup, placement: .native))
        #expect(!policy.canPreloadCleanup(speechLoading: false, speechMissing: true, requiredRoom: cleanup, availableMemory: 4 * cleanup, placement: .native))
        policy.recordMemoryWarning(at: start)
        #expect(!policy.canPreloadCleanup(speechLoading: false, requiredRoom: cleanup, availableMemory: 4 * cleanup,
                                          now: start.addingTimeInterval(60), placement: speechInPage))
    }

    @Test func thePageOpensWithRoomForItsViewAndPreloadsOutsideTheCooldown() {
        let start = Date(timeIntervalSince1970: 7_000)
        var policy = KeyboardMemoryPolicy()
        let room = KeyboardMemoryPolicy.webViewHeadroom
        #expect(!KeyboardMemoryPolicy.pageHasRoom(availableMemory: room - 1))
        #expect(KeyboardMemoryPolicy.pageHasRoom(availableMemory: room))
        #expect(KeyboardMemoryPolicy.pageHasRoom(availableMemory: 0))
        #expect(policy.canPreloadPage(availableMemory: room, now: start))
        policy.recordMemoryWarning(at: start)
        #expect(!policy.canPreloadPage(availableMemory: 4 * room, now: start.addingTimeInterval(299)))
        #expect(policy.canPreloadPage(availableMemory: room, now: start.addingTimeInterval(KeyboardMemoryPolicy.reloadAfterWarning)))
    }
}

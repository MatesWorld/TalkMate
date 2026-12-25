import Foundation
import Testing
@testable import TalkMateCore

@Suite struct ReviewPromptTests {
    @Test func waitsForTenCompletedDictations() {
        let calm = ReviewPromptMoment()
        #expect(!ReviewPrompt.shouldPrompt(dictationCount: 0, currentVersion: "1.19", promptedVersion: nil, at: calm))
        #expect(!ReviewPrompt.shouldPrompt(dictationCount: 9, currentVersion: "1.19", promptedVersion: nil, at: calm))
        #expect(ReviewPrompt.shouldPrompt(dictationCount: 10, currentVersion: "1.19", promptedVersion: nil, at: calm))
        #expect(ReviewPrompt.shouldPrompt(dictationCount: 15, currentVersion: "1.19", promptedVersion: nil, at: calm))
    }

    @Test func promptsAtMostOncePerAppVersion() throws {
        let suite = "TalkMateCore.ReviewPromptTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let calm = ReviewPromptMoment()
        #expect(ReviewPrompt.shouldPrompt(dictationCount: 10, currentVersion: "1.19", defaults: defaults, at: calm))

        ReviewPrompt.recordPrompted(version: "1.19", defaults: defaults)
        #expect(!ReviewPrompt.shouldPrompt(dictationCount: 10, currentVersion: "1.19", defaults: defaults, at: calm))
        #expect(!ReviewPrompt.shouldPrompt(dictationCount: 25, currentVersion: "1.19", defaults: defaults, at: calm))
        #expect(ReviewPrompt.shouldPrompt(dictationCount: 25, currentVersion: "1.20", defaults: defaults, at: calm))

        ReviewPrompt.recordPrompted(version: "", defaults: defaults)
        #expect(defaults.string(forKey: ReviewPrompt.promptedVersionKey) == "1.19")
    }

    @Test func skipsEmptyVersionString() {
        let calm = ReviewPromptMoment()
        #expect(!ReviewPrompt.shouldPrompt(dictationCount: 10, currentVersion: "", promptedVersion: nil, at: calm))
        #expect(!ReviewPrompt.shouldPrompt(dictationCount: 25, currentVersion: "", promptedVersion: "1.19", at: calm))
    }

    @Test func blocksDuringAnyNonCalmMoment() {
        let nonCalmMoments: [ReviewPromptMoment] = [
            ReviewPromptMoment(active: false),
            ReviewPromptMoment(setupComplete: false),
            ReviewPromptMoment(onHomeTab: false),
            ReviewPromptMoment(openedByLink: true),
            ReviewPromptMoment(blockingSheetVisible: true),
            ReviewPromptMoment(dictationBusy: true)
        ]

        #expect(ReviewPromptMoment().isCalm)
        for moment in nonCalmMoments {
            #expect(!moment.isCalm)
            #expect(!ReviewPrompt.shouldPrompt(dictationCount: 12, currentVersion: "1.19", promptedVersion: nil, at: moment))
        }
    }
}

import Foundation
import Testing
@testable import TalkMateCore

@Suite struct UpdatePromptTests {
    private func defaults() throws -> (UserDefaults, String) {
        let suite = "TalkMateCore.UpdatePromptTests.\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    private func live(_ version: String, urgent: Bool = false, minimum: String = "26.0") -> AppUpdate {
        AppUpdate(version: version, minimumOsVersion: minimum, urgent: urgent)
    }

    @Test func comparesVersionsNumberByNumber() {
        #expect(UpdatePrompt.isNewer("1.10", than: "1.9"))
        #expect(UpdatePrompt.isNewer("2.0", than: "1.99.9"))
        #expect(!UpdatePrompt.isNewer("1.2", than: "1.2.0"))
        #expect(!UpdatePrompt.isNewer("1.2", than: "1.3"))
        for odd in ["", "1.", "v2", "1.x", "1..2", "9999999999"] {
            #expect(!UpdatePrompt.isNewer(odd, than: "1.0"))
            #expect(!UpdatePrompt.isNewer("2.0", than: odd))
        }
    }

    @Test func readsApplesAnswer() {
        let apple = #"{"resultCount":1,"results":[{"trackId":6826575436,"price":0.00,"minimumOsVersion":"26.0","version":"1.29"}]}"#
        #expect(AppUpdate(lookup: Data("\n\n\n\(apple)\n".utf8)) == live("1.29"))
        for odd in ["", "<html>", #"{"resultCount":0,"results":[]}"#, #"{"results":[{"version":"1.30"}]}"#,
                    #"{"results":[{"version":"1.30-beta","minimumOsVersion":"26.0"}]}"#] {
            #expect(AppUpdate(lookup: Data(odd.utf8)) == nil)
        }
    }

    @Test func asksWhetherOnlyANewerVersionIsUrgent() {
        #expect(UpdatePrompt.urgencyRequest(current: "1.29", live: "1.30")?.absoluteString
            == "https://gettalkmate.com/updates/ios?current=1.29&live=1.30")
        #expect(UpdatePrompt.urgencyRequest(current: "1.30", live: "1.30") == nil)
        #expect(UpdatePrompt.urgencyRequest(current: "1.30&x=1", live: "1.31") == nil)
        #expect(UpdatePrompt.isUrgent(Data(#"{"urgent":true}"#.utf8)))
        for other in [#"{"urgent":false}"#, "{}", "<html>", ""] { #expect(!UpdatePrompt.isUrgent(Data(other.utf8))) }
    }

    @Test func asksAtMostOnceAnHour() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSince1970: 1_797_500_000)
        #expect(UpdatePrompt.checkDue(defaults: defaults, now: start))
        UpdatePrompt.record(nil, defaults: defaults, now: start)
        #expect(!UpdatePrompt.checkDue(defaults: defaults, now: start.addingTimeInterval(3599)))
        #expect(UpdatePrompt.checkDue(defaults: defaults, now: start.addingTimeInterval(3600)))
        #expect(UpdatePrompt.checkDue(defaults: defaults, now: start.addingTimeInterval(-60)))
    }

    @Test func offersOnlyANewerVersionThisDeviceCanRun() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        func due(_ current: String = "1.30", system: String = "26.1.0") -> AppUpdate? {
            UpdatePrompt.due(current: current, system: system, defaults: defaults)
        }
        #expect(due() == nil)
        UpdatePrompt.record(live("1.31"), defaults: defaults)
        #expect(due() == live("1.31"))
        // A check that found nothing keeps what was known.
        UpdatePrompt.record(nil, defaults: defaults)
        #expect(due()?.version == "1.31")
        UpdatePrompt.record(live("1.32", minimum: "27.0"), defaults: defaults)
        #expect(due() == nil)
        #expect(due(system: "27.0.0")?.version == "1.32")
        // The answer is dropped once TalkMate is that version, or past it.
        #expect(due("1.32", system: "27.0.0") == nil)
        #expect(due(system: "27.0.0") == nil)
        UpdatePrompt.record(live("1.32"), defaults: defaults)
        #expect(due("1.33") == nil && due() == nil)
    }

    @Test func notNowHidesAVersionForAWeekOrADayWhenUrgent() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSince1970: 1_797_500_000)
        func due(after seconds: TimeInterval) -> AppUpdate? {
            UpdatePrompt.due(current: "1.30", system: "26.0.0", defaults: defaults, now: start.addingTimeInterval(seconds))
        }
        UpdatePrompt.record(live("1.31"), defaults: defaults)
        UpdatePrompt.hide(try #require(due(after: 0)), defaults: defaults, now: start)
        #expect(due(after: 7 * 86400 - 1) == nil)
        #expect(due(after: 7 * 86400) != nil)
        // The same version, now urgent, asks again after a day.
        UpdatePrompt.record(live("1.31", urgent: true), defaults: defaults)
        #expect(due(after: 86399) == nil)
        #expect(due(after: 86400)?.urgent == true)
        // A newer version asks at once.
        UpdatePrompt.record(live("1.32"), defaults: defaults)
        #expect(due(after: 60)?.version == "1.32")
    }

    @Test func asksOnlyInACalmMoment() {
        #expect(UpdatePromptMoment().isCalm)
        #expect(!UpdatePromptMoment(active: false).isCalm)
        #expect(!UpdatePromptMoment(inSetup: true).isCalm)
        #expect(!UpdatePromptMoment(covered: true).isCalm)
        #expect(!UpdatePromptMoment(openedByLink: true).isCalm)
        #expect(!UpdatePromptMoment(dictationBusy: true).isCalm)
        #expect(!UpdatePromptMoment(typing: true).isCalm)
    }
}

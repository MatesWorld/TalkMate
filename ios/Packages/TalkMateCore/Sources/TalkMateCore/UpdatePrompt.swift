import Foundation

/// The version of TalkMate that is live on the App Store.
public struct AppUpdate: Codable, Equatable, Sendable {
    public let version: String
    /// The oldest iOS the version runs on. An older iPhone is never asked to update.
    public let minimumOsVersion: String
    /// The version, or one the app would skip over to reach it, should not wait a week.
    public var urgent: Bool

    public init(version: String, minimumOsVersion: String, urgent: Bool = false) {
        (self.version, self.minimumOsVersion, self.urgent) = (version, minimumOsVersion, urgent)
    }

    /// Apple's answer about TalkMate, or nil when it is not one: an error page, an empty list, or
    /// a version that is not dotted numbers.
    public init?(lookup: Data) {
        struct Answer: Decodable {
            struct App: Decodable { let version: String, minimumOsVersion: String }
            let results: [App]
        }
        guard let app = (try? JSONDecoder().decode(Answer.self, from: lookup))?.results.first,
              UpdatePrompt.isVersion(app.version), UpdatePrompt.isVersion(app.minimumOsVersion) else { return nil }
        self.init(version: app.version, minimumOsVersion: app.minimumOsVersion)
    }
}

/// What TalkMate is doing when it might ask to update. It never asks over anything else.
public struct UpdatePromptMoment: Sendable, Equatable {
    public var active: Bool
    /// Setup or the model update covers the tabs.
    public var inSetup: Bool
    /// A sheet, dialog, alert or another prompt is on screen, or was this time in the foreground.
    public var covered: Bool
    public var openedByLink: Bool
    public var dictationBusy: Bool
    /// A text field in TalkMate has the keyboard. The prompt never takes it away.
    public var typing: Bool

    public init(active: Bool = true, inSetup: Bool = false, covered: Bool = false,
                openedByLink: Bool = false, dictationBusy: Bool = false, typing: Bool = false) {
        (self.active, self.inSetup, self.covered) = (active, inSetup, covered)
        (self.openedByLink, self.dictationBusy, self.typing) = (openedByLink, dictationBusy, typing)
    }

    public var isCalm: Bool { active && !inSetup && !covered && !openedByLink && !dictationBusy && !typing }
}

/// The "Update available" prompt's rules, with no network and no screen. The app asks
/// Apple which version is live when it becomes active, at most once an hour, and keeps the
/// answer. Only when that is a newer one does it ask gettalkmate.com whether it is urgent. "Not now" hides a version for a week, or a day when it is urgent. A newer version
/// asks again at once.
public enum UpdatePrompt {
    public static let checkInterval: TimeInterval = 3600
    /// The prompt comes up from the saved answer. An answer that arrives later than this after
    /// TalkMate became active waits for the next time, so the prompt never appears mid-task.
    public static let freshAnswerWithin: TimeInterval = 3
    /// More than either answer ever is. Apple's holds the whole App Store page.
    public static let largestAnswer = 256 << 10
    public static let hiddenFor: TimeInterval = 7 * 86400
    public static let urgentHiddenFor: TimeInterval = 86400
    public static let appStorePage = URL(string: "https://apps.apple.com/app/id6826575436")!

    static let checkedKey = "updatePrompt.checkedAt"
    static let liveKey = "updatePrompt.live"
    static let hiddenVersionKey = "updatePrompt.hiddenVersion"
    static let hiddenAtKey = "updatePrompt.hiddenAt"

    /// Apple's public lookup of TalkMate.
    public static let lookup = URL(string: "https://itunes.apple.com/lookup?id=6826575436")!

    /// Where to ask whether the step from `current` to `live` is urgent, or nil when it is not a
    /// step up. Nothing else about the app or its user is sent.
    public static func urgencyRequest(current: String, live: String) -> URL? {
        guard isNewer(live, than: current) else { return nil }
        return URL(string: "https://gettalkmate.com/updates/ios?current=\(current)&live=\(live)")
    }

    /// The site's answer to `urgencyRequest`. Anything unexpected is not urgent.
    public static func isUrgent(_ answer: Data) -> Bool {
        (try? JSONDecoder().decode([String: Bool].self, from: answer))?["urgent"] ?? false
    }

    /// Whether it is time to ask again. A clock set back asks again.
    public static func checkDue(defaults: UserDefaults = .standard, now: Date = Date()) -> Bool {
        guard let checked = defaults.object(forKey: checkedKey) as? Date else { return true }
        let since = now.timeIntervalSince(checked)
        return since < 0 || since >= checkInterval
    }

    /// Keeps the live version. Without one, when Apple's answer was no use, what was known stays.
    /// Either way counts as a check.
    public static func record(_ live: AppUpdate?, defaults: UserDefaults = .standard, now: Date = Date()) {
        defaults.set(now, forKey: checkedKey)
        guard let live, let saved = try? JSONEncoder().encode(live) else { return }
        defaults.set(saved, forKey: liveKey)
    }

    /// The update to ask about now, if any: live, newer than `current`, for this iOS, and not
    /// hidden by "Not now". The saved answer is dropped only once the app has reached its version.
    public static func due(current: String, system: String, defaults: UserDefaults = .standard, now: Date = Date()) -> AppUpdate? {
        guard let saved = defaults.data(forKey: liveKey),
              let live = try? JSONDecoder().decode(AppUpdate.self, from: saved) else { return nil }
        guard isNewer(live.version, than: current) else {
            if isVersion(current) { defaults.removeObject(forKey: liveKey) }
            return nil
        }
        guard !isNewer(live.minimumOsVersion, than: system) else { return nil }
        if defaults.string(forKey: hiddenVersionKey) == live.version,
           let hidden = defaults.object(forKey: hiddenAtKey) as? Date {
            let since = now.timeIntervalSince(hidden)
            if since >= 0, since < (live.urgent ? urgentHiddenFor : hiddenFor) { return nil }
        }
        return live
    }

    /// "Not now": hides `update`'s version from now.
    public static func hide(_ update: AppUpdate, defaults: UserDefaults = .standard, now: Date = Date()) {
        defaults.set(update.version, forKey: hiddenVersionKey)
        defaults.set(now, forKey: hiddenAtKey)
    }

    /// The version in the app's Info.plist, as the App Store shows it.
    public static func currentAppVersion(bundle: Bundle = .main) -> String {
        bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// This device's iOS, as `26.1` or `26.1.2`.
    public static func systemVersion(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    /// Dotted numbers only, such as `1.30` or `26.0.1`.
    static func isVersion(_ text: String) -> Bool { parts(text) != nil }

    /// Whether `version` is later than `other`, number by number: 1.10 is newer than 1.9, and 1.2
    /// is the same as 1.2.0. Anything that is not dotted numbers is never newer.
    public static func isNewer(_ version: String, than other: String) -> Bool {
        guard let left = parts(version), let right = parts(other) else { return false }
        for index in 0..<max(left.count, right.count) {
            let (a, b) = (index < left.count ? left[index] : 0, index < right.count ? right[index] : 0)
            if a != b { return a > b }
        }
        return false
    }

    private static func parts(_ text: String) -> [Int]? {
        let pieces = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !pieces.isEmpty, pieces.count <= 6 else { return nil }
        var numbers: [Int] = []
        for piece in pieces {
            guard !piece.isEmpty, piece.count <= 9, piece.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = Int(piece) else { return nil }
            numbers.append(number)
        }
        return numbers
    }
}

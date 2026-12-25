import Foundation

/// App state checked before asking for an App Store rating in the main app.
public struct ReviewPromptMoment: Sendable, Equatable {
    public var active: Bool
    public var setupComplete: Bool
    public var onHomeTab: Bool
    public var openedByLink: Bool
    public var blockingSheetVisible: Bool
    public var dictationBusy: Bool

    public init(
        active: Bool = true,
        setupComplete: Bool = true,
        onHomeTab: Bool = true,
        openedByLink: Bool = false,
        blockingSheetVisible: Bool = false,
        dictationBusy: Bool = false
    ) {
        self.active = active
        self.setupComplete = setupComplete
        self.onHomeTab = onHomeTab
        self.openedByLink = openedByLink
        self.blockingSheetVisible = blockingSheetVisible
        self.dictationBusy = dictationBusy
    }

    public var isCalm: Bool {
        active
            && setupComplete
            && onHomeTab
            && !openedByLink
            && !blockingSheetVisible
            && !dictationBusy
    }
}

/// App Store rating prompt policy, evaluated only in the main app.
/// Fires at most once per `CFBundleShortVersionString` after `minimumDictations` completed dictations,
/// and only during a calm active moment on Home.
public enum ReviewPrompt {
    public static let minimumDictations = 10
    public static let promptedVersionKey = "reviewPrompt.lastPromptedVersion"

    public static func currentAppVersion(bundle: Bundle = .main) -> String {
        bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    public static func shouldPrompt(
        dictationCount: Int,
        currentVersion: String,
        promptedVersion: String?,
        at moment: ReviewPromptMoment
    ) -> Bool {
        guard !currentVersion.isEmpty,
              dictationCount >= minimumDictations,
              promptedVersion != currentVersion,
              moment.isCalm else {
            return false
        }
        return true
    }

    public static func shouldPrompt(
        dictationCount: Int,
        currentVersion: String,
        defaults: UserDefaults = .standard,
        at moment: ReviewPromptMoment
    ) -> Bool {
        shouldPrompt(
            dictationCount: dictationCount,
            currentVersion: currentVersion,
            promptedVersion: defaults.string(forKey: promptedVersionKey),
            at: moment
        )
    }

    public static func recordPrompted(version: String, defaults: UserDefaults = .standard) {
        guard !version.isEmpty else { return }
        defaults.set(version, forKey: promptedVersionKey)
    }
}

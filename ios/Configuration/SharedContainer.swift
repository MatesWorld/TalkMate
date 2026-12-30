import Foundation
import UIKit
import TalkMateStorage
import TalkMateCore

/// The keyboard's on/off settings, in the order of Apple's keyboard settings. The app writes them to
/// the App Group; the keyboard reads them when it appears. Until a user changes one, it follows
/// Apple's keyboard default, which the keyboard also uses when it cannot read the group.
enum KeyboardSetting: String, CaseIterable, Identifiable {
    case autoCapitalization, autocorrect, lingoboard, spatialAutocorrect, learnHowIType, capsLock, predictiveText, shortcuts, emojiSuggestions, smartPunctuation, slideToType,
         characterPreview, returnSelection, periodShortcut, sounds, haptics

    var id: String { rawValue }
    var key: String { "keyboard.\(rawValue)" }
    var title: String {
        switch self {
        case .autoCapitalization: "Auto-capitalization"
        case .autocorrect: "Auto-Correction"
        case .lingoboard: "AI Auto-Correction"
        case .spatialAutocorrect: "Spatial autocorrect"
        case .learnHowIType: "Learn how I type"
        case .capsLock: "Caps Lock"
        case .predictiveText: "Predictive text"
        case .shortcuts: "Shortcuts"
        case .emojiSuggestions: "Emoji suggestions"
        case .smartPunctuation: "Smart punctuation"
        case .slideToType: "Slide to type"
        case .characterPreview: "Character preview"
        case .returnSelection: "Hold Return or Send to select text"
        case .periodShortcut: "Double-space period"
        case .sounds: "Sounds"
        case .haptics: "Haptic feedback"
        }
    }
    /// Return keeps its normal action until the user opts into selection.
    var appleDefault: Bool { self != .haptics && self != .returnSelection }
    var isOn: Bool { KeyboardPreferences.store?.object(forKey: key) as? Bool ?? appleDefault }
}

extension KeyHapticStrength {
    static let key = "keyboard.hapticStrength"
    static var current: Self {
        get { KeyboardPreferences.store?.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .light }
        set { KeyboardPreferences.store?.set(newValue.rawValue, forKey: key) }
    }
}

enum KeyboardPreferences {
    /// Opened once per process: the keyboard reads it many times each time it appears.
    /// UserDefaults is thread-safe, which Swift cannot see.
    nonisolated(unsafe) static let store: UserDefaults? = SharedContainer.identifier.flatMap(UserDefaults.init(suiteName:))
    private static let readyKey = "keyboard.ready"
    /// Whether the keyboard has run with Full Access, which it needs to reach this shared store.
    static var keyboardReady: Bool { store?.bool(forKey: readyKey) ?? false }
    private static let shownKey = "keyboard.shown"
    /// When the keyboard last appeared with Full Access, so setup can tell it was switched to.
    static var keyboardShown: Date? { store?.object(forKey: shownKey) as? Date }
    static func markKeyboardReady() {
        if store?.bool(forKey: readyKey) != true { store?.set(true, forKey: readyKey) }
        store?.set(Date(), forKey: shownKey)
    }
    #if DEBUG
    static func forgetKeyboard() {
        store?.removeObject(forKey: readyKey)
        store?.removeObject(forKey: shownKey)
    }
    #endif
    /// Where the keyboard's dictation is, for setup's coaching beside the keyboard: nil while none
    /// is in progress. Written by the keyboard as it changes.
    enum DictationStage: String { case recording, processing }
    private static let stageKey = "keyboard.dictationStage"
    static var dictationStage: DictationStage? {
        get { store?.string(forKey: stageKey).flatMap(DictationStage.init) }
        set { if dictationStage != newValue { store?.set(newValue?.rawValue, forKey: stageKey) } }
    }

    /// The History entry of the dictation the keyboard last put in, so setup knows its text was
    /// dictated, not typed.
    private static let insertedKey = "keyboard.insertedDictation"
    static var insertedDictation: UUID? {
        get { store?.string(forKey: insertedKey).flatMap(UUID.init) }
        set { store?.set(newValue?.uuidString, forKey: insertedKey) }
    }

    /// Completed dictations delivered by the keyboard, kept in the App Group so pruning, deletes,
    /// and sync do not affect the rating prompt threshold.
    private static let completedDictationsKey = "dictation.completedCount"
    static var completedDictations: Int { store?.integer(forKey: completedDictationsKey) ?? 0 }
    static func recordCompletedDictation() {
        guard let store else { return }
        store.set(store.integer(forKey: completedDictationsKey) + 1, forKey: completedDictationsKey)
    }

    /// When the keyboard last said its dictation stage still holds: about once a second while it
    /// is on screen. A stage much older was left by a keyboard that is gone, such as one iOS ended.
    private static let stageSeenKey = "keyboard.dictationStageSeen"
    static var dictationStageSeen: Date? {
        get { store?.object(forKey: stageSeenKey) as? Date }
        set { store?.set(newValue, forKey: stageSeenKey) }
    }

    /// The keyboard's dictation stage, while the keyboard is still there to finish it.
    static var liveDictationStage: DictationStage? {
        guard let stage = dictationStage, let seen = dictationStageSeen, Date().timeIntervalSince(seen) < 3 else { return nil }
        return stage
    }

    /// Why the Dictation Screen last said this device took over from the Connected Computer, since the
    /// computer last did a dictation's work (`ComputerTakeover`). Kept here, as iOS makes the
    /// keyboard's process again often.
    private static let takeoverKey = "keyboard.computerTakeoverSaid"
    static var computerTakeoverSaid: ComputerTakeover.Reason? {
        get { store?.string(forKey: takeoverKey).flatMap(ComputerTakeover.Reason.init(rawValue:)) }
        set { store?.set(newValue?.rawValue, forKey: takeoverKey) }
    }

    /// When a tap on Talk last came to nothing: it could not dictate, or the dictation ended with a
    /// message. Setup offers a way past its first dictation after one.
    private static let talkFailedKey = "keyboard.talkFailedAt"
    static var talkFailedAt: Date? {
        get { store?.object(forKey: talkFailedKey) as? Date }
        set { store?.set(newValue, forKey: talkFailedKey) }
    }

    /// A writing format the keyboard's dictations use in place of the chosen one, without saving
    /// it: setup's email try sets it for one sentence. It lapses after ten minutes, so one left
    /// behind by a setup that stopped half way never sticks.
    private static let formatKey = "dictation.formatOverride"
    private static let formatUntilKey = "dictation.formatOverrideUntil"
    static var formatOverride: WritingFormat? {
        get {
            guard let until = store?.object(forKey: formatUntilKey) as? Date, until > Date() else { return nil }
            return store?.string(forKey: formatKey).flatMap(WritingFormat.init)
        }
        set {
            store?.set(newValue?.rawValue, forKey: formatKey)
            store?.set(newValue == nil ? nil : Date().addingTimeInterval(600), forKey: formatUntilKey)
        }
    }

    /// Whether the keyboard is turned on in Settings, from the system's list of enabled keyboards.
    /// Says nothing about Full Access, which only the keyboard itself can report.
    static var keyboardAdded: Bool {
        guard let app = Bundle.main.bundleIdentifier else { return false }
        return UserDefaults.standard.stringArray(forKey: "AppleKeyboards")?.contains("\(app).keyboard") == true
    }

    /// Settings › Dictation › Auto-send, off by default: Return is pressed after every dictation,
    /// in a field whose Return key sends.
    static let autoSendKey = "dictation.autoSend"
    static var autoSend: Bool { store?.bool(forKey: autoSendKey) ?? false }

    /// Settings › Keyboard › Labs › Smart context autocorrect (whole-line typing model), off by default.
    static let wholeLineTypingEnabledKey = "labs.wholeLineTyping"
    static var wholeLineTypingEnabled: Bool {
        get { store?.bool(forKey: wholeLineTypingEnabledKey) ?? false }
        set { store?.set(newValue, forKey: wholeLineTypingEnabledKey) }
    }

    /// App Group 7-day crash-guard marker written while the keyboard loads the whole-line typing model.
    static let wholeLineTypingLoadingKey = "labs.wholeLineTyping.loading"
    /// Persisted when the user explicitly removes the whole-line typing model.
    static let wholeLineTypingRemovedKey = "labs.wholeLineTyping.removed"
}

/// Settings › Keyboard › Labs › Adaptive touch. In the App Group so the app and the
/// keyboard both see the switch and the reset; what the keyboard learned stays in its own container.
enum AdaptiveTouchSettings {
    // A new key enables Adaptive touch for everyone once, when dynamic hit targets ship.
    static let enabledKey = "adaptiveTouch.enabled"
    static let enabledByDefault = true
    private static let resetKey = "adaptiveTouch.resetAt"
    private static let tapsKey = "adaptiveTouch.summary.taps"
    private static let activeKey = "adaptiveTouch.summary.active"

    static var isEnabled: Bool {
        KeyboardPreferences.store?.object(forKey: enabledKey) as? Bool ?? enabledByDefault
    }

    /// When Reset touch learning last ran: a keyboard holding older averages drops them.
    static var resetAt: TimeInterval { KeyboardPreferences.store?.double(forKey: resetKey) ?? 0 }

    /// What the keyboard last reported, for Settings: the most taps learned on one keyboard, and
    /// whether personal centres are in use. Counts only.
    static var summary: (taps: Int, active: Bool)? {
        get {
            guard let store = KeyboardPreferences.store, store.object(forKey: tapsKey) != nil else { return nil }
            return (store.integer(forKey: tapsKey), store.bool(forKey: activeKey))
        }
        set {
            if let newValue {
                KeyboardPreferences.store?.set(newValue.taps, forKey: tapsKey)
                KeyboardPreferences.store?.set(newValue.active, forKey: activeKey)
            } else {
                KeyboardPreferences.store?.removeObject(forKey: tapsKey)
                KeyboardPreferences.store?.removeObject(forKey: activeKey)
            }
        }
    }

    /// Reset touch learning: every keyboard forgets what it learned, at once if it is running.
    static func requestReset() {
        KeyboardPreferences.store?.set(max(Date().timeIntervalSince1970, resetAt + 0.001), forKey: resetKey)
        summary = nil
    }

    /// What Settings says under the switch: without Full Access the keyboard keeps what it
    /// learns only until it closes.
    static var status: String {
        guard KeyboardPreferences.keyboardReady else { return "Session only" }
        guard let summary else { return "Learning 0 of \(AdaptiveTouchModel.activeTaps)" }
        return summary.active ? "Active" : "Learning \(min(summary.taps, AdaptiveTouchModel.activeTaps)) of \(AdaptiveTouchModel.activeTaps)"
    }
}

/// The microphone dictation uses, chosen in Settings and applied at each Talk. It lives in the App
/// Group, which the keyboard reads. The device's own is the default; a headset only when chosen.
enum MicrophonePreference: String, CaseIterable {
    /// Always the device's own microphone, so AirPods keep playing at full quality.
    case builtIn
    /// A connected headset, such as AirPods, otherwise the device's own microphone. Saved as
    /// "automatic", its name before the device's own became the default.
    case headset = "automatic"
    static let key = "dictation.microphone"
    static var current: Self {
        get { KeyboardPreferences.store?.string(forKey: key).flatMap(Self.init) ?? .builtIn }
        set { KeyboardPreferences.store?.set(newValue.rawValue, forKey: key) }
    }

    @MainActor var title: String {
        switch self {
        case .builtIn: "\(UIDevice.current.model) Microphone"
        case .headset: "Headset"
        }
    }
}

/// Settings › Dictation › Keep recordings, as on the desktop: 3 days unless changed. In the App
/// Group, as the keyboard removes recordings past it too.
extension RecordingRetention {
    static let key = "dictation.recordingRetention"
    static var current: Self {
        get { KeyboardPreferences.store?.string(forKey: key).flatMap(Self.init) ?? .standard }
        set { KeyboardPreferences.store?.set(newValue.rawValue, forKey: key) }
    }

    /// The desktop's wording.
    var title: String {
        switch self {
        case .oneDay: "1 day"
        case .threeDays: "3 days"
        case .sevenDays: "7 days"
        case .thirtyDays: "30 days"
        }
    }
}

extension DictationRecordings {
    /// `Recordings` in the App Group, where the keyboard records and TalkMate re-transcribes. Nil
    /// without the App Group.
    static var shared: DictationRecordings? {
        (try? SharedContainer.root()).map { DictationRecordings(directory: $0.appendingPathComponent("Recordings", isDirectory: true)) }
    }
}

/// What the keyboard opens TalkMate at:`talkmate://setup/<step>` or `talkmate://settings/paste`.
enum SetupLink: String {
    case speechModel = "speech-model", microphone, fullAccess = "full-access", pasteSettings = "paste"

    // Each development keyboard opens only its own app.
    private static var scheme: String {
        Bundle.main.object(forInfoDictionaryKey: "TalkMateURLScheme") as? String ?? "talkmate"
    }

    var url: URL {
        switch self {
        case .pasteSettings: URL(string: "\(Self.scheme)://settings/paste")!
        case .speechModel, .microphone, .fullAccess: URL(string: "\(Self.scheme)://setup/\(rawValue)")!
        }
    }

    init?(url: URL) {
        guard url.scheme == Self.scheme else { return nil }
        if url.host == "settings", url.lastPathComponent == "paste" {
            self = .pasteSettings
            return
        }
        guard url.host == "setup" else { return nil }
        self.init(rawValue: url.lastPathComponent)
    }
}

/// Why Talk cannot dictate. Only the setup ones open TalkMate, at their step; for the others a tap
/// on Talk tries again in the keyboard.
enum DictationBlocker: Equatable {
    case fullAccess, speechModel, microphone, memory, failed, storage, stopped

    /// What the Keyboard Bar says. The wording is the owner's.
    @MainActor var message: String {
        switch self {
        case .fullAccess: "Turn on Full Access to dictate"
        case .speechModel: "Download the speech model in TalkMate"
        case .microphone: "Allow the microphone in TalkMate"
        case .memory: "Not enough memory - Please close other apps and try again"
        case .failed: "Something went wrong. Try again."
        case .storage: "\(UIDevice.current.model) storage is almost full - Please free up some space and try again"
        case .stopped: "Dictation stopped - Please close other apps and try again"
        }
    }

    /// Where in TalkMate it is set up, for the setup ones.
    var setup: SetupLink? {
        switch self {
        case .fullAccess: .fullAccess
        case .speechModel: .speechModel
        case .microphone: .microphone
        case .memory, .failed, .storage, .stopped: nil
        }
    }
}

enum SharedContainer {
    static var identifier: String? {
        (Bundle.main.object(forInfoDictionaryKey: "TalkMateAppGroup") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
    static func root() throws -> URL {
        guard let identifier,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) else {
            throw StorageError.unavailable
        }
        return container
    }
    static func open() throws -> TransportStore {
        try open(at: root())
    }

    // Keep the counters in the same protected, backup-excluded folder as History.
    static func usage() throws -> CloudUsageStore {
        let container = try (try? root()) ?? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
        return try CloudUsageStore(url: directory(at: container).appendingPathComponent("usage.sqlite"))
    }

    static func record(_ request: CloudUsage?) {
        guard let request else { return }
        // A storage failure must never trigger a second paid call or lose the user's text.
        try? usage().append(request)
    }

    private static func directory(at container: URL) throws -> URL {
        var directory = container.appendingPathComponent("Dictation", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.complete])
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try directory.setResourceValues(attributes)
        return directory
    }

    static func open(at container: URL) throws -> TransportStore {
        let url = try directory(at: container).appendingPathComponent("transport.sqlite")
        let store = try TransportStore(url: url)
        for path in [url.path, url.path + "-wal", url.path + "-shm"] where FileManager.default.fileExists(atPath: path) {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: path)
        }
        return store
    }
}

/// The models the keyboard found it can run, as it reports them to TalkMate.
struct KeyboardModels: Equatable {
    var speech: Set<SpeechModel>
    var cleanup: Set<CleanupModel>
}

/// What the keyboard needs to dictate by itself, while TalkMate is not running: the models, in the
/// App Group where it can read them, and what TalkMate knows about them. TalkMate writes these;
/// the keyboard reads them.
enum SharedModels {
    private static let speechKey = "dictation.speechModel"
    private static let cleanupKey = "dictation.cleanupModel"
    private static let microphoneKey = "dictation.microphoneAllowed"

    /// `Models` in the App Group.
    static func root() throws -> URL { try SharedContainer.root().appendingPathComponent("Models", isDirectory: true) }

    /// Root folder for the whole-line typing model (`Models` in the App Group, or Application Support
    /// in unsigned simulator builds where the App Group container is unavailable).
    static var typingLMModelsRoot: URL {
        (try? root())
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Models", isDirectory: true)
    }

    /// Installed folder for the whole-line typing model (`Models/typing-lm-v1/`).
    static var typingLMDirectory: URL {
        TypingLMModelStore.directory(in: typingLMModelsRoot)
    }

    /// `Models` in the App Group, after moving there what an earlier TalkMate installed, or was
    /// still downloading, in its own `support` folder, which the keyboard cannot read. The move is
    /// a rename, so nothing is copied or downloaded again.
    static func adopt(from support: URL) throws -> URL {
        let shared = try root()
        let fm = FileManager.default
        func move(_ name: String) throws {
            let old = support.appendingPathComponent(name)
            let new = shared.deletingLastPathComponent().appendingPathComponent(name)
            if fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) { try fm.moveItem(at: old, to: new) }
        }
        // Models that cannot move stay in use where they are. A download that cannot move starts again.
        try move("Models")
        try? move("Models.download")
        return shared
    }

    /// The installed speech model dictation uses, and the installed cleanup model cleanup runs
    /// with. Nil while that model is not in the App Group.
    static var speech: SpeechModel? {
        get { KeyboardPreferences.store?.string(forKey: speechKey).flatMap(SpeechModel.init) }
        set { KeyboardPreferences.store?.set(newValue?.rawValue, forKey: speechKey) }
    }
    static var cleanup: CleanupModel? {
        get { KeyboardPreferences.store?.string(forKey: cleanupKey).flatMap(CleanupModel.init) }
        set { KeyboardPreferences.store?.set(newValue?.rawValue, forKey: cleanupKey) }
    }

    /// The speech and cleanup models the keyboard found it can run, from the memory iOS gives it,
    /// which only the keyboard can measure. Nil until the keyboard has run under the current
    /// memory budgets (`keyboardModelsVersion`). TalkMate watches `keyboardModelsKey`, so it has
    /// no dots, which KVO cannot follow.
    static let keyboardModelsKey = "keyboardModels"
    private static let keyboardModelsVersionKey = "keyboardModelsVersion"
    /// Raised whenever the models or their memory budgets change, so a stale pre-update report from
    /// an earlier keyboard build cannot hide or downgrade newly unlocked models before the
    /// updated keyboard runs once.
    private static let keyboardModelsVersion = 3
    static var keyboardModels: KeyboardModels? {
        get {
            guard KeyboardPreferences.store?.integer(forKey: keyboardModelsVersionKey) == keyboardModelsVersion else { return nil }
            return (KeyboardPreferences.store?.stringArray(forKey: keyboardModelsKey)).map {
                KeyboardModels(speech: Set($0.compactMap(SpeechModel.init)), cleanup: Set($0.compactMap(CleanupModel.init)))
            }
        }
        set {
            let names = newValue.map { $0.speech.map(\.rawValue) + $0.cleanup.map(\.rawValue) }
            KeyboardPreferences.store?.set(newValue == nil ? 0 : keyboardModelsVersion, forKey: keyboardModelsVersionKey)
            KeyboardPreferences.store?.set(names?.sorted(), forKey: keyboardModelsKey)
        }
    }

    /// Whether the iPhone has too little free storage for iOS to prepare the speech model for the
    /// Neural Engine, and to keep it prepared. Loading it then takes minutes, and more memory than
    /// the keyboard has. This counts storage that is free now: iOS does not clear space for that work.
    static var storageLow: Bool {
        guard let root = try? SharedContainer.root(),
              let free = try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity else { return false }
        return free < 2 * 1024 * 1024 * 1024
    }

    /// Whether TalkMate may use the microphone. The keyboard records under that permission and
    /// cannot ask for it.
    static var microphoneAllowed: Bool {
        get { KeyboardPreferences.store?.bool(forKey: microphoneKey) ?? false }
        set { if microphoneAllowed != newValue { KeyboardPreferences.store?.set(newValue, forKey: microphoneKey) } }
    }
}

/// The signed model list in the App Group (`SignedList`): TalkMate downloads and saves it, and
/// both TalkMate and the keyboard put it in use from here. Without one, or with one that fails its
/// check, the built-in cloud models, cleanup instructions and keyboard look stay.
enum SignedListStore {
    private static let lock = NSLock()
    /// The saved file as last read, so an unchanged file is not checked again.
    private nonisolated(unsafe) static var read: Date?

    /// Beside the models, readable while the device is locked, as a keyboard may be used then.
    private static func url() throws -> URL {
        try SharedContainer.root().appendingPathComponent("Lists", isDirectory: true).appendingPathComponent("model-list.json")
    }

    /// The saved list, its signature checked again. Nil without one that passes.
    static func saved() -> SignedList? {
        guard let url = try? url(), let data = contents(url) else { return nil }
        return SignedList(saved: data)
    }

    /// The file, unless it is larger than a saved list can be.
    private static func contents(_ url: URL) -> Data? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= SignedList.largestSaved else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Puts the saved list in use when the file changed since it was last read. A dictation
    /// calls this as it starts (`PersonalAPI.choice`), so it only looks at the file's date.
    static func useSaved() {
        guard let url = try? url(),
              let changed = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return }
        lock.lock()
        defer { lock.unlock() }
        guard changed != read else { return }
        read = changed
        guard let data = contents(url), let list = SignedList(saved: data) else { return }
        CloudModels.use(list)
        let day = list.keyboardLook.flatMap(KeyboardLook.day(ofRemote:)) ?? ""
        if KeyboardPreferences.store?.string(forKey: lookDayKey) != day { KeyboardPreferences.store?.set(day, forKey: lookDayKey) }
    }

    /// The day the saved list's keyboard look was made, as `2026-12-23`; empty without one.
    private static let lookDayKey = "signedList.keyboardLookDay"

    /// The keyboard's look in the saved list, as JSON, the list's signature checked again. Nil
    /// unless it is newer than the look TalkMate was built with. The keyboard asks once as it
    /// starts, where every millisecond shows, so without a newer look it costs one read of the
    /// day `useSaved` keeps. The day only saves the check: a look is never used without it.
    static func savedKeyboardLook() -> String? {
        guard let day = KeyboardPreferences.store?.string(forKey: lookDayKey), day > KeyboardLook.builtIn.updated else { return nil }
        return saved()?.keyboardLook
    }

    /// Keeps `list` in place of the saved one, and puts it in use here.
    static func save(_ list: SignedList) throws {
        let url = try url()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        try list.saved.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        useSaved()
    }
}

#if DEBUG
import ObjectiveC

/// Development-only investigation of iOS app return. No private selectors enter release builds.
@MainActor
enum PrototypeAppNavigation {
    @available(iOSApplicationExtension, unavailable)
    static func open(_ bundleID: String) -> Bool {
        guard UIApplication.shared.applicationState == .active, validBundleID(bundleID),
              bundleID != Bundle.main.bundleIdentifier,
              let workspaceClass = NSClassFromString("LSApplicationWorkspace"),
              let factory = class_getClassMethod(workspaceClass, NSSelectorFromString("defaultWorkspace")),
              method_getNumberOfArguments(factory) == 2, returnsObject(factory) else { return false }
        typealias Factory = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        let makeWorkspace = unsafeBitCast(method_getImplementation(factory), to: Factory.self)
        guard let workspace = makeWorkspace(workspaceClass, NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject else { return false }
        let selector = NSSelectorFromString("openApplicationWithBundleID:")
        guard let method = class_getInstanceMethod(type(of: workspace), selector),
              method_getNumberOfArguments(method) == 3 else { return false }
        let returnType = method_copyReturnType(method)
        defer { free(returnType) }
        guard let argumentType = method_copyArgumentType(method, 2) else { return false }
        defer { free(argumentType) }
        guard ["B", "c"].contains(String(cString: returnType)),
              String(cString: argumentType).hasPrefix("@") else { return false }
        typealias Open = @convention(c) (NSObject, Selector, NSString) -> Bool
        let open = unsafeBitCast(method_getImplementation(method), to: Open.self)
        return open(workspace, selector, bundleID as NSString)
    }

    private static func validBundleID(_ value: String) -> Bool {
        value.count < 256 && value.contains(".") && value.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_" )).contains($0)
        }
    }

    private static func returnsObject(_ method: Method) -> Bool {
        let type = method_copyReturnType(method)
        defer { free(type) }
        return String(cString: type).hasPrefix("@")
    }
}
#endif

extension UserDefaults {
    /// The keyboard's report of the models it can run, for TalkMate to watch as it changes.
    @objc dynamic var keyboardModels: [String]? { stringArray(forKey: SharedModels.keyboardModelsKey) }
}

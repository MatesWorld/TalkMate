import Foundation
#if os(iOS)
import QuartzCore
import UIKit
import UniformTypeIdentifiers
#endif

/// What the Keyboard Bar offers from the clipboard or iOS's one-time-code AutoFill.
/// Deciding to offer reads only pasteboard metadata (`changeCount`, `hasStrings`, `hasURLs`,
/// and item types), never its contents.
public enum KeyboardClipboardOffer: Equatable, Sendable {
    /// Something pasteable was copied recently, hasn't been pasted from the keyboard yet, and the
    /// field is empty.
    case paste
    /// An empty field that expects a one-time code with Apple's keyboard enabled: paste a copied
    /// code, or switch to Apple's keyboard so iOS can offer a code from Messages or Mail.
    case code(canPaste: Bool, opensList: Bool = false)

    public var showsCodeFromMessages: Bool {
        if case .code = self { return true }
        return false
    }

    /// Whether the Code from Messages button opens iOS's keyboard list rather than switching
    /// straight to the next keyboard; nil when no Code button is shown.
    public var opensList: Bool? {
        switch self {
        case .code(_, let list): list
        case .paste: nil
        }
    }

    public var canPaste: Bool {
        switch self {
        case .code(let paste, _): paste
        case .paste: true
        }
    }
}

/// Platform-independent content-type signal for one-time-code detection.
public enum KeyboardContentKind: Equatable, Sendable {
    case other
    case oneTimeCode
}

/// Platform-independent autocorrection trait signal for the chat-box false-positive guard.
public enum KeyboardAutocorrectionMode: Equatable, Sendable {
    case `default`
    case no
    case yes
}

/// Metadata-only snapshot of a pasteboard. Never holds text contents.
public struct KeyboardPasteboardSnapshot: Equatable, Sendable {
    public var changeCount: Int
    public var hasStrings: Bool
    public var hasURLs: Bool
    public var types: [String]

    public init(changeCount: Int, hasStrings: Bool, hasURLs: Bool, types: [String]) {
        self.changeCount = changeCount
        self.hasStrings = hasStrings
        self.hasURLs = hasURLs
        self.types = types
    }

    /// Whether the pasteboard holds text or a URL that is neither a file URL nor a password
    /// manager's secret/transient copy.
    public var holdsPasteableText: Bool {
        guard hasStrings || hasURLs else { return false }
        let typeSet = Set(types)
        guard !typeSet.contains(KeyboardClipboardTracker.fileURLType),
              typeSet.isDisjoint(with: KeyboardClipboardTracker.secretTypes) else { return false }
        return true
    }
}

/// What the paste guide can do without reading clipboard contents.
public enum PasteSetupAction: Equatable, Sendable {
    case copyFirst, request, openSettings
}

public enum KeyboardClipboardNotice: Equatable, Sendable {
    case prompted, refused

    public var message: String {
        switch self {
        case .prompted: "Stop these prompts:\nAllow Paste in Settings"
        case .refused: "In Settings, set\nPaste from Other Apps to Allow."
        }
    }

    public var announcement: String {
        switch self {
        case .prompted: "To paste without being asked, go to Settings, Apps, TalkMate, Paste from Other Apps, and choose Allow."
        case .refused: "Paste was blocked. Go to Settings, Apps, TalkMate, Paste from Other Apps, and choose Allow."
        }
    }
}

/// Inspects active input modes to choose whether Code from Messages switches directly to the next
/// keyboard or opens iOS's keyboard list.
public enum KeyboardInputModes {
    public struct Mode: Equatable, Sendable {
        public var primaryLanguage: String?
        public var className: String

        public init(primaryLanguage: String?, className: String) {
            self.primaryLanguage = primaryLanguage
            self.className = className
        }
    }

    /// How Code from Messages reaches Apple's keyboard.
    public enum Route: Equatable, Sendable {
        /// Switching to the next keyboard always lands on Apple's.
        case next
        /// Switching could land on Emoji or another third-party keyboard: open iOS's keyboard list.
        case list
    }

    /// Apple's own keyboard for a language: not Emoji or dictation, and not an extension.
    public static func hasAppleKeyboard(_ modes: [Mode]) -> Bool {
        modes.contains { mode in
            !["emoji", "dictation"].contains(mode.primaryLanguage) && !mode.className.contains("Extension")
        }
    }

    /// Nil without Apple's keyboard. Next keyboard is always Apple's on a number pad, and elsewhere
    /// only when Emoji and other third-party keyboards are off.
    public static func route(_ modes: [Mode], numberPad: Bool) -> Route? {
        guard hasAppleKeyboard(modes) else { return nil }
        if numberPad { return .next }
        let onlyApple = !modes.contains { $0.primaryLanguage == "emoji" }
            && modes.filter { $0.className.contains("Extension") }.count <= 1
        return onlyApple ? .next : .list
    }

    #if os(iOS)
    @MainActor
    public static func hasAppleKeyboard(_ modes: [UITextInputMode] = UITextInputMode.activeInputModes) -> Bool {
        hasAppleKeyboard(modes.map { Mode(primaryLanguage: $0.primaryLanguage, className: NSStringFromClass(type(of: $0))) })
    }

    @MainActor
    public static func route(numberPad: Bool, _ modes: [UITextInputMode] = UITextInputMode.activeInputModes) -> Route? {
        route(modes.map { Mode(primaryLanguage: $0.primaryLanguage, className: NSStringFromClass(type(of: $0))) }, numberPad: numberPad)
    }
    #endif
}

/// Tracks fresh copies, pasted/owned change counts, and Allow Paste prompt hints in `UserDefaults`.
public struct KeyboardClipboardTracker {
    /// A copy stays fresh for proactive Paste for three minutes after the keyboard first notices it.
    public static let freshness: TimeInterval = 3 * 60
    /// A read that took at least this long waited for the user to answer iOS's Allow Paste prompt.
    public static let askedReadDuration: TimeInterval = 0.3
    /// How many prompted pastes show the Allow Paste notice; a refused read always shows it.
    public static let allowPasteHintLimit = 3
    /// Clipboard types password managers attach to concealed or short-lived copies.
    public static let secretTypes: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "com.agilebits.onepassword",
    ]
    /// File URL UTI (`UTType.fileURL.identifier`): copied files carry a file URL that `hasStrings`
    /// counts, and pasting would type the file path.
    public static let fileURLType = "public.file-url"

    private enum Key {
        static let seenChange = "keyboard.clipboard.seenChange"
        static let seenAt = "keyboard.clipboard.seenAt"
        static let usedChange = "keyboard.clipboard.usedChange"
        static let ownedChange = "keyboard.clipboard.ownedChange"
        static let allowPasteHints = "keyboard.clipboard.allowPasteHints"
        static let allowPastePrompted = "keyboard.clipboard.allowPastePrompted"
        static let pasteSetupChange = "keyboard.clipboard.pasteSetupChange"
        static let pasteRequested = "keyboard.clipboard.pasteRequested"
    }

    private let defaults: UserDefaults?

    public init(defaults: UserDefaults?) {
        self.defaults = defaults
    }

    /// Only in an empty field: offers Code from Messages (without requiring Full Access) and/or
    /// proactive Paste (requiring Full Access and a fresh, non-secret, non-file copy).
    public func offer(
        contentKind: KeyboardContentKind,
        inputType: KeyboardInputType?,
        autocorrection: KeyboardAutocorrectionMode,
        fieldIsEmpty: Bool,
        hasFullAccess: Bool,
        canSwitchKeyboard: Bool = true,
        appleKeyboardRoute: (_ numberPad: Bool) -> KeyboardInputModes.Route?,
        pasteboard: KeyboardPasteboardSnapshot?,
        now: Date = Date()
    ) -> KeyboardClipboardOffer? {
        guard fieldIsEmpty else { return nil }
        let fresh = hasFullAccess && pasteboard.map { hasFreshCopy(pasteboard: $0, now: now) } == true
        if Self.expectsCode(contentKind: contentKind, inputType: inputType, autocorrection: autocorrection),
           let route = appleKeyboardRoute(Self.isNumberPad(inputType)) {
            return .code(canPaste: fresh, opensList: route == .list || !canSwitchKeyboard)
        }
        return fresh ? .paste : nil
    }

    /// A `.oneTimeCode` field with a number pad, or with autocorrection explicitly set (WebKit
    /// sets it for `autocomplete="one-time-code"`). Some chat apps (e.g. ChatGPT) tag their
    /// message box `.oneTimeCode` with `.default` keyboardType and `.default` autocorrection:
    /// those keep normal suggestions instead of Code from Messages.
    public static func expectsCode(
        contentKind: KeyboardContentKind,
        inputType: KeyboardInputType?,
        autocorrection: KeyboardAutocorrectionMode
    ) -> Bool {
        guard contentKind == .oneTimeCode else { return false }
        if isNumberPad(inputType) || inputType == .numbersAndPunctuation { return true }
        return autocorrection == .yes || autocorrection == .no
    }

    public static func isNumberPad(_ inputType: KeyboardInputType?) -> Bool {
        [.numberPad, .asciiCapableNumberPad, .decimalPad, .phonePad].contains(inputType)
    }

    /// Older builds recorded only onboarding and keyboard prompts. Even a cleared prompt
    /// flag means a cross-app paste was attempted, so the setting can be opened directly.
    public func pasteSetupAction(requested: Bool, snapshot: @autoclosure () -> KeyboardPasteboardSnapshot) -> PasteSetupAction {
        if requested || defaults?.bool(forKey: Key.pasteRequested) == true ||
            defaults?.object(forKey: Key.allowPastePrompted) != nil { return .openSettings }
        let copy = snapshot()
        guard copy.hasStrings, copy.holdsPasteableText, !isOwnedCopy(changeCount: copy.changeCount) else { return .copyFirst }
        return .request
    }

    /// A refused request also reveals the setting. Never store the value that was read.
    func recordPasteRequest(changeCount: Int) {
        guard !isOwnedCopy(changeCount: changeCount), defaults?.bool(forKey: Key.pasteRequested) != true else { return }
        defaults?.set(true, forKey: Key.pasteRequested)
    }

    /// Whether the keyboard has seen iOS prompt or refuse a cross-app paste and has not yet seen a
    /// silent cross-app paste since.
    public var needsAllowPasteSetting: Bool {
        defaults?.bool(forKey: Key.allowPastePrompted) ?? false
    }

    /// Whether the keyboard's last cross-app paste went through without iOS asking. False until one has.
    public var pastesWithoutAsking: Bool {
        (defaults?.object(forKey: Key.allowPastePrompted) as? Bool) == false
    }

    /// Going to Settings is not proof that the user chose Allow. Try the next
    /// eligible copy once. Only a successful silent read enables further checks.
    public func beganPasteSetup(changeCount: Int) {
        defaults?.set(changeCount, forKey: Key.pasteSetupChange)
    }

    public func mayReadSharedCopy(_ snapshot: @autoclosure () -> KeyboardPasteboardSnapshot) -> Bool {
        guard let defaults else { return false }
        if pastesWithoutAsking { return true }
        guard let previous = defaults.object(forKey: Key.pasteSetupChange) as? Int else { return false }
        let copy = snapshot()
        guard copy.changeCount != previous, copy.holdsPasteableText, !isOwnedCopy(changeCount: copy.changeCount) else { return false }
        defaults.removeObject(forKey: Key.pasteSetupChange)
        return true
    }

    /// After a Paste tap's read: whether to show the Allow Paste notice. A refused read always
    /// shows it; a slow read (>= 0.3 s) shows it up to `allowPasteHintLimit` times.
    public func shouldPointToAllowPaste(readDuration: TimeInterval, refused: Bool) -> Bool {
        defaults?.removeObject(forKey: Key.pasteSetupChange)
        if refused {
            defaults?.set(true, forKey: Key.allowPastePrompted)
            return true
        }
        guard readDuration >= Self.askedReadDuration else { return false }
        defaults?.set(true, forKey: Key.allowPastePrompted)
        let shown = defaults?.integer(forKey: Key.allowPasteHints) ?? 0
        guard shown < Self.allowPasteHintLimit else { return false }
        defaults?.set(shown + 1, forKey: Key.allowPasteHints)
        return true
    }

    /// Records a copy written by TalkMate itself so a later fast paste of our own copy does not
    /// clear `needsAllowPasteSetting`.
    public func markOwnedCopy(changeCount: Int) {
        defaults?.set(changeCount, forKey: Key.ownedChange)
    }

    public func isOwnedCopy(changeCount: Int) -> Bool {
        guard let owned = defaults?.object(forKey: Key.ownedChange) as? Int else { return false }
        return owned == changeCount
    }

    /// A fast paste without prompting: if the copy came from another app (not owned by TalkMate),
    /// Paste from Other Apps is Allow, so clear the prompted state and reset the hint counter.
    public func recordSilentPaste(changeCount: Int) {
        guard let defaults else { return }
        if isOwnedCopy(changeCount: changeCount) { return }
        defaults.removeObject(forKey: Key.pasteSetupChange)
        defaults.set(false, forKey: Key.allowPastePrompted)
        defaults.set(0, forKey: Key.allowPasteHints)
    }

    public func markPasted(changeCount: Int) {
        defaults?.set(changeCount, forKey: Key.usedChange)
    }

    /// Whether `pasteboard` holds a fresh, pasteable copy that has not already been pasted.
    public func hasFreshCopy(pasteboard: KeyboardPasteboardSnapshot, now: Date = Date()) -> Bool {
        let change = pasteboard.changeCount
        if let defaults,
           defaults.object(forKey: Key.usedChange) != nil,
           defaults.integer(forKey: Key.usedChange) == change {
            return false
        }
        guard pasteboard.holdsPasteableText else { return false }
        guard let defaults else { return true }
        if defaults.object(forKey: Key.seenChange) == nil || defaults.integer(forKey: Key.seenChange) != change {
            defaults.set(change, forKey: Key.seenChange)
            defaults.set(now.timeIntervalSince1970, forKey: Key.seenAt)
            return true
        }
        return now.timeIntervalSince1970 - defaults.double(forKey: Key.seenAt) < Self.freshness
    }
}

#if os(iOS)
public extension KeyboardClipboardTracker {
    @MainActor private static var generalCache: (changeCount: Int, snapshot: KeyboardPasteboardSnapshot, checkedAt: TimeInterval)?

    /// Metadata-only inspection of `pasteboard`. Never reads `.string` or `.url`.
    @MainActor
    static func snapshot(of pasteboard: UIPasteboard = .general, bypassCache: Bool = false) -> KeyboardPasteboardSnapshot {
        if pasteboard === UIPasteboard.general {
            let now = CACurrentMediaTime()
            if !bypassCache, let cached = generalCache, now - cached.checkedAt < 0.5 {
                return cached.snapshot
            }
            let currentChange = pasteboard.changeCount
            if !bypassCache, let cached = generalCache, cached.changeCount == currentChange {
                generalCache = (currentChange, cached.snapshot, now)
                return cached.snapshot
            }
            let snap = KeyboardPasteboardSnapshot(
                changeCount: currentChange,
                hasStrings: pasteboard.hasStrings,
                hasURLs: pasteboard.hasURLs,
                types: pasteboard.types
            )
            generalCache = (currentChange, snap, now)
            return snap
        }
        return KeyboardPasteboardSnapshot(
            changeCount: pasteboard.changeCount,
            hasStrings: pasteboard.hasStrings,
            hasURLs: pasteboard.hasURLs,
            types: pasteboard.types
        )
    }

    /// Explicit pastes of a pairing code or API key can include password manager text.
    /// Keep these reads separate from history and the keyboard's filtered Paste offer.
    @MainActor
    func readString(_ pasteboard: UIPasteboard = .general) -> String? {
        let changeCount = pasteboard.changeCount
        guard pasteboard.hasStrings else { return nil }
        let text = pasteboard.string
        guard pasteboard.changeCount == changeCount else { return nil }
        recordPasteRequest(changeCount: changeCount)
        return text
    }

    /// Reads the pasteboard for Paste or clipboard history: text first, else a URL string.
    /// Always inspects fresh metadata and checks that `changeCount` did not change across the read.
    @MainActor
    func read(_ pasteboard: UIPasteboard = .general, forHistory: Bool = false) -> String? {
        let snap = Self.snapshot(of: pasteboard, bypassCache: true)
        guard snap.holdsPasteableText else { return nil }
        let start = CACurrentMediaTime()
        let value: String?
        if snap.hasStrings { value = pasteboard.string }
        else { value = pasteboard.url?.absoluteString }
        guard pasteboard.changeCount == snap.changeCount else { return nil }
        recordPasteRequest(changeCount: snap.changeCount)
        if forHistory {
            defaults?.removeObject(forKey: Key.pasteSetupChange)
            if value == nil || CACurrentMediaTime() - start >= Self.askedReadDuration {
                defaults?.set(true, forKey: Key.allowPastePrompted)
            } else if !pastesWithoutAsking {
                recordSilentPaste(changeCount: snap.changeCount)
            }
        }
        return value
    }

    @MainActor
    func offer(
        textContentType: UITextContentType?,
        keyboardType: UIKeyboardType?,
        autocorrectionType: UITextAutocorrectionType?,
        fieldIsEmpty: Bool,
        hasFullAccess: Bool,
        canSwitchKeyboard: Bool = true,
        appleKeyboardRoute: (_ numberPad: Bool) -> KeyboardInputModes.Route? = { KeyboardInputModes.route(numberPad: $0) },
        pasteboard: UIPasteboard = .general,
        now: Date = Date()
    ) -> KeyboardClipboardOffer? {
        let contentKind: KeyboardContentKind = textContentType == .oneTimeCode ? .oneTimeCode : .other
        let inputType = keyboardType.map(KeyboardInputType.from)
        let autocorrection: KeyboardAutocorrectionMode = switch autocorrectionType {
        case .yes?: .yes
        case .no?: .no
        default: .default
        }
        let snap = hasFullAccess && fieldIsEmpty ? Self.snapshot(of: pasteboard) : nil
        return offer(
            contentKind: contentKind,
            inputType: inputType,
            autocorrection: autocorrection,
            fieldIsEmpty: fieldIsEmpty,
            hasFullAccess: hasFullAccess,
            canSwitchKeyboard: canSwitchKeyboard,
            appleKeyboardRoute: appleKeyboardRoute,
            pasteboard: snap,
            now: now
        )
    }

    @MainActor
    func markPasted(pasteboard: UIPasteboard = .general) {
        markPasted(changeCount: pasteboard.changeCount)
    }

    @MainActor
    func markOwnedCopy(pasteboard: UIPasteboard = .general) {
        markOwnedCopy(changeCount: pasteboard.changeCount)
    }

    @MainActor
    func recordSilentPaste(pasteboard: UIPasteboard = .general) {
        recordSilentPaste(changeCount: pasteboard.changeCount)
    }
}
#endif

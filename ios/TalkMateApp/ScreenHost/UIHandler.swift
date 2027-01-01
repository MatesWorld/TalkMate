import Foundation
import TalkMateScreenContract
import UIKit
import UniformTypeIdentifiers

/// `ui.*`, `clipboard.*`, `haptics.*` and `prefs.*`: what a screen needs from iOS that React
/// Native is not given a package for.
@MainActor
final class UIHandler {
    /// The longest text the clipboard or a preference is given.
    private static let longestText = 1_000_000

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        handlers.answer(.uiConfirmDelete) { (words: Wire.Confirmation) in
            guard !words.title.isEmpty, words.title.count <= 200, words.message.count <= 2000 else { throw BridgeError.badParams }
            return Wire.Confirmed(confirmed: await app.presenter.confirmDelete(title: words.title, message: words.message))
        }
        handlers.run(.clipboardCopy) { (copy: Wire.Copy) in
            guard copy.text.utf8.count <= Self.longestText, (copy.html?.utf8.count ?? 0) <= Self.longestText else { throw BridgeError.badParams }
            if let html = copy.html {
                UIPasteboard.general.setItems([[UTType.html.identifier: html, UTType.utf8PlainText.identifier: copy.text]])
            } else {
                UIPasteboard.general.string = copy.text
            }
            KeyboardPreferences.clipboard.markOwnedCopy()
        }
        handlers.run(.hapticsPlay) { (request: Wire.HapticRequest) in
            switch request.kind {
            case .success: UINotificationFeedbackGenerator().notificationOccurred(.success)
            case .warning: UINotificationFeedbackGenerator().notificationOccurred(.warning)
            case .error: UINotificationFeedbackGenerator().notificationOccurred(.error)
            case .selection: UISelectionFeedbackGenerator().selectionChanged()
            }
        }
        handlers.answer(.prefsGet) { (request: Wire.PrefKeys) in
            guard request.keys.count <= 64, request.keys.allSatisfy(Self.allowed) else { throw BridgeError.badParams }
            return Wire.PrefValues(values: Dictionary(request.keys.map { ($0, Self.read($0)) }) { first, _ in first })
        }
        handlers.run(.prefsSet) { (change: Wire.PrefChange) in
            guard Self.allowed(change.key), Self.fits(change.value, key: change.key) else { throw BridgeError.badParams }
            switch change.value {
            case .string(let text): UserDefaults.standard.set(text, forKey: change.key)
            // A whole number is kept as one, as `@AppStorage` keeps "usage.days".
            case .number(let number): if let whole = Int(exactly: number) { UserDefaults.standard.set(whole, forKey: change.key) } else { UserDefaults.standard.set(number, forKey: change.key) }
            case .bool(let on): UserDefaults.standard.set(on, forKey: change.key)
            case .none: UserDefaults.standard.removeObject(forKey: change.key)
            }
        }
    }

    /// The keys the Swift screens keep with `@AppStorage`, by what each holds.
    private enum Kept { case bool, text, days, metric }
    private static let kept: [String: Kept] = [
        "vocabulary.promoHidden": .bool, "shortcuts.promoHidden": .bool, "notes.promoHidden": .bool,
        "usage.days": .days, "usage.metric": .metric, "usage.hiddenProviders": .text
    ]

    /// The screens read and write only those keys and their own, under `screens.`: never the
    /// rest of TalkMate's preferences.
    private static func allowed(_ key: String) -> Bool {
        if kept[key] != nil { return true }
        return key.hasPrefix("screens.") && (9...128).contains(key.utf8.count)
            && key.utf8.allSatisfy { (97...122).contains($0) || (65...90).contains($0) || (48...57).contains($0) || $0 == 46 || $0 == 45 || $0 == 95 }
    }

    private static func fits(_ value: Wire.PrefValue, key: String) -> Bool {
        switch (kept[key], value) {
        case (_, .none): true
        case (.bool, .bool): true
        case (.days, .number(let days)): [1, 7, 30, 90].contains(days)
        case (.metric, .string(let metric)): ["Requests", "Minutes", "Tokens", "Cost"].contains(metric)
        case (.text, .string(let text)): text.utf8.count <= 4096
        case (nil, .string(let text)): text.utf8.count <= 4096
        case (nil, .number(let number)): number.isFinite
        case (nil, .bool): true
        default: false
        }
    }

    private static func read(_ key: String) -> Wire.PrefValue {
        switch UserDefaults.standard.object(forKey: key) {
        case let text as String: .string(text)
        // A switch is kept as a number that says it is one.
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): .bool(number.boolValue)
        case let number as NSNumber: .number(number.doubleValue)
        default: .none
        }
    }
}

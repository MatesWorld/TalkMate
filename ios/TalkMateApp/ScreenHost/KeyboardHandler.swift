import Combine
import Foundation
import Observation
import TalkMateCore
import TalkMateScreenContract
import UIKit

/// `keyboard.*`: the keyboard's switches, key haptics, Adaptive touch and Smart context
/// autocorrect, as Settings › Keyboard shows and changes them.
@MainActor
final class KeyboardHandler {
    private let feed: ChangeFeed<Wire.Keyboard>
    private let haptics = CoreHapticsKeyTickDriver()
    private var resigned: AnyCancellable?

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        let feed = ChangeFeed(.keyboardChanged, app) { Self.state() }
        // The switches are kept there, and the keyboard reports what it learned there.
        feed.follow(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: KeyboardPreferences.store))
        // The keyboard is set up in iOS Settings, so look again on coming back.
        feed.follow(UIApplication.didBecomeActiveNotification)
        self.feed = feed
        followDownload()
        // The Swift page lets the haptic engine go as it closes. Here that is when TalkMate is left.
        resigned = NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [haptics] _ in Task { @MainActor in haptics.tearDown() } }

        handlers.answer(.keyboardGet) { feed.value() }
        handlers.run(.keyboardSet) { (change: Wire.KeyboardSet) in
            guard let setting = Self.settings.first(where: { $0.id == change.id }) else { throw BridgeError.badParams }
            KeyboardPreferences.store?.set(change.on, forKey: setting.key)
            feed.changed()
        }
        handlers.run(.keyboardSetHapticStrength) { [haptics] (choice: Wire.ID) in
            guard let strength = KeyHapticStrength(rawValue: choice.id) else { throw BridgeError.badParams }
            KeyHapticStrength.current = strength
            // The choice is felt as it is made.
            haptics.tick(strength: strength)
            feed.changed()
        }
        handlers.run(.keyboardSetAdaptiveTouch) { (change: Wire.Switch) in
            KeyboardPreferences.store?.set(change.on, forKey: AdaptiveTouchSettings.enabledKey)
            feed.changed()
        }
        handlers.run(.keyboardResetAdaptiveTouch) {
            AdaptiveTouchSettings.requestReset()
            feed.changed()
        }
        handlers.run(.keyboardWholeLine) { (request: Wire.WholeLineRequest) in
            let downloader = TypingLMDownloader.shared
            guard downloader.isSupported else { throw BridgeError.badParams }
            switch request.action {
            case .on:
                KeyboardPreferences.store?.set(true, forKey: KeyboardPreferences.wholeLineTypingEnabledKey)
                downloader.switchTurnedOn()
            case .off:
                KeyboardPreferences.store?.set(false, forKey: KeyboardPreferences.wholeLineTypingEnabledKey)
                downloader.switchTurnedOff()
            case .download: downloader.start()
            case .cancel: downloader.cancel()
            case .retry: downloader.retry()
            case .remove: _ = downloader.remove()
            }
            feed.changed()
        }
    }

    /// Looks again whenever the typing model's download moves.
    private func followDownload() {
        withObservationTracking {
            _ = (TypingLMDownloader.shared.state, TypingLMDownloader.shared.revision)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.feed.changed()
                self.followDownload()
            }
        }
    }

    /// iPad keys have no slide to type or character preview, as on Apple's docked iPad keyboard.
    private static var settings: [KeyboardSetting] {
        KeyboardSetting.allCases.filter {
            UIDevice.current.userInterfaceIdiom == .phone || ($0 != .slideToType && $0 != .characterPreview)
        }
    }

    private static func state() -> Wire.Keyboard {
        let autocorrect = KeyboardSetting.autocorrect.isOn
        let groups = Wire.KeyboardGroupID.allCases.compactMap { group -> Wire.KeyboardGroup? in
            // Both refinements depend on Autocorrect.
            let shown = settings.filter { $0.group == group && (autocorrect || ($0 != .spatialAutocorrect && $0 != .lingoboard)) }
            guard !shown.isEmpty else { return nil }
            return Wire.KeyboardGroup(id: group, settings: shown.map { Wire.KeyboardSwitch(id: $0.id, title: $0.title, on: $0.isOn) })
        }
        return Wire.Keyboard(ready: KeyboardPreferences.keyboardReady, setUp: KeyboardPreferences.isSetUp, groups: groups,
                             hapticStrength: KeyHapticStrength.current.rawValue,
                             hapticStrengthOptions: KeyHapticStrength.allCases.map { Wire.Option(id: $0.rawValue, title: $0.title) },
                             adaptiveTouch: Wire.AdaptiveTouch(on: AdaptiveTouchSettings.isEnabled, status: AdaptiveTouchSettings.status),
                             wholeLine: wholeLine())
    }

    private static func wholeLine() -> Wire.WholeLine {
        let downloader = TypingLMDownloader.shared
        let size = TypingLMInstaller.wholeMegabytes(TypingLMModelStore.release.bytes)
        guard downloader.isSupported else {
            return Wire.WholeLine(on: false, state: .unsupported, progress: nil, failure: nil, sizeText: size, installedSizeText: nil)
        }
        let installed = downloader.isInstalled
        let bytes = installed ? downloader.installedBytes : 0
        let (state, progress, failure): (Wire.WholeLineState, Double?, String?) = switch downloader.state {
        case .downloading(let share): (.downloading, share, nil)
        case .preparing: (.preparing, nil, nil)
        case .failed(let message): (.failed, nil, message)
        case .idle: (installed ? .ready : .notDownloaded, nil, nil)
        }
        return Wire.WholeLine(on: KeyboardPreferences.store?.bool(forKey: KeyboardPreferences.wholeLineTypingEnabledKey) ?? false,
                              state: state, progress: progress, failure: failure, sizeText: size,
                              installedSizeText: bytes > 0 ? TypingLMInstaller.wholeMegabytes(bytes) : nil)
    }
}

// The same grouping is private to `SettingsView.swift`. This takes over when the Swift screens go.
private extension KeyboardSetting {
    var group: Wire.KeyboardGroupID {
        switch self {
        case .autoCapitalization, .autocorrect, .lingoboard, .spatialAutocorrect, .learnHowIType, .capsLock, .predictiveText, .shortcuts, .emojiSuggestions,
             .smartPunctuation, .periodShortcut: .typing
        case .slideToType, .characterPreview, .returnSelection: .gestures
        case .sounds, .haptics: .feedback
        }
    }
}

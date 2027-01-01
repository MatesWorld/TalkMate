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
        handlers.run(.keyboardOpenPasteGuide) { app.presenter.openPasteGuide() }
        handlers.run(.keyboardSet) { (change: Wire.KeyboardSet) in
            guard let setting = KeyboardSetting.available.first(where: { $0.id == change.id }) else { throw BridgeError.badParams }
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
            case .remove: downloader.remove()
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

    private static func state() -> Wire.Keyboard {
        let autocorrect = KeyboardSetting.autocorrect.isOn
        let groups = KeyboardSetting.SettingsGroup.allCases.compactMap { group -> Wire.KeyboardGroup? in
            let shown = KeyboardSetting.shown(in: group, autocorrect: autocorrect)
            guard !shown.isEmpty else { return nil }
            let id: Wire.KeyboardGroupID = switch group {
            case .typing: .typing
            case .gestures: .gestures
            case .feedback: .feedback
            }
            return Wire.KeyboardGroup(id: id, settings: shown.map { Wire.KeyboardSwitch(id: $0.id, title: $0.title, on: $0.isOn) })
        }
        return Wire.Keyboard(ready: KeyboardPreferences.keyboardReady, setUp: KeyboardPreferences.keyboardSetUp,
                             pastesWithoutAsking: KeyboardPreferences.clipboard.pastesWithoutAsking, groups: groups,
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

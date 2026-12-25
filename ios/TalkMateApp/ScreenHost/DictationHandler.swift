import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract
import UIKit

/// `dictation.*`: whether TalkMate can dictate, and the models' download that makes it ready,
/// as Home's hero and Finish setup show them.
@MainActor
final class DictationHandler {
    private let feed: ChangeFeed<Wire.Dictation>

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        let coordinator = app.coordinator
        let feed = ChangeFeed(.dictationChanged, app) { Self.state(coordinator) }
        feed.follow(coordinator.$status)
        feed.follow(coordinator.$ready)
        feed.follow(coordinator.$prepared)
        feed.follow(coordinator.$progress)
        feed.follow(coordinator.$downloadSize)
        feed.follow(coordinator.$needsModelUpdate)
        // The keyboard is set up in iOS Settings, so look again on coming back.
        feed.follow(UIApplication.didBecomeActiveNotification)
        self.feed = feed

        handlers.answer(.dictationGet) { feed.value() }
        handlers.run(.dictationDownloadModels) { coordinator.downloadModels() }
        handlers.run(.dictationCancelDownload) { coordinator.cancelDownload() }
        handlers.answer(.dictationRequestMicrophone) {
            let allowed = await coordinator.requestMicrophone()
            feed.changed()
            return Wire.Allowed(allowed: allowed)
        }
    }

    private static func state(_ coordinator: DictationCoordinator) -> Wire.Dictation {
        Wire.Dictation(status: coordinator.status, ready: coordinator.ready, prepared: coordinator.prepared,
                       progress: coordinator.progress, downloadSize: coordinator.downloadSize,
                       needsModels: coordinator.stillNeedsModels, needsModelUpdate: coordinator.needsModelUpdate,
                       keyboardReady: KeyboardPreferences.keyboardReady, keyboardSetUp: KeyboardPreferences.isSetUp,
                       microphone: coordinator.microphoneAllowed ? .allowed : coordinator.microphoneDenied ? .denied : .undetermined)
    }
}

// The same two facts are private to `SettingsView.swift`, under the names `needsModels` and
// `keyboardSetUp`. These take over when the Swift screens go.
extension DictationCoordinator {
    /// Whether the speech or cleanup model is still to download, once storage knows.
    var stillNeedsModels: Bool { prepared && !ready }
}

extension KeyboardPreferences {
    /// Ready with Full Access, and still in the system's list: removing the keyboard in iOS
    /// Settings leaves the ready flag set.
    static var isSetUp: Bool { keyboardReady && keyboardAdded }
}

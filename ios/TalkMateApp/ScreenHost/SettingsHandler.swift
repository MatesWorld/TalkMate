import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract
import UIKit

/// `settings.*`: what the Settings overview, Dictation and AI Text Cleanup show and change.
@MainActor
final class SettingsHandler {
    private let feed: ChangeFeed<Wire.Settings>

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        let coordinator = app.coordinator
        let feed = ChangeFeed(.settingsChanged, app) { Self.state(coordinator) }
        feed.follow(coordinator.$settings)
        feed.follow(coordinator.$installed)
        feed.follow(coordinator.$imports)
        feed.follow(coordinator.$cleanupInUse)
        feed.follow(coordinator.$prepared)
        feed.follow(coordinator.$ready)
        feed.follow(coordinator.network.$computers)
        feed.follow(APIKeys.changed)
        feed.follow(ComputerStore.changed)
        // The microphone, Keep recordings, Auto-send and Use computer are kept there.
        feed.follow(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: KeyboardPreferences.store))
        // The keyboard is set up in iOS Settings, so look again on coming back.
        feed.follow(UIApplication.didBecomeActiveNotification)
        self.feed = feed

        handlers.answer(.settingsGet) { feed.value() }
        handlers.run(.settingsSet) { (change: Wire.SettingsChange) in
            let patch = change.patch
            // Everything is checked before anything changes.
            let style = try patch.style.map { try CleanupStyle(rawValue: $0.rawValue) ?? { throw BridgeError.badParams }() }
            let format = try patch.format.map { try WritingFormat(rawValue: $0.rawValue) ?? { throw BridgeError.badParams }() }
            let microphone = try patch.microphone.map { try MicrophonePreference(rawValue: $0) ?? { throw BridgeError.badParams }() }
            let retention = try patch.keepRecordings.map { id in
                try RecordingRetention.allCases.first { $0.rawValue == id } ?? { throw BridgeError.badParams }()
            }
            if patch.cleanup != nil || style != nil || format != nil || patch.fullStop != nil || patch.spokenFormatting != nil {
                try await coordinator.saveSettings { saved in
                    if let cleanup = patch.cleanup { saved.cleanup = cleanup }
                    if let style { saved.style = style }
                    if let format { saved.format = format }
                    if let fullStop = patch.fullStop { saved.fullStop = fullStop }
                    if let spokenFormatting = patch.spokenFormatting { saved.spokenFormatting = spokenFormatting }
                }
            }
            if let microphone { MicrophonePreference.current = microphone }
            if let autoSend = patch.autoSend { KeyboardPreferences.store?.set(autoSend, forKey: KeyboardPreferences.autoSendKey) }
            if let retention, retention != RecordingRetention.current {
                RecordingRetention.current = retention
                // A shorter time takes effect at once, as on the desktop.
                await coordinator.pruneRecordings()
            }
            feed.changed()
        }
    }

    private static func state(_ coordinator: DictationCoordinator) -> Wire.Settings {
        let (settings, api) = (coordinator.settings, PersonalAPI.choice)
        let followsStyle = coordinator.cleanupFollowsStyle(api)
        let cleanupTitle = coordinator.cleanupTitle(api)
        return Wire.Settings(
            cleanup: settings.cleanup,
            style: Wire.CleanupStyle(rawValue: settings.style.rawValue) ?? .semiFormal,
            format: Wire.WritingFormat(rawValue: settings.format.rawValue) ?? .general,
            fullStop: settings.fullStop,
            spokenFormatting: settings.spokenFormatting,
            speechTitle: coordinator.speechTitle(api),
            cleanupTitle: cleanupTitle,
            cleanupFollowsStyle: followsStyle,
            cleanupSummary: SettingsSummary.cleanup(on: settings.cleanup, model: cleanupTitle,
                                                    style: followsStyle ? settings.style.title : nil, format: settings.format),
            usesSmart: api.usesSmart,
            microphone: MicrophonePreference.current.rawValue,
            microphoneOptions: MicrophonePreference.allCases.map { Wire.Option(id: $0.rawValue, title: $0.title) },
            keepRecordings: RecordingRetention.current.rawValue,
            keepRecordingsOptions: RecordingRetention.allCases.map { Wire.Option(id: $0.rawValue, title: $0.title) },
            autoSend: KeyboardPreferences.autoSend,
            stepsLeft: [coordinator.stillNeedsModels, !KeyboardPreferences.isSetUp].count { $0 },
            computer: ComputerStore.computer.map { Wire.ComputerInUse(name: $0.name, inUse: ComputerUse.isOn(in: KeyboardPreferences.store)) },
            devices: coordinator.network.computers.map(\.name) + coordinator.network.legacyComputers.map(\.name),
            savedKeys: (ChatGPT.status == .connected ? ["ChatGPT"] : []) + APIProvider.allCases.filter(APIKeys.saved.contains).map(\.name))
    }
}

// What the overview and its pages say about the models in use, given what the API keys do (`api`).
// The same three are private to `SettingsView.swift`. These take over when the Swift screens go.
private extension DictationCoordinator {
    func speechTitle(_ api: PersonalAPIChoice) -> String {
        let model = availableSettings.speechModel
        return api.title(for: .speech) ?? imports.first { $0.model == .speech(model) }?.name
            ?? (installed.contains(.speech(model)) ? model.title : SettingsSummary.notDownloaded)
    }

    /// Nil until this device's own model is downloaded, when no provider cleans.
    func cleanupTitle(_ api: PersonalAPIChoice) -> String? {
        api.title(for: .cleanup) ?? cleanupInUse.flatMap { chosen in imports.first { $0.model == .cleanup(chosen) }?.name ?? chosen.title }
    }

    func cleanupFollowsStyle(_ api: PersonalAPIChoice) -> Bool {
        SettingsSummary.followsStyle(api: api, model: cleanupInUse ?? settings.cleanupModel)
    }
}

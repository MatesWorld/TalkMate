/// A model this device can download, switch to, or delete: a speech model or a cleanup model.
public enum LocalModel: Hashable, Sendable {
    case speech(SpeechModel)
    case cleanup(CleanupModel)
}

/// Which of this device's own models it must have before it can dictate as set up now, and whether
/// they are in. Home, Settings and setup all go by this.
public struct ModelReadiness: Equatable, Sendable {
    /// The chosen speech model unless a provider transcribes, and the chosen cleanup model while AI
    /// Text Cleanup is on, unless a provider cleans.
    public let required: [LocalModel]
    /// Only these models need a download. Installed imports have no bundled manifest entry.
    public let missing: [LocalModel]
    public var ready: Bool { missing.isEmpty }

    /// `api` names only providers whose key is saved, and the ChatGPT plan only while signed in
    /// (`PersonalAPIChoice.usable`).
    public init(settings: DictationSettings, api: PersonalAPIChoice, installed: Set<LocalModel>) {
        var required: [LocalModel] = []
        if api.speech == nil { required.append(.speech(settings.speechModel)) }
        if settings.cleanup, !api.usesCombined, api.cloudCleanup == nil { required.append(.cleanup(settings.cleanupModel)) }
        self.required = required
        missing = required.filter { !installed.contains($0) }
    }

    /// Whether a launch finds that an update of TalkMate changed which model is needed, such as by
    /// replacing a default or retiring a model. `wasReady` is what the last launch left, nil before
    /// TalkMate kept it. False there means the user's own change, such as a removed key, left a
    /// model missing: Home and Settings offer that download, and nothing starts by itself.
    public func needsUpdate(installedBefore: Bool, wasReady: Bool?) -> Bool {
        !ready && installedBefore && wasReady != false
    }
}

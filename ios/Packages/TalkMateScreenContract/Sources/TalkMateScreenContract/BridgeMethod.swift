/// Every method the screens can call, by the name it has in `contract/bridge.ts`.
public enum BridgeMethod: String, CaseIterable, Sendable {
    case appHello = "app.hello"
    case appReady = "app.ready"
    case appJSError = "app.jsError"
    case appOpenSystemSettings = "app.openSystemSettings"
    case appOpenURL = "app.openURL"

    case uiConfirmDelete = "ui.confirmDelete"
    case clipboardCopy = "clipboard.copy"
    case hapticsPlay = "haptics.play"
    case prefsGet = "prefs.get"
    case prefsSet = "prefs.set"

    case deletesGet = "deletes.get"
    case deletesDelete = "deletes.delete"
    case deletesUndo = "deletes.undo"
    case deletesFinish = "deletes.finish"
    case deletesKeepAll = "deletes.keepAll"

    case dictationGet = "dictation.get"
    case dictationDownloadModels = "dictation.downloadModels"
    case dictationCancelDownload = "dictation.cancelDownload"
    case dictationRequestMicrophone = "dictation.requestMicrophone"

    case historyList = "history.list"
    case historyRetranscribe = "history.retranscribe"
    case historySaveToNotes = "history.saveToNotes"
    case recordingsToggle = "recordings.toggle"
    case recordingsStop = "recordings.stop"

    case notesList = "notes.list"
    case notesOpen = "notes.open"

    case vocabularyList = "vocabulary.list"
    case vocabularySave = "vocabulary.save"

    case shortcutsList = "shortcuts.list"
    case shortcutsSave = "shortcuts.save"

    case settingsGet = "settings.get"
    case settingsSet = "settings.set"

    case modelsList = "models.list"
    case modelsSelect = "models.select"
    case modelsDownload = "models.download"
    case modelsCancelDownload = "models.cancelDownload"
    case modelsAdd = "models.add"

    case apiGet = "api.get"
    case apiChange = "api.change"
    case apiAddKey = "api.addKey"
    case apiRemoveKey = "api.removeKey"
    case apiConnectChatGPT = "api.connectChatGPT"
    case apiDisconnectChatGPT = "api.disconnectChatGPT"
    case apiDismissChatGPTSignOut = "api.dismissChatGPTSignOut"

    case keyboardGet = "keyboard.get"
    case keyboardOpenPasteGuide = "keyboard.openPasteGuide"
    case keyboardSet = "keyboard.set"
    case keyboardSetHapticStrength = "keyboard.setHapticStrength"
    case keyboardSetAdaptiveTouch = "keyboard.setAdaptiveTouch"
    case keyboardResetAdaptiveTouch = "keyboard.resetAdaptiveTouch"
    case keyboardWholeLine = "keyboard.wholeLine"

    case devicesGet = "devices.get"
    case devicesSetKind = "devices.setKind"
    case devicesRemove = "devices.remove"
    case devicesPair = "devices.pair"
    case devicesPaste = "devices.paste"
    case devicesSyncNow = "devices.syncNow"
    case devicesRefresh = "devices.refresh"

    case computerGet = "computer.get"
    case computerCheck = "computer.check"
    case computerChooseSpeech = "computer.chooseSpeech"
    case computerChooseCleanup = "computer.chooseCleanup"
    case computerDownloadModel = "computer.downloadModel"
    case computerRemoveModel = "computer.removeModel"

    case usageGet = "usage.get"

    case aboutGet = "about.get"
    case aboutNotice = "about.notice"

    /// The proof page's, answered by DEBUG builds only. It goes when the proof page does.
    case proofReport = "proof.report"

    /// What the method takes and what it answers. Nil is nothing.
    public var shape: (params: (any Wire.Value.Type)?, result: (any Wire.Value.Type)?) {
        switch self {
        case .appHello: (nil, Wire.Hello.self)
        case .appReady: (Wire.Ready.self, nil)
        case .appJSError: (Wire.JSError.self, nil)
        case .appOpenSystemSettings: (nil, nil)
        case .appOpenURL: (Wire.Link.self, nil)
        case .uiConfirmDelete: (Wire.Confirmation.self, Wire.Confirmed.self)
        case .clipboardCopy: (Wire.Copy.self, nil)
        case .hapticsPlay: (Wire.HapticRequest.self, nil)
        case .prefsGet: (Wire.PrefKeys.self, Wire.PrefValues.self)
        case .prefsSet: (Wire.PrefChange.self, nil)
        case .deletesGet: (nil, Wire.Deletes.self)
        case .deletesDelete: (Wire.DeleteRequest.self, nil)
        case .deletesUndo: (Wire.DeleteUndo.self, nil)
        case .deletesFinish: (Wire.DeleteFinish.self, nil)
        case .deletesKeepAll: (nil, nil)
        case .dictationGet: (nil, Wire.Dictation.self)
        case .dictationDownloadModels, .dictationCancelDownload: (nil, nil)
        case .dictationRequestMicrophone: (nil, Wire.Allowed.self)
        case .historyList: (nil, Wire.History.self)
        case .historyRetranscribe: (Wire.ID.self, Wire.Failure.self)
        case .historySaveToNotes: (Wire.Text.self, Wire.SavedNote.self)
        case .recordingsToggle: (Wire.ID.self, nil)
        case .recordingsStop: (nil, nil)
        case .notesList: (nil, Wire.Notes.self)
        case .notesOpen: (Wire.OpenNote.self, nil)
        case .vocabularyList: (nil, Wire.Vocabulary.self)
        case .vocabularySave: (Wire.VocabularySave.self, Wire.VocabularySaved.self)
        case .shortcutsList: (nil, Wire.Shortcuts.self)
        case .shortcutsSave: (Wire.ShortcutSave.self, Wire.ShortcutSaved.self)
        case .settingsGet: (nil, Wire.Settings.self)
        case .settingsSet: (Wire.SettingsChange.self, nil)
        case .modelsList: (Wire.Kind.self, Wire.Models.self)
        case .modelsSelect, .modelsDownload: (Wire.Model.self, nil)
        case .modelsCancelDownload: (nil, nil)
        case .modelsAdd: (Wire.Kind.self, nil)
        case .apiGet: (nil, Wire.API.self)
        case .apiChange: (Wire.APIChange.self, nil)
        case .apiAddKey: (Wire.AddKey.self, nil)
        case .apiRemoveKey: (Wire.ProviderID.self, nil)
        case .apiConnectChatGPT, .apiDisconnectChatGPT, .apiDismissChatGPTSignOut: (nil, nil)
        case .keyboardGet: (nil, Wire.Keyboard.self)
        case .keyboardOpenPasteGuide: (nil, nil)
        case .keyboardSet: (Wire.KeyboardSet.self, nil)
        case .keyboardSetHapticStrength: (Wire.ID.self, nil)
        case .keyboardSetAdaptiveTouch: (Wire.Switch.self, nil)
        case .keyboardResetAdaptiveTouch: (nil, nil)
        case .keyboardWholeLine: (Wire.WholeLineRequest.self, nil)
        case .devicesGet: (nil, Wire.Devices.self)
        case .devicesSetKind: (Wire.KindSwitch.self, nil)
        case .devicesRemove: (Wire.ID.self, nil)
        case .devicesPaste: (nil, Wire.Text.self)
        case .devicesPair: (Wire.PairDevice.self, Wire.DevicePairing.self)
        case .devicesSyncNow: (nil, nil)
        case .devicesRefresh: (Wire.ID.self, nil)
        case .computerGet: (nil, Wire.Computer.self)
        case .computerCheck: (nil, nil)
        case .computerChooseSpeech, .computerChooseCleanup, .computerDownloadModel, .computerRemoveModel: (Wire.ID.self, nil)
        case .usageGet: (Wire.UsageQuery.self, Wire.Usage.self)
        case .aboutGet: (nil, Wire.About.self)
        case .aboutNotice: (Wire.NoticeName.self, Wire.Text.self)
        case .proofReport: (Wire.ProofReport.self, nil)
        }
    }
}

/// Every event the app sends unasked. A `changed` event carries the same value its `get` answers.
public enum BridgeEvent: String, CaseIterable, Sendable {
    case deletesChanged = "deletes.changed"
    case dictationChanged = "dictation.changed"
    case historyChanged = "history.changed"
    case historyRetranscribing = "history.retranscribing"
    case recordingsPlayback = "recordings.playback"
    case notesChanged = "notes.changed"
    case vocabularyChanged = "vocabulary.changed"
    case shortcutsChanged = "shortcuts.changed"
    case settingsChanged = "settings.changed"
    case modelsChanged = "models.changed"
    case apiChanged = "api.changed"
    case keyboardChanged = "keyboard.changed"
    case devicesChanged = "devices.changed"
    case computerChanged = "computer.changed"
    case usagePricesChanged = "usage.pricesChanged"

    /// What the event carries. Nil is nothing.
    public var payload: (any Wire.Value.Type)? {
        switch self {
        case .deletesChanged: Wire.Deletes.self
        case .dictationChanged: Wire.Dictation.self
        case .historyChanged: Wire.Revision.self
        case .historyRetranscribing: Wire.Retranscribing.self
        case .recordingsPlayback: Wire.Playback.self
        case .notesChanged: Wire.Notes.self
        case .vocabularyChanged: Wire.Vocabulary.self
        case .shortcutsChanged: Wire.Shortcuts.self
        case .settingsChanged: Wire.Settings.self
        case .modelsChanged: Wire.AllModels.self
        case .apiChanged: Wire.API.self
        case .keyboardChanged: Wire.Keyboard.self
        case .devicesChanged: Wire.Devices.self
        case .computerChanged: Wire.Computer.self
        case .usagePricesChanged: nil
        }
    }
}

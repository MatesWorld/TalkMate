import Foundation

/// The values that cross the bridge, one for each schema in `ios/AppScreens/contract/bridge.ts`,
/// where each field is described. A field of a result or an event that may have no value is
/// `@Null`, so it is written as `null`. A parameter that may be left out is an optional.
public enum Wire {
    public typealias Value = Codable & Equatable & Sendable

    // MARK: Shared

    public enum SyncKind: String, Value, CaseIterable { case shortcut, vocabulary, note, dictation, clipboard }
    public enum CleanupStyle: String, Value { case semiCasual = "semi-casual", semiFormal = "semi-formal", formal }
    public enum WritingFormat: String, Value { case general, email }
    public enum APIProvider: String, Value, CaseIterable { case openai, gemini, claude }
    public enum ModelKind: String, Value { case speech, cleanup }
    public enum GeminiMode: String, Value { case smart, verbatim }

    public struct Option: Value {
        public var id: String
        public var title: String
        public init(id: String, title: String) { (self.id, self.title) = (id, title) }
    }

    public struct Day: Value {
        public var date: Date
        public var words: Int
        public var dictations: Int
        public init(date: Date, words: Int, dictations: Int) { (self.date, self.words, self.dictations) = (date, words, dictations) }
    }

    public struct ID: Value {
        public var id: String
        public init(id: String) { self.id = id }
    }

    public struct Switch: Value {
        public var on: Bool
        public init(on: Bool) { self.on = on }
    }

    public struct PairDevice: Value {
        public var digits: String?
    }

    public struct KindSwitch: Value {
        public var id: String
        public var kind: String
        public var on: Bool
    }

    public struct Kind: Value {
        public var kind: ModelKind
    }

    public struct Model: Value {
        public var kind: ModelKind
        public var id: String
    }

    // MARK: app

    public enum Idiom: String, Value { case phone, pad }

    public struct Hello: Value {
        public var appVersion: String
        public var build: String
        public var idiom: Idiom
        public var device: String
        public var canScanCodes: Bool
        public var debug: Bool
        public init(appVersion: String, build: String, idiom: Idiom, device: String, canScanCodes: Bool, debug: Bool) {
            (self.appVersion, self.build, self.idiom, self.device) = (appVersion, build, idiom, device)
            (self.canScanCodes, self.debug) = (canScanCodes, debug)
        }
    }

    public struct Ready: Value {
        public var surface: String
        public var ms: Double
    }

    public struct JSError: Value {
        public var surface: String
        public var message: String
        public var fatal: Bool
    }

    public struct Link: Value {
        public var url: String
    }

    public struct ProofReport: Value {
        public var label: String
        public var updateId: String?
        public var embedded: Bool
        public var updatesOn: Bool
        public var runtime: String?
    }

    // MARK: ui

    public struct Confirmation: Value {
        public var title: String
        public var message: String
    }

    public struct Confirmed: Value {
        public var confirmed: Bool
        public init(confirmed: Bool) { self.confirmed = confirmed }
    }

    public struct Copy: Value {
        public var text: String
        public var html: String?
    }

    public enum Haptic: String, Value { case success, selection, warning, error }

    public struct HapticRequest: Value {
        public var kind: Haptic
    }

    /// What the screens keep for themselves: text, a number, a switch, or nothing.
    public enum PrefValue: Value {
        case string(String), number(Double), bool(Bool), none

        public init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() { self = .none }
            else if let bool = try? container.decode(Bool.self) { self = .bool(bool) }
            else if let number = try? container.decode(Double.self) { self = .number(number) }
            else { self = .string(try container.decode(String.self)) }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .string(let string): try container.encode(string)
            // A whole number is written without a fraction, as it was set.
            case .number(let number): if let whole = Int(exactly: number) { try container.encode(whole) } else { try container.encode(number) }
            case .bool(let bool): try container.encode(bool)
            case .none: try container.encodeNil()
            }
        }
    }

    public struct PrefKeys: Value {
        public var keys: [String]
    }

    public struct PrefValues: Value {
        public var values: [String: PrefValue]
        public init(values: [String: PrefValue]) { self.values = values }
    }

    public struct PrefChange: Value {
        public var key: String
        public var value: PrefValue

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            key = try container.decode(String.self, forKey: .key)
            value = try container.decodeIfPresent(PrefValue.self, forKey: .value) ?? .none
        }
    }

    // MARK: deletes

    public enum DeleteKind: String, Value { case dictation, clipboard, note, word, shortcut, model }

    public struct DeleteKey: Value {
        public var kind: DeleteKind
        public var id: String
        public init(kind: DeleteKind, id: String) { (self.kind, self.id) = (kind, id) }
    }

    public struct DeleteOffer: Value {
        public var key: DeleteKey
        public var text: String
        public init(key: DeleteKey, text: String) { (self.key, self.text) = (key, text) }
    }

    public struct Deletes: Value {
        public var hidden: [DeleteKey]
        @Null public var offer: DeleteOffer?
        public var covered: Bool
        public init(hidden: [DeleteKey], offer: DeleteOffer?, covered: Bool) {
            (self.hidden, self.offer, self.covered) = (hidden, offer, covered)
        }
    }

    public struct DeleteRequest: Value {
        public var kind: DeleteKind
        public var id: String
        public var text: String
        public var modelKind: ModelKind?
    }

    public struct DeleteUndo: Value {
        public var key: DeleteKey
    }

    public struct DeleteFinish: Value {
        public var kind: DeleteKind
    }

    // MARK: dictation

    public enum Microphone: String, Value { case allowed, denied, undetermined }

    public struct Dictation: Value {
        public var status: String
        public var ready: Bool
        public var prepared: Bool
        @Null public var progress: Double?
        public var downloadSize: String
        public var needsModels: Bool
        public var needsModelUpdate: Bool
        public var keyboardReady: Bool
        public var keyboardSetUp: Bool
        public var microphone: Microphone
        public init(status: String, ready: Bool, prepared: Bool, progress: Double?, downloadSize: String, needsModels: Bool,
                    needsModelUpdate: Bool, keyboardReady: Bool, keyboardSetUp: Bool, microphone: Microphone) {
            (self.status, self.ready, self.prepared, self.progress, self.downloadSize) = (status, ready, prepared, progress, downloadSize)
            (self.needsModels, self.needsModelUpdate) = (needsModels, needsModelUpdate)
            (self.keyboardReady, self.keyboardSetUp, self.microphone) = (keyboardReady, keyboardSetUp, microphone)
        }
    }

    public struct Allowed: Value {
        public var allowed: Bool
        public init(allowed: Bool) { self.allowed = allowed }
    }

    // MARK: history

    public enum RecentKind: String, Value { case dictation, clipboard }

    public struct HistoryEntry: Value {
        public var kind: RecentKind
        public var id: String
        public var createdAt: Date
        public var rawText: String
        public var finalText: String
        @Null public var outcome: String?
        public var hasTranscript: Bool
        public var hasAIEdit: Bool
        public init(kind: RecentKind, id: String, createdAt: Date, rawText: String, finalText: String, outcome: String?, hasTranscript: Bool, hasAIEdit: Bool) {
            self.kind = kind
            (self.id, self.createdAt, self.rawText, self.finalText) = (id, createdAt, rawText, finalText)
            (self.outcome, self.hasTranscript, self.hasAIEdit) = (outcome, hasTranscript, hasAIEdit)
        }
    }

    public struct DictationStats: Value {
        public var today: Day
        public var week: [Day]
        public var weekWords: Int
        public var weekDictations: Int
        public var activity: [Day]
        public var currentStreak: Int
        public var bestStreak: Int
        public init(today: Day, week: [Day], weekWords: Int, weekDictations: Int, activity: [Day], currentStreak: Int, bestStreak: Int) {
            (self.today, self.week, self.weekWords, self.weekDictations) = (today, week, weekWords, weekDictations)
            (self.activity, self.currentStreak, self.bestStreak) = (activity, currentStreak, bestStreak)
        }
    }

    public struct History: Value {
        public var entries: [HistoryEntry]
        public var recorded: [String]
        public var stats: DictationStats
        @Null public var retranscribing: String?
        public init(entries: [HistoryEntry], recorded: [String], stats: DictationStats, retranscribing: String?) {
            (self.entries, self.recorded, self.stats, self.retranscribing) = (entries, recorded, stats, retranscribing)
        }
    }

    public struct Failure: Value {
        @Null public var failure: String?
        public init(failure: String?) { self.failure = failure }
    }

    public struct Text: Value {
        public var text: String
        public init(text: String) { self.text = text }
    }

    public struct SavedNote: Value {
        @Null public var noteId: String?
        public init(noteId: String?) { self.noteId = noteId }
    }

    public struct Revision: Value {
        public var revision: Int
        public init(revision: Int) { self.revision = revision }
    }

    public struct Retranscribing: Value {
        @Null public var id: String?
        public init(id: String?) { self.id = id }
    }

    public struct Playback: Value {
        @Null public var playing: String?
        public var failed: Bool
        public init(playing: String?, failed: Bool) { (self.playing, self.failed) = (playing, failed) }
    }

    // MARK: notes

    public struct NoteRow: Value {
        public var id: String
        public var title: String
        public var preview: String
        public var searchText: String
        @Null public var updatedAt: Date?
        public init(id: String, title: String, preview: String, searchText: String, updatedAt: Date?) {
            (self.id, self.title, self.preview, self.searchText, self.updatedAt) = (id, title, preview, searchText, updatedAt)
        }
    }

    public struct Notes: Value {
        public var notes: [NoteRow]
        public init(notes: [NoteRow]) { self.notes = notes }
    }

    public struct OpenNote: Value {
        public var id: String?
        public var title: String?
    }

    // MARK: vocabulary

    public struct VocabularyTerm: Value {
        public var id: String
        public var term: String
        public var aliases: [String]
        public var addedFromSuggestion: Bool
        public init(id: String, term: String, aliases: [String], addedFromSuggestion: Bool) {
            (self.id, self.term, self.aliases, self.addedFromSuggestion) = (id, term, aliases, addedFromSuggestion)
        }
    }

    public struct Vocabulary: Value {
        public var terms: [VocabularyTerm]
        public init(terms: [VocabularyTerm]) { self.terms = terms }
    }

    public struct VocabularySave: Value {
        public var originalId: String?
        public var original: VocabularyTerm?
        public var term: String
        public var misspellings: [String]?
    }

    public enum VocabularyProblemCode: String, Value { case tooShort, noMisspelling, duplicate, sameAsWord, alreadyCorrected }

    public struct VocabularyProblem: Value {
        public var code: VocabularyProblemCode
        @Null public var term: String?
        @Null public var misspelling: String?
        public init(code: VocabularyProblemCode, term: String? = nil, misspelling: String? = nil) {
            (self.code, self.term, self.misspelling) = (code, term, misspelling)
        }
    }

    public struct VocabularySaved: Value {
        @Null public var error: VocabularyProblem?
        public init(error: VocabularyProblem?) { self.error = error }
    }

    // MARK: shortcuts

    public struct VoiceShortcut: Value {
        public var id: String
        public var phrase: String
        @Null public var typedVersion: String?
        public var replacement: String
        public var aliases: [String]
        public init(id: String, phrase: String, typedVersion: String?, replacement: String, aliases: [String]) {
            (self.id, self.phrase, self.typedVersion, self.replacement, self.aliases) = (id, phrase, typedVersion, replacement, aliases)
        }
    }

    public struct Shortcuts: Value {
        public var shortcuts: [VoiceShortcut]
        public init(shortcuts: [VoiceShortcut]) { self.shortcuts = shortcuts }
    }

    public struct ShortcutSave: Value {
        public var originalId: String?
        public var original: VoiceShortcut?
        public var phrase: String
        public var replacement: String
        public var typedVersion: String?
        public var misspellings: [String]?
    }

    public enum ShortcutProblemCode: String, Value {
        case tooShort, noMisspelling, duplicate, sameAsWord, alreadyCorrected, typedConflict
    }

    public struct ShortcutProblem: Value {
        public var code: ShortcutProblemCode
        @Null public var phrase: String?
        @Null public var misspelling: String?
        @Null public var message: String?
        public init(code: ShortcutProblemCode, phrase: String? = nil, misspelling: String? = nil, message: String? = nil) {
            (self.code, self.phrase, self.misspelling, self.message) = (code, phrase, misspelling, message)
        }
    }

    public struct ShortcutSaved: Value {
        @Null public var error: ShortcutProblem?
        public init(error: ShortcutProblem?) { self.error = error }
    }

    // MARK: settings

    public struct ComputerInUse: Value {
        public var name: String
        public var inUse: Bool
        public init(name: String, inUse: Bool) { (self.name, self.inUse) = (name, inUse) }
    }

    public struct Settings: Value {
        public var cleanup: Bool
        public var style: CleanupStyle
        public var format: WritingFormat
        public var fullStop: Bool
        public var spokenFormatting: Bool
        public var speechTitle: String
        @Null public var cleanupTitle: String?
        public var cleanupFollowsStyle: Bool
        public var cleanupSummary: String
        public var usesSmart: Bool
        public var microphone: String
        public var microphoneOptions: [Option]
        public var keepRecordings: String
        public var keepRecordingsOptions: [Option]
        public var liveTranscription: Bool
        public var autoSend: Bool
        public var stepsLeft: Int
        @Null public var computer: ComputerInUse?
        public var devices: [String]
        public var savedKeys: [String]
        public init(cleanup: Bool, style: CleanupStyle, format: WritingFormat, fullStop: Bool, spokenFormatting: Bool,
                    speechTitle: String, cleanupTitle: String?, cleanupFollowsStyle: Bool, cleanupSummary: String, usesSmart: Bool,
                    microphone: String, microphoneOptions: [Option], keepRecordings: String, keepRecordingsOptions: [Option],
                    liveTranscription: Bool, autoSend: Bool, stepsLeft: Int, computer: ComputerInUse?, devices: [String], savedKeys: [String]) {
            (self.cleanup, self.style, self.format, self.fullStop, self.spokenFormatting) = (cleanup, style, format, fullStop, spokenFormatting)
            (self.speechTitle, self.cleanupTitle, self.cleanupFollowsStyle) = (speechTitle, cleanupTitle, cleanupFollowsStyle)
            (self.cleanupSummary, self.usesSmart) = (cleanupSummary, usesSmart)
            (self.microphone, self.microphoneOptions) = (microphone, microphoneOptions)
            (self.keepRecordings, self.keepRecordingsOptions) = (keepRecordings, keepRecordingsOptions)
            self.liveTranscription = liveTranscription
            (self.autoSend, self.stepsLeft, self.computer, self.devices, self.savedKeys) = (autoSend, stepsLeft, computer, devices, savedKeys)
        }
    }

    public struct SettingsPatch: Value {
        public var cleanup: Bool?
        public var style: CleanupStyle?
        public var format: WritingFormat?
        public var fullStop: Bool?
        public var spokenFormatting: Bool?
        public var microphone: String?
        public var keepRecordings: String?
        public var liveTranscription: Bool?
        public var autoSend: Bool?
    }

    public struct SettingsChange: Value {
        public var patch: SettingsPatch
    }

    // MARK: models

    public struct ModelStat: Value {
        public var label: String
        public var value: String
        public init(_ label: String, _ value: String) { (self.label, self.value) = (label, value) }

        /// Written as a pair: `["Languages", "14"]`.
        public init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            label = try container.decode(String.self)
            value = try container.decode(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.unkeyedContainer()
            try container.encode(label)
            try container.encode(value)
        }
    }

    public struct ModelDownload: Value {
        public var progress: Double
        @Null public var failure: String?
        public init(progress: Double, failure: String?) { (self.progress, self.failure) = (progress, failure) }
    }

    public struct ModelCard: Value {
        public var id: String
        public var title: String
        public var recommended: Bool
        public var stats: [ModelStat]
        public var installed: Bool
        public var selected: Bool
        @Null public var backs: String?
        public var size: String
        public var runsInKeyboard: Bool
        public var deletable: Bool
        @Null public var download: ModelDownload?
        public init(id: String, title: String, recommended: Bool, stats: [ModelStat], installed: Bool, selected: Bool, backs: String?,
                    size: String, runsInKeyboard: Bool, deletable: Bool, download: ModelDownload?) {
            (self.id, self.title, self.recommended, self.stats, self.installed) = (id, title, recommended, stats, installed)
            (self.selected, self.backs, self.size, self.runsInKeyboard) = (selected, backs, size, runsInKeyboard)
            (self.deletable, self.download) = (deletable, download)
        }
    }

    public struct Importing: Value {
        public var progress: Double
        public init(progress: Double) { self.progress = progress }
    }

    public struct Models: Value {
        public var cards: [ModelCard]
        public var busy: Bool
        @Null public var importing: Importing?
        public init(cards: [ModelCard], busy: Bool, importing: Importing?) { (self.cards, self.busy, self.importing) = (cards, busy, importing) }
    }

    public struct AllModels: Value {
        public var speech: Models
        public var cleanup: Models
        public init(speech: Models, cleanup: Models) { (self.speech, self.cleanup) = (speech, cleanup) }
    }

    // MARK: api

    public struct APIChoice: Value {
        @Null public var speech: APIProvider?
        public var live: Bool
        public var geminiMode: GeminiMode
        public var openaiRealtime: Bool
        @Null public var cleanup: APIProvider?
        public var cleanupModels: [String: String]
        public var usesSmart: Bool
        public var usesRealtime: Bool
        @Null public var writing: APIProvider?
        public init(speech: APIProvider?, live: Bool, geminiMode: GeminiMode, openaiRealtime: Bool, cleanup: APIProvider?,
                    cleanupModels: [String: String], usesSmart: Bool, usesRealtime: Bool, writing: APIProvider? = nil) {
            self.writing = writing
            (self.speech, self.live, self.geminiMode, self.openaiRealtime) = (speech, live, geminiMode, openaiRealtime)
            (self.cleanup, self.cleanupModels, self.usesSmart, self.usesRealtime) = (cleanup, cleanupModels, usesSmart, usesRealtime)
        }
    }

    public struct Provider: Value {
        public var id: APIProvider
        public var name: String
        public var transcribes: Bool
        public var cleanupModels: [Option]
        public init(id: APIProvider, name: String, transcribes: Bool, cleanupModels: [Option]) {
            (self.id, self.name, self.transcribes, self.cleanupModels) = (id, name, transcribes, cleanupModels)
        }
    }

    public enum ChatGPTStatus: String, Value { case notConnected, connected, signInAgain }
    public enum ChatGPTSignOut: String, Value { case ending, unconfirmed }

    public struct ChatGPT: Value {
        public var status: ChatGPTStatus
        @Null public var signOut: ChatGPTSignOut?
        @Null public var account: String?
        public var selected: Bool
        public var model: String
        public var models: [Option]
        @Null public var lastFailure: String?
        public var limitReached: Bool
        public init(status: ChatGPTStatus, signOut: ChatGPTSignOut?, account: String?, selected: Bool, model: String, models: [Option],
                    lastFailure: String?, limitReached: Bool) {
            (self.status, self.signOut, self.account, self.selected, self.model) = (status, signOut, account, selected, model)
            (self.models, self.lastFailure, self.limitReached) = (models, lastFailure, limitReached)
        }
    }

    public struct API: Value {
        public var choice: APIChoice
        public var saved: [APIProvider]
        @Null public var lastFailure: String?
        public var providers: [Provider]
        @Null public var computer: String?
        @Null public var chatgpt: ChatGPT?
        public init(choice: APIChoice, saved: [APIProvider], lastFailure: String?, providers: [Provider], computer: String?,
                    chatgpt: ChatGPT?) {
            (self.choice, self.saved, self.lastFailure, self.providers, self.computer) = (choice, saved, lastFailure, providers, computer)
            self.chatgpt = chatgpt
        }
    }

    public struct CleanupModelChoice: Value {
        public var provider: APIProvider
        public var id: String
    }

    public struct APIPatch: Value {
        public var speech: APIProvider?
        public var cleanup: APIProvider?
        public var live: Bool?
        public var geminiMode: GeminiMode?
        public var openaiRealtime: Bool?
        public var cleanupModel: CleanupModelChoice?
        public var chatgpt: Bool?
        public var chatgptModel: String?
    }

    public struct APIChange: Value {
        public var patch: APIPatch
    }

    public struct AddKey: Value {
        public var provider: APIProvider
        public var use: ModelKind?
    }

    public struct ProviderID: Value {
        public var provider: APIProvider
    }

    // MARK: keyboard

    public enum KeyboardGroupID: String, Value, CaseIterable { case typing, gestures, feedback }

    public struct KeyboardSwitch: Value {
        public var id: String
        public var title: String
        public var on: Bool
        public init(id: String, title: String, on: Bool) { (self.id, self.title, self.on) = (id, title, on) }
    }

    public struct KeyboardGroup: Value {
        public var id: KeyboardGroupID
        public var settings: [KeyboardSwitch]
        public init(id: KeyboardGroupID, settings: [KeyboardSwitch]) { (self.id, self.settings) = (id, settings) }
    }

    public struct AdaptiveTouch: Value {
        public var on: Bool
        public init(on: Bool) { self.on = on }
    }

    public enum WholeLineState: String, Value { case unsupported, notDownloaded, downloading, preparing, ready, failed }

    public struct WholeLine: Value {
        public var on: Bool
        public var state: WholeLineState
        @Null public var progress: Double?
        @Null public var failure: String?
        public var sizeText: String
        @Null public var installedSizeText: String?
        public init(on: Bool, state: WholeLineState, progress: Double? = nil, failure: String? = nil, sizeText: String, installedSizeText: String?) {
            (self.on, self.state, self.progress, self.failure) = (on, state, progress, failure)
            (self.sizeText, self.installedSizeText) = (sizeText, installedSizeText)
        }
    }

    public struct Keyboard: Value {
        public var ready: Bool
        public var setUp: Bool
        public var pastesWithoutAsking: Bool
        public var groups: [KeyboardGroup]
        public var hapticStrength: String
        public var hapticStrengthOptions: [Option]
        public var adaptiveTouch: AdaptiveTouch
        public var wholeLine: WholeLine
        public init(ready: Bool, setUp: Bool, pastesWithoutAsking: Bool, groups: [KeyboardGroup], hapticStrength: String,
                    hapticStrengthOptions: [Option], adaptiveTouch: AdaptiveTouch, wholeLine: WholeLine) {
            (self.ready, self.setUp, self.pastesWithoutAsking, self.groups) = (ready, setUp, pastesWithoutAsking, groups)
            (self.hapticStrength, self.hapticStrengthOptions) = (hapticStrength, hapticStrengthOptions)
            (self.adaptiveTouch, self.wholeLine) = (adaptiveTouch, wholeLine)
        }
    }

    public struct KeyboardSet: Value {
        public var id: String
        public var on: Bool
    }

    public enum WholeLineAction: String, Value { case on, off, download, cancel, retry, remove }

    public struct WholeLineRequest: Value {
        public var action: WholeLineAction
    }

    // MARK: devices

    public enum SyncedState: String, Value { case waiting, syncing, upToDate, failed, offline, offThere, removed, notSyncing }

    public struct SyncedComputer: Value {
        public var id: String
        public var name: String
        public var state: SyncedState
        @Null public var lastSynced: Date?
        public var kinds: [SyncKind]
        @Null public var transcription: Bool?
        public init(id: String, name: String, state: SyncedState, lastSynced: Date?, kinds: [SyncKind], transcription: Bool?) {
            (self.id, self.name, self.state, self.lastSynced) = (id, name, state, lastSynced)
            self.kinds = kinds
            self.transcription = transcription
        }
    }

    public struct Devices: Value {
        public var computers: [SyncedComputer]
        public init(computers: [SyncedComputer]) { self.computers = computers }
    }

    public enum DevicePairingOutcome: String, Value { case paired, modelsOnly, syncOnly, multiple, cancelled, cameraDenied, notACode, unreachable, wrongCode, failed }

    public struct DevicePairing: Value {
        public var outcome: DevicePairingOutcome
        @Null public var name: String?
        public init(_ outcome: DevicePairingOutcome, name: String? = nil) { (self.outcome, self.name) = (outcome, name) }
    }

    // MARK: computer

    public struct ComputerName: Value {
        public var name: String
        public init(name: String) { self.name = name }
    }

    public struct ComputerPicker: Value {
        public var chosen: String
        public var options: [Option]
        public init(chosen: String, options: [Option]) { (self.chosen, self.options) = (chosen, options) }
    }

    public struct ComputerModel: Value {
        public var id: String
        public var name: String
        public var installed: Bool
        public var inUse: Bool
        @Null public var downloading: Double?
        @Null public var size: String?
        public init(id: String, name: String, installed: Bool, inUse: Bool, downloading: Double?, size: String?) {
            (self.id, self.name, self.installed, self.inUse, self.downloading, self.size) = (id, name, installed, inUse, downloading, size)
        }
    }

    public struct SharedComputer: Value {
        public var speech: ComputerPicker
        @Null public var cleanup: ComputerPicker?
        public var speechModels: [ComputerModel]
        public var cleanupModels: [ComputerModel]
        public init(speech: ComputerPicker, cleanup: ComputerPicker?, speechModels: [ComputerModel], cleanupModels: [ComputerModel]) {
            (self.speech, self.cleanup, self.speechModels, self.cleanupModels) = (speech, cleanup, speechModels, cleanupModels)
        }
    }

    public struct Computer: Value {
        @Null public var computer: ComputerName?
        public var inUse: Bool
        @Null public var reachable: Bool?
        @Null public var shared: SharedComputer?
        public var busy: Bool
        @Null public var problem: String?
        public init(computer: ComputerName?, inUse: Bool, reachable: Bool?, shared: SharedComputer?, busy: Bool, problem: String?) {
            (self.computer, self.inUse, self.reachable, self.shared, self.busy, self.problem) = (computer, inUse, reachable, shared, busy, problem)
        }
    }

    // MARK: usage

    public struct UsageQuery: Value {
        public var days: Int
        public var hidden: [String]
    }

    public struct UsageTotals: Value {
        public var requests: Int
        public var seconds: Double
        public var input: Int
        public var cached: Int
        public var output: Int
        public var cost: Double
        public var priced: Int
        public var estimated: Bool
        public init(requests: Int, seconds: Double, input: Int, cached: Int, output: Int, cost: Double, priced: Int, estimated: Bool) {
            (self.requests, self.seconds, self.input, self.cached) = (requests, seconds, input, cached)
            (self.output, self.cost, self.priced, self.estimated) = (output, cost, priced, estimated)
        }
    }

    public struct UsagePeriod: Value {
        public var start: Date
        public var total: UsageTotals
        public var providers: [String: UsageTotals]
        public init(start: Date, total: UsageTotals, providers: [String: UsageTotals]) {
            (self.start, self.total, self.providers) = (start, total, providers)
        }
    }

    public struct UsageModel: Value {
        public var provider: String
        public var name: String
        public var speech: Bool
        public var includesCleanup: Bool
        public var total: UsageTotals
        public init(provider: String, name: String, speech: Bool, includesCleanup: Bool, total: UsageTotals) {
            (self.provider, self.name, self.speech, self.includesCleanup, self.total) = (provider, name, speech, includesCleanup, total)
        }
    }

    public struct Usage: Value {
        public var now: Date
        public var total: UsageTotals
        public var periods: [UsagePeriod]
        public var providers: [String: UsageTotals]
        public var models: [UsageModel]
        public init(now: Date, total: UsageTotals, periods: [UsagePeriod], providers: [String: UsageTotals], models: [UsageModel]) {
            (self.now, self.total, self.periods, self.providers, self.models) = (now, total, periods, providers, models)
        }
    }

    // MARK: about

    public struct About: Value {
        public var version: String
        public var policyURL: String
        public var notices: [String]
        public init(version: String, policyURL: String, notices: [String]) {
            (self.version, self.policyURL, self.notices) = (version, policyURL, notices)
        }
    }

    public struct NoticeName: Value {
        public var name: String
    }
}

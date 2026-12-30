import Foundation

/// The writing style, from least to most formal. The cases are named for S1-mini's modes; the user
/// reads them as "very casual", "Casual" and "Formal.".
public enum CleanupStyle: String, CaseIterable, Codable, Sendable {
    case semiCasual = "semi-casual", semiFormal = "semi-formal", formal

    /// A saved "casual", the removed lowest style, reads as very casual.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let saved = try container.decode(String.self)
        guard let style = Self(rawValue: saved == "casual" ? Self.semiCasual.rawValue : saved) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown writing style \(saved)")
        }
        self = style
    }
}

/// The speech recognition model, as on the desktop. FluidVoice's Parakeet TDT v3 fine-tunes and
/// Cohere Transcribe 2 run on the Neural Engine through FluidAudio.
public enum SpeechModel: RawRepresentable, CaseIterable, Codable, Hashable, Sendable {
    /// Cohere Transcribe 2 Nano by Cohere Labs, 8-bit: 14 languages. The default.
    case cohereNano
    /// Cohere Transcribe 2 by Cohere Labs: fewest mistakes, and the largest download and memory.
    case cohere
    /// Fluid Speech Pro, 8-bit: fewer errors on accented English.
    case balanced
    case custom(String)

    public static let allCases: [Self] = [.cohereNano, .cohere, .balanced]
    public var isCustom: Bool { if case .custom = self { return true }; return false }

    public init?(rawValue: String) {
        switch rawValue {
        case "cohere_transcribe_2_nano": self = .cohereNano
        case "cohere_transcribe_2": self = .cohere
        case "fluid_speech_pro": self = .balanced
        default:
            guard ImportedModel.valid(rawValue, kind: "speech") else { return nil }
            self = .custom(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .cohereNano: "cohere_transcribe_2_nano"
        case .cohere: "cohere_transcribe_2"
        case .balanced: "fluid_speech_pro"
        case .custom(let id): id
        }
    }

    /// Where it is installed under `Models`. FluidAudio loads Fluid Speech Pro as Parakeet v3, from a
    /// folder named after that model's repository.
    public var folder: String {
        switch self {
        case .cohereNano: "cohere-transcribe-2.0-nano"
        case .cohere: "cohere-transcribe-2.0"
        case .balanced: "fluid-speech-pro/parakeet-tdt-0.6b-v3"
        case .custom(let id): "imports/\(id)"
        }
    }

    /// Whether it runs through FluidAudio's Cohere pipeline rather than Parakeet's.
    public var isCohere: Bool { self == .cohereNano || self == .cohere }

    /// The model installed in `directory`, as `folder` names it.
    public static func installed(in directory: URL) -> SpeechModel? {
        if let custom = Self(rawValue: directory.lastPathComponent), custom.isCustom { return custom }
        return allCases.first { directory.path.hasSuffix("/" + $0.folder) }
    }

    /// The peak memory the keyboard must have left to load it (including one-time Core ML
    /// compilation). The Neural Engine holds the weights, which iOS does not count against the
    /// keyboard's limit; this is what the keyboard itself needs while loading.
    public var keyboardRoom: Int {
        switch self {
        case .balanced, .cohereNano, .custom: 64 * 1_048_576
        case .cohere: 320 * 1_048_576
        }
    }

    /// The steady non-ANE memory this speech model keeps after loading, used when checking whether
    /// an AI Text Cleanup model also fits beside it inside the keyboard's limit. Measured on
    /// physical iPhone 15 Pro: Cohere Transcribe 2 Nano holds +15 to +20 MiB warm steady (32 MiB
    /// with margin); Fluid Speech Pro holds +38 to +43 MiB (48 MiB with margin).
    public var keyboardSteadyRoom: Int {
        switch self {
        case .cohereNano: 32 * 1_048_576
        case .balanced, .custom: 48 * 1_048_576
        case .cohere: 320 * 1_048_576
        }
    }

    /// Whether it fits in a keyboard that iOS lets use `limit` bytes in all and that used
    /// `started` bytes before any model loaded. A nil limit, as in the simulator, fits everything.
    public func fitsKeyboard(limit: Int?, started: Int) -> Bool {
        guard let limit else { return true }
        return limit >= started + keyboardRoom
    }
}

/// What `Models` keeps: the files of every model TalkMate offers, and the keyboard's typing model.
/// Anything else there was left by a model TalkMate no longer offers, or by a download, so retiring
/// a model takes only removing its case: its files go at the next launch.
public enum ModelsFolder {
    /// What to delete, as paths under `Models`, given the names at its top (`top`) and in its
    /// `cleanup` folder (`cleanup`). `installs` are the paths under `Models` that the offered
    /// models' downloads put there, such as S1-mini's licence beside its weights: they stay too,
    /// or the model would no longer count as installed.
    public static func leftovers(top: [String], cleanup: [String], installs: [String]) -> [String] {
        let typing = TypingLMModelStore.folderName
        let kept = Set(SpeechModel.allCases.compactMap { $0.folder.split(separator: "/").first.map(String.init) })
            .union(["imports", cleanupFolder, typing, TypingLMModelStore.release.asset + ".partial"])
        let keptCleanup = Set((CleanupModel.allCases.map(\.file) + installs)
            .filter { $0.hasPrefix(cleanupFolder + "/") }
            .map { String($0.dropFirst(cleanupFolder.count + 1)) })
        return top.filter { !kept.contains($0) && !$0.hasPrefix(".\(typing).") }
            + cleanup.filter { !keptCleanup.contains($0) }.map { "\(cleanupFolder)/\($0)" }
    }

    /// The folder every cleanup model's file is in.
    static let cleanupFolder = "cleanup"
}

/// The AI Text Cleanup model, as on the desktop.
public enum CleanupModel: RawRepresentable, CaseIterable, Codable, Hashable, Sendable {
    /// MiniDictate 01 by MiniDictate contributors, a fine-tune of S1-mini by Superwhisper. It takes
    /// S1-mini's prompt and runs as S1-mini does. Default on devices with 8 GB+ RAM.
    case miniDictate
    /// S1-mini by Superwhisper: keeps every word, creates lists, and follows the writing style.
    /// The default on 8 GB+ devices before MiniDictate 01.
    case precise
    /// Emberon-2 by Promethic Labs: smallest memory footprint (~16 MiB peak), so it fits even on
    /// 6 GB iPhones (~131 MiB keyboard limit). It ignores the writing style and never formats lists.
    /// Default on devices with less than 8 GB RAM.
    case lite
    case custom(String)

    public static let allCases: [Self] = [.miniDictate, .precise, .lite]
    public var isCustom: Bool { if case .custom = self { return true }; return false }

    public init?(rawValue: String) {
        switch rawValue {
        case "minidictate_01": self = .miniDictate
        case "s1_mini": self = .precise
        case "emberon_2": self = .lite
        default:
            guard ImportedModel.valid(rawValue, kind: "text") else { return nil }
            self = .custom(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .miniDictate: "minidictate_01"
        case .precise: "s1_mini"
        case .lite: "emberon_2"
        case .custom(let id): id
        }
    }

    /// Physical memory threshold (bytes) at or above which an iOS device has 8 GB+ RAM and
    /// defaults to MiniDictate 01 rather than Lite (`Emberon-2`). 6 GB iPhones report
    /// ~5.5–6.0 GB; 8 GB iPhones report ~7.5–8.0 GB.
    public static let preciseDefaultMinimumMemory: UInt64 = 7_000_000_000

    /// The default cleanup model for a device with `physicalMemory` bytes of RAM:
    /// MiniDictate 01 on 8 GB+ devices, Lite (`Emberon-2`) on devices with less RAM.
    public static func defaultModel(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> CleanupModel {
        physicalMemory >= preciseDefaultMinimumMemory ? .miniDictate : .lite
    }

    /// Where its weights are installed under `Models`.
    public var file: String {
        switch self {
        case .miniDictate: "cleanup/s1-mini-minidictate-01-q4_k_m.gguf"
        case .precise: "cleanup/s1-mini-q4_k_m.gguf"
        case .lite: "cleanup/Emberon-2-Q4_K_M.gguf"
        case .custom(let id): "imports/\(id)/model.gguf"
        }
    }
}

extension CleanupModel {
    /// The peak non-ANE memory the keyboard must have left for this model to load and clean,
    /// measured on physical iPhone 15 Pro with `use_extra_bufts = false`, Q8_0 KV cache + Flash
    /// Attention, `n_ubatch = 16`, and dynamic context sizing:
    /// - Lite (`Emberon-2`): +15.5 MiB peak -> 32 MiB budget (fits 6 GB+ iPhones and all iPads).
    /// - Precise (`S1-mini`): +78 to +100 MiB peak -> 112 MiB budget (fits 8 GB+ iPhones beside
    ///   Cohere Transcribe 2 Nano and all iPads; blocked on 6 GB iPhones). MiniDictate 01 has
    ///   S1-mini's layers in a smaller file, so it gets the same budget.
    /// - Imports share this budget after the file and architecture checks in ImportedModel.
    public var keyboardRoom: Int { (self == .lite ? 32 : 112) * 1_048_576 }

    /// Whether this model fits, beside `speech`, in a keyboard that iOS lets use `limit` bytes in
    /// all and that used `started` bytes before any model loaded. Uses `speech.keyboardSteadyRoom`
    /// because cleanup never loads concurrently with speech compilation. A nil limit, as in the
    /// simulator, fits everything.
    public func fitsKeyboard(limit: Int?, started: Int, beside speech: SpeechModel) -> Bool {
        guard let limit else { return true }
        return limit >= started + speech.keyboardSteadyRoom + keyboardRoom
    }
}

/// The cleanup model's Context setting: flowing text, or a greeting, body and sign-off.
public enum WritingFormat: String, CaseIterable, Codable, Sendable {
    case general, email
}

public struct VoiceShortcut: Codable, Equatable, Sendable {
    /// Names the shortcut on every device it syncs to.
    public let id: String
    public let phrase: String
    /// Nil means the spoken phrase also works when typed.
    public let typedVersion: String?
    public var typedPhrase: String { typedVersion ?? phrase }
    public let replacement: String
    /// Misspellings, lowercased. Each becomes `phrase` before expansion, so a misheard phrase still
    /// expands, as on the desktop.
    public let aliases: [String]
    /// When it was added and last changed, as `SyncStamp.now` writes them.
    public let createdAt: String
    public let updatedAt: String

    public init(phrase: String, replacement: String, aliases: [String] = [], typedVersion: String? = nil, id: String = SyncStamp.newID(),
                createdAt: String = SyncStamp.now(), updatedAt: String? = nil) {
        self.id = id
        self.phrase = phrase
        self.typedVersion = Self.customType(typedVersion, phrase: phrase)
        self.replacement = replacement
        self.aliases = aliases
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    public static func customType(_ typedVersion: String?, phrase: String) -> String? {
        let value = Vocabulary.collapsed(typedVersion ?? "")
        return value.isEmpty || value.lowercased() == Vocabulary.collapsed(phrase).lowercased() ? nil : value
    }

    public static func typedConflict(phrase: String, typedVersion: String?, others: [VoiceShortcut]) -> String? {
        let typed = customType(typedVersion, phrase: phrase) ?? Vocabulary.collapsed(phrase)
        guard !typed.isEmpty, let owner = others.first(where: { $0.typedPhrase.lowercased() == typed.lowercased() }) else { return nil }
        return "“\(typed)” is already used by the shortcut \(owner.phrase)"
    }

    /// The user's edit of this shortcut: the same shortcut on every device, changed now.
    public func edited(phrase: String, replacement: String, aliases: [String], typedVersion: String?) -> VoiceShortcut {
        VoiceShortcut(phrase: phrase, replacement: replacement, aliases: aliases, typedVersion: typedVersion, id: id, createdAt: createdAt, updatedAt: SyncStamp.now())
    }

    private enum CodingKeys: String, CodingKey { case id, phrase, replacement, aliases, typedVersion, createdAt, updatedAt }

    /// Shortcuts saved before misspellings or sync existed load with no misspellings and a new id.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        phrase = try container.decode(String.self, forKey: .phrase)
        typedVersion = Self.customType(try container.decodeIfPresent(String.self, forKey: .typedVersion), phrase: phrase)
        replacement = try container.decode(String.self, forKey: .replacement)
        aliases = container.contains(.aliases) ? try container.decode([String].self, forKey: .aliases) : []
        id = container.contains(.id) ? try container.decode(String.self, forKey: .id) : SyncStamp.newID()
        createdAt = container.contains(.createdAt) ? try container.decode(String.self, forKey: .createdAt) : SyncStamp.now()
        updatedAt = container.contains(.updatedAt) ? try container.decode(String.self, forKey: .updatedAt) : createdAt
    }
}

/// Saved in TalkMate's shared storage. The keyboard shows the Shortcuts and can change the
/// style while recording.
public struct DictationSettings: Codable, Equatable, Sendable {
    public var cleanup = true
    public var style = CleanupStyle.semiFormal
    public var format = WritingFormat.general
    public var vocabulary: [VocabularyTerm] = []
    public var shortcuts: [VoiceShortcut] = []
    /// Whether a dictation keeps the full stop it ends with. Off by default, as on the desktop: a final
    /// full stop reads oddly in chats, and without it typing can continue the sentence.
    public var fullStop = false
    /// Whether spoken numbers, punctuation, symbols and line breaks are written out before cleanup.
    public var spokenFormatting = false
    /// The chosen speech model. Settings saved before `speechDefaultMove` read as Cohere Transcribe
    /// 2 Nano, so an update moves everyone to it once, keeping the model they had installed to
    /// switch back to. A saved model TalkMate no longer offers also reads as Nano.
    public var speechModel = SpeechModel.cohereNano
    /// The last move of everyone to the default speech model these settings have had.
    public var speechDefaultMove = Self.speechDefaultMove
    /// Raised to move everyone to the default speech model once more, as the desktop's
    /// `speech_default.move` does.
    public static let speechDefaultMove = 1
    /// Use the device's default only when there is no saved choice or the model is retired.
    public var cleanupModel = CleanupModel.defaultModel()
    /// Older versions need this marker to keep a saved choice when they read these settings.
    private var cleanupDefaultMove = 1
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case cleanup, style, format, vocabulary, shortcuts, fullStop, spokenFormatting,
             speechModel, speechDefaultMove, cleanupModel, cleanupDefaultMove
    }

    /// A missing or unreadable field keeps its default rather than failing the whole record, so
    /// settings saved by an older or newer TalkMate keep the user's vocabulary and shortcuts. Those
    /// two lists are the exception: an unreadable one fails the record. Read as empty, it would be
    /// saved over the user's list and synced to every device as deleted.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cleanup = (try? container.decodeIfPresent(Bool.self, forKey: .cleanup)) ?? cleanup
        style = (try? container.decodeIfPresent(CleanupStyle.self, forKey: .style)) ?? style
        format = (try? container.decodeIfPresent(WritingFormat.self, forKey: .format)) ?? format
        if container.contains(.vocabulary) { vocabulary = try container.decode([VocabularyTerm].self, forKey: .vocabulary) }
        if container.contains(.shortcuts) { shortcuts = try container.decode([VoiceShortcut].self, forKey: .shortcuts) }
        fullStop = (try? container.decodeIfPresent(Bool.self, forKey: .fullStop)) ?? fullStop
        spokenFormatting = (try? container.decodeIfPresent(Bool.self, forKey: .spokenFormatting)) ?? spokenFormatting
        speechModel = (try? container.decodeIfPresent(SpeechModel.self, forKey: .speechModel)) ?? speechModel
        // Saved before the latest move: the default speech model replaces the one chosen, once.
        let moved = (try? container.decodeIfPresent(Int.self, forKey: .speechDefaultMove)) ?? 0
        if moved < Self.speechDefaultMove { speechModel = .cohereNano }
        cleanupModel = (try? container.decodeIfPresent(CleanupModel.self, forKey: .cleanupModel)) ?? cleanupModel
    }
}

/// Sync or the keyboard changed the entry after the user opened the editor or requested deletion.
public struct StaleEdit: Error {}

extension DictationSettings {
    /// Undo delays deletion. Only remove the version that was on screen when Delete was tapped.
    public mutating func delete(_ word: VocabularyTerm) throws {
        guard let index = vocabulary.firstIndex(of: word) else { throw StaleEdit() }
        vocabulary.remove(at: index)
    }

    public mutating func delete(_ shortcut: VoiceShortcut) throws {
        guard let index = shortcuts.firstIndex(of: shortcut) else { throw StaleEdit() }
        shortcuts.remove(at: index)
    }

    public mutating func save(_ word: VocabularyTerm, replacing original: VocabularyTerm?) throws {
        let index = vocabulary.firstIndex { $0.id == word.id }
        guard index.map({ vocabulary[$0] }) == original else { throw StaleEdit() }
        let others = vocabulary.filter { $0.id != word.id }
        _ = try Vocabulary.validate(word.term, misspellings: word.aliases.isEmpty ? nil : word.aliases, existing: others)
        if let index { vocabulary[index] = word } else { vocabulary.append(word) }
    }

    public mutating func save(_ shortcut: VoiceShortcut, replacing original: VoiceShortcut?) throws {
        let index = shortcuts.firstIndex { $0.id == shortcut.id }
        guard index.map({ shortcuts[$0] }) == original else { throw StaleEdit() }
        let others = shortcuts.filter { $0.id != shortcut.id }
        _ = try ShortcutMisspellings.validate(shortcut.phrase, misspellings: shortcut.aliases.isEmpty ? nil : shortcut.aliases, others: others)
        guard VoiceShortcut.typedConflict(phrase: shortcut.phrase, typedVersion: shortcut.typedVersion, others: others) == nil else {
            throw TextValidationError.duplicate(shortcut.phrase)
        }
        if let index { shortcuts[index] = shortcut } else { shortcuts.append(shortcut) }
    }
}

public enum CleanupOutcome: String, Codable, Sendable {
    case raw, cleaned, failed, timedOut, invalidOutput, protectedTermLost, truncated
}

/// History and Recents share this entry. DictationRecordings keeps its audio separately on this device.
public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let rawText: String
    public let finalText: String
    public let outcome: CleanupOutcome
    public init(id: UUID, createdAt: Date, rawText: String, finalText: String, outcome: CleanupOutcome) {
        self.id = id
        self.createdAt = createdAt
        self.rawText = rawText
        self.finalText = finalText
        self.outcome = outcome
    }
    /// The keyboard dates History at recording start, before setup can observe it recording.
    public func delivered(insertion: UUID?, previous: UUID?, entered: Date) -> Bool {
        id == insertion && id != previous && createdAt >= entered && hasTranscript
    }

    /// The recording is in History, but speech recognition has not supplied any words yet.
    public static func noTranscript(id: UUID, createdAt: Date) -> Self {
        Self(id: id, createdAt: createdAt, rawText: "", finalText: "", outcome: .raw)
    }

    public var hasTranscript: Bool { !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Whether AI cleanup changed the text, so "Undo AI edits" has something to show.
    public var hasAIEdit: Bool { rawText != finalText && (outcome == .cleaned) }
    /// History is kept for 30 days.
    public static let retention: TimeInterval = 30 * 24 * 3600
}


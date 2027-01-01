import Foundation
import Testing
@testable import TalkMateCore

@Test func cleanupDefaultFollowsDeviceMemoryAndReplacesRetiredModels() throws {
    // 4 GB and 6 GB devices default to Lite (Emberon-2); 8 GB+ devices default to MiniDictate 01.
    #expect(CleanupModel.defaultModel(physicalMemory: 4_000_000_000) == .lite)
    #expect(CleanupModel.defaultModel(physicalMemory: 5_800_000_000) == .lite)
    #expect(CleanupModel.defaultModel(physicalMemory: 6_442_450_944) == .lite)
    #expect(CleanupModel.defaultModel(physicalMemory: 7_500_000_000) == .miniDictate)
    #expect(CleanupModel.defaultModel(physicalMemory: 8_000_000_000) == .miniDictate)
    #expect(CleanupModel.defaultModel(physicalMemory: 16_000_000_000) == .miniDictate)
    let expectedDefault = CleanupModel.defaultModel()
    let missing = try JSONDecoder().decode(DictationSettings.self, from: Data(#"{"cleanup":true,"style":"casual"}"#.utf8))
    #expect(missing.cleanupModel == expectedDefault && DictationSettings().cleanupModel == expectedDefault)
    // Users upgrading from the retired S1-ASR-Cleanup model switch to this device's default even
    // after `cleanupDefaultMove`, while keeping every other saved setting intact.
    let retired = try JSONDecoder().decode(
        DictationSettings.self,
        from: Data(#"{"cleanup":true,"cleanupModel":"s1_asr_cleanup","cleanupDefaultMove":1,"style":"formal","vocabulary":[{"term":"TalkMate","aliases":[]}]}"#.utf8)
    )
    #expect(retired.cleanupModel == expectedDefault)
    #expect(retired.style == .formal && retired.vocabulary.map(\.term) == ["TalkMate"])
}

/// Keep a saved choice even in settings from before the old one-time move.
@Test func aSavedCleanupModelStaysWhenTheDefaultChanges() throws {
    for model in CleanupModel.allCases {
        let saved = try JSONEncoder().encode(["cleanupModel": model.rawValue])
        let picked = try JSONDecoder().decode(DictationSettings.self, from: saved)
        #expect(picked.cleanupModel == model)
        let encoded = try JSONEncoder().encode(picked)
        let fields = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        #expect(fields?["cleanupDefaultMove"] as? Int == 1)
        let reread = try JSONDecoder().decode(DictationSettings.self, from: encoded)
        #expect(reread.cleanupModel == model)
    }
}

@Test func anUpdateMovesEveryoneToCohereNanoOnceThenKeepsTheirPick() throws {
    let older = try JSONDecoder().decode(DictationSettings.self, from: Data(#"{"cleanup":true}"#.utf8))
    #expect(older.speechModel == .cohereNano && DictationSettings().speechModel == .cohereNano)
    let beforeTheMove = try JSONDecoder().decode(DictationSettings.self, from: Data(#"{"speechModel":"fluid_speech_pro"}"#.utf8))
    #expect(beforeTheMove.speechModel == .cohereNano)
    // Saved again after the move, a pick stays.
    var picked = beforeTheMove
    picked.speechModel = .balanced
    let reread = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(picked))
    #expect(reread.speechModel == .balanced)
}

@Test func aSavedFluidSpeechMiniReadsAsCohereNanoAndKeepsTheRest() throws {
    let saved = try JSONDecoder().decode(DictationSettings.self, from: Data(
        #"{"speechModel":"fluid_speech_mini","speechDefaultMove":1,"fullStop":true}"#.utf8))
    #expect(saved.speechModel == .cohereNano)
    #expect(saved.fullStop)
    #expect(SpeechModel(rawValue: "fluid_speech_mini") == nil)
}

@Test func onlyOfferedModelsAndTheTypingModelStayInModels() {
    let leftovers = ModelsFolder.leftovers(
        top: ["cohere-transcribe-2.0-nano", "fluid-speech-pro", "cleanup", "parakeet-tdt-0.6b-v3",
              "typing-lm-v1", ".typing-lm-v1.unpacking-1234", "HexTypingLM-38M-v1-fp16.zip.partial",
              "installed.sha256"],
        cleanup: ["s1-mini-q4_k_m.gguf", "Emberon-2-Q4_K_M.gguf", "s1-asr-cleanup-v1.0-Q4_K_M.gguf", "LICENSE", "README.md"],
        installs: ["cleanup/LICENSE", "cleanup/README.md", "cleanup/s1-mini-q4_k_m.gguf", "fluid-speech-pro/model.mlmodelc"])
    #expect(leftovers == ["parakeet-tdt-0.6b-v3", "installed.sha256", "cleanup/s1-asr-cleanup-v1.0-Q4_K_M.gguf"])
}

/// S1-mini's download puts its licence and readme beside its weights. Deleting them as leftovers
/// made TalkMate count S1-mini as not installed at every launch, and download them again.
/// MiniDictate 01's licence and notice have names of their own, so both models' files stay.
@Test func aCleanupModelsOtherDownloadedFilesStay() {
    let both = ModelsFolder.leftovers(
        top: ["cleanup"],
        cleanup: ["s1-mini-q4_k_m.gguf", "LICENSE", "README.md", "s1-mini-minidictate-01-q4_k_m.gguf",
                  "s1-mini-minidictate-01-LICENSE", "s1-mini-minidictate-01-NOTICE"],
        installs: ["cleanup/LICENSE", "cleanup/README.md", "cleanup/s1-mini-minidictate-01-LICENSE",
                   "cleanup/s1-mini-minidictate-01-NOTICE"])
    #expect(both.isEmpty)
}

@Test func vocabularyValidationPreservesCanonicalSpelling() throws {
    #expect(try Vocabulary.validate("  TalkMate  Pro \n", existing: []) == "TalkMate Pro")
    #expect(throws: TextValidationError.self) { try Vocabulary.validate("talkmate", existing: [VocabularyTerm("TalkMate")]) }
    #expect(throws: TextValidationError.self) { try Vocabulary.validate("AI", existing: []) }
}

@Test func statsCountWordsAndStreaksLikeTheDesktop() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 19, hour: 9)))
    func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: -offset, to: now)! }
    // Active yesterday and the day before, a gap, then a three-day run.
    let entries = [(day(0), ""), (day(3), "  "), (day(1), "one two three"), (day(1), "four"), (day(2), "five six"),
                   (day(4), "a"), (day(5), "b"), (day(6), "c"), (day(40), "too old for the week")]
    let stats = DictationStats(entries: entries.map { (date: $0.0, text: $0.1) }, now: now, calendar: calendar)
    #expect(stats.today.words == 0)
    #expect(stats.week.count == 7 && stats.week.last?.date == calendar.startOfDay(for: now))
    #expect((stats.weekWords, stats.weekDictations) == (9, 6))
    // Before today's first dictation, the streak still counts through yesterday.
    #expect((stats.currentStreak, stats.bestStreak) == (2, 3))
    #expect(stats.activity.count == 30)
}

@Test func wordsAreTheTextBetweenWhitespace() {
    // Every ASCII and Latin character, the general punctuation with its unusual spaces, and marks that join.
    let characters = [0..<0x250, 0x300..<0x310, 0x2000..<0x2070, 0xFE00..<0xFE10].joined()
        .compactMap { UnicodeScalar(UInt32($0)).map { String($0) } }
    let texts = characters.flatMap { ["\($0)", "a\($0)b", " \($0) ", "\($0)a\($0)\($0)b\($0)", "é \($0)’", "\r\n\($0)\n—\($0)\r\n"] } + [
        "", " ", "one", " one  two\r\nthree\n\n", "“It’s” — fine…", "café – déjà vu", "a \u{301}b c", "你好 世界", "👋 hi", "👩‍👩‍👧 ok"
    ]
    for text in texts {
        #expect(DictationStats.wordCount(text) == text.split(whereSeparator: \.isWhitespace).count, "\(text.debugDescription)")
    }
}

/// Days of 23 and 25 hours, and days that start at 1:00 because midnight was skipped.
@Test(arguments: ["UTC", "America/New_York", "Asia/Kolkata", "Asia/Beirut", "America/Santiago", "Australia/Lord_Howe"])
func statsPutEveryDictationOnItsOwnDay(zone: String) throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: zone))
    let start = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1)))
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 12)))
    // Every half hour of the year, and the last moment before each.
    let dates = (0..<365 * 48).flatMap { half in [0, -0.001].map { start.addingTimeInterval(Double(half) * 1800 + $0) } }.filter { $0 >= start }
    let expected = Dictionary(grouping: dates, by: calendar.startOfDay(for:)).mapValues(\.count)
    for order in [dates, dates.reversed(), dates.enumerated().sorted { ($0.offset * 7919) % 104_729 < ($1.offset * 7919) % 104_729 }.map(\.element)] {
        let stats = DictationStats(entries: order.map { (date: $0, text: "two words") }, now: now, calendar: calendar, activityDays: 365)
        for day in stats.activity { #expect(day.dictations == expected[day.date, default: 0] && day.words == day.dictations * 2) }
        #expect(stats.activity.reduce(0) { $0 + $1.dictations } == dates.count)
    }
}

@Test func theRemovedCasualStyleReadsAsVeryCasual() throws {
    let saved = try JSONDecoder().decode(DictationSettings.self, from: Data(#"{"style":"casual"}"#.utf8))
    #expect(saved.style == .semiCasual)
}

@Test func savedSettingsKeepWhatTheyCanRead() throws {
    // An earlier record had only the style and shortcuts; a later one may add fields or styles.
    let older = Data(#"{"style":"formal","shortcuts":[{"phrase":"sig","replacement":"Thanks"}]}"#.utf8)
    let settings = try JSONDecoder().decode(DictationSettings.self, from: older)
    #expect((settings.style, settings.cleanup, settings.vocabulary.isEmpty, settings.fullStop) == (.formal, true, true, false))
    #expect(settings.shortcuts.map(\.phrase) == ["sig"] && settings.shortcuts[0].replacement == "Thanks")
    let newer = Data(#"{"style":"poetic","cleanup":false,"vocabulary":[{"term":"TalkMate","aliases":[]}],"tone":1}"#.utf8)
    let kept = try JSONDecoder().decode(DictationSettings.self, from: newer)
    #expect((kept.style, kept.cleanup, kept.vocabulary.map(\.term)) == (.semiFormal, false, ["TalkMate"]))
}

@Test func settingsSavedBeforeTheFormatExistedReadAsGeneral() throws {
    #expect(try JSONDecoder().decode(DictationSettings.self, from: Data("{\"cleanup\":true}".utf8)).format == .general)
}

@Test func spokenFormattingDefaultsOffAndRoundTrips() throws {
    #expect(!DictationSettings().spokenFormatting)
    let legacy = try JSONDecoder().decode(DictationSettings.self, from: Data(#"{"cleanup":true}"#.utf8))
    #expect(!legacy.spokenFormatting)
    var enabled = DictationSettings()
    enabled.spokenFormatting = true
    let reread = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(enabled))
    #expect(reread.spokenFormatting)
}

@Test func deliveredTextDropsTheFullStopOnlyWhenNothingFollowsThenExpandsShortcuts() {
    var settings = DictationSettings()
    settings.shortcuts = [VoiceShortcut(phrase: "my email", replacement: "a@b.co")]
    let end = DocumentContext(before: "", after: "")
    #expect(DeliveredText.apply("Send it to my email.", cleaned: true, settings: settings, context: end) == "Send it to a@b.co")
    let middle = DocumentContext(before: "", after: " Thanks")
    #expect(DeliveredText.apply("Send it now.", cleaned: true, settings: settings, context: middle) == "Send it now.")
    settings.fullStop = true
    #expect(DeliveredText.apply("Send it now.", cleaned: true, settings: settings, context: end) == "Send it now.")
}

@Test func aCleanupModelRunsInTheKeyboardOnlyWhereItsMemoryAllows() {
    let mb = KeyboardMemoryPolicy.megabyte
    // 6 GB iPhone (~131 MiB cap, 20 MiB start): Lite fits beside Cohere Nano and Fluid Speech Pro;
    // Precise stays blocked so it never crashes 6 GB keyboards.
    #expect(CleanupModel.lite.fitsKeyboard(limit: 131 * mb, started: 20 * mb, beside: .cohereNano))
    #expect(CleanupModel.lite.fitsKeyboard(limit: 131 * mb, started: 20 * mb, beside: .balanced))
    #expect(!CleanupModel.precise.fitsKeyboard(limit: 131 * mb, started: 20 * mb, beside: .cohereNano))
    // 8 GB iPhone 15 Pro (176 MiB cap, 20–24 MiB start): both Lite and Precise fit beside
    // Cohere Nano; beside Fluid Speech Pro (48 MiB steady), Lite fits while Precise stays gated.
    #expect(CleanupModel.lite.fitsKeyboard(limit: 176 * mb, started: 24 * mb, beside: .cohereNano))
    #expect(CleanupModel.precise.fitsKeyboard(limit: 176 * mb, started: 24 * mb, beside: .cohereNano))
    #expect(CleanupModel.lite.fitsKeyboard(limit: 176 * mb, started: 24 * mb, beside: .balanced))
    #expect(!CleanupModel.precise.fitsKeyboard(limit: 176 * mb, started: 24 * mb, beside: .balanced))
    // iPad Pro M5 (289 MiB cap, 30 MiB start): both cleanup models fit beside Nano and Pro.
    #expect(CleanupModel.precise.fitsKeyboard(limit: 289 * mb, started: 30 * mb, beside: .cohereNano))
    #expect(CleanupModel.precise.fitsKeyboard(limit: 289 * mb, started: 30 * mb, beside: .balanced))
    // Full Cohere Transcribe 2 (320 MiB steady) leaves no room on a 289 MiB iPad.
    #expect(!CleanupModel.precise.fitsKeyboard(limit: 289 * mb, started: 30 * mb, beside: .cohere))
    #expect(CleanupModel.precise.fitsKeyboard(limit: 500 * mb, started: 40 * mb, beside: .cohere))
    // Where iOS sets no limit, as in the simulator, every model fits.
    #expect(CleanupModel.allCases.allSatisfy { $0.fitsKeyboard(limit: nil, started: 0, beside: .cohere) })
}

@Test func aSpeechModelRunsInTheKeyboardOnlyWhereItsMemoryAllows() {
    let mb = KeyboardMemoryPolicy.megabyte
    // 6 GB (~131 MB) and 8 GB (~176 MB) iPhone keyboard limits leave room for Cohere Nano, not Cohere 2.
    #expect(SpeechModel.cohereNano.fitsKeyboard(limit: 131 * mb, started: 20 * mb))
    #expect(SpeechModel.cohereNano.fitsKeyboard(limit: 84 * mb, started: 20 * mb))
    #expect(!SpeechModel.cohereNano.fitsKeyboard(limit: 84 * mb - 1, started: 20 * mb))
    #expect(!SpeechModel.cohere.fitsKeyboard(limit: 300 * mb, started: 40 * mb))
    #expect(SpeechModel.allCases.allSatisfy { $0.fitsKeyboard(limit: nil, started: 0) })
}

@Test func setupAcceptsNewlyDeliveredRecordingsDatedBeforeTheFirstPoll() {
    let entered = Date(), before = UUID(), id = UUID()
    let start = entered.addingTimeInterval(0.1)
    let entry = HistoryEntry(id: id, createdAt: start, rawText: "Hello", finalText: "Hello", outcome: .raw)
    #expect(entry.delivered(insertion: id, previous: nil, entered: entered))
    #expect(entry.delivered(insertion: id, previous: before, entered: entered))
    #expect(!entry.delivered(insertion: id, previous: id, entered: entered))
    #expect(!entry.delivered(insertion: before, previous: nil, entered: entered))
    #expect(!entry.delivered(insertion: id, previous: nil, entered: entered.addingTimeInterval(0.25)))
    #expect(!HistoryEntry.noTranscript(id: id, createdAt: start).delivered(insertion: id, previous: nil, entered: entered))
}

@Test func staleEditsCannotReplaceLearnedAliasesOrSyncedShortcutText() throws {
    var settings = DictationSettings()
    let word = VocabularyTerm("TalkMate")
    let shortcut = VoiceShortcut(phrase: "sign off", replacement: "Thanks")
    try settings.save(word, replacing: nil)
    try settings.save(shortcut, replacing: nil)
    settings.vocabulary = VocabularyLearning.adding(heard: "talk mate", term: word.term, to: settings.vocabulary)
    let synced = shortcut.edited(phrase: shortcut.phrase, replacement: "Regards", aliases: [], typedVersion: nil)
    try settings.save(synced, replacing: shortcut)
    #expect(throws: StaleEdit.self) {
        try settings.save(word.edited(term: "TalkMate Pro", aliases: []), replacing: word)
    }
    #expect(throws: StaleEdit.self) {
        try settings.save(shortcut.edited(phrase: "bye", replacement: "Thanks", aliases: [], typedVersion: nil), replacing: shortcut)
    }
    #expect(settings.vocabulary.first?.aliases == ["talk mate"])
    #expect(settings.shortcuts == [synced])
    settings.shortcuts = []
    #expect(throws: StaleEdit.self) { try settings.save(shortcut, replacing: synced) }
    #expect(settings.shortcuts.isEmpty)
}

@Test func savedListsOnlyMigrateMissingFields() throws {
    let decoder = JSONDecoder()
    let legacy = Data(#"{"vocabulary":[{"term":"Hello"}],"shortcuts":[{"phrase":"Hi","replacement":"Hello"}]}"#.utf8)
    let settings = try decoder.decode(DictationSettings.self, from: legacy)
    #expect(settings.vocabulary.first?.aliases == [])
    #expect(settings.shortcuts.first?.aliases == [])
    #expect(try decoder.decode(DictationSettings.self, from: JSONEncoder().encode(settings)) == settings)
    for (list, fields) in [("vocabulary", #""term":"Hello""#), ("shortcuts", #""phrase":"Hi","replacement":"Hello""#)] {
        for value in ["null", "false"] {
            let bad = Data(#"{"\#(list)":\#(value)}"#.utf8)
            #expect(throws: DecodingError.self) { try decoder.decode(DictationSettings.self, from: bad) }
            for key in ["aliases", "id", "createdAt", "updatedAt"] {
                let entry = Data(#"{"\#(list)":[{\#(fields),"\#(key)":\#(value)}]}"#.utf8)
                #expect(throws: DecodingError.self) { try decoder.decode(DictationSettings.self, from: entry) }
            }
        }
    }
}

@Test func aSpeechModelIsFoundByItsFolder() {
    // Existing destinations in Resources/model-manifest.json.
    #expect(SpeechModel.cohereNano.folder == "cohere-transcribe-2.0-nano")
    #expect(SpeechModel.cohere.folder == "cohere-transcribe-2.0")
    #expect(SpeechModel.balanced.folder == "fluid-speech-pro/parakeet-tdt-0.6b-v3")
    let root = URL(fileURLWithPath: "/Models")
    for model in SpeechModel.allCases {
        #expect(SpeechModel.installed(in: root.appendingPathComponent(model.folder)) == model)
    }
}

@Test func reimportRepairsMissingAndDamagedModelFiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = "custom-text-" + String(repeating: "a", count: 64)
    let folder = root.appendingPathComponent(id)
    let installed = folder.appendingPathComponent("model.gguf")
    let verified = Data("good".utf8)
    for name in ["first", "missing", "corrupt"] {
        if name == "missing" { try FileManager.default.removeItem(at: installed) }
        if name == "corrupt" { try Data("oops".utf8).write(to: installed) }
        let stage = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        try verified.write(to: stage.appendingPathComponent("model.gguf"))
        let receipt = ImportedModel(id: id, name: name, bytes: 4, prefix: "", suffix: "")
        try receipt.install(from: stage)
        #expect(try Data(contentsOf: installed) == verified)
        let saved = try Data(contentsOf: folder.appendingPathComponent("model.json"))
        #expect(try JSONDecoder().decode(ImportedModel.self, from: saved) == receipt)
    }
}

@Test func importsKeepTheirIdentityAcrossLaunchesWithoutAcceptingPaths() throws {
    let hash = String(repeating: "1", count: 64)
    var settings = DictationSettings()
    settings.speechModel = try #require(SpeechModel(rawValue: "custom-speech-" + hash))
    settings.cleanupModel = try #require(CleanupModel(rawValue: "custom-text-" + hash))
    let saved = try JSONEncoder().encode(settings)
    let loaded = try JSONDecoder().decode(DictationSettings.self, from: saved)
    #expect(loaded.speechModel == settings.speechModel && loaded.cleanupModel == settings.cleanupModel)
    #expect(loaded.cleanupModel.file == "imports/custom-text-" + hash + "/model.gguf")
    #expect(SpeechModel(rawValue: loaded.cleanupModel.rawValue) == nil)
    #expect(CleanupModel(rawValue: "custom-text-../../file") == nil)
    #expect(ModelsFolder.leftovers(top: ["imports"], cleanup: [], installs: []).isEmpty)
    #expect(ImportedModel.repository("https://huggingface.co/user/repo/") == "user/repo")
    #expect(ImportedModel.repository("https://example.com/user/repo") == nil)
    #expect(ImportedModel.repository("../repo") == nil)
}

@Test func interruptedImportsLeaveInstalledModelsAndOtherFilesAlone() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let partial = root.appendingPathComponent(UUID().uuidString)
    let installed = root.appendingPathComponent("custom-text-" + String(repeating: "a", count: 64))
    let file = root.appendingPathComponent(UUID().uuidString)
    for folder in [partial, installed] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    try Data([1]).write(to: partial.appendingPathComponent("model.gguf"))
    try Data([2]).write(to: file)
    ImportedModel.discardInterrupted(in: root)
    #expect(!fm.fileExists(atPath: partial.path))
    #expect(fm.fileExists(atPath: installed.path))
    #expect(fm.fileExists(atPath: file.path))
}

@Test func keyboardRejectsOversizedModelsEvenWhenHighlyCompressed() {
    let id = "custom-text-" + String(repeating: "a", count: 64)
    func model(_ bytes: Int64) -> LocalModel? {
        ImportedModel(id: id, name: "Local", bytes: bytes, prefix: "start", suffix: "end").model
    }
    #expect(model(730_909_024) != nil)
    #expect(model(ImportedModel.maximumCleanupBytes + 1) == nil)
    #expect(ImportedModel.fitsCleanupArchitecture(layers: 16, width: 2048, vocabulary: 65536))
    #expect(!ImportedModel.fitsCleanupArchitecture(layers: 48, width: 4096, vocabulary: 65536))
}

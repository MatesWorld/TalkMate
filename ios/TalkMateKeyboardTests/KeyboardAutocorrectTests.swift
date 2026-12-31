import TalkMateCore
import Testing
import UIKit

@MainActor
struct KeyboardAutocorrectTests {
    @Test func lingoboardUsesTheBundledModelAndRespectsTheSwitch() async throws {
        #expect(KeyboardSetting.lingoboard.appleDefault)
        let keyboard = try TypedKeyboard("muchas ", lingoboard: true)
        keyboard.type("gracais")
        let dictionary = keyboard.controller.dictionary
        let deadline = ContinuousClock.now + .seconds(15)
        while dictionary.lingoboardPrediction == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(keyboard.controller.requestedWord == Lingoboard.Request(before: "muchas gracais"))
        #expect(dictionary.lingoboardPrediction?.candidate == "gracias")
        keyboard.type(" ")
        #expect(keyboard.field.text == "muchas gracias ")
        keyboard.delete()
        keyboard.bar.onSuggestion?(0)
        #expect(keyboard.field.text == "muchas gracais")

        // Start fresh so Undo's keep-as-typed preference cannot mask a request.
        let disabled = try TypedKeyboard("muchas ", lingoboard: false)
        disabled.type("gracais")
        #expect(Lingoboard.Request(before: disabled.field.text) != nil)
        #expect(disabled.controller.requestedWord == nil)
        disabled.type(" ")
        #expect(disabled.field.text != "muchas gracias ")
        disabled.type("teh ")
        #expect(disabled.field.text.hasSuffix(" the "))
    }

    @Test func lingoboardIgnoresPrivateTokensAndUnrelatedResults() throws {
        for text in ["user@example.com", "file.txt", "https://example.com", "API", "getData", "a1b", "`code wster"] {
            #expect(Lingoboard.Request(before: text) == nil)
        }
        let dictionary = TypingDictionary(journalURL: nil)
        let request = try #require(Lingoboard.Request(before: "i need some wster"))
        let baseline = dictionary.suggestions(for: "wster", completing: true, before: "other wster").autocorrection
        // Pick a different valid candidate from the built-in spelling guess.
        let matching = dictionary.suggestions(for: "wster", completing: true, before: "i need some wster").autocorrection
        let candidate = matching == "water" || baseline == "water" ? "winter" : "water"
        try #require(candidate != matching && candidate != baseline)
        dictionary.lingoboardPrediction = .init(request: request, candidate: candidate, keep: false)
        #expect(dictionary.suggestions(for: "wster", completing: true, before: "i need some wster").autocorrection == candidate)
        #expect(dictionary.suggestions(for: "wster", completing: true, before: "other wster").autocorrection == baseline)
        dictionary.recordKept("wster")
        #expect(dictionary.suggestions(for: "wster", completing: true, before: "i need some wster").autocorrection == nil)
    }

    @Test func typingNeverReplacesAWordWithAnEmoji() throws {
        let keyboard = try TypedKeyboard("I want ")
        let dictionary = keyboard.controller.dictionary
        dictionary.setLexicon([("pizza", "🍕"), ("hbd", "🎂"), ("ily", "I love you ❤️")])
        keyboard.type("pizza ")
        #expect(keyboard.field.text == "I want pizza ")
        keyboard.type("hbd.")
        #expect(keyboard.field.text == "I want pizza hbd.")
        keyboard.type(" ily ")
        #expect(keyboard.field.text == "I want pizza hbd. I love you ❤️ ")
        for (word, emoji) in [("pizza", "🍕"), ("hbd", "🎂")] {
            let suggestions = dictionary.suggestions(for: word, completing: true)
            #expect(suggestions.emoji == emoji)
            #expect(suggestions.autocorrection == nil)
        }
        #expect(dictionary.textReplacement(for: "Pizza") == "🍕")
    }

    @Test func aShortcutForAnEmojiNeedsATap() throws {
        let keyboard = try TypedKeyboard("I want ")
        keyboard.controller.fullAccess = true
        keyboard.controller.typedShortcuts = .init([.init(phrase: "pizza", replacement: "🍕"), .init(phrase: "sig", replacement: "Thanks, Anshy")])
        keyboard.type("pizza sig ")
        #expect(keyboard.field.text == "I want pizza Thanks, Anshy ")
        keyboard.type("pizza")
        keyboard.bar.onSuggestion?(1)
        #expect(keyboard.field.text == "I want pizza Thanks, Anshy 🍕 ")
    }

    @Test(arguments: ["🍕", "🍕\u{200B}"], [false, true])
    func aDoubleSpaceStillEndsASentenceAfterAnEmojiShortcut(replacement: String, keptWithATap: Bool) throws {
        let keyboard = try TypedKeyboard("I want ")
        keyboard.controller.readSettings = { [.shortcuts, .periodShortcut] }
        keyboard.controller.viewWillAppear(false)
        keyboard.controller.fullAccess = true
        keyboard.controller.typedShortcuts = .init([.init(phrase: "pizza", replacement: replacement)])
        keyboard.type("pizza")
        if keptWithATap { keyboard.bar.onSuggestion?(0) }
        keyboard.type("  ")
        #expect(keyboard.field.text == "I want pizza. ")
    }

    /// The keyboard goes by the character alone. Check it against what iOS draws. A symbol that can be
    /// either, like a plain ♥, may wait for a tap too.
    @Test func everySymbolDrawnAsEmojiNeedsATap() {
        let font = UIFont.systemFont(ofSize: 17)
        func isDrawnAsEmoji(_ text: String) -> Bool {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
            return (CTLineGetGlyphRuns(line) as? [CTRun] ?? []).contains {
                let drawn = (CTRunGetAttributes($0) as NSDictionary)[kCTFontAttributeName] as? UIFont
                return drawn?.fontName.contains("Emoji") == true
            }
        }
        #expect(isDrawnAsEmoji("🍕") && !isDrawnAsEmoji("a"))
        let symbols = (0x80...0x1FAFF).compactMap(Unicode.Scalar.init).filter(\.properties.isEmoji)
        let missed = symbols.flatMap { symbol in ["", "\u{FE0E}", "\u{FE0F}"].map { "\(symbol)\($0)" } }
            .filter { isDrawnAsEmoji($0) && !EmojiText.isOnlyEmoji($0) }
        #expect(missed == [])
    }

    @Test func anUndoneTextReplacementStaysUndone() throws {
        let keyboard = try TypedKeyboard("ok ")
        keyboard.controller.dictionary.setLexicon([("omw", "On my way!")])
        keyboard.type("omw ")
        #expect(keyboard.field.text == "ok On my way! ")
        keyboard.delete()
        keyboard.bar.onSuggestion?(0)
        #expect(keyboard.field.text == "ok omw")
        keyboard.type(" omw ")
        #expect(keyboard.field.text == "ok omw omw ")
    }

    @Test func dismissingTheKeyboardEndsRetroactiveSuppression() throws {
        let keyboard = try TypedKeyboard()
        keyboard.controller.readSettings = { [.autocorrect, .spatialAutocorrect] }
        keyboard.controller.viewWillAppear(false)
        keyboard.type("were going ")
        try #require(SmartPunctuation.plain(keyboard.field.text) == "we're going ")
        keyboard.delete()
        #expect(keyboard.field.text == "were going ")
        keyboard.field.text = ""
        keyboard.controller.selectionDidChange(nil)
        keyboard.type("were going ")
        #expect(keyboard.field.text == "were going ")
        keyboard.controller.viewWillDisappear(false)
        keyboard.field.text = ""
        keyboard.controller.viewWillAppear(false)
        keyboard.type("were going ")
        #expect(SmartPunctuation.plain(keyboard.field.text) == "we're going ")
    }

    private func letterLayout() -> LetterLayout {
        let keys = ["qwertyuiop", "asdfghjkl", "zxcvbnm"].enumerated().flatMap { row, letters in
            letters.enumerated().map { index, letter in
                let rect = CGRect(x: index * 40, y: row * 50, width: 40, height: 50)
                return LetterKey(letter: letter, cap: rect, hitArea: rect, row: row)
            }
        }
        return LetterLayout(keys: keys, space: nil, context: "test")
    }

    @Test func repeatedWordsAreProtectedOnlyAfterThreeEligibleSessions() throws {
        let dictionary = TypingDictionary(journalURL: nil)
        let word = "bilkulji"
        let layout = letterLayout()
        let taps = try word.map { letter in
            let key = try #require(layout.keys.first { $0.letter == letter })
            let point = CGPoint(x: key.cap.midX, y: key.cap.midY)
            return try #require(KeyTap(letter: String(letter), point: point, down: point, slid: false))
        }
        var document = UUID()
        let reading = TapReading(taps: taps, layout: layout)
        func typeWord(then next: String = " hai", interrupted: Bool = false) {
            var proxy = RetroactiveWordRepair.ProxySnapshot(document: document, rawBefore: word, after: nil, selectedText: nil, now: 1)
            dictionary.considerWord(word, separator: " ", reading: reading, in: proxy)
            if interrupted { dictionary.interruptTyping() }
            proxy.rawBefore = word + next
            dictionary.confirmPreviousWord(in: proxy)
        }
        dictionary.setLexicon([(word, word)])
        dictionary.setVocabulary(nil)
        typeWord()
        dictionary.endSession()
        dictionary.setLexicon([])
        var settings = DictationSettings()
        settings.vocabulary = [VocabularyTerm(word)]
        dictionary.setVocabulary(settings)
        typeWord()
        dictionary.endSession()
        dictionary.setVocabulary(nil)
        dictionary.spatialEnabled = false
        typeWord()
        dictionary.spatialEnabled = true
        dictionary.learnEnabled = false
        typeWord()
        dictionary.learnEnabled = true
        typeWord(then: " ")
        dictionary.endSession()
        // Dictation, paste and shortcut insertion all interrupt an unfinished candidate.
        dictionary.setVocabulary(nil)
        typeWord(interrupted: true)
        dictionary.endSession()
        let firstField = document, secondField = UUID()
        for session in 1...3 {
            dictionary.setVocabulary(nil)
            #expect(dictionary.suggestions(for: word, completing: true, before: word, reading: reading).autocorrection == nil)
            for field in [firstField, secondField, firstField] {
                document = field
                typeWord()
            }
            dictionary.endSession()
            #expect(dictionary.ownWords.contains(word) == (session == 3))
        }
        #expect(dictionary.suggestions(for: word, completing: true).autocorrection == nil)
        #expect(dictionary.retroactiveProtection().rejected.contains(word))
        dictionary.learnEnabled = false
        #expect(!dictionary.ownWords.contains(word))
    }

    @Test func restoringAWordProtectsItOnSpaceAndInLaterSessions() {
        let dictionary = TypingDictionary(journalURL: nil)
        let proxy = RetroactiveWordRepair.ProxySnapshot(document: UUID(), rawBefore: "kal", after: nil, selectedText: nil, now: 1)
        for attempt in 1...2 {
            dictionary.recordAutocorrected(typed: "kal", final: "pal", separator: " ", in: proxy)
            var edit = proxy
            if attempt == 1 {
                edit.rawBefore = "pal"
                dictionary.willErase(in: edit)
            } else {
                edit.rawBefore = ""
                edit.selectedText = "pal"
                edit.after = " "
                dictionary.checkPendingEdits(in: edit)
                dictionary.willReplaceSelection(in: edit)
            }
            #expect(dictionary.suggestions(for: "kal", completing: true).autocorrection == nil)
            dictionary.didFinish("kal")
            #expect(dictionary.retroactiveProtection().suppressedInSession.contains("kal"))
            #expect(dictionary.suggestions(for: "kal", completing: true).autocorrection == nil)
            dictionary.endSession()
            #expect(dictionary.retroactiveProtection().rejected.contains("kal") == (attempt == 2))
        }
        #expect(dictionary.retroactiveProtection().suppressedInSession.isEmpty)
        #expect(dictionary.suggestions(for: "Kal", completing: true).autocorrection == nil)
        dictionary.learnEnabled = false
        #expect(dictionary.retroactiveProtection().rejected.isEmpty)
        var field = proxy
        field.rawBefore = "hai"
        dictionary.recordAutocorrected(typed: "hai", final: "hat", separator: " ", in: field)
        field.rawBefore = "hat"
        dictionary.willErase(in: field)
        dictionary.didFinish("hai")
        #expect(dictionary.retroactiveProtection().suppressedInSession.isEmpty)
    }

    @Test func retypingACompoundAfterErasingBothWordsKeepsIt() {
        let dictionary = TypingDictionary(journalURL: nil)
        var proxy = RetroactiveWordRepair.ProxySnapshot(
            document: UUID(), rawBefore: "open fastpath", after: nil, selectedText: nil, now: 1
        )
        dictionary.recordAutocorrected(typed: "fastpath", final: "fast path", separator: " ", in: proxy)
        for tail in ["fast path", "fast pat", "fast pa", "fast p", "fast ", "fast", "fas", "fa", "f"] {
            proxy.rawBefore = "open " + tail
            dictionary.willErase(in: proxy)
        }
        dictionary.didFinish("fastpath")
        #expect(dictionary.retroactiveProtection().suppressedInSession.contains("fastpath"))
    }

    @Test func restoringInASlidingContextWindowCountsAsARejection() {
        let dictionary = TypingDictionary(journalURL: nil)
        let original = RetroactiveWordRepair.ProxySnapshot(
            document: UUID(), rawBefore: "a long message says kal", after: " after lunch", selectedText: nil, now: 1
        )
        for _ in 0..<2 {
            dictionary.recordAutocorrected(typed: "kal", final: "pal", separator: " ", in: original)
            var edit = original
            edit.rawBefore = " long message says pal "
            edit.after = " after lunc"
            dictionary.checkPendingEdits(in: edit)
            edit.rawBefore = "long message says pal"
            dictionary.willErase(in: edit)
            for tail in ["pa", "p", "", "k", "ka", "kal"] {
                edit.rawBefore = "message says " + tail
                dictionary.checkPendingEdits(in: edit)
            }
            dictionary.didFinish("kal")
            #expect(dictionary.retroactiveProtection().suppressedInSession.contains("kal"))
            dictionary.endSession()
        }
        #expect(dictionary.retroactiveProtection().rejected.contains("kal"))
    }

    @Test func editingAnotherOccurrenceDoesNotRejectTheCorrection() {
        let dictionary = TypingDictionary(journalURL: nil)
        let original = RetroactiveWordRepair.ProxySnapshot(document: UUID(), rawBefore: "pal and kal", after: nil, selectedText: nil, now: 1)
        for selecting in [false, true] {
            dictionary.recordAutocorrected(typed: "kal", final: "pal", separator: " ", in: original)
            var other = original
            other.rawBefore = selecting ? "" : "pal"
            other.after = " and pal "
            if selecting {
                other.selectedText = "pal"
                dictionary.willReplaceSelection(in: other)
            } else {
                dictionary.willErase(in: other)
            }
            dictionary.didFinish("kal")
            #expect(!dictionary.retroactiveProtection().suppressedInSession.contains("kal"))
        }
        #expect(!dictionary.retroactiveProtection().rejected.contains("kal"))
    }

    @Test func aLegacySuggestionsFileStillAllowsNewLearning() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"entries":[],"kept":[]}"#.utf8).write(to: url)
        let dictionary = TypingDictionary(journalURL: { url })
        for _ in 0..<2 { dictionary.recordKept("hai", undone: "hat") }
        dictionary.endSession()
        let reopened = TypingDictionary(journalURL: { url })
        #expect(reopened.ownWords.contains("hai"))
    }

    @Test func anUnreadableJournalIsPreservedAndRetriedNextSession() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let unreadable = Data("invalid".utf8)
        try unreadable.write(to: url)
        let dictionary = TypingDictionary(journalURL: { url })
        dictionary.recordKept("hai", undone: "hat")
        dictionary.endSession()
        // A fresh load runs behind any queued writes.
        let other = TypingDictionary(journalURL: { url })
        #expect(other.ownWords.isEmpty)
        #expect(try Data(contentsOf: url) == unreadable)
        var saved = TypingJournal()
        for _ in 0..<2 { saved.record(.undone, typed: "pal", final: "kal") }
        try JSONEncoder().encode(saved).write(to: url)
        dictionary.learnEnabled = true
        #expect(dictionary.ownWords.contains("kal"))
    }

    @Test func dynamicHitTargetsFollowTheWordAndTeachTheKeysNothing() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let dictionary = TypingDictionary(journalURL: { url })
        let layout = letterLayout()
        // On D's key, just under E's.
        let high = CGPoint(x: 100, y: 52)
        #expect(dictionary.letter(at: high, under: "d", layout: layout, readsWord: true, before: "say th") == "e")
        #expect(dictionary.letter(at: high, under: "d", layout: layout, readsWord: true, before: "we ha") == "d")
        #expect(dictionary.letter(at: high, under: "d", layout: layout, readsWord: false, before: "say th") == "d")
        #expect(dictionary.letter(at: CGPoint(x: 100, y: 75), under: "d", layout: layout, readsWord: true, before: "say th") == "d")
        // Learn how I type takes where the finger landed on the key under it, never on a claimed key.
        let own = try #require(KeyTap(letter: "d", point: high, down: high, slid: false))
        let claimed = try #require(KeyTap(letter: "e", point: high, down: high, slid: false, claimed: true))
        for _ in 0..<20 {
            dictionary.recordTap(own, layout: layout)
            dictionary.recordTap(claimed, layout: layout)
        }
        dictionary.endSession()
        // A fresh load runs behind the queued save.
        _ = TypingDictionary(journalURL: { url }).ownWords
        let offsets = try JSONDecoder().decode(TypingJournal.self, from: Data(contentsOf: url)).offsets(on: layout)
        #expect(offsets["d"] != nil && offsets["e"] == nil)
    }
}

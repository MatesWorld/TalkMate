import TalkMateCore
import Testing
import UIKit

@MainActor
struct KeyboardMemoryLifecycleTests {
    /// iOS can keep an input view long after its controller goes away. Hold on to those
    /// views here too, so releasing the controller alone cannot make this test pass.
    @Test func dismissedKeyboardsReleaseTheirKeysAndBar() async throws {
        let cycles = 20, warmup = 4
        var inputs: [UIView] = []
        var footprints: [Double] = []
        for _ in 0..<cycles {
            weak var keys: TypingKeyboardView?
            weak var bar: KeyboardBarView?
            try autoreleasepool {
                let controller = KeyboardViewController()
                let input = try #require(controller.view)
                inputs.append(input)
                let stack = try #require(input.subviews.compactMap { $0 as? UIStackView }.first)
                keys = try #require(stack.arrangedSubviews.compactMap { $0 as? TypingKeyboardView }.first)
                bar = try #require(stack.arrangedSubviews.compactMap { $0 as? KeyboardBarView }.first)
                keys?.configure(.init())
                input.frame = CGRect(x: 0, y: 0, width: 393, height: 270)
                input.layoutIfNeeded()
            }
            try await Task.sleep(for: .milliseconds(50))
            try #require(keys == nil && bar == nil)
            let footprint = KeyboardMemory.footprint
            try #require(footprint > 0)
            footprints.append(Double(footprint) / Double(KeyboardMemory.megabyte))
        }
        // Allow four cycles to warm UIKit caches. A retained keyboard cost about 1 MB per cycle.
        let growth = (footprints[cycles - 1] - footprints[warmup - 1]) / Double(cycles - warmup)
        #expect(growth < 0.5, "MB per cycle: \(growth), samples: \(footprints)")
        #expect(inputs.allSatisfy { input in !input.subviews.contains { $0 is UIStackView } })
    }

    @Test func dismissingDuringFrameChecksReleasesTheController() async throws {
        weak var controller: KeyboardViewController?
        try autoreleasepool {
            let keyboard = try TypedKeyboard()
            controller = keyboard.controller
            keyboard.controller.viewDidAppear(false)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(controller == nil)
    }

    @Test func dictationButtonsAreReleasedWithTheScreen() async throws {
        let buttons = NSHashTable<BarButton>.weakObjects()
        try autoreleasepool {
            let screen = DictationScreenView()
            // Track Cancel, Done, Send and any future buttons in any order.
            for case let button as BarButton in screen.subviews { buttons.add(button) }
            try #require(buttons.count >= 3)
            screen.content = .init(action: .spinner, waveform: .processing, message: "Processing…")
            screen.content = nil
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(buttons.allObjects.isEmpty)
    }
}

@MainActor
struct EmojiKeyboardTests {
    private func results(in keyboard: TypedKeyboard, startingWith symbol: String? = nil) async throws -> InlineEmojiStrip {
        func current() -> InlineEmojiStrip? {
            keyboard.bar.subviews.compactMap { $0 as? InlineEmojiStrip }.first {
                symbol == nil || $0.matches.first?.title == symbol
            }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while current() == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        keyboard.controller.view.layoutIfNeeded()
        return try #require(current(), "Unexpected emoji results for \(keyboard.field.text)")
    }

    @Test func colonSearchUpdatesTheBarAndDeleteRestoresTheQuery() async throws {
        let keyboard = try TypedKeyboard("Try this! ")
        let height = keyboard.controller.view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height
        keyboard.type(":s")
        let strip = try await results(in: keyboard)
        #expect(!strip.isHidden && strip.bounds.height == KeyboardBarView.controlHeight)
        #expect(strip.contentSize.width > strip.bounds.width)
        #expect(strip.matches.prefix(8).contains { $0.title == "😊" })
        keyboard.type("mil")
        keyboard.controller.textDidChange(nil)
        let narrowed = try await results(in: keyboard, startingWith: "😊")
        #expect(narrowed === strip)
        #expect(keyboard.controller.view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height == height)
        let index = try #require(narrowed.matches.firstIndex { $0.title == "😇" })
        let path = IndexPath(item: index, section: 0)
        let cell = try #require(narrowed.cellForItem(at: path))
        #expect(cell.accessibilityLabel == "smiling face with halo")
        narrowed.delegate?.collectionView?(narrowed, didSelectItemAt: path)
        #expect(keyboard.field.text == "Try this! 😇")
        #expect(narrowed.superview == nil)
        keyboard.delete()
        #expect(keyboard.field.text == "Try this! :smil")
        _ = try await results(in: keyboard, startingWith: "😇")
        keyboard.type(" ")
        #expect(keyboard.field.text == "Try this! :smil ")
        #expect(!keyboard.bar.subviews.contains { $0 is InlineEmojiStrip })
    }

    @Test func pasteRemindersAreCenteredAndTappableUntilDismissed() throws {
        let bar = KeyboardBarView(state: DictationButtonState())
        var taps = 0
        bar.onNoticeAction = { taps += 1 }
        for (width, leftHanded) in [(320.0, false), (402.0, true), (1024.0, false)] {
            bar.frame = CGRect(x: 0, y: 0, width: width, height: KeyboardBarView.height)
            bar.leftHanded = leftHanded
            for notice in [KeyboardClipboardNotice.prompted, .refused] {
                bar.actionNotice = notice
                bar.layoutIfNeeded()
                let label = try #require(bar.subviews.compactMap { $0 as? UILabel }.first { !$0.isHidden })
                #expect(label.text == notice.message)
                #expect(label.textAlignment == .center)
                #expect(abs(label.frame.midX - bar.bounds.midX) < 1)
                #expect(!label.isAccessibilityElement)
                let center = CGPoint(x: bar.bounds.midX, y: KeyboardBarView.rowCenter)
                let button = try #require(bar.hitTest(center, with: nil) as? UIButton)
                #expect(button.accessibilityLabel == notice.message.replacingOccurrences(of: "\n", with: " "))
                #expect(button.frame.height >= 44)
                button.sendActions(for: .touchUpInside)
                bar.actionNotice = nil
                #expect(bar.hitTest(center, with: nil) !== button)
            }
        }
        #expect(taps == 6)
    }

    @Test func noticesTakePriorityOverEmojiSearch() throws {
        let bar = KeyboardBarView(state: DictationButtonState())
        bar.show([.init(title: "❤️", kind: .emoji)], emojiSearch: true)
        let strip = try #require(bar.subviews.compactMap { $0 as? InlineEmojiStrip }.first)
        bar.actionNotice = .prompted
        #expect(strip.isHidden)
        bar.actionNotice = nil
        #expect(!strip.isHidden)
        bar.notice = "Try again"
        #expect(strip.isHidden)
        bar.notice = nil
        bar.flash("Saved in History")
        #expect(strip.isHidden)
        #expect(bar.subviews.contains { ($0 as? UILabel)?.text == "Saved in History" && !$0.isHidden })
    }

    @Test func pickingAnEmojiInAPrivateFieldDoesNotSaveIt() throws {
        let keyboard = try TypedKeyboard(contentType: .oneTimeCode)
        keyboard.keys.onAction?(.emoji)
        let stack = try #require(keyboard.controller.view.subviews.compactMap { $0 as? UIStackView }.first)
        let picker = try #require(stack.arrangedSubviews.compactMap { $0 as? EmojiKeyboardView }.first)
        picker.onSelect?("👍🏽", "👍")
        #expect(keyboard.field.text == "👍🏽")
        let history = keyboard.controller.emojiHistory
        #expect(history.recents == EmojiGroup.defaultRecents)
        #expect(history.tones.isEmpty && history.usage.scores().isEmpty)
    }

    @Test func changingAndResettingToneKeepsOneFavourite() {
        let history = KeyboardEmojiHistory(defaults: nil)
        for symbol in ["✌🏽", "✌🏿", "✌️"] {
            history.record(symbol, preferredBase: "✌️")
            history.record("✌🏽") // A stale tap cannot bring back the previous preference.
            #expect(history.frequentlyUsed.filter { ["✌🏽", "✌🏿", "✌️"].contains($0) } == [symbol])
            #expect(history.recents.first == symbol)
            #expect(history.recents.filter { EmojiText.withoutSkinTone($0) == "✌️" } == [symbol])
            #expect(Set(history.usage.scores().keys) == ["✌️"])
        }
    }

    @Test func anOpenPickerRetapsTheNewToneInTheSameSlot() throws {
        let picker = EmojiKeyboardView()
        picker.show(recents: ["🍕", "👍🏽", "❤️"], sections: [])
        let grid = try #require(picker.subviews.compactMap { $0 as? UICollectionView }.first { !$0.isHidden })
        var inserted: [String] = []
        picker.onSelect = { symbol, _ in inserted.append(symbol) }
        for symbol in ["👍🏿", "👍"] {
            picker.updatePreferredSkinTone(base: "👍", variant: symbol)
            picker.collectionView(grid, didSelectItemAt: IndexPath(item: 1, section: 0))
        }
        #expect(inserted == ["👍🏿", "👍"])
    }

    @Test func legacyRecentsFollowTheCurrentToneOnFirstOpen() throws {
        let suite = "emoji-tests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["👍🏽", "🍕", "👍", "✌🏻", "✌🏾"], forKey: "emoji.recents")
        defaults.set(["👍": "👍🏿"], forKey: "emoji.skinTones")
        let history = KeyboardEmojiHistory(defaults: defaults)
        #expect(history.recents == ["👍🏿", "🍕", "✌️"])
        #expect(history.frequentlyUsed.prefix(3) == history.recents[...])
        history.record("👍🏽")
        let restored = KeyboardEmojiHistory(defaults: defaults)
        #expect(restored.recents == history.recents)
        #expect(Set(restored.usage.scores().keys) == ["👍"])
    }

    @Test func colonSearchLeavesOrdinaryWordsAndTimesAlone() async throws {
        let keyboard = try TypedKeyboard("Meet at 10:30 ")
        keyboard.type(":heart")
        _ = try await results(in: keyboard, startingWith: "❤️")
        keyboard.bar.onSuggestion?(0)
        keyboard.type("!")
        #expect(keyboard.field.text == "Meet at 10:30 ❤️!")
        keyboard.type(" :pizza")
        _ = try await results(in: keyboard, startingWith: "🍕")
        keyboard.type(" today")
        #expect(keyboard.field.text == "Meet at 10:30 ❤️! :pizza today")
        #expect(!keyboard.bar.subviews.contains { $0 is InlineEmojiStrip })
    }

    @Test func colonSearchCannotReplaceTextAfterTheCursorMoves() async throws {
        let keyboard = try TypedKeyboard()
        keyboard.type(":heart")
        let strip = try await results(in: keyboard, startingWith: "❤️")
        #expect(strip.matches.first?.title == "❤️")
        keyboard.field.text = "Changed elsewhere"
        keyboard.bar.onSuggestion?(0)
        #expect(keyboard.field.text == "Changed elsewhere")
        #expect(strip.superview == nil)
    }

    @Test func favouritesCarryFromThePickerToColonSearchAndBack() async throws {
        let keyboard = try TypedKeyboard()
        keyboard.keys.onAction?(.emoji)
        let stack = try #require(keyboard.controller.view.subviews.compactMap { $0 as? UIStackView }.first)
        let picker = try #require(stack.arrangedSubviews.compactMap { $0 as? EmojiKeyboardView }.first)
        for _ in 0..<5 { picker.onSelect?("💙", nil) }
        picker.onSelect?("👍🏽", "👍")
        picker.onClose?()
        #expect(keyboard.controller.emojiHistory.frequentlyUsed.first == "💙")
        #expect(keyboard.controller.emojiHistory.recents.first == "👍🏽")
        keyboard.type(" :corazon")
        _ = try await results(in: keyboard, startingWith: "💙")
        keyboard.bar.onSuggestion?(0)
        #expect(keyboard.field.text.hasSuffix("👍🏽 💙"))
        #expect(keyboard.controller.emojiHistory.recents.first == "💙")

        keyboard.keys.onAction?(.emoji)
        picker.onBeginSearch?()
        keyboard.keys.onAction?(.text("Herz"))
        let strip = try #require(picker.subviews.compactMap { $0 as? UICollectionView }.first { !$0.isHidden })
        let deadline = ContinuousClock.now + .seconds(3)
        let first = IndexPath(item: 0, section: 0)
        while ContinuousClock.now < deadline {
            keyboard.controller.view.layoutIfNeeded()
            if strip.cellForItem(at: first)?.accessibilityLabel == "blue heart" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(strip.cellForItem(at: first)?.accessibilityLabel == "blue heart")
        strip.delegate?.collectionView?(strip, didSelectItemAt: first)
        #expect(keyboard.field.text.hasSuffix("👍🏽 💙💙"))
    }

    @Test func emojiPreferencesSurviveAKeyboardRestart() throws {
        let suite = "emoji-tests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["🍕", "🍉"], forKey: "emoji.recents")
        let history = KeyboardEmojiHistory(defaults: defaults)
        #expect(history.frequentlyUsed.prefix(2) == ["🍕", "🍉"])
        history.record("👍🏽", preferredBase: "👍")
        history.record("👍🏽")
        history.record("🍕")
        let restored = KeyboardEmojiHistory(defaults: defaults)
        #expect(restored.frequentlyUsed.first == "👍🏽")
        #expect(restored.recents.first == "🍕")
        #expect(restored.tones["👍"] == "👍🏽")
        #expect(Set(restored.usage.scores().keys) == ["👍", "🍕"])
    }

    @Test func colonSearchRespectsTheEmojiSettingAndPrivateFields() async throws {
        let keyboard = try TypedKeyboard()
        keyboard.type(":heart")
        _ = try await results(in: keyboard, startingWith: "❤️")
        keyboard.controller.viewWillDisappear(false)
        keyboard.controller.readSettings = { [.predictiveText] }
        keyboard.controller.viewWillAppear(false)
        keyboard.controller.textDidChange(nil)
        let privateKeyboard = try TypedKeyboard(contentType: .oneTimeCode)
        privateKeyboard.type(":heart")
        try await Task.sleep(for: .milliseconds(100))
        for input in [keyboard, privateKeyboard] {
            #expect(!input.bar.subviews.contains { $0 is InlineEmojiStrip })
            #expect(input.field.text == ":heart")
        }
    }

    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func closeReturnsToTypingFromBrowseAndSearch(appearance: UIUserInterfaceStyle) throws {
        let controller = KeyboardViewController()
        let input = try #require(controller.view)
        input.overrideUserInterfaceStyle = appearance
        let stack = try #require(input.subviews.compactMap { $0 as? UIStackView }.first)
        let keys = try #require(stack.arrangedSubviews.compactMap { $0 as? TypingKeyboardView }.first)
        let bar = try #require(stack.arrangedSubviews.compactMap { $0 as? KeyboardBarView }.first)
        let typingHeight = controller.view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height
        input.frame = CGRect(x: 0, y: 0, width: 393, height: typingHeight)
        for searching in [false, true] {
            keys.onAction?(.emoji)
            let picker = try #require(stack.arrangedSubviews.compactMap { $0 as? EmojiKeyboardView }.first)
            if searching {
                let search = try #require(picker.subviews.first { $0.accessibilityLabel == "Search emoji" })
                #expect(search.accessibilityActivate())
            }
            input.layoutIfNeeded()
            let expected = searching
                ? EmojiKeyboardView.searchHeight(compactLandscape: false) + keys.phoneRows.height
                : EmojiKeyboardView.browseHeight(rows: 5, compactLandscape: false)
            #expect(controller.view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height == expected)
            let close = try #require(picker.accessibilityElements?.first as? BarButton)
            // iOS can still be showing the old typing height when the picker first draws.
            let search = try #require(picker.subviews.first { $0.accessibilityLabel == "Search emoji" })
            for control in [close, search] {
                #expect(input.bounds.contains(control.convert(control.bounds, to: input)))
            }
            let glyph = try #require(close.subviews.compactMap { $0 as? UIImageView }.first)
            #expect(glyph.image?.isSymbolImage == true && glyph.contentMode == .center)
            #expect(close.accessibilityLabel == "Close")
            #expect(close.accessibilityTraits.contains(.button))
            #expect(close.bounds.size == CGSize(width: 36, height: 36))
            #expect(close.point(inside: CGPoint(x: -4, y: -4), with: nil))
            #expect(close.point(inside: CGPoint(x: 39, y: 39), with: nil))
            close.sendActions(for: .touchUpInside)
            input.layoutIfNeeded()
            #expect(!keys.isHidden && !bar.isHidden && picker.isHidden)
            #expect(controller.view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height == typingHeight)
        }
    }

    @Test func lettersOnlyAppearForSearchAndDoneReturnsToTyping() throws {
        let controller = KeyboardViewController()
        let stack = try #require(controller.view.subviews.compactMap { $0 as? UIStackView }.first)
        let keys = try #require(stack.arrangedSubviews.compactMap { $0 as? TypingKeyboardView }.first)
        let bar = try #require(stack.arrangedSubviews.compactMap { $0 as? KeyboardBarView }.first)

        keys.onAction?(.emoji)
        let picker = try #require(stack.arrangedSubviews.compactMap { $0 as? EmojiKeyboardView }.first)
        #expect(!picker.isHidden && keys.isHidden && bar.isHidden)
        let search = try #require(picker.subviews.first { $0.accessibilityLabel == "Search emoji" })
        #expect(search.accessibilityActivate())
        #expect(!keys.isHidden && !picker.isHidden && bar.isHidden)
        keys.onAction?(.text("heart"))
        #expect(search.accessibilityValue == "heart")

        keys.onAction?(.emoji)
        #expect(keys.isHidden && !picker.isHidden)
        #expect(search.accessibilityActivate())
        #expect(search.accessibilityValue == "")
        keys.onAction?(.enter)
        #expect(!keys.isHidden && !bar.isHidden && picker.isHidden)
        withExtendedLifetime(controller) {}
    }
}

@MainActor
struct RecentsTests {
    @Test func pasteReminderChecksTheNextCopyOnlyAfterSettingsOpens() throws {
        let suite = "Recents.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tracker = KeyboardClipboardTracker(defaults: defaults)
        let reminder = try #require(SetupLink(url: SetupLink.pasteSettings.url))
        let next = KeyboardPasteboardSnapshot(changeCount: 2, hasStrings: true, hasURLs: false, types: ["public.utf8-plain-text"])
        #expect(tracker.shouldPointToAllowPaste(readDuration: 0, refused: true))
        reminder.settingsOpened(false, changeCount: 1, clipboard: tracker)
        SetupLink.fullAccess.settingsOpened(true, changeCount: 1, clipboard: tracker)
        #expect(!tracker.mayReadSharedCopy(next))
        reminder.settingsOpened(true, changeCount: 1, clipboard: tracker)
        #expect(!tracker.pastesWithoutAsking)
        #expect(tracker.mayReadSharedCopy(next))
        #expect(!tracker.mayReadSharedCopy(next))
    }

    @Test func aCopyCapturedForSyncIsNotReadAgainWhenRecentsOpens() throws {
        let suite = "Recents.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let copy = KeyboardViewController.newClipboardText(changeCount: 1, defaults: defaults, read: "Copied on iPad")
        #expect(copy == "Copied on iPad")
        #expect(KeyboardViewController.newClipboardText(changeCount: 1, defaults: defaults, read: "duplicate") == nil)
        #expect(KeyboardViewController.newClipboardText(changeCount: 2, defaults: defaults, read: "123456") == nil)
        #expect(KeyboardViewController.newClipboardText(changeCount: 2, defaults: defaults, read: "not read again") == nil)
        #expect(KeyboardViewController.newClipboardText(changeCount: 4, defaults: defaults, read: "sk-1234567890abcdefghijklmnop") == nil)
        #expect(KeyboardViewController.newClipboardText(changeCount: 3, defaults: defaults, read: nil) == nil)
        #expect(KeyboardViewController.newClipboardText(changeCount: 3, defaults: defaults, read: "Allowed") == "Allowed")
    }

    @Test func refusedClipboardReadCanBeRetriedUntilCaptured() throws {
        let suite = "Recents.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var reads = 0
        func read(_ text: String?) -> String? {
            reads += 1
            return text
        }
        #expect(KeyboardViewController.newClipboardText(changeCount: 0, defaults: defaults, read: read(nil)) == nil)
        #expect(KeyboardViewController.newClipboardText(changeCount: 0, defaults: defaults, read: read("Hello")) == "Hello")
        let duplicate = KeyboardViewController.newClipboardText(changeCount: 0, defaults: defaults, read: read("Hello"))
        #expect(duplicate == nil)
        #expect(reads == 2)
        #expect(KeyboardViewController.newClipboardText(changeCount: 1, defaults: defaults, read: read("Next")) == "Next")
        // iOS allowed the read. Skipping this copy in Recents must not prompt again.
        for (index, text) in [" \n", String(repeating: "a", count: ClipboardHistory.maxLength + 1)].enumerated() {
            let before = reads
            for _ in 0..<2 {
                let result = KeyboardViewController.newClipboardText(changeCount: index + 2, defaults: defaults, read: read(text))
                #expect(result == nil)
            }
            #expect(reads == before + 1)
        }
    }

    @Test func searchKeepsTheQueryWhenSwitchingSources() throws {
        let model = OptionsScreenModel()
        model.open(.recents)
        let id = UUID()
        let spoken = HistoryEntry(id: id, createdAt: Date(timeIntervalSince1970: 100), rawText: "draft",
                                  finalText: "Friday draft", outcome: .cleaned)
        let copy = ClipboardEntry(text: "  Friday link  ", id: id, copiedAt: 150_000)
        model.load(history: [spoken], recorded: [], clipboard: [copy, .init(text: "Older", copiedAt: 50_000)], shortcuts: [])
        #expect(model.items.compactMap { model.insertion(for: $0)?.text } == ["  Friday link  ", "Friday draft", "Older"])
        #expect(Set(model.items.map(\.id)).count == 3)
        model.beginSearch()
        model.type("friday")
        #expect(model.items.count == 2)
        var inserted: [OptionsScreenModel.Insertion] = []
        model.onInsert = { inserted.append($0) }
        model.pressReturn()
        model.selectFilter(.dictations)
        #expect(model.searching && model.query == "friday" && model.items.count == 1)
        let entry = try #require(model.items.first)
        model.tap(entry)
        model.selectFilter(.clipboard)
        #expect(model.items.count == 1)
        model.pressReturn()
        #expect(inserted == [.init(text: copy.text, verbatim: true), .init(text: spoken.finalText, verbatim: false),
                             .init(text: copy.text, verbatim: true)])
        model.type(" draft")
        #expect(!model.returnEnabled)
        model.selectFilter(.all)
        #expect(model.firstText == spoken.finalText)
        model.close()
        #expect(!model.searching && model.page == nil && model.query.isEmpty)
    }
}

@MainActor
struct KeyboardShortcutTests {
    @Test func copyKeepsTheListOpenAndOnlyTappingTheRowInserts() throws {
        let model = OptionsScreenModel()
        let shortcut = VoiceShortcut(phrase: "sign off", replacement: "Thanks,\nAnshy", typedVersion: "sig")
        model.open(.shortcuts)
        model.load(history: [], recorded: [], clipboard: [], shortcuts: [shortcut])
        let item = try #require(model.items.first)
        var copied: [String] = []
        var inserted: [OptionsScreenModel.Insertion] = []
        model.onCopy = { copied.append($0) }
        model.onInsert = { inserted.append($0) }

        model.copy(item)
        #expect(copied == [shortcut.replacement])
        #expect(inserted.isEmpty)
        #expect(model.notice?.text == "Copied" && model.notice?.done == true)
        #expect(model.page == .shortcuts)
        model.tap(item)
        #expect(inserted == [.init(text: shortcut.replacement, verbatim: false)])
        #expect(copied.count == 1)
    }

    @Test func returnInsertsTheTextNotThePhraseThatLeadsTheRow() {
        let model = OptionsScreenModel()
        model.open(.shortcuts)
        model.load(history: [], recorded: [], clipboard: [],
                   shortcuts: [VoiceShortcut(phrase: "my address", replacement: "1 Example Street", typedVersion: "addr")])
        var inserted: [OptionsScreenModel.Insertion] = []
        model.onInsert = { inserted.append($0) }
        model.type("addr")
        #expect(model.returnEnabled)
        model.pressReturn()
        let address = OptionsScreenModel.Insertion(text: "1 Example Street", verbatim: false)
        #expect(inserted == [address])

        model.type("zzz")
        #expect(!model.returnEnabled)
        model.pressReturn()
        #expect(inserted == [address])
        let list = model.listID
        model.clearSearch()
        #expect(model.query.isEmpty && model.listID != list)
        model.pressReturn()
        #expect(inserted == [address, address])

        model.close()
        model.open(.shortcuts)
        #expect(!model.returnEnabled)
        model.pressReturn()
        model.load(history: [], recorded: [], clipboard: [], shortcuts: [])
        #expect(!model.returnEnabled)
        model.pressReturn()
        model.load(history: [], recorded: [], clipboard: [], shortcuts: [.init(phrase: "new", replacement: "Current")])
        model.available = false
        #expect(!model.returnEnabled)
        model.pressReturn()
        #expect(inserted == [address, address])
        model.available = true
        model.pressReturn()
        #expect(inserted.last == .init(text: "Current", verbatim: false))
    }
}

@Test(arguments: [true, false])
func clearingPredictionsLeavesAModelLoadUnderWayAlone(byEmptyField: Bool) async throws {
    let found = DispatchSemaphore(value: 0)
    let model = KeyboardNeuralLM(locate: {
        found.wait()
        return nil
    }, sharedDefaults: nil, requiresNeuralEngine: false)
    model.warmUp()
    #expect(model.status == .loading)
    if byEmptyField { model.prefetchBoundary(leftContext: "") } else { model.clearPrefetch() }
    found.signal()
    for _ in 0..<200 where model.status == .loading { try await Task.sleep(for: .milliseconds(10)) }
    // Ignored, the load would stay "loading" for good, and dictation would wait for it.
    #expect(model.status == .unavailable(.notInstalled))
}

@MainActor @Test func aTypingModelRemovedInTheAppLeavesTheKeyboardsMemory() {
    let found = DispatchSemaphore(value: 0)
    let model = KeyboardNeuralLM(locate: {
        if !Thread.isMainThread { found.wait() }
        return nil
    }, sharedDefaults: nil, requiresNeuralEngine: false)
    model.warmUp()
    #expect(model.status == .loading)
    model.unloadIfRemoved()
    #expect(model.status == .unloaded)
    found.signal()
}

@Test func partialDownloadsOnlyWriteAtAValidResumePosition() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(throws: CocoaError.self) { try TypingLMInstaller.openPartial(url, at: 0) }
    try Data("abc".utf8).write(to: url)
    #expect(throws: CocoaError.self) { try TypingLMInstaller.openPartial(url, at: 4) }
    #expect(try Data(contentsOf: url) == Data("abc".utf8))
    for offset: Int64 in [3, 0] {
        let file = try TypingLMInstaller.openPartial(url, at: offset)
        try file.write(contentsOf: Data("def".utf8))
        try file.close()
        #expect(try Data(contentsOf: url) == Data((offset == 0 ? "def" : "abcdef").utf8))
    }
}

@Test func aTypingModelDownloadThatGoesOnFromAPartialFilePassesItsCheck() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let release = TypingLMModelStore.Release(
        tag: "test", asset: "model.zip", bytes: 6,
        sha256: "bef57ec7f53a6d40beb640a780a639c83bc29ac8a9816f1fc6c5c6dcd93c4721"
    )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("abc".utf8).write(to: TypingLMInstaller.partialURL(for: release, in: root))
    var passed = false
    // Six bytes are no archive, so the install still ends in an error, after the check.
    await #expect(throws: TypingLMArchive.ArchiveError.self) {
        try await TypingLMInstaller.install(release: release, root: root, fetch: { partial in
            let file = try FileHandle(forWritingTo: partial)
            try file.seekToEnd()
            try file.write(contentsOf: Data("def".utf8))
            try file.close()
        }, preparing: { passed = true })
    }
    #expect(passed)
}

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
    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func closeReturnsToTypingFromBrowseAndSearch(appearance: UIUserInterfaceStyle) throws {
        let controller = KeyboardViewController()
        let input = try #require(controller.view)
        input.overrideUserInterfaceStyle = appearance
        let stack = try #require(input.subviews.compactMap { $0 as? UIStackView }.first)
        let keys = try #require(stack.arrangedSubviews.compactMap { $0 as? TypingKeyboardView }.first)
        let bar = try #require(stack.arrangedSubviews.compactMap { $0 as? KeyboardBarView }.first)
        let typingHeight = controller.preferredContentSize.height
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
            #expect(controller.preferredContentSize.height == expected)
            let close = try #require(picker.accessibilityElements?.first as? BarButton)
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
            #expect(controller.preferredContentSize.height == typingHeight)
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
        #expect(model.notice?.text == "Copied")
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

import ObjectiveC
import class SwiftUI.UIHostingController
import TalkMateCore
import Testing
import UIKit
import WebKit

/// Types on the real keyboard with real touches, into a text field kept here.
@MainActor
final class TypedKeyboard {
    final class Field: NSObject, UITextDocumentProxy {
        var text = ""
        @objc var documentIdentifier = UUID()
        var contextLimit: Int?
        var documentContextBeforeInput: String? {
            guard !text.isEmpty else { return nil }
            return contextLimit.map { String(text.suffix($0)) } ?? text
        }
        var returnKeyType = UIReturnKeyType.default
        private var after: String?
        var contents: String { text + (selectedText ?? "") + (after ?? "") }
        var documentContextAfterInput: String? {
            get {
                guard let after, let contextLimit else { return after }
                return String(after.prefix(contextLimit))
            }
            set { after = newValue }
        }
        var selectedText: String?
        var documentInputMode: UITextInputMode? { nil }
        var hasText: Bool { !text.isEmpty }
        var autocapitalizationType = UITextAutocapitalizationType.sentences
        var autocorrectionType = UITextAutocorrectionType.default
        var spellCheckingType = UITextSpellCheckingType.default
        var keyboardType = UIKeyboardType.default
        var textContentType: UITextContentType! = nil
        var isSecureTextEntry = false
        func adjustTextPosition(byCharacterOffset offset: Int) {
            let value = contents
            let position = String.Index(utf16Offset: text.utf16.count + offset, in: value)
            text = String(value[..<position])
            selectedText = nil
            documentContextAfterInput = String(value[position...])
        }
        enum Marking { case select, ignore, insertPlain }
        var marking = Marking.select
        var hasMark = false
        var markedText: String?
        func setMarkedText(_ markedText: String, selectedRange: NSRange) {
            guard marking != .ignore else { return }
            if marking == .insertPlain { text += markedText; return }
            if let existing = self.markedText, selectedText == nil, text.hasSuffix(existing) {
                text.removeLast(existing.count)
            }
            if selectedRange.length > 0 {
                hasMark = true
                self.markedText = markedText
                selectedText = markedText
            } else {
                hasMark = !markedText.isEmpty
                self.markedText = markedText.isEmpty ? nil : markedText
                selectedText = nil
                text += markedText
            }
        }
        func unmarkText() {
            hasMark = false
            markedText = nil
        }
        func insertText(_ text: String) {
            if let existing = markedText, selectedText == nil, self.text.hasSuffix(existing) {
                self.text.removeLast(existing.count)
            }
            hasMark = false
            markedText = nil
            selectedText = nil
            self.text += text
        }
        func deleteBackward() {
            hasMark = false
            markedText = nil
            if selectedText?.isEmpty == false { selectedText = nil }
            else { _ = text.popLast() }
        }
    }

    final class Touch: UITouch {
        var point = CGPoint.zero
        var input: UIView?
        override var view: UIView? { input?.hitTest(point, with: nil) }
        override func location(in view: UIView?) -> CGPoint { input?.convert(point, to: view) ?? point }
    }

    private static var fields: [ObjectIdentifier: Field] = [:]
    /// The system provides the text field only to a keyboard on screen, so tests answer for it.
    private static let installed: Void = {
        let answer: @convention(block) (UIInputViewController) -> UITextDocumentProxy = { controller in
            MainActor.assumeIsolated { fields[ObjectIdentifier(controller)] ?? Field() }
        }
        class_addMethod(KeyboardViewController.self, #selector(getter: UIInputViewController.textDocumentProxy),
                        imp_implementationWithBlock(answer), "@@:")
        // This field has no host app to request a globe key. Asking UIKit
        // anyway logs a warning on every key refresh during the tap benchmark.
        let needsGlobe: @convention(block) (UIInputViewController) -> Bool = { _ in false }
        class_addMethod(KeyboardViewController.self, #selector(getter: UIInputViewController.needsInputModeSwitchKey),
                        imp_implementationWithBlock(needsGlobe), "B@:")
    }()

    let field = Field()
    let controller = KeyboardViewController()
    let keys: TypingKeyboardView
    let bar: KeyboardBarView

    init(_ text: String = "", contentType: UITextContentType? = nil, dictionary: TypingDictionary? = nil,
         lingoboard: Bool = false, returnSelection: Bool = false, holdForNumbers: Bool = false) throws {
        _ = Self.installed
        Self.fields[ObjectIdentifier(controller)] = field
        field.text = text
        field.textContentType = contentType
        controller.dictionary = dictionary ?? TypingDictionary(journalURL: nil)
        controller.emojiHistory = KeyboardEmojiHistory(defaults: nil)
        controller.readSettings = {
            var settings = Set(KeyboardSetting.allCases.filter { $0.appleDefault && ($0 != .lingoboard || lingoboard) })
            if returnSelection { settings.insert(.returnSelection) }
            if holdForNumbers { settings.insert(.holdForNumbers) }
            return settings
        }
        let view = try #require(controller.view)
        let stack = try #require(view.subviews.compactMap { $0 as? UIStackView }.first)
        keys = try #require(stack.arrangedSubviews.compactMap { $0 as? TypingKeyboardView }.first)
        bar = try #require(stack.arrangedSubviews.compactMap { $0 as? KeyboardBarView }.first)
        view.frame = CGRect(x: 0, y: 0, width: 402, height: 270)
        controller.viewWillAppear(false)
        view.layoutIfNeeded()
        keys.previewEnabled = false
    }

    isolated deinit {
        controller.viewWillDisappear(false)
        Self.fields[ObjectIdentifier(controller)] = nil
    }

    var layout: LetterLayout { keys.letterLayout! }

    func centre(_ key: Character) -> CGPoint {
        let cap = key == " " ? layout.space! : layout.keys.first { $0.letter == Character(key.lowercased()) }!.cap
        return CGPoint(x: cap.midX, y: cap.midY)
    }

    func press(_ point: CGPoint) -> Touch {
        let touch = Touch()
        touch.point = point
        keys.touchesBegan([touch], with: nil)
        return touch
    }

    /// The panel a held key opens, once it is there. `resting` is what the keys show without it.
    static func popup(on keys: TypingKeyboardView, over resting: [UIView]) async throws -> UIView {
        let deadline = ContinuousClock.now + .seconds(5)
        while keys.subviews == resting && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        return try #require(keys.subviews.first { !resting.contains($0) })
    }

    func tap(_ point: CGPoint) {
        let touch = press(point)
        keys.touchesEnded([touch], with: nil)
    }

    /// Taps each letter and space dead centre. A capital chooses Shift first, a lowercase letter
    /// turns off a Shift the keyboard chose, and a mark comes from the 123 page.
    func type(_ text: String) {
        for character in text {
            if character == " " || character.isLetter {
                if character.isLetter, keys.isShifted != character.isUppercase { keys.onAction?(.shift) }
                tap(centre(character))
            } else {
                keys.onAction?(.text(String(character)))
            }
        }
    }

    func delete() {
        keys.onDeleteBegan?()
        keys.onDeleteEnded?()
    }
}

@MainActor
struct KeyboardResponsivenessTests {
    private final class ModelRequest: NSObject, WKURLSchemeTask {
        let request = URLRequest(url: URL(string: "talkmate-gpu://app/models/example")!)
        var finished = false
        func didReceive(_ response: URLResponse) {}
        func didReceive(_ data: Data) {}
        func didFinish() { finished = true }
        func didFailWithError(_ error: any Error) { Issue.record("Model request failed") }
    }

    @Test func modelDeliveryWaitsForTypingButResumesOnDemand() async throws {
        let files = GPUEngineFiles(resolve: { _ in nil })
        let engine = KeyboardGPUEngine(files: files)
        let page = WKWebView()
        let cancelled = ModelRequest(), active = ModelRequest()
        var checks = 0
        engine.shouldDeferModelData = { checks += 1; return true }
        files.deferUntil = .now + .seconds(15)
        files.webView(page, start: cancelled)
        files.webView(page, start: active)
        let deadline = ContinuousClock.now + .seconds(5)
        while checks < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(checks >= 2)
        #expect(!active.finished && !cancelled.finished)
        files.webView(page, stop: cancelled)
        engine.shouldDeferModelData = { false }
        while !active.finished, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(active.finished && !cancelled.finished)
    }

    @Test func anOlderKeyboardClosingCannotHideTheNewKeyboardsPage() throws {
        let first = try TypedKeyboard()
        let second = try TypedKeyboard()
        let page = KeyboardGPUEngine.shared
        // Simulate the page already in use, without a model or recording.
        page.appeared(in: second.controller.view)
        first.controller.viewWillDisappear(false)
        #expect(page.visible)
        second.controller.viewWillDisappear(false)
        #expect(!page.visible)
    }

    @Test func firstKeyCommitsOnOpeningAndReopening() throws {
        let keyboard = try TypedKeyboard()
        keyboard.type("A")
        #expect(keyboard.field.text == "A")
        keyboard.controller.viewWillDisappear(false)
        keyboard.controller.viewWillAppear(false)
        keyboard.type("b")
        #expect(keyboard.field.text == "Ab")
    }

    @Test func quickTapsReuseTheBalloonWithoutHoldingTheKey() async throws {
        let keyboard = try TypedKeyboard("we ")
        let keys = keyboard.keys
        keys.traitOverrides.userInterfaceIdiom = .phone
        keys.updateTraitsIfNeeded()
        keys.previewEnabled = true
        let resting = keys.subviews
        let first = keyboard.press(keyboard.centre("a"))
        let popup = try #require(keys.subviews.first { !resting.contains($0) })
        let label = try #require(popup.subviews.compactMap { $0 as? UILabel }.first)
        #expect(label.text == "a")
        keys.touchesEnded([first], with: nil)
        #expect(keyboard.field.text == "we a")
        #expect(!keys.isTouching && popup.superview === keys)
        let second = keyboard.press(keyboard.centre("b"))
        #expect(label.text == "b")
        try await Task.sleep(for: .milliseconds(120))
        #expect(popup.superview === keys)
        keys.touchesEnded([second], with: nil)
        #expect(keyboard.field.text == "we ab")
        #expect(popup.superview === keys)
        try await Task.sleep(for: .milliseconds(120))
        #expect(popup.superview == nil)
    }

    @Test func movingToAnIdenticalLineCannotUndoTheWrongParagraph() throws {
        let prefix = "Other paragraph\nLast\n"
        let inserted = "First\nLast"
        let keyboard = try TypedKeyboard(prefix + inserted)
        let field = keyboard.field
        let draft = DictationDraft(.init(document: field.documentIdentifier, before: prefix, selection: nil, after: ""))
        field.contextLimit = "Last".count
        keyboard.controller.trackInsertion(inserted, draft: draft)
        try #require(keyboard.bar.showsUndo)
        field.adjustTextPosition(byCharacterOffset: -(inserted.utf16.count + 1))
        try #require(field.documentContextBeforeInput == "Last")
        keyboard.controller.selectionDidChange(nil)
        #expect(!keyboard.bar.showsUndo)
        keyboard.bar.onUndoDictation?()
        #expect(field.contents == prefix + inserted)

        field.contextLimit = nil
        field.adjustTextPosition(byCharacterOffset: inserted.utf16.count + 1)
        keyboard.controller.trackInsertion(inserted, draft: draft)
        field.documentIdentifier = UUID()
        keyboard.bar.onUndoDictation?()
        #expect(field.contents == prefix + inserted)
        #expect(!keyboard.bar.showsUndo)
    }

    @Test(arguments: [false, true])
    func holdingSpaceRespectsHaptics(enabled: Bool) async throws {
        let keyboard = try TypedKeyboard("some text")
        let keys = keyboard.keys
        keys.hapticsEnabled = enabled
        let touch = keyboard.press(keyboard.centre(" "))
        defer { keys.touchesEnded([touch], with: nil) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !keys.isDraggingCursor && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(keys.isDraggingCursor)
        #expect((keys.selectionHaptic != nil) == enabled)
    }

    @Test(arguments: ["hello", "hello "])
    func slidingDeleteBackRestoresTheEntireSwipe(prefix: String) async throws {
        let keyboard = try TypedKeyboard(prefix)
        let keys = keyboard.keys
        keys.onSwipeBegan?()
        keys.onSwipe?("world".map { keyboard.centre($0) })
        let deadline = ContinuousClock.now + .seconds(5)
        while keyboard.field.text == prefix && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let inserted = keyboard.field.text
        try #require(inserted.hasPrefix("hello ") && inserted.count > "hello w".count)
        keys.onDeleteBegan?()
        #expect(keyboard.field.text == prefix)
        keys.onDeleteSwipeBegan?(100, 20)
        for _ in 0..<2 {
            keys.onDeleteSwipeMoved?(80)
            #expect(keyboard.field.text.isEmpty)
            keys.onDeleteSwipeMoved?(100)
            #expect(keyboard.field.text == inserted)
        }
        keys.onDeleteEnded?()
        #expect(keyboard.field.text == inserted)
    }

    @Test func rolloverSlidingCancellationAndSwipeLeaveOnlyTheCurrentPreview() throws {
        let keyboard = try TypedKeyboard("we ")
        let keys = keyboard.keys
        keys.traitOverrides.userInterfaceIdiom = .phone
        keys.updateTraitsIfNeeded()
        keys.previewEnabled = true
        let resting = keys.subviews
        let first = keyboard.press(keyboard.centre("a"))
        let second = keyboard.press(keyboard.centre("b"))
        keys.touchesEnded([first], with: nil)
        #expect(keyboard.field.text == "we a")
        let popup = try #require(keys.subviews.first { !resting.contains($0) })
        let label = try #require(popup.subviews.compactMap { $0 as? UILabel }.first)
        #expect(label.text == "b")
        keys.swipeEnabled = false
        second.point = keyboard.centre("c")
        keys.touchesMoved([second], with: nil)
        #expect(label.text == "c")
        keys.touchesEnded([second], with: nil)
        #expect(keyboard.field.text == "we ac")
        keys.cancelTouches()
        #expect(popup.superview == nil)
        let third = keyboard.press(keyboard.centre("d"))
        keys.touchesCancelled([third], with: nil)
        #expect(popup.superview == nil)
        keys.swipeEnabled = true
        var swiped = false
        keys.onSwipe = { _ in swiped = true }
        let swipe = keyboard.press(keyboard.centre("a"))
        swipe.point = keyboard.centre("f")
        keys.touchesMoved([swipe], with: nil)
        #expect(popup.superview == nil)
        keys.touchesEnded([swipe], with: nil)
        #expect(swiped && keyboard.field.text == "we ac")
    }

    @Test func alternativesStillWorkWithPreviewsOff() async throws {
        let keyboard = try TypedKeyboard("we ")
        let keys = keyboard.keys
        let resting = keys.subviews
        let touch = keyboard.press(keyboard.centre("a"))
        #expect(keys.subviews == resting)
        let popup = try await TypedKeyboard.popup(on: keys, over: resting)
        let labels = popup.subviews.compactMap { $0 as? UILabel }
        let alternate = try #require(labels.first { $0.text == "á" })
        touch.point = keys.convert(alternate.center, from: popup)
        keys.touchesMoved([touch], with: nil)
        keys.touchesEnded([touch], with: nil)
        #expect(keyboard.field.text == "we á")
        #expect(popup.superview == nil)
    }

    @Test func aHeldKeyAndTheGapsBetweenTapsAreBusyOnBothDevices() throws {
        let keyboard = try TypedKeyboard("we ")
        let keys = keyboard.keys
        keys.previewEnabled = true
        keys.traitOverrides.userInterfaceIdiom = .pad
        keys.updateTraitsIfNeeded()
        keys.metrics = KeyboardFamily.pad.metrics(landscape: false)
        keys.bounds.size = CGSize(width: 834, height: 280)
        keys.configure(.init(family: .pad))
        let resting = keys.subviews
        let touch = keyboard.press(keyboard.centre("a"))
        #expect(keys.subviews == resting)
        #expect(!keys.idle(for: .milliseconds(400), now: .now + .seconds(2)))
        keys.touchesEnded([touch], with: nil)
        #expect(!keys.idle(for: .milliseconds(400)))
        #expect(keys.idle(for: .milliseconds(400), now: .now + .milliseconds(410)))
        #expect(keyboard.field.text == "we a")
    }

    @Test func onlyTheLatestWordCanBePickedAfterABurst() async throws {
        let keyboard = try TypedKeyboard("we ")
        keyboard.controller.dictionary.setLexicon([("ab", "old"), ("abc", "latest")])
        keyboard.type("ab")
        await Task.yield()
        keyboard.type("c")
        try await Task.sleep(for: .milliseconds(500))
        keyboard.bar.onSuggestion?(1)
        #expect(keyboard.field.text.trimmingCharacters(in: .whitespaces) == "we latest")
    }
}

@MainActor
struct ReturnSelectionTests {
    private func press(_ label: String, on keyboard: TypedKeyboard) throws -> TypedKeyboard.Touch {
        let controls = try #require(keyboard.keys.accessibilityElements as? [UIView])
        let key = try #require(controls.first { $0.accessibilityLabel == label })
        return keyboard.press(CGPoint(x: key.frame.midX, y: key.frame.midY))
    }

    private func waitForSelection(_ text: String?, on keyboard: TypedKeyboard) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while keyboard.field.selectedText != text, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(keyboard.field.selectedText == text)
    }

    @Test(arguments: [UIReturnKeyType.default, .go, .send])
    func selectionIsOffByDefaultAndReturnStillActsOnRelease(type: UIReturnKeyType) async throws {
        #expect(!KeyboardSetting.returnSelection.appleDefault)
        let keyboard = try TypedKeyboard("Hello world")
        keyboard.field.returnKeyType = type
        keyboard.controller.textDidChange(nil)
        let label = type == .go ? "Go" : type == .send ? "Send" : "Return"
        let touch = try press(label, on: keyboard)
        try await Task.sleep(for: .milliseconds(450))
        #expect(!keyboard.keys.isDraggingCursor)
        #expect(!keyboard.bar.showsDeselect)
        keyboard.keys.touchesEnded([touch], with: nil)
        #expect(keyboard.field.contents == "Hello world\n")
        #expect(keyboard.field.selectedText == nil)
    }

    @Test func reopeningTheKeyboardReadsTheUpdatedSettingAndHint() throws {
        let keyboard = try TypedKeyboard("Hello world")
        for enabled in [false, true, false] {
            keyboard.controller.viewWillDisappear(false)
            keyboard.controller.readSettings = { enabled ? [.returnSelection] : [] }
            keyboard.controller.viewWillAppear(false)
            keyboard.controller.view.layoutIfNeeded()
            let controls = try #require(keyboard.keys.accessibilityElements as? [UIView])
            let key = try #require(controls.first { $0.accessibilityLabel == "Return" })
            #expect((key.accessibilityHint != nil) == enabled)
        }
    }

    @Test(arguments: [UIReturnKeyType.default, .go, .send])
    func tapActsNormallyButHoldSelectsWithoutSubmitting(type: UIReturnKeyType) async throws {
        let keyboard = try TypedKeyboard("Hello world", returnSelection: true)
        keyboard.field.returnKeyType = type
        keyboard.controller.textDidChange(nil)
        let label = type == .go ? "Go" : type == .send ? "Send" : "Return"
        let touch = try press(label, on: keyboard)
        try await Task.sleep(for: .milliseconds(450))
        try #require(keyboard.keys.isSelectingText)
        touch.point.x -= 45
        keyboard.keys.touchesMoved([touch], with: nil)
        keyboard.keys.touchesEnded([touch], with: nil)
        try await waitForSelection("world", on: keyboard)
        #expect(keyboard.field.contents == "Hello world")
        keyboard.type("a")
        #expect(keyboard.field.contents == "Hello a")
        let tap = try press(label, on: keyboard)
        keyboard.keys.touchesEnded([tap], with: nil)
        #expect(keyboard.field.contents == "Hello a\n")
    }

    private func selectWord(on keyboard: TypedKeyboard, suffix: String = "world") async throws {
        let original = keyboard.field.contents
        let touch = try press("Return", on: keyboard)
        try await Task.sleep(for: .milliseconds(450))
        try #require(keyboard.keys.isSelectingText)
        touch.point.x -= CGFloat(9 * suffix.count)
        keyboard.keys.touchesEnded([touch], with: nil)
        try await waitForDeselect(on: keyboard)
        #expect(keyboard.field.selectedText == suffix)
        #expect(keyboard.field.contents == original)
    }

    private func waitForDeselect(on keyboard: TypedKeyboard) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while !keyboard.bar.showsDeselect, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(keyboard.bar.showsDeselect)
    }

    @Test func deselectRestoresInlineEmojiSearch() async throws {
        let keyboard = try TypedKeyboard("Try this! ", returnSelection: true)
        func waitForResults() async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !keyboard.bar.subviews.contains(where: { $0 is InlineEmojiStrip && !$0.isHidden }) {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        keyboard.type(":smil")
        try await waitForResults()
        try await selectWord(on: keyboard, suffix: "smil")
        #expect(!keyboard.bar.subviews.contains { $0 is InlineEmojiStrip && !$0.isHidden })
        keyboard.bar.onDeselect?()
        try await waitForResults()
        #expect(keyboard.field.contents == "Try this! :smil")
    }

    @Test func selectingTheWholeVisibleWindowAllowsDeselectAndReselect() async throws {
        let original = "Earlier text Hello world"
        let keyboard = try TypedKeyboard(original, returnSelection: true)
        keyboard.field.contextLimit = 10
        for _ in 0..<2 {
            try await selectWord(on: keyboard, suffix: "ello world")
            keyboard.bar.onDeselect?()
            #expect(!keyboard.bar.showsDeselect)
            #expect(!keyboard.field.hasMark)
            #expect(keyboard.field.text == original)
        }
    }

    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func deselectKeepsTextAndAllowsReselection(style: UIUserInterfaceStyle) async throws {
        let keyboard = try TypedKeyboard("Hello world", returnSelection: true)
        keyboard.controller.view.overrideUserInterfaceStyle = style
        try await selectWord(on: keyboard)
        keyboard.controller.view.layoutIfNeeded()
        let point = CGPoint(x: keyboard.bar.bounds.midX, y: KeyboardBarView.rowCenter)
        let button = try #require(keyboard.bar.hitTest(point, with: nil) as? UIButton)
        #expect(button.accessibilityLabel == "Deselect")
        button.sendActions(for: .touchUpInside)
        #expect(!keyboard.bar.showsDeselect)
        #expect(!keyboard.field.hasMark)
        #expect(keyboard.field.selectedText == nil)
        #expect(keyboard.field.text == "Hello world")
        try await selectWord(on: keyboard)
        keyboard.bar.onDeselect?()
        keyboard.type("x")
        #expect(keyboard.field.contents == "Hello worldx")
    }

    @Test func anotherHoldClearsThePreviousMarkEvenWhenIOSStillReportsItSelected() async throws {
        let keyboard = try TypedKeyboard("Hello world", returnSelection: true)
        try await selectWord(on: keyboard)
        try await selectWord(on: keyboard)
        keyboard.type("x")
        #expect(keyboard.field.contents == "Hello x")
        #expect(!keyboard.bar.showsDeselect)
    }

    @Test func hostDismissalClearsTheMarkAndHonoursTheNewCaret() async throws {
        let keyboard = try TypedKeyboard("Hello world", returnSelection: true)
        try await selectWord(on: keyboard)
        keyboard.field.selectedText = nil
        keyboard.field.text = "Hello w"
        keyboard.field.documentContextAfterInput = "orld"
        keyboard.controller.selectionDidChange(nil)
        #expect(!keyboard.field.hasMark)
        #expect(!keyboard.bar.showsDeselect)
        #expect(keyboard.field.contents == "Hello world")
        #expect(keyboard.field.text == "Hello w")
    }

    @Test func deselectCannotWriteIntoADifferentDocument() async throws {
        let keyboard = try TypedKeyboard("Hello world", returnSelection: true)
        try await selectWord(on: keyboard)
        keyboard.field.documentIdentifier = UUID()
        keyboard.bar.onDeselect?()
        #expect(keyboard.field.selectedText == "world")
        #expect(keyboard.field.text == "Hello ")
        #expect(!keyboard.bar.showsDeselect)
    }

    @Test func forwardSelectionCanReachTheEndOfTheVisibleWindow() async throws {
        let keyboard = try TypedKeyboard("Hello", returnSelection: true)
        keyboard.field.contextLimit = 5
        keyboard.field.documentContextAfterInput = "world again"
        let touch = try press("Return", on: keyboard)
        try await Task.sleep(for: .milliseconds(450))
        touch.point.x += 45
        keyboard.keys.touchesEnded([touch], with: nil)
        try await waitForSelection("world", on: keyboard)
        try await waitForDeselect(on: keyboard)
        keyboard.bar.onDeselect?()
        #expect(keyboard.field.text == "Helloworld")
        #expect(keyboard.field.contents == "Helloworld again")
    }

    @Test func forwardSelectionFollowsTheMovingContextWindow() async throws {
        let keyboard = try TypedKeyboard("Earlier text Hello world", returnSelection: true)
        keyboard.field.contextLimit = 10
        keyboard.field.documentContextAfterInput = " again"
        let touch = try press("Return", on: keyboard)
        try await Task.sleep(for: .milliseconds(450))
        let start = touch.point
        for (offset, expected) in [(1, " "), (4, " aga"), (2, " a"), (-1, "d")] {
            touch.point.x = start.x + CGFloat(9 * offset)
            keyboard.keys.touchesMoved([touch], with: nil)
            try await waitForSelection(expected, on: keyboard)
            #expect(keyboard.field.contents == "Earlier text Hello world again")
        }
        keyboard.keys.touchesEnded([touch], with: nil)
        keyboard.bar.onDeselect?()
        #expect(keyboard.field.text == "Earlier text Hello world")
        #expect(keyboard.field.documentContextAfterInput == " again")
    }

    @Test func selectionCrossesTheAnchorInEitherDirection() async throws {
        let keyboard = try TypedKeyboard("Hi 👋🏽", returnSelection: true)
        keyboard.field.documentContextAfterInput = " 🐈 there"
        let touch = try press("Return", on: keyboard)
        try await Task.sleep(for: .milliseconds(450))
        let start = touch.point
        for (offset, expected) in [(-3, "i 👋🏽"), (-1, "👋🏽"), (2, " 🐈"), (0, nil)] {
            touch.point.x = start.x + CGFloat(9 * offset)
            keyboard.keys.touchesMoved([touch], with: nil)
            try await waitForSelection(expected, on: keyboard)
            #expect(keyboard.field.contents == "Hi 👋🏽 🐈 there")
        }
        keyboard.keys.touchesEnded([touch], with: nil)
        #expect(keyboard.field.text == "Hi 👋🏽")
    }

    @Test func verticalMotionMatchesSpaceAndCancellationRestoresTheCaret() async throws {
        let keyboard = try TypedKeyboard("First\nabc", returnSelection: true)
        keyboard.field.documentContextAfterInput = "def\nlast"
        let touch = try press("Return", on: keyboard)
        try await Task.sleep(for: .milliseconds(450))
        touch.point.y -= 22
        keyboard.keys.touchesMoved([touch], with: nil)
        try await waitForSelection("st\nabc", on: keyboard)
        touch.point.y += 44
        keyboard.keys.touchesMoved([touch], with: nil)
        try await waitForSelection("def\nlas", on: keyboard)
        keyboard.keys.touchesCancelled([touch], with: nil)
        try await waitForSelection(nil, on: keyboard)
        try await Task.sleep(for: .milliseconds(60))
        #expect(keyboard.field.text == "First\nabc")
        #expect(keyboard.field.contents == "First\nabcdef\nlast")
    }

    @Test func holdWithoutMovementAndPrivateFieldsNeverSubmit() async throws {
        for content in [nil, UITextContentType.oneTimeCode] {
            let keyboard = try TypedKeyboard("123456", contentType: content, returnSelection: true)
            let touch = try press("Return", on: keyboard)
            try await Task.sleep(for: .milliseconds(450))
            if content != nil { touch.point.x -= 20 }
            keyboard.keys.touchesEnded([touch], with: nil)
            #expect(keyboard.field.contents == "123456")
            #expect(keyboard.field.selectedText == nil)
        }
    }

    @Test func sendKeepsItsHoldWhenTheKeysWereRebuiltBehindDictation() async throws {
        let keyboard = try TypedKeyboard("Hello world", returnSelection: true)
        keyboard.field.returnKeyType = .send
        keyboard.controller.textDidChange(nil)
        // Model the last configuration while covered, then reveal those keys.
        keyboard.keys.configure(.init(returnTitle: "send", returnSelectionEnabled: true, dictating: true))
        let touch = try press("Send", on: keyboard)
        try await Task.sleep(for: .milliseconds(450))
        try #require(keyboard.keys.isSelectingText)
        touch.point.x -= 45
        keyboard.keys.touchesEnded([touch], with: nil)
        try await waitForSelection("world", on: keyboard)
        #expect(keyboard.field.contents == "Hello world")
    }

    @Test(arguments: ["A long sentence before Hello world", "A long sentence before aaaaaaaaaaaaaaa"])
    func limitedContextNeverLosesOrDuplicatesARejectedSelection(text: String) async throws {
        for marking in [TypedKeyboard.Field.Marking.ignore, .insertPlain] {
            let keyboard = try TypedKeyboard(text, returnSelection: true)
            keyboard.field.contextLimit = 10
            keyboard.field.marking = marking
            let touch = try press("Return", on: keyboard)
            try await Task.sleep(for: .milliseconds(450))
            touch.point.x -= 45
            keyboard.keys.touchesEnded([touch], with: nil)
            try await Task.sleep(for: .milliseconds(350))
            #expect(keyboard.field.contents == text)
            #expect(keyboard.field.selectedText == nil)
        }
    }

    @Test(arguments: [false, true])
    func rejectedSelectionIsRepairedBeforeMovingTheCaretOrChangingFields(switchFields: Bool) async throws {
        for marking in [TypedKeyboard.Field.Marking.ignore, .insertPlain] {
            let keyboard = try TypedKeyboard("Hello world", returnSelection: true)
            keyboard.field.marking = marking
            let touch = try press("Return", on: keyboard)
            try await Task.sleep(for: .milliseconds(450))
            touch.point.x -= 45
            keyboard.keys.touchesMoved([touch], with: nil)
            try #require(keyboard.field.contents == "Hello world")
            if switchFields {
                keyboard.field.documentIdentifier = UUID()
                keyboard.field.text = "Another field"
            } else {
                keyboard.field.adjustTextPosition(byCharacterOffset: -1)
            }
            keyboard.controller.selectionDidChange(nil)
            keyboard.keys.touchesEnded([touch], with: nil)
            try await Task.sleep(for: .milliseconds(350))
            #expect(keyboard.field.contents == (switchFields ? "Another field" : "Hello world"))
            #expect(keyboard.field.text == (switchFields ? "Another field" : "Hello worl"))
            #expect(keyboard.field.selectedText == nil)
        }
    }

    @Test func movingInsideRepeatedTextAfterPlainInsertionNeverDuplicatesIt() async throws {
        let keyboard = try TypedKeyboard("Hello a", returnSelection: true)
        keyboard.field.contextLimit = 5
        keyboard.field.documentContextAfterInput = "aaaaa"
        keyboard.field.marking = .insertPlain
        let touch = try press("Return", on: keyboard)
        try await Task.sleep(for: .milliseconds(450))
        touch.point.x -= 9
        keyboard.keys.touchesEnded([touch], with: nil)
        #expect(keyboard.field.contents == "Hello aaaaaa")
        keyboard.field.adjustTextPosition(byCharacterOffset: -1)
        keyboard.controller.selectionDidChange(nil)
        try await Task.sleep(for: .milliseconds(350))
        #expect(keyboard.field.contents == "Hello aaaaaa")
        #expect(keyboard.field.text == "Hello ")
        #expect(!keyboard.bar.showsDeselect)
    }

    @Test func spaceStillMovesWithoutSelecting() async throws {
        let keyboard = try TypedKeyboard("Hello world")
        let touch = keyboard.press(keyboard.centre(" "))
        try await Task.sleep(for: .milliseconds(450))
        touch.point.x -= 45
        keyboard.keys.touchesMoved([touch], with: nil)
        keyboard.keys.touchesEnded([touch], with: nil)
        #expect(keyboard.field.text == "Hello ")
        #expect(keyboard.field.documentContextAfterInput == "world")
        #expect(keyboard.field.selectedText == nil)
    }

    @Test func rejectedSelectionIsRepairedBeforeTheNextKey() async throws {
        let keyboard = try TypedKeyboard("Hello world", returnSelection: true)
        keyboard.field.marking = .ignore
        let touch = try press("Return", on: keyboard)
        try await Task.sleep(for: .milliseconds(450))
        touch.point.x -= 45
        keyboard.keys.touchesEnded([touch], with: nil)
        keyboard.type("x")
        #expect(keyboard.field.contents == "Hello worldx")
    }

    @Test func selectingAcrossAnAttachmentLeavesItUntouched() async throws {
        let keyboard = try TypedKeyboard("Hi\u{FFFC}ok", returnSelection: true)
        let touch = try press("Return", on: keyboard)
        try await Task.sleep(for: .milliseconds(450))
        touch.point.x -= 45
        keyboard.keys.touchesEnded([touch], with: nil)
        #expect(keyboard.field.contents == "Hi\u{FFFC}ok")
        #expect(keyboard.field.selectedText == nil)
    }

    @Test func changedDocumentNeverReceivesAnEdit() async throws {
        let keyboard = try TypedKeyboard("Original", returnSelection: true)
        let touch = try press("Return", on: keyboard)
        try await Task.sleep(for: .milliseconds(450))
        keyboard.field.documentIdentifier = UUID()
        keyboard.field.text = "Another field"
        touch.point.x -= 36
        keyboard.keys.touchesEnded([touch], with: nil)
        #expect(keyboard.field.contents == "Another field")
        #expect(keyboard.field.selectedText == nil)
    }
}

@MainActor
struct TypingParityTests {
    @Test func nativeKeyboardTypesMatchFieldRoutes() {
        let types: [(UIKeyboardType, KeyboardInputType)] = [
            (.default, .default), (.asciiCapable, .asciiCapable), (.numbersAndPunctuation, .numbersAndPunctuation),
            (.URL, .url), (.numberPad, .numberPad), (.phonePad, .phonePad), (.namePhonePad, .namePhonePad),
            (.emailAddress, .emailAddress), (.decimalPad, .decimalPad), (.twitter, .twitter),
            (.webSearch, .webSearch), (.asciiCapableNumberPad, .asciiCapableNumberPad)
        ]
        for (native, input) in types {
            #expect(KeyboardFieldRouting.route(for: native) == KeyboardFieldRouting.route(for: input))
        }
        #expect(KeyboardFieldRouting.route(for: UIKeyboardType?.none) == KeyboardFieldRouting.route(for: KeyboardInputType?.none))
    }

    private func typed(_ text: String, after context: String = "we saw ") throws -> String {
        let keyboard = try TypedKeyboard(context)
        keyboard.type(text)
        return SmartPunctuation.plain(String(keyboard.field.text.dropFirst(context.count)))
    }

    /// "deli", a tap `depth` of the way down the space bar under C, then "ate".
    private func typeDelicate(depth: CGFloat, after context: String = "the ") throws -> TypedKeyboard {
        let keyboard = try TypedKeyboard(context)
        keyboard.type("deli")
        keyboard.tap(edgeUnderC(keyboard, depth: depth))
        #expect(keyboard.field.text == context + "deli ")
        keyboard.type("ate ")
        return keyboard
    }

    private func edgeUnderC(_ keyboard: TypedKeyboard, depth: CGFloat) -> CGPoint {
        let space = keyboard.layout.space!
        return CGPoint(x: keyboard.centre("c").x, y: space.minY + space.height * depth)
    }

    @Test func aSpaceTappedForTheLetterAboveJoinsTheWords() throws {
        #expect(try typeDelicate(depth: 0.02).field.text == "the delicate ")
        #expect(try typeDelicate(depth: 0.5).field.text == "the deli ate ")
    }

    @Test func aSpaceBeforeAWordsLastLetterJoinsToo() throws {
        let keyboard = try TypedKeyboard()
        keyboard.type("I ha")
        let space = try #require(keyboard.layout.space)
        keyboard.tap(CGPoint(x: keyboard.centre("v").x, y: space.minY + space.height * 0.02))
        keyboard.type("e ")
        #expect(keyboard.field.text == "I have ")
    }

    @Test func undoingAJoinRestoresBothWordsAndKeepsThem() throws {
        let keyboard = try typeDelicate(depth: 0.02)
        keyboard.delete()
        #expect(keyboard.field.text == "the deli ate")
        keyboard.type(" the deli")
        keyboard.tap(edgeUnderC(keyboard, depth: 0.02))
        keyboard.type("ate ")
        #expect(keyboard.field.text == "the deli ate the deli ate ")
    }

    @Test(arguments: ["@", "#", "example.org/", "`"])
    func handlesLinksAndCodeAreNeverJoined(prefix: String) throws {
        let keyboard = try typeDelicate(depth: 0.02, after: "see " + prefix)
        #expect(keyboard.field.text == "see \(prefix)deli ate ")
    }

    @Test(arguments: [
        ("andMary", "and Mary"), ("laterMary", "later Mary"), ("toJohn", "to John"), ("andI", "and I"),
        ("Marys", "Mary's"), ("Melanies", "Melanie's"), ("mary", "Mary"), ("github", "GitHub"),
        ("teh", "the"), ("dont", "don't"), ("i", "I"), ("im", "I'm"), ("DONT", "DON'T"), ("definately", "definitely"), ("irrelivant", "irrelevant"),
    ])
    func namesAndSureFixes(typed text: String, expected: String) throws {
        #expect(try typed(text + " ") == expected + " ")
    }

    @Test(arguments: [
        "getUserId", "fetchData", "parseJSON", "andData", "andMARY", "aMary", "Toms", "James", "Charles", "Lukas", "Windows",
        "brb", "HTTP", "NAD", "Rima", "kubectl", "qa",
        "https://example.org/teh", "@teh", "#teh", "user@teh", "snake_teh", "node.teh", ".github", "`teh", "`code teh",
    ])
    func wordsMeantAsTypedStay(_ text: String) throws {
        #expect(try typed(text + " ") == text + " ")
    }

    @Test func theNextWordDecidesItsAndItIs() throws {
        #expect(try typed("Its a nice day ", after: "") == "It's a nice day ")
        #expect(try typed("Its a.", after: "") == "It's a.")
        #expect(try typed("Plan A ", after: "") == "Plan A ")
        #expect(try typed("Its like ", after: "") == "It's like ")
        #expect(try typed("Its color ", after: "") == "Its color ")
        let keyboard = try TypedKeyboard()
        keyboard.type("Its like ")
        keyboard.delete()
        #expect(keyboard.field.text == "Its like ")
        keyboard.type("that. Its like ")
        #expect(SmartPunctuation.plain(keyboard.field.text).hasSuffix("Its like "))
        #expect(try typed("I think its color ", after: "") == "I think its color ")
        #expect(try typed("I hope your day ", after: "") == "I hope your day ")
        #expect(try typed("I think its like ", after: "") == "I think it's like ")
    }

    @Test(arguments: ["I am ill.", "See you next Wed.", "id.me", "I think its ", "Is that your "])
    func aWordThatMayBeAContractionWaitsForTheNext(_ text: String) throws {
        #expect(try typed(text, after: "") == text)
    }

    @Test(arguments: ["andMary.smith@example.com", "Marys.smith@example.com"])
    func aPeriodInAnAddressDoesNotCorrectTheName(_ text: String) throws {
        #expect(try typed(text) == text)
    }

    @Test func deleteKeepsTheCorrectionUntilTheUserChoosesUndo() throws {
        let keyboard = try TypedKeyboard("we saw ")
        keyboard.type("teh ")
        #expect(keyboard.field.text == "we saw the ")
        keyboard.delete()
        #expect(keyboard.field.text == "we saw the")
        keyboard.bar.onSuggestion?(0)
        #expect(keyboard.field.text == "we saw teh")
        keyboard.type(" and teh ")
        #expect(keyboard.field.text == "we saw teh and teh ")
    }

    @Test func deletingTheSeparatorIsNotARejection() throws {
        let keyboard = try TypedKeyboard("we saw ")
        keyboard.type("teh ")
        keyboard.delete()
        keyboard.type(" and teh,")
        keyboard.delete()
        #expect(keyboard.field.text == "we saw the and the")
        keyboard.delete()
        #expect(keyboard.field.text == "we saw the and th")
    }

    @Test func aCorrectionCanBeExtendedAndUndoCannotChangeAnotherWord() throws {
        let keyboard = try TypedKeyboard("she ")
        keyboard.type("recieve ")
        keyboard.delete()
        keyboard.type("s")
        #expect(keyboard.field.text == "she receives")
        keyboard.type(" teh ")
        keyboard.delete()
        keyboard.field.text = "another the"
        keyboard.bar.onSuggestion?(0)
        #expect(keyboard.field.text == "another the")
    }

    @Test func usernamesAreNeverCorrected() throws {
        let keyboard = try TypedKeyboard(contentType: .username)
        keyboard.type("andMary ")
        #expect(keyboard.field.text == "andMary ")
    }

    @Test func autoFillHintFollowsEmptyEmailAndUsernameFields() throws {
        let keyboard = try TypedKeyboard(contentType: .username)
        let field = keyboard.field
        #expect(keyboard.bar.showsAutoFillHint)
        keyboard.type("a")
        #expect(!keyboard.bar.showsAutoFillHint)
        keyboard.delete()
        #expect(keyboard.bar.showsAutoFillHint)

        field.textContentType = nil
        keyboard.controller.textDidChange(nil)
        #expect(!keyboard.bar.showsAutoFillHint)
        field.textContentType = .emailAddress
        keyboard.controller.textDidChange(nil)
        #expect(keyboard.bar.showsAutoFillHint)
        field.textContentType = nil
        field.keyboardType = .emailAddress
        keyboard.controller.textDidChange(nil)
        #expect(keyboard.bar.showsAutoFillHint)
        field.documentContextAfterInput = "already filled"
        keyboard.controller.selectionDidChange(nil)
        #expect(!keyboard.bar.showsAutoFillHint)
        field.documentContextAfterInput = nil
        field.selectedText = "selected"
        keyboard.controller.selectionDidChange(nil)
        #expect(!keyboard.bar.showsAutoFillHint)
        field.selectedText = nil
        for type: UITextContentType in [.oneTimeCode, .password, .newPassword, .URL] {
            field.textContentType = type
            keyboard.controller.textDidChange(nil)
            #expect(!keyboard.bar.showsAutoFillHint)
        }
        field.textContentType = .username
        field.isSecureTextEntry = true
        keyboard.controller.textDidChange(nil)
        #expect(!keyboard.bar.showsAutoFillHint)
    }

    @Test func vocabularyStaysOutOfTheJournal() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let dictionary = TypingDictionary { url }
        var settings = DictationSettings()
        settings.vocabulary = [VocabularyTerm("HexaBright"), VocabularyTerm("Zorvia")]
        let keyboard = try TypedKeyboard("we saw ", dictionary: dictionary)
        dictionary.setVocabulary(settings)
        keyboard.type("hexabrighx")
        keyboard.delete()
        keyboard.type("t ")
        #expect(keyboard.field.text == "we saw HexaBright ")
        keyboard.delete()
        keyboard.type(" andZorvia Zorvias ")
        #expect(SmartPunctuation.plain(keyboard.field.text).hasSuffix("and Zorvia Zorvia's "))
        keyboard.type("wrod")
        keyboard.delete(); keyboard.delete(); keyboard.delete()
        keyboard.type("ord ")
        dictionary.endSession()
        // The last write has the last fix. A fresh load runs behind the queued save.
        _ = TypingDictionary(journalURL: { url }).ownWords
        let saved = try String(contentsOf: url, encoding: .utf8).lowercased()
        #expect(saved.contains("wrod"))
        #expect(!saved.contains("hexa") && !saved.contains("zorvia"))
    }

    @Test func vocabularyIsKeptAndSpelledTheUsersWay() {
        let dictionary = TypingDictionary(journalURL: nil)
        #expect(dictionary.suggestions(for: "teh", completing: true, before: "teh").autocorrection == "the")
        var settings = DictationSettings()
        settings.vocabulary = [VocabularyTerm("teh"), VocabularyTerm("HexaBright"), VocabularyTerm("Set Up")]
        dictionary.setVocabulary(settings)
        #expect(dictionary.suggestions(for: "teh", completing: true, before: "teh").autocorrection == nil)
        #expect(dictionary.suggestions(for: "hexabright", completing: true, before: "hexabright").autocorrection == "HexaBright")
        #expect(dictionary.suggestions(for: "hexabright", completing: true, before: "`code hexabright").autocorrection == nil)
        #expect(dictionary.suggestions(for: "set", completing: true, before: "set").autocorrection == nil)
    }
}

@MainActor
struct KeyboardDismissalTests {
    private func acceptsSwipe(_ keyboard: TypedKeyboard, x: CGFloat, y: CGFloat = 35) throws -> Bool {
        let input = try #require(keyboard.controller.view)
        input.layoutIfNeeded()
        // A screen change can request a different height from the host.
        input.frame.size.height = input.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height
        input.layoutIfNeeded()
        let swipes = input.gestureRecognizers?.compactMap { $0 as? UISwipeGestureRecognizer }
        let swipe = try #require(swipes?.first { $0.direction == .down })
        let touch = TypedKeyboard.Touch()
        touch.input = input
        touch.point = CGPoint(x: x, y: y)
        try #require(touch.view != nil)
        return swipe.isEnabled && swipe.delegate?.gestureRecognizer?(swipe, shouldReceive: touch) == true
    }

    @Test(arguments: [390, 1024])
    func typingAndMenusShareTheSwipeAboveTheKeys(width: CGFloat) throws {
        let keyboard = try TypedKeyboard()
        let input = try #require(keyboard.controller.view)
        input.frame.size.width = width
        keyboard.bar.isPhone = width < 600
        keyboard.bar.dictationStarted() // Clear any setup hint covering the suggestions.
        keyboard.bar.notice = nil
        keyboard.bar.show([.init(title: "Hello", kind: .normal)])
        #expect(try acceptsSwipe(keyboard, x: width / 2))
        #expect(try !acceptsSwipe(keyboard, x: 35))
        #expect(try !acceptsSwipe(keyboard, x: width - 35))
        #expect(try !acceptsSwipe(keyboard, x: width / 2, y: KeyboardBarView.height + 1))
        keyboard.bar.clipboardOffer = .code(canPaste: false, opensList: true)
        #expect(try !acceptsSwipe(keyboard, x: width / 2))

        let options = try #require(input.hitTest(CGPoint(x: 35, y: 35), with: nil) as? UIButton)
        let buttonFrame = options.convert(options.bounds, to: input)
        options.sendActions(for: .touchUpInside)
        #expect(try acceptsSwipe(keyboard, x: width / 2))
        #expect(options.convert(options.bounds, to: input) == buttonFrame)
        #expect(try !acceptsSwipe(keyboard, x: 35))
        #expect(try !acceptsSwipe(keyboard, x: width - 35))
        #expect(try !acceptsSwipe(keyboard, x: 95, y: KeyboardBarView.height - 1))
        #expect(try !acceptsSwipe(keyboard, x: 95, y: 89))
    }

    @Test(arguments: [390, 1024])
    func optionsScreensAllowSwipingTheTitleAndSearchFieldButKeepTheListScrollable(width: CGFloat) throws {
        let keyboard = try TypedKeyboard()
        keyboard.controller.view.frame.size.width = width
        for page in [OptionsScreenModel.Page.recents, .shortcuts] {
            keyboard.bar.onPage?(page)
            let hosts = keyboard.controller.children.compactMap { $0 as? UIHostingController<OptionsScreenView> }
            let host = try #require(hosts.first)
            let model = host.rootView.model
            #expect(try acceptsSwipe(keyboard, x: width / 2))
            model.available = true
            #expect(try acceptsSwipe(keyboard, x: width / 2))
            #expect(try !acceptsSwipe(keyboard, x: 35))
            #expect(try !acceptsSwipe(keyboard, x: width - 35))
            #expect(try acceptsSwipe(keyboard, x: width - 79) == (page == .shortcuts))
            let results = KeyboardBarView.topSpace + OptionsScreenView.navHeight + 1
            #expect(try !acceptsSwipe(keyboard, x: width / 2, y: results))
            if page == .recents {
                model.onShowFilter(CGRect(x: width - 97, y: results - 45, width: 36, height: 36))
                #expect(try acceptsSwipe(keyboard, x: width / 2))
                #expect(try !acceptsSwipe(keyboard, x: width - 140, y: results - 2))
                let menu = try #require(host.view.superview?.subviews.compactMap { $0 as? KeyboardDropdown }.first)
                menu.sendActions(for: .touchUpInside)
            }
            model.beginSearch()
            #expect(try acceptsSwipe(keyboard, x: width / 2))
            #expect(try !acceptsSwipe(keyboard, x: width / 2, y: results))
            let clear = width - (page == .recents ? 83 : 39)
            #expect(try acceptsSwipe(keyboard, x: clear))
            model.type("a")
            #expect(try !acceptsSwipe(keyboard, x: clear))
            model.onClose()
        }
    }

    @Test(arguments: [390, 1024])
    func emojiAllowsSwipingTheSearchFieldButLeavesTheGridAndResultsAlone(width: CGFloat) throws {
        let keyboard = try TypedKeyboard()
        keyboard.controller.view.frame.size.width = width
        keyboard.keys.onAction?(.emoji)
        let picker = try #require(keyboard.bar.superview?.subviews.compactMap { $0 as? EmojiKeyboardView }.first)
        for mode in [EmojiKeyboardView.Mode.browse, .search] {
            if mode == .search { picker.onBeginSearch?() }
            #expect(try acceptsSwipe(keyboard, x: width / 2))
            #expect(try !acceptsSwipe(keyboard, x: 35))
            #expect(try !acceptsSwipe(keyboard, x: width / 2, y: 65))
        }
        keyboard.keys.onAction?(.text("a"))
        #expect(try !acceptsSwipe(keyboard, x: width - picker.edgeInset - 19))
        #expect(try acceptsSwipe(keyboard, x: width / 2))
    }

    @Test(arguments: [false, true])
    func dictationKeepsCancelDoneAndSendOutOfTheSwipe(leftHanded: Bool) throws {
        let keyboard = try TypedKeyboard()
        keyboard.controller.fullAccess = false
        keyboard.bar.leftHanded = leftHanded
        keyboard.bar.onTalkUp?(true)
        let screen = try #require(keyboard.controller.view.subviews.compactMap { $0 as? DictationScreenView }.first)
        #expect(try acceptsSwipe(keyboard, x: 200))
        var listening = DictationScreenView.Content(action: .done, waveform: .listening, title: "Listening", detail: nil)
        listening.send = true
        screen.content = listening
        #expect(try acceptsSwipe(keyboard, x: 200))
        #expect(try !acceptsSwipe(keyboard, x: 200, y: 90))
        for label in ["Cancel", "Done", "Send"] {
            let button = try #require(screen.subviews.first { $0.accessibilityLabel == label })
            #expect(try !acceptsSwipe(keyboard, x: button.center.x))
        }
    }
}

@MainActor
struct KeyboardSpacingTests {
    @Test(arguments: [320, 393, 820, 1024])
    func autoFillHintUsesOnlyTheFreeSpaceBetweenTheButtons(width: CGFloat) throws {
        let bar = KeyboardBarView(state: DictationButtonState())
        bar.isPhone = width < 768
        bar.frame = CGRect(x: 0, y: 0, width: width, height: KeyboardBarView.height)
        bar.showsAutoFillHint = true
        let hint = try #require(bar.subviews.compactMap { $0 as? UIStackView }.first {
            $0.arrangedSubviews.contains { ($0 as? UILabel)?.text == "Hold field for AutoFill" }
        })
        for leftHanded in [false, true] {
            bar.leftHanded = leftHanded
            bar.layoutIfNeeded()
            #expect(!hint.isHidden)
            #expect(abs(hint.frame.midX - bar.bounds.midX) < 1)
            #expect(hint.frame.minX > KeyboardBarView.buttonInset + KeyboardBarView.buttonSize)
            #expect(hint.bounds.height > 0 && hint.bounds.height <= KeyboardBarView.rowHeight)
        }
        bar.clipboardOffer = .paste
        #expect(hint.isHidden)
        bar.clipboardOffer = nil
        #expect(!hint.isHidden)
        bar.notice = "Try again"
        #expect(hint.isHidden)
        bar.notice = nil
        #expect(!hint.isHidden)
    }

    @Test func openingKeepsTheKeysAtTheirFinalSizeAndAnchoredToTheBottom() throws {
        let keyboard = try TypedKeyboard()
        let input = try #require(keyboard.controller.view)
        let talk = try #require(keyboard.bar.subviews.compactMap { $0 as? BarButton }.first { !$0.isUserInteractionEnabled })
        let height = keyboard.keys.phoneRows.height + KeyboardBarView.height
        #expect(keyboard.controller.inputView?.allowsSelfSizing == true)
        // iOS can draw a full-screen frame and its default keyboard before accepting our height.
        input.frame.size.height = height
        input.layoutIfNeeded()
        let layout = keyboard.layout
        for hostHeight: CGFloat in [852, 216, height, height + 44, height] {
            input.frame.size.height = hostHeight
            input.layoutIfNeeded()
            #expect(keyboard.controller.view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height == height)
            let button = talk.convert(talk.bounds, to: input)
            let keys = keyboard.keys.convert(keyboard.keys.bounds, to: input)
            if hostHeight >= height { #expect(button.minY == 17 && button.height == 36) }
            if hostHeight == height { #expect(keys.minY - button.maxY == 11) }
            #expect(keys.height == keyboard.keys.phoneRows.height)
            #expect(keyboard.layout == layout)
            #expect(keys.maxY == input.bounds.height)
        }
    }

    @Test func theHostAndKeyboardShareOneTopInset() throws {
        let keyboard = try TypedKeyboard()
        let controller = keyboard.controller
        let input = try #require(controller.view)
        let talk = try #require(keyboard.bar.subviews.compactMap { $0 as? BarButton }.first { !$0.isUserInteractionEnabled })
        let screen = CGRect(x: 0, y: 0, width: 390, height: 844)
        let typing = KeyboardBarView.height + keyboard.keys.phoneRows.height
        input.frame = CGRect(x: 0, y: 0, width: 390, height: typing)
        keyboard.bar.show([.init(title: "Word", kind: .correction)])
        let slots = try #require(keyboard.bar.subviews.compactMap { $0 as? UIStackView }.first {
            $0.arrangedSubviews.contains { $0.accessibilityLabel == "Word, autocorrection" }
        })
        input.layoutIfNeeded()
        // A host can round the initial requested height to its pixel grid.
        input.frame.size.height += 1.0 / 3
        for top: CGFloat in [17, 17, 0, 17, 0] {
            let height = input.bounds.height + 58 + top
            let frame = CGRect(x: 0, y: screen.height - height, width: 390, height: height)
            controller.applyKeyboardFrame(frame, screen: screen)
            input.layoutIfNeeded()
            // The extension can draw again before the host applies the new height.
            #expect(keyboard.keys.bounds.height == keyboard.keys.phoneRows.height)
            input.frame.size.height = controller.view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height
            input.layoutIfNeeded()
            #expect(input.bounds.height + top == typing)
            #expect(slots.convert(slots.bounds, to: input).minY >= 0)
            #expect(slots.bounds.height == KeyboardBarView.controlHeight)
            #expect(talk.convert(talk.bounds, to: input).minY + top == 17)
            #expect(keyboard.keys.bounds.height == keyboard.keys.phoneRows.height)
            if top == 17 {
                controller.viewWillDisappear(false)
                controller.viewWillAppear(false)
                input.layoutIfNeeded()
                #expect(input.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height == typing - top)
            }
            for y: CGFloat in [0, 43] {
                #expect(input.hitTest(CGPoint(x: 35, y: y), with: nil)?.accessibilityLabel == "Options")
                #expect(input.hitTest(CGPoint(x: 355, y: y), with: nil)?.accessibilityLabel?.hasPrefix("Talk") == true)
            }
        }
        for frame in [CGRect.zero, CGRect(x: 0, y: 460, width: 390, height: 384),
                      CGRect(x: 0, y: 420, width: 390, height: 340)] {
            controller.applyKeyboardFrame(frame, screen: screen)
            input.layoutIfNeeded()
            #expect(controller.view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height == typing)
        }
    }

    @Test func dictationButtonsKeepTheirTapAreaWhenTheHostAddsTheTopMargin() throws {
        let input = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 248))
        let screen = DictationScreenView()
        var listening = DictationScreenView.Content(action: .done, waveform: .listening, title: "Listening", detail: nil)
        listening.send = true
        screen.content = listening
        input.addSubview(screen)
        screen.frame = CGRect(x: 0, y: -17, width: 390, height: 265)
        input.layoutIfNeeded()
        for label in ["Cancel", "Send", "Done"] {
            let button = try #require(screen.subviews.first { $0.accessibilityLabel == label })
            for y: CGFloat in [0, 43] {
                #expect(input.hitTest(CGPoint(x: button.center.x, y: y), with: nil) === button)
            }
        }
    }

    @Test func actionKeysUseBlueOnlyWhenEnabled() {
        let blue = UIColor(red: 0, green: 122 / 255, blue: 1, alpha: 1)
        for dark in [false, true] {
            for title in ["search", "go", "send", "done", "join", "route", "SOS", "next", "continue", "return"] {
                let action = !["next", "continue", "return"].contains(title)
                let key = TypingKeyboardView.returnKey(.init(returnTitle: title))
                let normal = TypingKeyColors.colors(for: key, dark: dark, pressed: false)
                #expect((normal.fill == blue) == action)
                if action { #expect(normal.ink == UIColor.white) }
                let pressed = TypingKeyColors.colors(for: key, dark: dark, pressed: true)
                #expect(pressed.fill != normal.fill)
                let off = TypingKeyboardView.returnKey(.init(returnTitle: title, returnEnabled: false))
                let disabled = TypingKeyColors.colors(for: off, dark: dark, pressed: false)
                #expect(disabled.fill != blue)
                #expect(disabled.ink.cgColor.alpha < 0.2)
            }
        }
    }

    @Test func keyDetailsFollowTheCurrentLayout() throws {
        let keys = TypingKeyboardView()
        keys.bounds.size = CGSize(width: 393, height: keys.phoneRows.height)
        func face(_ name: String) throws -> UIView {
            let controls = try #require(keys.accessibilityElements as? [UIView])
            return try #require(controls.first { $0.accessibilityLabel == name }?.subviews.first)
        }
        func labels(_ name: String) throws -> [String] {
            try face(name).subviews.compactMap { $0.isHidden ? nil : ($0 as? UILabel)?.text }
        }
        for enabled in [false, true, false] {
            keys.configure(.init(holdForNumbers: enabled))
            #expect(try labels("q") == (enabled ? ["q", "1"] : ["q"]))
        }
        keys.configure(.init(fieldKind: .numberPad))
        #expect(try labels("2") == ["2", "ABC"])
        let delete = try face("Delete")
        #expect(delete.subviews.contains { ($0 as? UIImageView)?.image != nil })
    }

    @Test func mainPagesFitAcrossPhoneAndPadSizes() throws {
        let keys = TypingKeyboardView()
        for (width, height) in [(375, 667), (393, 852), (440, 956), (744, 1133), (834, 1210), (1032, 1376)] {
            let pad = width >= 744
            let family = KeyboardFamily.current(idiom: pad ? .pad : .phone, shortSide: CGFloat(width))
            for sideways in [false, true] {
                keys.metrics = family.metrics(landscape: sideways)
                keys.phoneRows = PhoneKeyboardRows(longSide: CGFloat(height), landscape: sideways, iOS26: false, look: .builtIn)
                let h = family.keysHeight(landscape: sideways, phoneRows: keys.phoneRows)
                keys.bounds.size = CGSize(width: CGFloat(sideways ? height : width), height: h)
                for page in [KeyboardPage.letters, .numbers, .symbols] {
                    keys.configure(.init(family: family, page: page, returnTitle: "search", needsGlobe: pad))
                    keys.layoutIfNeeded()
                    let controls = try #require(keys.accessibilityElements as? [UIView])
                    let action = try #require(controls.first { $0.accessibilityLabel == "Search" })
                    #expect(action.subviews.first?.backgroundColor == TypingKeyColors.action)
                    let boundary = keys.bounds.insetBy(dx: -0.01, dy: -0.01)
                    #expect(controls.allSatisfy { !$0.frame.isEmpty && boundary.contains($0.frame) })
                    if page == .letters {
                        let layout = try #require(keys.letterLayout)
                        #expect(layout.keys.count == 26)
                        let space = try #require(layout.space)
                        #expect(space.width > 0 && space.maxY <= h + 0.01)
                    }
                }
            }
        }
    }

    @Test(arguments: [320, 393, 1024])
    func optionsAndTalkKeepFingerSizedTargets(width: CGFloat) throws {
        let bar = KeyboardBarView(state: DictationButtonState())
        bar.isPhone = width < 600
        bar.frame = CGRect(x: 0, y: 0, width: width, height: KeyboardBarView.height)
        bar.show([.init(title: "Hello", kind: .normal), .init(title: "there", kind: .normal)])
        bar.layoutIfNeeded()

        let options = try #require(bar.hitTest(CGPoint(x: 35, y: 35), with: nil) as? UIButton)
        #expect(options.frame == CGRect(x: 17, y: 17, width: 36, height: 36))
        for x: CGFloat in [14, 56] {
            for y: CGFloat in [14, 56] {
                #expect(bar.hitTest(CGPoint(x: x, y: y), with: nil) === options)
                #expect(bar.hitTest(CGPoint(x: width - x, y: y), with: nil)?.accessibilityLabel == "Talk")
            }
        }
        #expect(!bar.subviews.contains { $0.accessibilityLabel == "Hide keyboard" })
        var dismissed = false
        bar.onHide = { dismissed = true }
        #expect(bar.accessibilityPerformEscape() == bar.isPhone)
        #expect(dismissed == bar.isPhone)
        #expect((options.accessibilityCustomActions?.first?.name == "Hide keyboard") == bar.isPhone)
    }

    @Test func emojiStartBesideTalkAndWordsBesideOptions() {
        func places(_ kinds: KeyboardBarView.Suggestion.Kind...) -> [Int?] {
            KeyboardBarView.arrange(kinds.map { .init(title: "a", kind: $0) })
        }
        #expect(places(.typed, .emoji) == [0, nil, 1])
        #expect(places(.typed, .emoji, .correction) == [0, 2, 1])
        #expect(places(.normal, .normal, .emoji) == [0, 1, 2])
        #expect(places(.emoji) == [nil, nil, 0])
        #expect(places(.emoji, .emoji, .emoji) == [2, 1, 0])
        #expect(places(.typed, .correction) == [0, 1, nil])
    }

    @Test(arguments: [false, true])
    func leftHandedModeMirrorsTheBarAndTheDictationScreen(leftHanded: Bool) throws {
        let width: CGFloat = 393
        let keyboard = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 265))
        let bar = KeyboardBarView(state: DictationButtonState())
        keyboard.addSubview(bar)
        bar.frame = CGRect(x: 0, y: 0, width: width, height: KeyboardBarView.height)
        bar.leftHanded = leftHanded
        bar.show([.init(title: "pizza", kind: .typed), .init(title: "🍕", kind: .emoji)])
        keyboard.layoutIfNeeded()
        // Points are measured from the edge Options is on.
        func button(_ x: CGFloat) -> UIButton? {
            bar.hitTest(CGPoint(x: leftHanded ? width - x : x, y: KeyboardBarView.rowCenter), with: nil) as? UIButton
        }
        let options = try #require(button(35)), talk = try #require(button(width - 35))
        #expect(options.accessibilityLabel == "Options" && button(4) === options)
        #expect(talk.accessibilityLabel == "Talk" && button(width - 4) === talk)
        #expect(button(100)?.accessibilityLabel == "Keep pizza")
        let emoji = try #require(button(width - 100))
        #expect(emoji.title(for: .normal) == "🍕")
        var picked: Int?
        bar.onSuggestion = { picked = $0 }
        emoji.sendActions(for: .touchUpInside)
        #expect(picked == 1)

        let screen = DictationScreenView()
        screen.leftHanded = leftHanded
        var listening = DictationScreenView.Content(action: .done, waveform: .listening, title: "Listening", detail: nil)
        listening.send = true
        screen.content = listening
        screen.frame = keyboard.bounds
        screen.layoutIfNeeded()
        func frame(_ label: String) throws -> CGRect { try #require(screen.subviews.first { $0.accessibilityLabel == label }).frame }
        #expect(try frame("Cancel") == options.frame)
        #expect(try frame("Done").midX == (leftHanded ? 35 : width - 35))
        #expect(try (frame("Send").midX > frame("Done").midX) == leftHanded)

        // The menu opens on the side Options is on.
        options.sendActions(for: .touchUpInside)
        keyboard.layoutIfNeeded()
        let item = keyboard.hitTest(CGPoint(x: leftHanded ? width - 95 : 95, y: 89), with: nil)
        #expect(item?.accessibilityLabel == "Recents")
    }

    @Test(arguments: [false, true], [1, 30])
    func emojiSearchStartsBesideTalk(leftHanded: Bool, count: Int) throws {
        let keyboard = UIView(frame: CGRect(x: 0, y: 0, width: 393, height: 265))
        let bar = KeyboardBarView(state: DictationButtonState())
        keyboard.addSubview(bar)
        bar.frame = CGRect(x: 0, y: 0, width: 393, height: KeyboardBarView.height)
        bar.leftHanded = leftHanded
        // The second search reuses the row after it was scrolled.
        for symbol in ["🍍", "🍕"] {
            bar.show((0..<count).map { _ in .init(title: symbol, kind: .emoji) }, emojiSearch: true)
            keyboard.layoutIfNeeded()
            let strip = try #require(bar.subviews.compactMap { $0 as? InlineEmojiStrip }.first)
            strip.layoutIfNeeded()
            let best = try #require(strip.cellForItem(at: [0, 0]))
            let frame = best.convert(best.bounds, to: bar)
            #expect(leftHanded ? abs(frame.minX - strip.frame.minX) < 1 : abs(frame.maxX - strip.frame.maxX) < 1)
            if count > 1 { strip.scrollToItem(at: [0, count - 1], at: .centeredHorizontally, animated: false) }
        }
    }

    @Test func reopeningTheKeyboardReadsLeftHandedMode() throws {
        #expect(!KeyboardSetting.leftHanded.appleDefault)
        let keyboard = try TypedKeyboard()
        for leftHanded in [true, false] {
            keyboard.controller.viewWillDisappear(false)
            keyboard.controller.readSettings = { leftHanded ? [.leftHanded] : [] }
            keyboard.controller.viewWillAppear(false)
            #expect(keyboard.bar.leftHanded == leftHanded)
        }
    }

    @Test(arguments: [320, 393, 834, 1194])
    func optionsMenuOpensOverKeysAndDismisses(width: CGFloat) throws {
        let keyboard = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 265))
        let bar = KeyboardBarView(state: DictationButtonState())
        keyboard.addSubview(bar)
        bar.frame = CGRect(x: 0, y: 0, width: width, height: KeyboardBarView.height)
        keyboard.layoutIfNeeded()
        let options = try #require(bar.hitTest(CGPoint(x: 35, y: 35), with: nil) as? UIButton)
        var opened: OptionsScreenModel.Page?
        bar.onPage = { opened = $0 }
        let pages: [OptionsScreenModel.Page] = [.recents, .shortcuts]
        for (index, page) in pages.enumerated() {
            options.sendActions(for: .touchUpInside)
            keyboard.layoutIfNeeded()
            #expect(options.accessibilityLabel == "Close options")
            let point = CGPoint(x: 95, y: 89 + index * 46)
            let item = try #require(keyboard.hitTest(point, with: nil) as? UIButton)
            #expect(item.accessibilityLabel == page.title)
            item.sendActions(for: .touchUpInside)
            #expect(opened == page)
            #expect(options.accessibilityLabel == "Options")
            #expect(keyboard.subviews.count == 1)
        }
        options.sendActions(for: .touchUpInside)
        let backdrop = try #require(keyboard.hitTest(CGPoint(x: width - 20, y: 210), with: nil) as? UIControl)
        backdrop.sendActions(for: .touchUpInside)
        #expect(keyboard.subviews.count == 1)
    }

    @Test(arguments: [false, true])
    func filterMenuOpensUnderItsButtonAndPreservesSearch(searching: Bool) throws {
        let keyboard = UIView(frame: CGRect(x: 0, y: 0, width: 393, height: 265))
        let model = OptionsScreenModel()
        model.open(.recents)
        if searching {
            model.beginSearch()
            model.type("Friday")
        }
        let anchor = CGRect(x: searching ? 340 : 296, y: 16, width: 36, height: 36)
        let menu = KeyboardDropdown()
        for filter in OptionsScreenModel.Filter.allCases {
            menu.addItem(filter.rawValue, icon: filter.icon, selected: model.filter == filter) {
                model.selectFilter(filter)
            }
        }
        menu.present(in: keyboard, below: anchor)
        keyboard.layoutIfNeeded()
        for (index, filter) in OptionsScreenModel.Filter.allCases.enumerated() {
            let point = CGPoint(x: anchor.midX, y: anchor.maxY + 36 + CGFloat(index) * 46)
            let row = try #require(keyboard.hitTest(point, with: nil) as? UIButton)
            #expect(row.accessibilityLabel == filter.rawValue)
            #expect(row.accessibilityTraits.contains(.selected) == (filter == .all))
            #expect(row.convert(row.bounds, to: keyboard).minY > anchor.maxY)
            if filter == .clipboard { row.sendActions(for: .touchUpInside) }
        }
        #expect(model.filter == .clipboard)
        #expect(model.query == (searching ? "Friday" : ""))
    }

    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func roundActionsKeepTheirSizeAndColours(appearance: UIUserInterfaceStyle) throws {
        let bounds = CGRect(x: 0, y: 0, width: 393, height: 265)
        let screen = DictationScreenView()
        screen.traitOverrides.userInterfaceStyle = appearance
        screen.updateTraitsIfNeeded()
        screen.frame = bounds
        var listening = DictationScreenView.Content(action: .done, waveform: .listening, title: "Listening", detail: nil)
        listening.send = true
        screen.content = listening
        screen.layoutIfNeeded()
        let controls = screen.subviews.compactMap { $0 as? BarButton }
        let done = try #require(controls.first { $0.accessibilityLabel == "Done" })
        let cancel = try #require(controls.first { $0.accessibilityLabel == "Cancel" })
        let send = try #require(controls.first { $0.accessibilityLabel == "Send" })
        #expect(!send.isHidden)
        let keyboard = UIView(frame: bounds)
        let state = DictationButtonState()
        state.mode = .ready
        let bar = KeyboardBarView(state: state)
        bar.traitOverrides.userInterfaceStyle = appearance
        keyboard.addSubview(bar)
        bar.updateTraitsIfNeeded()
        bar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: KeyboardBarView.height)
        keyboard.layoutIfNeeded()
        let options = try #require(bar.subviews.first { $0.accessibilityLabel == "Options" } as? BarButton)
        let talk = try #require(bar.subviews.compactMap { $0 as? BarButton }.first { !$0.isUserInteractionEnabled })
        #expect(options.traitCollection.userInterfaceStyle == appearance)
        #expect(done.traitCollection.userInterfaceStyle == appearance)
        #expect(talk.frame == done.frame)
        #expect(options.frame == cancel.frame)
        for button in [cancel, send, talk, options, screen.globe] {
            #expect(button.frame.size == done.frame.size)
            #expect(button.backgroundColor == cancel.backgroundColor)
            #expect(button.tintColor == cancel.tintColor)
        }
        state.pressed = true
        cancel.isHighlighted = true
        #expect(talk.backgroundColor == cancel.backgroundColor)
        state.pressed = false
        cancel.isHighlighted = false
        let glyph = try #require(options.subviews.compactMap { $0 as? UIImageView }.first)
        func expectSymbol(_ view: UIImageView, _ name: String) throws {
            let config = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
            let symbol = try #require(UIImage(systemName: name, withConfiguration: config))
            #expect(view.image == symbol.withRenderingMode(.alwaysTemplate))
            #expect(view.contentMode == .center)
        }
        try expectSymbol(glyph, "square.grid.2x2")
        #expect(glyph.transform.isIdentity)
        options.sendActions(for: .touchUpInside)
        #expect(glyph.transform.isIdentity && glyph.layer.animationKeys() == nil)
        #expect(options.accessibilityLabel == "Close options")
        try expectSymbol(glyph, "xmark")
        #expect(options.transform.isIdentity)
        #expect(options.frame == cancel.frame)
        #expect(options.backgroundColor == cancel.backgroundColor)
        #expect(options.tintColor == cancel.tintColor)
        bar.closeOptions()
        try expectSymbol(glyph, "square.grid.2x2")
        #expect(glyph.transform.isIdentity && glyph.layer.animationKeys() == nil)
        #expect(options.frame == cancel.frame)
        #expect(options.backgroundColor == cancel.backgroundColor)
        #expect(options.tintColor == cancel.tintColor)

        let actionGlyph = try #require(done.subviews.compactMap { $0 as? UIImageView }.first)
        try expectSymbol(actionGlyph, "checkmark")
        screen.content = .init(action: .replay, message: "Try again")
        try expectSymbol(actionGlyph, "arrow.clockwise")
        screen.content = .init(action: .open, message: "Allow microphone access")
        try expectSymbol(actionGlyph, "arrow.up.right.square")
    }

    @Test func tapsTrackTheSpaceBarWhenThePhoneTurns() throws {
        let keyboard = try TypedKeyboard()
        let keys = keyboard.keys
        keys.letterTarget = nil
        keys.configure(.init())
        var typed = ""
        keys.onAction = { action in
            switch action {
            case .text(let character): typed += character
            case .space: typed += " "
            default: break
            }
        }
        for sideways in [false, true, false] {
            keys.phoneRows = PhoneKeyboardRows(longSide: 852, landscape: sideways, iOS26: false, look: .builtIn)
            keys.bounds.size = CGSize(width: sideways ? 852 : 393, height: keys.phoneRows.height)
            keys.layoutIfNeeded()
            let space = try #require(keyboard.layout.space)
            let c = try #require(keyboard.layout.keys.first { $0.letter == "c" })
            #expect(space.maxY == keys.bounds.height - (sideways ? 2 : 0))
            #expect(c.cap.height == space.height)
            if !sideways {
                let x = try #require(keyboard.layout.keys.first { $0.letter == "x" })
                let n = try #require(keyboard.layout.keys.first { $0.letter == "n" })
                #expect(abs(space.minX - x.cap.minX) < 0.001)
                #expect(abs(space.maxX - n.cap.maxX) < 0.001)
            }
            let boundary = (c.cap.maxY + space.minY) / 2
            typed = ""
            for y in [boundary - 0.5, boundary + 0.5, keys.bounds.height - 0.5] {
                keyboard.tap(CGPoint(x: c.cap.midX, y: y))
            }
            #expect(typed == "c  ")
        }
    }
}

@MainActor
struct LivePreviewMarkedTextTests {
    @Test func livePreviewMarksWithoutSelectingInRealTextView() throws {
        let textView = UITextView(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        window.addSubview(textView)
        window.makeKeyAndVisible()
        defer {
            textView.resignFirstResponder()
            textView.removeFromSuperview()
            window.isHidden = true
        }
        textView.text = "Hi "
        textView.selectedRange = NSRange(location: 3, length: 0)
        textView.becomeFirstResponder()

        let document = UUID()
        func snapshot() -> DictationDraft.Field {
            let selected = textView.selectedRange
            let ns = textView.text as NSString
            let before = ns.substring(to: selected.location)
            let sel = selected.length > 0 ? ns.substring(with: selected) : nil
            let after = ns.substring(from: selected.location + selected.length)
            return DictationDraft.Field(document: document, before: before, selection: sel, after: after)
        }

        let draft = DictationDraft(snapshot())
        #expect(draft.preview("Try Open Whisper", milliseconds: 0, in: snapshot()) == nil)
        let first = try #require(draft.preview("Try Open Whisper", milliseconds: 300, in: snapshot()))
        #expect(first.selectedRange == NSRange(location: 0, length: 0))
        textView.setMarkedText(first.text, selectedRange: first.selectedRange)
        #expect(textView.markedTextRange != nil)
        #expect(textView.selectedRange == NSRange(location: 3, length: 0))
        #expect(textView.text == "Hi " + first.text)
        #expect(draft.verify(snapshot()))

        let advanced = try #require(draft.advanceCaret(in: snapshot()))
        #expect(advanced.selectedRange == NSRange(location: first.text.utf16.count, length: 0))
        textView.setMarkedText(advanced.text, selectedRange: advanced.selectedRange)
        #expect(textView.markedTextRange != nil)
        #expect(textView.selectedRange == NSRange(location: ("Hi " + first.text).utf16.count, length: 0))
        #expect(textView.text == "Hi " + first.text)
        #expect(draft.verify(snapshot()))

        let raw = try #require(draft.preview("Try Open Whisper", milliseconds: nil, in: snapshot()))
        textView.setMarkedText(raw.text, selectedRange: raw.selectedRange)
        #expect(textView.markedTextRange != nil)
        #expect(textView.selectedRange == NSRange(location: ("Hi " + raw.text).utf16.count, length: 0))
        #expect(textView.text == "Hi " + raw.text)
        #expect(draft.finish(in: snapshot()))

        let final = "Try OpenWhispr "
        textView.setMarkedText(final, selectedRange: NSRange(location: final.utf16.count, length: 0))
        textView.unmarkText()
        #expect(textView.markedTextRange == nil)
        #expect(textView.selectedRange == NSRange(location: ("Hi " + final).utf16.count, length: 0))
        #expect(textView.text == "Hi " + final)
        #expect(draft.confirms(final, in: snapshot(), requireWholeText: true))

        // Unchanged final text commits with unmarkText() alone.
        let unchanged = DictationDraft(snapshot())
        let same = try #require(unchanged.preview("same words", milliseconds: nil, in: snapshot()))
        let prefixBeforeSame = textView.text!
        textView.setMarkedText(same.text, selectedRange: same.selectedRange)
        #expect(unchanged.verify(snapshot()))
        let sameAdvance = try #require(unchanged.advanceCaret(in: snapshot()))
        textView.setMarkedText(sameAdvance.text, selectedRange: sameAdvance.selectedRange)
        #expect(textView.markedTextRange != nil)
        #expect(textView.selectedRange.length == 0)
        #expect(unchanged.matchesFinalMarked(same.text))
        #expect(unchanged.finish(in: snapshot()))
        textView.unmarkText()
        #expect(textView.markedTextRange == nil)
        #expect(textView.text == prefixBeforeSame + same.text)
        #expect(!unchanged.awaitingCommit(for: same.text, in: snapshot()))
        #expect(unchanged.confirms(same.text, in: snapshot(), requireWholeText: true))

        // Cancelling an unselected marked draft removes the preview and leaves no mark.
        let cancelled = DictationDraft(snapshot())
        let beforeCancel = textView.text!
        let preview = try #require(cancelled.preview("draft words", milliseconds: nil, in: snapshot()))
        textView.setMarkedText(preview.text, selectedRange: preview.selectedRange)
        #expect(textView.markedTextRange != nil)
        #expect(textView.selectedRange.length == 0)
        let restored = try #require(cancelled.cancel(in: snapshot()))
        textView.setMarkedText(restored, selectedRange: NSRange(location: 0, length: restored.utf16.count))
        textView.unmarkText()
        #expect(textView.markedTextRange == nil)
        #expect(textView.text == beforeCancel)

        // Replacing an existing selection keeps the live preview unselected,
        // and cancelling puts the original text back cleanly without a mark.
        textView.text = "Before old after"
        textView.selectedRange = NSRange(location: 7, length: 3)
        let replacing = DictationDraft(snapshot())
        let replacement = try #require(replacing.preview("new words", milliseconds: nil, in: snapshot()))
        textView.setMarkedText(replacement.text, selectedRange: replacement.selectedRange)
        #expect(replacing.verify(snapshot()))
        let replacementAdvance = try #require(replacing.advanceCaret(in: snapshot()))
        textView.setMarkedText(replacementAdvance.text, selectedRange: replacementAdvance.selectedRange)
        #expect(textView.markedTextRange != nil)
        #expect(textView.selectedRange == NSRange(location: ("Before " + replacement.text).utf16.count, length: 0))
        #expect(textView.text == "Before " + replacement.text + " after")
        let originalSelection = try #require(replacing.cancel(in: snapshot()))
        #expect(originalSelection == "old")
        textView.setMarkedText(originalSelection, selectedRange: NSRange(location: 0, length: originalSelection.utf16.count))
        textView.unmarkText()
        #expect(textView.markedTextRange == nil)
        #expect(textView.text == "Before old after")
    }
}

@MainActor
struct KeyboardWritingTests {
    @Test(arguments: [false, true])
    func optionsShowOnlyAvailableTools(connected: Bool) async throws {
        let keyboard = UIView(frame: CGRect(x: 0, y: 0, width: 393, height: 265))
        let bar = KeyboardBarView(state: DictationButtonState())
        keyboard.addSubview(bar)
        bar.frame = CGRect(x: 0, y: 0, width: 393, height: KeyboardBarView.height)
        keyboard.layoutIfNeeded()
        let options = try #require(bar.hitTest(CGPoint(x: 35, y: 35), with: nil) as? UIButton)
        var checked = false
        bar.canWrite = {
            checked = true
            return connected
        }
        options.sendActions(for: .touchUpInside)
        let deadline = ContinuousClock.now + .seconds(2)
        while !checked && ContinuousClock.now < deadline { await Task.yield() }
        #expect(checked)
        keyboard.layoutIfNeeded()
        let menu = try #require(keyboard.subviews.compactMap { $0 as? KeyboardDropdown }.first)
        func buttons(_ view: UIView) -> [String] {
            if let button = view as? UIButton { return [button.accessibilityLabel ?? ""] }
            return view.subviews.flatMap { buttons($0) }
        }
        let names = buttons(menu)
        #expect(names == ["Recents", "Shortcuts"] + (connected ? ["Polish", "Translate", "Rewrite"] : []))
        let item = keyboard.hitTest(CGPoint(x: 95, y: 181), with: nil) as? UIButton
        #expect(item?.accessibilityLabel == (connected ? "Polish" : nil))
    }

    @Test(arguments: [false, true])
    func digitsComeBeforeAllExistingVariants(shifted: Bool) {
        let plain = TypingKeyboardView.rows(for: .init(shifted: shifted))
        let held = TypingKeyboardView.rows(for: .init(shifted: shifted, holdForNumbers: true))
        #expect(held.count == 4)
        #expect(held.map { $0.map(\.kind) } == plain.map { $0.map(\.kind) })
        for (index, digit) in "1234567890".enumerated() {
            #expect(held[0][index].secondary == String(digit))
            let letter = plain[0][index]
            #expect(held[0][index].alternates == [String(digit)] + (letter.alternates.isEmpty ? [letter.label] : letter.alternates))
        }
        #expect(held.dropFirst().joined().allSatisfy { $0.secondary == nil })
    }

    @Test func downwardFlickTypesTheDigitWhileATapStillTypesTheLetter() throws {
        let keyboard = try TypedKeyboard("we ", holdForNumbers: true)
        keyboard.tap(keyboard.centre("r"))
        let touch = keyboard.press(keyboard.centre("r"))
        touch.point.y += 40
        keyboard.keys.touchesMoved([touch], with: nil)
        keyboard.keys.touchesEnded([touch], with: nil)
        #expect(keyboard.field.text == "we r4")
    }

    @Test func holdingOSelectsNineAndSlidingStillSelectsAnAccent() async throws {
        let keyboard = try TypedKeyboard("we ", holdForNumbers: true)
        let keys = keyboard.keys
        let resting = keys.subviews
        for slide in [false, true] {
            let touch = keyboard.press(keyboard.centre("o"))
            let popup = try await TypedKeyboard.popup(on: keys, over: resting)
            let labels = popup.subviews.compactMap { $0 as? UILabel }
            if slide {
                let accent = try #require(labels.first { $0.text == "ó" })
                touch.point = keys.convert(accent.center, from: popup)
                keys.touchesMoved([touch], with: nil)
            }
            keys.touchesEnded([touch], with: nil)
        }
        #expect(keyboard.field.text == "we 9ó")
    }

    @Test func heldAlternativesFloatAboveTheKeyWithTheLetterBesideItsDigit() async throws {
        let keyboard = try TypedKeyboard("we ", holdForNumbers: true)
        let keys = keyboard.keys
        let resting = keys.subviews
        let centre = keyboard.centre("i")
        let touch = keyboard.press(centre)
        let popup = try await TypedKeyboard.popup(on: keys, over: resting)
        let key = try #require(resting.first { $0.frame.contains(centre) && $0.frame.width < keys.bounds.width / 2 })
        #expect(popup.frame.maxY <= key.frame.maxY && popup.frame.maxY < centre.y)
        #expect(popup.frame.minX >= 0 && popup.frame.maxX <= keys.bounds.width + 0.5)
        #expect(popup.frame.minY >= -keys.popupHeadroom)
        let labels = popup.subviews.compactMap { $0 as? UILabel }.sorted { $0.frame.minX < $1.frame.minX }
        #expect(labels.compactMap(\.text) == ["į", "ı", "ī", "ĩ", "ï", "í", "ì", "i", "8", "î", "ǐ"])
        let digit = try #require(labels.first { $0.text == "8" })
        #expect(abs(keys.convert(digit.center, from: popup).x - centre.x) < digit.frame.width / 2)
        keys.touchesEnded([touch], with: nil)
        #expect(keyboard.field.text == "we 8")
    }

    /// Holds `letter` on a keyboard of this size, `from` its centre (-1 is the key's left edge and 1
    /// its right), moves the finger by each offset, and lifts it. Gives every alternative highlighted
    /// on the way, in order, and checks that the last one is typed. Then holds it again and checks
    /// that the finger can go to each one once it has moved sideways, back through all of them, and
    /// home to the first.
    private func held(_ letter: Character, family: KeyboardFamily, screen: CGSize, iOS26: Bool = false,
                      digits: Bool = false, from: CGFloat = 0, moves: [CGVector]) async throws -> [String] {
        let landscape = screen.width > screen.height
        let rows = PhoneKeyboardRows(longSide: max(screen.width, screen.height), landscape: landscape, iOS26: iOS26,
                                     look: KeyboardAppearance.look)
        let keys = TypingKeyboardView()
        keys.traitOverrides.userInterfaceIdiom = family == .phone ? .phone : .pad
        keys.updateTraitsIfNeeded()
        keys.metrics = family.metrics(landscape: landscape)
        keys.phoneRows = rows
        keys.popupHeadroom = KeyboardBarView.height
        keys.frame = CGRect(x: 0, y: 0, width: screen.width, height: family.keysHeight(landscape: landscape, phoneRows: rows))
        var configuration = TypingKeyboardView.Configuration()
        configuration.family = family
        configuration.holdForNumbers = digits
        keys.configure(configuration)
        keys.layoutIfNeeded()
        var typed: String?
        keys.onAction = { if case .literal(let text) = $0 { typed = text } }
        let cap = try #require(keys.letterLayout?.keys.first { $0.letter == letter }?.cap)
        let start = CGPoint(x: cap.midX + from * cap.width / 2, y: cap.midY)
        keys.previewEnabled = false
        func hold() async throws -> (TypedKeyboard.Touch, UIView, highlight: UIView, labels: [UILabel]) {
            let touch = TypedKeyboard.Touch()
            touch.point = start
            let resting = keys.subviews
            keys.touchesBegan([touch], with: nil)
            let popup = try await TypedKeyboard.popup(on: keys, over: resting)
            let highlight = try #require(popup.subviews.first { !($0 is UILabel) })
            return (touch, popup, highlight, popup.subviews.compactMap { $0 as? UILabel })
        }

        let (touch, _, highlight, labels) = try await hold()
        var seen: [String] = []
        func look() {
            let label = labels.first { $0.frame == highlight.frame }
            if let text = label?.text, text != seen.last { seen.append(text) }
        }
        look()
        for move in moves {
            touch.point.x += move.dx
            touch.point.y += move.dy
            keys.touchesMoved([touch], with: nil)
            look()
        }
        keys.touchesEnded([touch], with: nil)
        #expect(typed == seen.last)

        let (again, popup, chosen, choices) = try await hold()
        func go(to label: UILabel) {
            again.point = keys.convert(label.center, from: popup)
            keys.touchesMoved([again], with: nil)
            #expect(chosen.frame == label.frame, "\(label.text ?? "") from \(from)")
        }
        let sideways = choices.drop { abs(keys.convert($0.center, from: popup).x - start.x) <= 10 }
        for label in sideways { go(to: label) }
        for label in choices.reversed() { go(to: label) }
        go(to: choices[choices.count - 1])
        again.point = start
        keys.touchesMoved([again], with: nil)
        #expect(chosen.frame == choices[0].frame, "back from \(from)")
        keys.touchesEnded([again], with: nil)
        return seen
    }

    @Test(arguments: [-0.95, -0.5, 0, 0.5, 0.95])
    func slidingFromAnywhereOnAHeldKeyReachesEachAlternative(from: Double) async throws {
        let pad = CGSize(width: 1366, height: 1024)
        let across = Array(repeating: CGVector(dx: 2, dy: 0), count: 50)
        let seen = try await held("e", family: .padLarge, screen: pad, from: from, moves: across)
        #expect(seen.prefix(3) == ["e", "è", "é"])
    }

    @Test(arguments: [-0.95, 0.95])
    func slidingStraightUpKeepsTheDigitOverItsKey(from: Double) async throws {
        let up = Array(repeating: CGVector(dx: 0, dy: -12), count: 5)
        for (letter, digit) in [("u", "7"), ("o", "9"), ("p", "0"), ("e", "3")] as [(Character, String)] {
            for (width, height, iOS26) in [(402.0, 874.0, false), (667, 375, false), (874, 402, false), (874, 402, true)] {
                let seen = try await held(letter, family: .phone, screen: CGSize(width: width, height: height), iOS26: iOS26,
                                          digits: true, from: from, moves: up)
                #expect(seen == [digit])
            }
        }
    }

    @Test func theSecondRowOfAlternativesIsReachable() async throws {
        let phone = CGSize(width: 402, height: 874)
        #expect(try await held("a", family: .phone, screen: phone, moves: [CGVector(dx: 0, dy: -50)]) == ["a"])
        #expect(try await held("a", family: .phone, screen: phone, moves: [CGVector(dx: 187, dy: -100)]) == ["a", "ą"])
    }

    @Test func capitalAlternativesStaySingleLetters() {
        #expect(TypingKeyboardView.alternates(for: "S") == ["S", "ẞ", "Ş", "Ș", "Ś", "Š"])
        #expect(TypingKeyboardView.alternates(for: "I").contains("İ"))
        for letter in "ABCDEFGHIJKLMNOPQRSTUVWXYZ" {
            let options = TypingKeyboardView.alternates(for: String(letter))
            #expect(Set(options).count == options.count && options.allSatisfy { $0.count == 1 })
        }
    }

    @Test(arguments: [false, true])
    func processingAndWritingUndoReuseTheCenteredDictationButton(leftHanded: Bool) throws {
        let bar = KeyboardBarView(state: DictationButtonState())
        bar.frame = CGRect(x: 0, y: 0, width: 320, height: KeyboardBarView.height)
        bar.leftHanded = leftHanded
        bar.undoState = .dictation
        bar.layoutIfNeeded()
        let button = try #require(bar.subviews.first { $0.accessibilityLabel == "Undo dictation" } as? UIButton)
        let center = button.center
        for state in [KeyboardBarView.UndoState.processing("Chinese (Simplified)"), .processing("Polishing"),
                      .processing("Email"), .writing, .dictation] {
            bar.undoState = state
            bar.layoutIfNeeded()
            #expect(!button.isHidden)
            #expect(abs(button.center.x - center.x) < 1)
            #expect(abs(button.center.y - center.y) < 1)
            #expect(abs(button.center.x - bar.bounds.midX) < 1)
            if case .processing(let name) = state {
                #expect(button.configuration?.showsActivityIndicator == true)
                #expect(button.accessibilityLabel == name)
            } else {
                #expect(button.configuration?.showsActivityIndicator == false)
                #expect(button.accessibilityLabel == (state == .writing ? "Undo" : "Undo dictation"))
            }
        }
    }

    private func waitForResult(_ bar: KeyboardBarView) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while case .processing = bar.undoState, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func rewriteOnlyReplacesTheSelectionAndUndoRestoresIt() async throws {
        let keyboard = try TypedKeyboard("Keep ")
        keyboard.field.selectedText = "this"
        keyboard.field.documentContextAfterInput = " too"
        keyboard.controller.fullAccess = true
        keyboard.controller.generateWriting = { text, instructions in
            #expect(text == "this")
            #expect(instructions.contains("punctuation"))
            return "that"
        }
        keyboard.bar.onWrite?(.polish)
        try await waitForResult(keyboard.bar)
        #expect(keyboard.field.contents == "Keep that too")
        #expect(keyboard.bar.showsUndo)
        keyboard.bar.onUndoDictation?()
        #expect(keyboard.field.contents == "Keep this too")
        #expect(!keyboard.bar.showsUndo)
    }

    @Test(arguments: ["unchanged", "failure", "cancel"])
    func secondEditKeepsUndoUntilItSucceeds(_ outcome: String) async throws {
        let keyboard = try TypedKeyboard("hey sam")
        keyboard.controller.fullAccess = true
        keyboard.controller.generateWriting = { _, _ in "Hey Sam!" }
        keyboard.bar.onWrite?(.rewrite(try #require(WritingPreset.all.first)))
        try await waitForResult(keyboard.bar)
        try #require(keyboard.field.contents == "Hey Sam!")
        keyboard.controller.generateWriting = { text, _ in
            if outcome == "failure" { throw APIFailure.failed }
            return outcome == "cancel" ? "Too late" : text
        }
        keyboard.bar.onWrite?(.polish)
        if outcome == "cancel" { keyboard.bar.onCancelWriting?() }
        try await waitForResult(keyboard.bar)
        #expect(keyboard.bar.undoState == .writing)
        keyboard.bar.onUndoDictation?()
        #expect(keyboard.field.contents == "hey sam")
    }

    @Test func lateReplyCannotOverwriteNewText() async throws {
        let keyboard = try TypedKeyboard("hey sam")
        keyboard.controller.fullAccess = true
        keyboard.controller.generateWriting = { [field = keyboard.field] _, _ in
            field.insertText(" and alex")
            return "Hey Sam."
        }
        keyboard.bar.onWrite?(.polish)
        try await waitForResult(keyboard.bar)
        #expect(keyboard.field.contents == "hey sam and alex")
        #expect(!keyboard.bar.showsUndo)
    }
}

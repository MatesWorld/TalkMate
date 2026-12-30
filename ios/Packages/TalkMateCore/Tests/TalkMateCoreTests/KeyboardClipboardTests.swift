import Foundation
import Testing
import UniformTypeIdentifiers
@testable import TalkMateCore

@Suite("KeyboardClipboard")
struct KeyboardClipboardTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.talkmate.tests.clipboard.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    private func plainSnapshot(changeCount: Int = 1, hasStrings: Bool = true, hasURLs: Bool = false, types: [String] = ["public.utf8-plain-text"]) -> KeyboardPasteboardSnapshot {
        KeyboardPasteboardSnapshot(changeCount: changeCount, hasStrings: hasStrings, hasURLs: hasURLs, types: types)
    }

    @Test func freshCopyExpiresAfterThreeMinutesAndResetsOnNewChange() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let tracker = KeyboardClipboardTracker(defaults: defaults)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let snap1 = plainSnapshot(changeCount: 10)

        #expect(tracker.hasFreshCopy(pasteboard: snap1, now: t0))
        #expect(tracker.hasFreshCopy(pasteboard: snap1, now: t0.addingTimeInterval(179)))
        #expect(!tracker.hasFreshCopy(pasteboard: snap1, now: t0.addingTimeInterval(180)))

        // A newer copy starts a fresh 3-minute window.
        let snap2 = plainSnapshot(changeCount: 11)
        #expect(tracker.hasFreshCopy(pasteboard: snap2, now: t0.addingTimeInterval(181)))
    }

    @Test func usedChangeSuppressesPasteOfferAndOwnedChangeSuppressesSilentPasteReset() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let tracker = KeyboardClipboardTracker(defaults: defaults)
        let t0 = Date(timeIntervalSince1970: 2_000)
        let snap = plainSnapshot(changeCount: 42)

        #expect(tracker.hasFreshCopy(pasteboard: snap, now: t0))
        tracker.markPasted(changeCount: 42)
        #expect(!tracker.hasFreshCopy(pasteboard: snap, now: t0.addingTimeInterval(5)))
        // Next change count is offered again.
        #expect(tracker.hasFreshCopy(pasteboard: plainSnapshot(changeCount: 43), now: t0.addingTimeInterval(6)))

        // Mark Allow Paste as prompted, then record an owned copy.
        #expect(tracker.shouldPointToAllowPaste(readDuration: 0.5, refused: false))
        #expect(tracker.needsAllowPasteSetting)

        tracker.markOwnedCopy(changeCount: 50)
        #expect(tracker.isOwnedCopy(changeCount: 50))
        #expect(!tracker.isOwnedCopy(changeCount: 51))

        // A fast paste of TalkMate's own copy must NOT clear needsAllowPasteSetting.
        tracker.recordSilentPaste(changeCount: 50)
        #expect(tracker.needsAllowPasteSetting)

        // A fast paste from another app proves Allow is set and clears the state.
        tracker.recordSilentPaste(changeCount: 51)
        #expect(!tracker.needsAllowPasteSetting)
    }

    @Test func excludesSecretTypesAndFileURLs() {
        #expect(KeyboardClipboardTracker.fileURLType == UTType.fileURL.identifier)

        #expect(plainSnapshot().holdsPasteableText)
        for secret in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"] {
            let snap = plainSnapshot(types: ["public.utf8-plain-text", secret])
            #expect(!snap.holdsPasteableText)
        }

        let fileSnap = plainSnapshot(hasStrings: true, hasURLs: true, types: ["public.utf8-plain-text", UTType.fileURL.identifier])
        #expect(!fileSnap.holdsPasteableText)

        let urlSnap = plainSnapshot(hasStrings: false, hasURLs: true, types: ["public.url"])
        #expect(urlSnap.holdsPasteableText)

        let emptySnap = plainSnapshot(hasStrings: false, hasURLs: false, types: [])
        #expect(!emptySnap.holdsPasteableText)
    }

    @Test func expectsCodeMatchesOTPFieldsAndGuardsAgainstChatBoxQuirk() {
        // Number pads and numbersAndPunctuation with .oneTimeCode expect a code.
        #expect(KeyboardClipboardTracker.expectsCode(contentKind: .oneTimeCode, inputType: .numberPad, autocorrection: .default))
        #expect(KeyboardClipboardTracker.expectsCode(contentKind: .oneTimeCode, inputType: .asciiCapableNumberPad, autocorrection: .default))
        #expect(KeyboardClipboardTracker.expectsCode(contentKind: .oneTimeCode, inputType: .decimalPad, autocorrection: .default))
        #expect(KeyboardClipboardTracker.expectsCode(contentKind: .oneTimeCode, inputType: .phonePad, autocorrection: .default))
        #expect(KeyboardClipboardTracker.expectsCode(contentKind: .oneTimeCode, inputType: .numbersAndPunctuation, autocorrection: .default))

        // WebKit sets autocorrection explicitly (.yes or .no) for autocomplete="one-time-code".
        #expect(KeyboardClipboardTracker.expectsCode(contentKind: .oneTimeCode, inputType: .default, autocorrection: .no))
        #expect(KeyboardClipboardTracker.expectsCode(contentKind: .oneTimeCode, inputType: .default, autocorrection: .yes))

        // ChatGPT quirk: .oneTimeCode with default keyboardType and default autocorrection is NOT a code field.
        #expect(!KeyboardClipboardTracker.expectsCode(contentKind: .oneTimeCode, inputType: .default, autocorrection: .default))
        #expect(!KeyboardClipboardTracker.expectsCode(contentKind: .oneTimeCode, inputType: nil, autocorrection: .default))

        // Non-OTP content types never expect a code.
        #expect(!KeyboardClipboardTracker.expectsCode(contentKind: .other, inputType: .numberPad, autocorrection: .no))
    }

    @Test func offersPasteAndCodeWithFullAccessAndInputModeRouting() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let tracker = KeyboardClipboardTracker(defaults: defaults)
        let snap = plainSnapshot(changeCount: 7)
        let now = Date(timeIntervalSince1970: 3_000)

        // Non-empty field never offers Paste or Code.
        let nonEmpty = tracker.offer(
            contentKind: .oneTimeCode,
            inputType: .numberPad,
            autocorrection: .no,
            fieldIsEmpty: false,
            hasFullAccess: true,
            appleKeyboardRoute: { _ in .next },
            pasteboard: snap,
            now: now
        )
        #expect(nonEmpty == nil)

        // Code from Messages works without Full Access (canPaste is false).
        let codeNoFullAccess = tracker.offer(
            contentKind: .oneTimeCode,
            inputType: .numberPad,
            autocorrection: .default,
            fieldIsEmpty: true,
            hasFullAccess: false,
            appleKeyboardRoute: { numberPad in numberPad ? .next : .list },
            pasteboard: snap,
            now: now
        )
        #expect(codeNoFullAccess == .code(canPaste: false, opensList: false))

        // Regular Paste requires Full Access.
        let pasteNoFullAccess = tracker.offer(
            contentKind: .other,
            inputType: .default,
            autocorrection: .default,
            fieldIsEmpty: true,
            hasFullAccess: false,
            appleKeyboardRoute: { _ in .next },
            pasteboard: snap,
            now: now
        )
        #expect(pasteNoFullAccess == nil)

        // Regular Paste with Full Access and fresh copy.
        let pasteWithFullAccess = tracker.offer(
            contentKind: .other,
            inputType: .default,
            autocorrection: .default,
            fieldIsEmpty: true,
            hasFullAccess: true,
            appleKeyboardRoute: { _ in .next },
            pasteboard: snap,
            now: now
        )
        #expect(pasteWithFullAccess == .paste)

        // KeyboardInputModes routing: .next vs .list vs nil.
        let appleEN = KeyboardInputModes.Mode(primaryLanguage: "en-US", className: "UIKeyboardInputMode")
        let talkMate = KeyboardInputModes.Mode(primaryLanguage: "en-US", className: "UIKeyboardExtensionInputMode")
        let emoji = KeyboardInputModes.Mode(primaryLanguage: "emoji", className: "UIKeyboardInputMode")
        let otherExt = KeyboardInputModes.Mode(primaryLanguage: "en-US", className: "UIKeyboardExtensionInputMode")

        #expect(KeyboardInputModes.route([talkMate], numberPad: false) == nil)
        #expect(KeyboardInputModes.route([talkMate, appleEN], numberPad: false) == .next)
        #expect(KeyboardInputModes.route([talkMate, appleEN, emoji], numberPad: false) == .list)
        #expect(KeyboardInputModes.route([talkMate, appleEN, emoji], numberPad: true) == .next)
        #expect(KeyboardInputModes.route([talkMate, appleEN, otherExt], numberPad: false) == .list)
    }

    @Test func allowPasteHintCapAndSilentPasteReset() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let tracker = KeyboardClipboardTracker(defaults: defaults)

        // Fast read (< 0.3s) without refusal does not prompt.
        #expect(!tracker.shouldPointToAllowPaste(readDuration: 0.05, refused: false))
        #expect(!tracker.needsAllowPasteSetting)

        // Slow reads (>= 0.3s) show the notice up to allowPasteHintLimit (3) times.
        #expect(tracker.shouldPointToAllowPaste(readDuration: 0.3, refused: false))
        #expect(tracker.shouldPointToAllowPaste(readDuration: 0.5, refused: false))
        #expect(tracker.shouldPointToAllowPaste(readDuration: 1.0, refused: false))
        #expect(!tracker.shouldPointToAllowPaste(readDuration: 0.8, refused: false))
        #expect(tracker.needsAllowPasteSetting)

        // A refused read always shows the notice even after the hint cap is reached.
        #expect(tracker.shouldPointToAllowPaste(readDuration: 0.01, refused: true))
        #expect(tracker.needsAllowPasteSetting)

        // Silent paste of a non-owned copy resets both the flag and the hint counter.
        tracker.recordSilentPaste(changeCount: 99)
        #expect(!tracker.needsAllowPasteSetting)
        #expect(tracker.shouldPointToAllowPaste(readDuration: 0.4, refused: false))
    }
}

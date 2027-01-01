import Foundation
import Testing
@testable import TalkMateCore

@Suite("KeyboardFieldRoutingAndHaptics")
struct KeyboardFieldRoutingTests {
    @Test func routesKeyboardTypesToExpectedFieldsAndInitialPages() {
        #expect(KeyboardFieldRouting.route(for: KeyboardInputType.numberPad) == .init(field: .numberPad, initialPage: .numbers))
        #expect(KeyboardFieldRouting.route(for: KeyboardInputType.asciiCapableNumberPad) == .init(field: .numberPad, initialPage: .numbers))
        #expect(KeyboardFieldRouting.route(for: KeyboardInputType.phonePad) == .init(field: .numberPad, initialPage: .numbers))
        #expect(KeyboardFieldRouting.route(for: KeyboardInputType.decimalPad) == .init(field: .decimalPad, initialPage: .numbers))
        #expect(KeyboardFieldRouting.route(for: KeyboardInputType.numbersAndPunctuation) == .init(field: .text, initialPage: .numbers))
        #expect(KeyboardFieldRouting.route(for: KeyboardInputType.default) == .init(field: .text, initialPage: .letters))
        #expect(KeyboardFieldRouting.route(for: KeyboardInputType.url) == .init(field: .url, initialPage: .letters))
        #expect(KeyboardFieldRouting.route(for: KeyboardInputType.emailAddress) == .init(field: .email, initialPage: .letters))
        #expect(KeyboardFieldRouting.route(for: KeyboardInputType.webSearch) == .init(field: .webSearch, initialPage: .letters))
    }

    @Test func phoneVsPadAndOverlayResolution() {
        // iPhone shows 3x4 pad for numberPad/decimalPad unless an overlay (Options Screen / Emoji) is open.
        #expect(KeyboardFieldRouting.showsNumberPad(field: .numberPad, isPhone: true, overlayOpen: false))
        #expect(KeyboardFieldRouting.showsNumberPad(field: .decimalPad, isPhone: true, overlayOpen: false))
        #expect(!KeyboardFieldRouting.showsNumberPad(field: .numberPad, isPhone: true, overlayOpen: true))
        #expect(!KeyboardFieldRouting.showsNumberPad(field: .decimalPad, isPhone: true, overlayOpen: true))
        #expect(!KeyboardFieldRouting.showsNumberPad(field: .text, isPhone: true, overlayOpen: false))

        // iPad never uses the 3x4 phone pad (uses `.numbers` page instead).
        #expect(!KeyboardFieldRouting.showsNumberPad(field: .numberPad, isPhone: false, overlayOpen: false))
        #expect(!KeyboardFieldRouting.showsNumberPad(field: .decimalPad, isPhone: false, overlayOpen: false))
    }

    @Test func onlyNumericFieldsFilterDictation() {
        func insert(_ text: String, into type: KeyboardInputType, locale: String = "en_AU") -> String? {
            let field = KeyboardFieldRouting.route(for: type).field
            return InsertionFormatter.finalOnly(text, field: field, locale: Locale(identifier: locale))
        }
        for type: KeyboardInputType in [.numberPad, .asciiCapableNumberPad, .phonePad] {
            #expect(insert("One, two, 3 4 five.", into: type) == "12345")
            #expect(insert("Oh, zero, ١２-3!", into: type) == "00123")
            #expect(insert("00.123", into: type) == "00123")
            #expect(insert("Try again.", into: type) == nil)
            #expect(insert("Oh no.", into: type) == nil)
        }
        #expect(insert("Twelve point zero five.", into: .decimalPad) == "12.05")
        #expect(insert("12.05.", into: .decimalPad, locale: "de_DE") == "12,05")
        #expect(insert("1.2.3", into: .decimalPad) == nil)
        for type: KeyboardInputType in [.default, .numbersAndPunctuation, .namePhonePad, .emailAddress, .url, .webSearch] {
            #expect(insert("One, two, three.", into: type) == "One, two, three.")
        }
    }

    @Test func numericFieldsHandleRawAndCleanedTranscriptsWithEitherFormattingSetting() {
        for enabled in [false, true] {
            var settings = DictationSettings()
            settings.spokenFormatting = enabled
            settings.fullStop = true
            let raw = TranscriptRules.apply("Zero one two three four.", settings: settings)
            for (text, cleaned) in [(raw, false), ("01, 234.", true), ("Zero, one, 2-3-4.", true)] {
                let delivered = DeliveredText.apply(text, cleaned: cleaned, settings: settings, context: nil)
                #expect(InsertionFormatter.finalOnly(delivered, field: .numberPad) == "01234")
            }
            let code = "double zero one two"
            #expect(InsertionFormatter.finalOnly(TranscriptRules.apply(code, settings: settings),
                                                 spoken: code, field: .numberPad) == "0012")
            let decimal = "one point two three four"
            #expect(InsertionFormatter.finalOnly(TranscriptRules.apply(decimal, settings: settings),
                                                 spoken: decimal, field: .decimalPad, locale: Locale(identifier: "de_DE")) == "1,234")
        }
    }

    @Test func numberPadLettersAndLocaleDecimalSeparators() {
        #expect(KeyboardNumberPad.letters(for: "1") == nil)
        #expect(KeyboardNumberPad.letters(for: "2") == "ABC")
        #expect(KeyboardNumberPad.letters(for: "7") == "PQRS")
        #expect(KeyboardNumberPad.letters(for: "9") == "WXYZ")
        #expect(KeyboardNumberPad.letters(for: "0") == nil)

        #expect(KeyboardNumberPad.decimalSeparator(for: Locale(identifier: "en_US")) == ".")
        #expect(KeyboardNumberPad.decimalSeparator(for: Locale(identifier: "de_DE")) == ",")
    }

    @Test func failedHapticsWaitBeforeTryingAnotherEngine() {
        var retry = KeyHapticRetry()
        var attempts = 0
        func tick(_ time: TimeInterval) -> Bool {
            retry.play(now: { time }, attempt: { attempts += 1; return attempts == 3 }, reset: {})
        }
        #expect(!tick(1))
        #expect(attempts == 2)
        #expect(!tick(1.1))
        #expect(!tick(1.499))
        #expect(attempts == 2)
        #expect(tick(1.5))
        #expect(attempts == 3)
    }

    @Test func hapticStrengthCoreHapticsAndUIKitFallbackSpecs() {
        #expect(KeyHapticStrength.allCases == [.light, .medium, .strong])
        #expect(KeyHapticStrength.light.title == "Light")
        #expect(KeyHapticStrength.medium.title == "Medium")
        #expect(KeyHapticStrength.strong.title == "Strong")

        #expect(KeyHapticStrength.light.coreHapticsProfile == .init(intensity: 0.45, sharpness: 0.85))
        #expect(KeyHapticStrength.medium.coreHapticsProfile == .init(intensity: 0.75, sharpness: 0.85))
        #expect(KeyHapticStrength.strong.coreHapticsProfile == .init(intensity: 1.0, sharpness: 0.65))

        #expect(KeyHapticStrength.light.uiKitFallback == .init(style: .rigid, intensity: 0.5))
        #expect(KeyHapticStrength.medium.uiKitFallback == .init(style: .rigid, intensity: 0.8))
        #expect(KeyHapticStrength.strong.uiKitFallback == .init(style: .medium, intensity: 1.0))
    }
}

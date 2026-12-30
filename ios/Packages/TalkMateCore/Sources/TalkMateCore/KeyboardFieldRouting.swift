import CoreGraphics
import Foundation

/// The kind of text field, as far as the key rows and editing behavior care.
public enum KeyboardFieldKind: Equatable, Sendable {
    case text
    case url
    case email
    case webSearch
    case numberPad
    case decimalPad

    /// Fields typed in prose words where autocorrect, suggestions, and smart punctuation apply.
    public var takesWords: Bool { self == .text || self == .webSearch }

    /// Whether the field requests a numeric or decimal keypad.
    public var isNumberPad: Bool { self == .numberPad || self == .decimalPad }
}

/// The initial key page selected when entering a field.
public enum KeyboardInitialPage: Equatable, Sendable {
    case letters
    case numbers
}

/// Field kind and initial page for a host input trait.
public struct KeyboardFieldRoute: Equatable, Sendable {
    public let field: KeyboardFieldKind
    public let initialPage: KeyboardInitialPage

    public init(field: KeyboardFieldKind, initialPage: KeyboardInitialPage) {
        self.field = field
        self.initialPage = initialPage
    }
}

/// Platform-independent mirror of `UIKeyboardType` values for routing and tests.
public enum KeyboardInputType: Int, Equatable, Sendable {
    case `default` = 0
    case asciiCapable = 1
    case numbersAndPunctuation = 2
    case url = 3
    case numberPad = 4
    case phonePad = 5
    case namePhonePad = 6
    case emailAddress = 7
    case decimalPad = 8
    case twitter = 9
    case webSearch = 10
    case asciiCapableNumberPad = 11
}

/// Routes a host field's keyboard type to TalkMate's field kind and initial page.
public enum KeyboardFieldRouting {
    public static func route(for inputType: KeyboardInputType?) -> KeyboardFieldRoute {
        switch inputType {
        case .url?:
            KeyboardFieldRoute(field: .url, initialPage: .letters)
        case .emailAddress?:
            KeyboardFieldRoute(field: .email, initialPage: .letters)
        case .webSearch?:
            KeyboardFieldRoute(field: .webSearch, initialPage: .letters)
        case .numberPad?, .asciiCapableNumberPad?, .phonePad?:
            KeyboardFieldRoute(field: .numberPad, initialPage: .numbers)
        case .decimalPad?:
            KeyboardFieldRoute(field: .decimalPad, initialPage: .numbers)
        case .numbersAndPunctuation?:
            KeyboardFieldRoute(field: .text, initialPage: .numbers)
        default:
            KeyboardFieldRoute(field: .text, initialPage: .letters)
        }
    }

    /// The 3x4 phone number/decimal pad renders only on iPhone for number/decimal fields
    /// while neither an Options Screen nor Emoji search is open. iPad uses the `.numbers` page.
    public static func showsNumberPad(field: KeyboardFieldKind, isPhone: Bool, overlayOpen: Bool = false) -> Bool {
        isPhone && field.isNumberPad && !overlayOpen
    }
}

/// Shared number-pad labels and layout constants adapted from Hex's `KeyboardNumberPad`.
public enum KeyboardNumberPad {
    /// Phone letters printed under digits 2 through 9.
    public static func letters(for digit: String) -> String? {
        switch digit {
        case "2": "ABC"
        case "3": "DEF"
        case "4": "GHI"
        case "5": "JKL"
        case "6": "MNO"
        case "7": "PQRS"
        case "8": "TUV"
        case "9": "WXYZ"
        default: nil
        }
    }

    /// Region-appropriate decimal separator (`.` or `,`).
    public static func decimalSeparator(for locale: Locale = .current) -> String {
        locale.decimalSeparator ?? "."
    }

    public static let gap: CGFloat = 6
    /// Centered column width in iPhone landscape.
    public static let landscapeKeyWidth: CGFloat = 412.0 / 3
}

#if canImport(UIKit)
import UIKit

extension KeyboardInputType {
    static func from(_ keyboardType: UIKeyboardType) -> KeyboardInputType {
        switch keyboardType {
        case .default: .default
        case .asciiCapable: .asciiCapable
        case .numbersAndPunctuation: .numbersAndPunctuation
        case .URL: .url
        case .numberPad: .numberPad
        case .phonePad: .phonePad
        case .namePhonePad: .namePhonePad
        case .emailAddress: .emailAddress
        case .decimalPad: .decimalPad
        case .twitter: .twitter
        case .webSearch: .webSearch
        case .asciiCapableNumberPad: .asciiCapableNumberPad
        @unknown default: .default
        }
    }
}

public extension KeyboardFieldRouting {
    static func route(for keyboardType: UIKeyboardType?) -> KeyboardFieldRoute {
        route(for: keyboardType.map(KeyboardInputType.from))
    }
}
#endif

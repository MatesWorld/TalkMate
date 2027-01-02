import SwiftUI
import UIKit

/// TalkMate's icons, the desktop's set (`src/components/icons` in TalkMate): Fluent UI System Icons,
/// with `book`, `undo` and `refresh` from Iconoir, `copy` and `devices` from Lucide, `grid` and `laptop` drawn
/// for TalkMate, and the API providers' own marks from Simple Icons. The drawings are in
/// `Resources/Icons.xcassets`, which the app and the keyboard both carry. Keys and pictures that
/// imitate iOS itself keep Apple's symbols.
enum IconName: String, CaseIterable {
    case home, noteEdit = "note-edit", book, bolt, settings
    case mic, micOff = "mic-off", warning, info, sparkle, history, bookmark, keyboard, airplane, rename
    case lockClosed = "lock-closed", chat, note, mail
    case copy, clipboard, checkmark, undo, delete, edit, add, compose, search, filter, open, link
    case dismiss, dismissCircle = "dismiss-circle", checkmarkCircle = "checkmark-circle", circle, radioButton = "radio-button"
    case moreVertical = "more-vertical", moreHorizontal = "more-horizontal", arrowSort = "arrow-sort"
    case arrowRight = "arrow-right", arrowDown = "arrow-down", arrowDownload = "arrow-download"
    case arrowCounterclockwise = "arrow-counterclockwise", refresh, grid, clock
    case play, stop, histogram, devices, laptop
    case chevronRight = "chevron-right", chevronLeft = "chevron-left", chevronUpDown = "chevron-up-down"
    case textFont = "text-font", textBold = "text-bold", textItalic = "text-italic", textUnderline = "text-underline"
    case textStrikethrough = "text-strikethrough", textQuote = "text-quote", code
    case bulletList = "bullet-list", numberList = "number-list", taskList = "task-list"
    case openai, gemini, claude

    /// Points the other way in a right-to-left language.
    var flips: Bool {
        switch self {
        case .arrowRight, .chevronRight, .chevronLeft, .bulletList, .taskList, .textQuote, .open, .undo: true
        default: false
        }
    }

    /// The drawing for a size. Fluent draws 16 points and below separately, and a solid version for
    /// what is selected; an icon without one of those falls back to the drawing it has.
    func asset(filled: Bool = false, size: CGFloat) -> String {
        let base = "icon-\(rawValue)"
        let small = size <= 16
        let names = [small && filled ? "\(base)-small-filled" : nil, filled ? "\(base)-filled" : nil, small ? "\(base)-small" : nil]
        return names.compactMap { $0 }.first { UIImage(named: $0, in: .main, compatibleWith: nil) != nil } ?? base
    }

    /// The icon at a fixed size, for UIKit and for what iOS draws itself: bars, tabs and menus. It
    /// takes the tint color.
    func image(filled: Bool = false, size: CGFloat) -> UIImage {
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)
        let drawing = UIImage(named: asset(filled: filled, size: size), in: .main, compatibleWith: nil)
        let image = UIGraphicsImageRenderer(bounds: bounds).image { _ in drawing?.draw(in: bounds) }.withRenderingMode(.alwaysTemplate)
        return flips ? image.imageFlippedForRightToLeftLayoutDirection() : image
    }
}

/// An icon in the color of the text around it. `size` is its side at the default text size; it
/// grows with the user's text size unless `fixed`, for places whose type doesn't grow either.
/// VoiceOver skips it: what it sits in carries the label.
struct Icon: View {
    private let name: IconName
    private let filled: Bool
    private let size: CGFloat
    private let fixed: Bool
    @ScaledMetric private var scale: CGFloat = 1

    init(_ name: IconName, filled: Bool = false, size: CGFloat, fixed: Bool = false) {
        self.name = name
        self.filled = filled
        self.size = size
        self.fixed = fixed
    }

    var body: some View {
        let side = fixed ? size : size * scale
        Image(decorative: name.asset(filled: filled, size: size), bundle: .main)
            .renderingMode(.template).resizable()
            .frame(width: side, height: side)
            .flipsForRightToLeftLayoutDirection(name.flips)
    }
}

extension Label where Title == Text, Icon == Image {
    /// A label for what iOS draws itself: a bar button, a tab, or a menu item.
    init(_ title: String, icon: IconName, filled: Bool = false, size: CGFloat = 22) {
        self.init { Text(title) } icon: { Image(uiImage: icon.image(filled: filled, size: size)) }
    }
}

/// The desktop's press feedback: a button shrinks slightly while held, so a tap never seems
/// ignored. Buttons shrink to 0.97 and small icon-only ones to 0.94, unless Reduce Motion is on.
private struct PressFeedback: ViewModifier {
    let pressed: Bool
    let scale: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.scaleEffect(pressed && !reduceMotion ? scale : 1)
            .animation(.easeOut(duration: 0.1), value: pressed)
    }
}

extension View {
    /// For a button style that draws its own pressed look.
    func pressFeedback(_ pressed: Bool, scale: CGFloat = 0.97) -> some View {
        modifier(PressFeedback(pressed: pressed, scale: scale))
    }
}

/// A button with no look of its own, like `.plain`, that dims and shrinks while held.
struct PressButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.97
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .pressFeedback(configuration.isPressed, scale: scale)
    }
}

extension ButtonStyle where Self == PressButtonStyle {
    /// A button with a label or a shape of its own.
    static var press: PressButtonStyle { PressButtonStyle() }
    /// A small icon-only button.
    static var pressIcon: PressButtonStyle { PressButtonStyle(scale: 0.94) }
}

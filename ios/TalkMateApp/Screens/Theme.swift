import SwiftUI
import UIKit

/// The TalkMate design's colours (`DESIGN.md`): neutral in light, warm in dark, with ink as the
/// accent. A switch that is on takes the accent, as on the desktop. Green is kept for the Home
/// graphs, and red and amber for status. On iPhone
/// and iPad the page is tinted and its cards and lists are plain: the lightest part in light, a
/// step lighter than the page in dark.
enum Palette {
    static let canvas = dynamic(0xF5F5F5, 0x171414)
    static let surface = dynamic(0xFFFFFF, 0x201D1D)
    static let raised = dynamic(0xFFFFFF, 0x201D1D)
    static let field = dynamic(0xFFFFFF, 0x201D1D)
    /// A sheet, like a desktop dialog's panel.
    static let sheet = dynamic(0xFFFFFF, 0x171414)
    static let tile = dynamic(0xEBEBEB, 0x322E2E)
    /// The chosen option of a segmented choice, which stands out from the tile around it.
    static let segment = dynamic(0xFFFFFF, 0x4A4545)
    /// The near-black under a backdrop photograph, the same in light and dark.
    static let ink = dynamic(0x0F0F0F, 0x0F0F0F)
    static let text = dynamic(0x1C1C1C, 0xFDFCFC)
    /// Explanations and labels: the light ink at 68% over whatever is below it, solid in dark.
    static let secondary = dynamic(light: lightInk(0.68), dark: UIColor(hex: 0xD4D0D0))
    static let muted = dynamic(0x6B6B6B, 0xA8A5A5)
    /// The quietest text. The desktop's faint shade has too little contrast on a tinted page, so
    /// this is the muted shade.
    static let whisper = muted
    /// The accent, on what is interactive or on: ink in light, cream in dark.
    static let accent = dynamic(0x1C1C1C, 0xFDFCFC)
    static let accentMuted = dynamic(0xB8B8B8, 0x5E5A5A)
    /// Primary actions, and the label on them.
    static let action = accent
    static let actionText = dynamic(0xFFFFFF, 0x201D1D)
    /// The Home graphs are bright green.
    static let chart = dynamic(0x10AB61, 0x4CC764)
    static let chartMuted = dynamic(light: UIColor(hex: 0x14C16F).withAlphaComponent(0.14), dark: UIColor(hex: 0x2B6E3A))
    static let navSelection = dynamic(0xE4E4E4, 0x322E2E)
    static let navSelectionText = dynamic(0x1C1C1C, 0xFDFCFC)
    /// A switch that is on: ink with a white thumb in light, cream with a dark thumb in dark.
    static let switchOn = accent
    static let switchThumbOn = dynamic(0xFFFFFF, 0x201D1D)
    /// A switch that is off: its track and thumb, quieter than one that is on.
    static let switchOff = dynamic(light: lightInk(0.12), dark: UIColor(hex: 0x4A4545))
    static let switchThumbOff = dynamic(0xFFFFFF, 0xD4D0D0)
    /// The shadow under a switch's thumb.
    static let shadowThumb = dynamic(light: lightInk(0.12), dark: UIColor(white: 0, alpha: 0.32))
    static let barIdle = dynamic(light: lightInk(0.08), dark: UIColor(hex: 0x3A3535))
    static let heatEmpty = dynamic(light: lightInk(0.05), dark: UIColor(hex: 0x2F2B2B))
    static let success = dynamic(0x1A8F34, 0x4CC764)
    static let warning = dynamic(0xDD5B00, 0xFF9A4D)
    static let error = dynamic(0xD4332F, 0xFF7369)
    /// The label on a destructive fill.
    static let textOnError = dynamic(0xFFFFFF, 0x171414)
    static let onInk = Color(uiColor: UIColor(hex: 0xFDFCFC))
    static let border = dynamic(light: lightInk(0.12), dark: UIColor(white: 1, alpha: 0.1))
    /// The line around a text field, a step stronger than a card's.
    static let borderStrong = dynamic(light: lightInk(0.24), dark: UIColor(white: 1, alpha: 0.22))
    /// The two shadows under a dialog: a wide one, then a tight one close to its edge.
    static let shadowDialogWide = dynamic(light: lightInk(0.1), dark: UIColor(white: 0, alpha: 0.56))
    static let shadowDialogTight = dynamic(light: lightInk(0.1), dark: UIColor(white: 0, alpha: 0.36))
    /// The two shadows under a popup, such as a toast: a tight one, then a wide one.
    static let shadowPopupTight = dynamic(light: lightInk(0.1), dark: UIColor(white: 0, alpha: 0.32))
    static let shadowPopupWide = dynamic(light: lightInk(0.1), dark: UIColor(white: 0, alpha: 0.36))
    /// The black over the page behind a dialog.
    static let scrim = dynamic(light: UIColor(white: 0, alpha: 0.5), dark: UIColor(white: 0, alpha: 0.7))
    /// A quiet line that still shows when dashed.
    static let borderSubtle = dynamic(light: lightInk(0.2), dark: UIColor(white: 1, alpha: 0.18))

    /// The light palette's ink at a low strength, for washes, hairlines and soft shadows.
    private static func lightInk(_ alpha: CGFloat) -> UIColor {
        UIColor(hex: 0x1C1C1C).withAlphaComponent(alpha)
    }

    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        dynamic(light: UIColor(hex: light), dark: UIColor(hex: dark))
    }

    private static func dynamic(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// The design's typefaces, in `Resources/Fonts`: Inter for all text, and Newsreader italic for the
/// wordmark's "Mate" and the first-run setup. A text style sets the size, and the type grows with the user's
/// text size. Screens that imitate iOS itself keep Apple's fonts.
extension Font {
    static func sans(_ style: TextStyle, _ weight: Weight = .regular, scale: CGFloat = 1) -> Font {
        .custom(sansName(weight), size: style.pointSize * scale, relativeTo: style)
    }

    /// A fixed size, for type a screen scales by itself.
    static func sans(size: CGFloat, _ weight: Weight = .regular) -> Font {
        .custom(sansName(weight), fixedSize: size)
    }

    /// Medium is the one italic the design uses.
    static func sansItalic(_ style: TextStyle) -> Font {
        .custom("Inter-MediumItalic", size: style.pointSize, relativeTo: style)
    }

    static func serifItalic(_ style: TextStyle, scale: CGFloat = 1) -> Font {
        .custom("Newsreader-Italic", size: style.pointSize * scale, relativeTo: style)
    }

    static func serifItalic(size: CGFloat) -> Font {
        .custom("Newsreader-Italic", fixedSize: size)
    }

    private static func sansName(_ weight: Weight) -> String {
        switch weight {
        case .medium: "Inter-Medium"
        case .semibold: "Inter-SemiBold"
        case .bold: "Inter-Bold"
        default: "Inter-Regular"
        }
    }
}

private extension Font.TextStyle {
    /// Apple's sizes at the default text size, which custom fonts start from.
    var pointSize: CGFloat {
        switch self {
        case .largeTitle: 34
        case .title: 28
        case .title2: 22
        case .title3: 20
        case .callout: 16
        case .subheadline: 15
        case .footnote: 13
        case .caption: 12
        case .caption2: 11
        default: 17
        }
    }
}

/// Sets the type UIKit draws for SwiftUI: the navigation bar's titles and the tab bar's labels.
/// Read once at launch, so a new text size reaches the bars the next time TalkMate opens.
enum BarFonts {
    static func apply() {
        guard let large = UIFont(name: "Inter-SemiBold", size: 26), let inline = UIFont(name: "Inter-SemiBold", size: 17),
              let tab = UIFont(name: "Inter-Medium", size: 10) else { return }
        let bar = UINavigationBar.appearance()
        // The design's page titles: semibold, tracked in by 0.015em.
        bar.largeTitleTextAttributes = [.font: UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: large), .kern: -0.39]
        bar.titleTextAttributes = [.font: UIFontMetrics(forTextStyle: .headline).scaledFont(for: inline)]
        UITabBarItem.appearance().setTitleTextAttributes([.font: tab], for: .normal)
    }
}

extension View {
    /// The design's card: the plain shade with a hairline border and 12pt corners. Banners and
    /// dialogs pass 16.
    func card(radius: CGFloat = Corner.card, fill: Color = Palette.raised) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Palette.border))
    }

    /// The design's dialog shadow. SwiftUI's radius is half a CSS blur, drawn in a little where the
    /// design's shadow has a negative spread.
    func dialogShadow() -> some View {
        shadow(color: Palette.shadowDialogTight, radius: 4, y: 8)
            .shadow(color: Palette.shadowDialogWide, radius: 14, y: 20)
    }

    /// The design's popup shadow, for what floats without a scrim, such as a toast.
    func popupShadow() -> some View {
        shadow(color: Palette.shadowPopupTight, radius: 3, y: 2)
            .shadow(color: Palette.shadowPopupWide, radius: 12, y: 10)
    }

    /// Keeps a single column of rows readable on a wide screen, such as an iPad held sideways:
    /// centred in the page rather than stretched across the window.
    func readableWidth() -> some View {
        frame(maxWidth: 720, alignment: .leading).frame(maxWidth: .infinity, alignment: .center)
    }

    /// The canvas behind every screen.
    func canvasBackground() -> some View {
        background(Palette.canvas.ignoresSafeArea())
    }
}

/// The design's corner sizes. A part inside another part has the smaller corner. Switches, the
/// avatar and Apple's own bars stay round.
enum Corner {
    /// Tags, graph bars, streak cells and their legend.
    static let small: CGFloat = 4
    /// Sidebar rows.
    static let row: CGFloat = 5
    /// Every control: buttons, fields, chips and icon tiles.
    static let control: CGFloat = 8
    /// Cards, lists and grouped settings.
    static let card: CGFloat = 12
    /// Banners and dialogs.
    static let banner: CGFloat = 16
}

/// A small section label in sentence case, as on the desktop.
struct Eyebrow: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.sans(.caption, .semibold))
            .foregroundStyle(Palette.muted)
    }
}

/// The wordmark's italic serif "Mate", a step larger than the words around it.
enum Wordmark {
    static func mate(_ style: Font.TextStyle) -> Text {
        Text("Mate").font(.serifItalic(style, scale: 37 / 34))
    }
}

/// A photograph from the desktop with its readability scrim: near opaque at the leading edge,
/// clearing towards the trailing edge.
struct Backdrop: View {
    let name: String
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack {
            Palette.ink
            if let image = UIImage(named: name) {
                Image(uiImage: image).resizable().scaledToFill()
            }
            LinearGradient(stops: scheme == .dark
                           ? [.init(color: .black.opacity(0.94), location: 0), .init(color: .black.opacity(0.83), location: 0.34),
                              .init(color: .black.opacity(0.34), location: 1)]
                           : [.init(color: .black.opacity(0.9), location: 0), .init(color: .black.opacity(0.74), location: 0.34),
                              .init(color: .black.opacity(0.18), location: 1)],
                           startPoint: .leading, endPoint: .trailing)
        }
        .accessibilityHidden(true)
        // Filling a wide card makes the photo taller than the card. Clipping hides that part but it
        // would still catch taps, such as those on the banner above Home's card on iPad.
        .allowsHitTesting(false)
    }
}

/// The desktop's primary button: the accent with its contrasting label, a quiet tile while disabled.
/// A destructive confirmation is the same button in the error red.
struct PrimaryButtonStyle: ButtonStyle {
    var fill = Palette.action
    var label = Palette.actionText
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.sans(.subheadline, .medium))
            .foregroundStyle(isEnabled ? label : Palette.muted)
            .padding(.horizontal, 20).padding(.vertical, 10).frame(minHeight: 44)
            .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(isEnabled ? fill : Palette.tile))
            .contentShape(RoundedRectangle(cornerRadius: Corner.control, style: .continuous))
            .opacity(configuration.isPressed ? 0.9 : 1)
            .pressFeedback(configuration.isPressed)
    }
}

/// The quiet companion to the primary button: a plain tile with a hairline ring.
struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.sans(.subheadline, .medium))
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 20).padding(.vertical, 10).frame(minHeight: 44)
            .card(radius: Corner.control)
            .contentShape(RoundedRectangle(cornerRadius: Corner.control, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .pressFeedback(configuration.isPressed)
    }
}

/// The desktop's switch: ink with a white thumb in light. In dark it is cream, where iOS's own
/// white thumb would vanish, so the thumb is dark while on, as on the desktop.
struct AccentSwitchStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 12) {
                configuration.label
                Spacer(minLength: 0)
                Capsule()
                    .fill(configuration.isOn ? Palette.switchOn : Palette.switchOff)
                    .frame(width: 51, height: 31)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle().fill(configuration.isOn ? Palette.switchThumbOn : Palette.switchThumbOff)
                            .padding(2)
                            .shadow(color: Palette.shadowThumb, radius: 2, y: 1)
                    }
                    .animation(.snappy(duration: 0.2), value: configuration.isOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.5)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

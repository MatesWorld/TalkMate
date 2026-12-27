import Foundation

/// How the keyboard looks: its colours, its sizes, the icons on its buttons and the order of the
/// Options menu. The look TalkMate is built with is `Resources/keyboard-look.json`. The signed list
/// (`SignedList`) can carry a newer one in `keyboard_look`, which changes the look without an App
/// Store release.
///
/// A published look can only change what is named here, and only within the limits written here.
/// It cannot add, remove or hide a button, or change words, links or what anything does. Each value
/// is checked by itself: one that is unknown, outside its range or hard to read keeps the built-in
/// value, and the rest still applies. Nothing here touches the network, storage or the screen.
public struct KeyboardLook: Equatable, Sendable {
    /// Red, green, blue and alpha, each from 0 to 1.
    public struct Color: Equatable, Sendable {
        public let red, green, blue, alpha: Double

        public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
            (self.red, self.green, self.blue, self.alpha) = (red, green, blue, alpha)
        }

        /// As the file writes one: red, green and blue from 0 to 255, then alpha from 0 to 1 when
        /// it is not 1.
        init?(parts: [Double]) {
            guard parts.count == 3 || parts.count == 4, parts.prefix(3).allSatisfy({ (0...255).contains($0) }) else { return nil }
            let alpha = parts.count == 4 ? parts[3] : 1
            guard (0...1).contains(alpha) else { return nil }
            self.init(red: parts[0] / 255, green: parts[1] / 255, blue: parts[2] / 255, alpha: alpha)
        }

        /// This colour laid over `other`.
        func over(_ other: Color) -> Color {
            let rest = other.alpha * (1 - alpha), total = alpha + rest
            guard total > 0 else { return other }
            func mix(_ top: Double, _ under: Double) -> Double { (top * alpha + under * rest) / total }
            return Color(red: mix(red, other.red), green: mix(green, other.green), blue: mix(blue, other.blue), alpha: total)
        }

        /// WCAG's relative luminance, for a colour that hides what is under it.
        var luminance: Double {
            func linear(_ part: Double) -> Double { part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }
    }

    /// A colour in the light and in the dark appearance.
    public struct Shade: Equatable, Sendable {
        public var light, dark: Color
        public func color(dark: Bool) -> Color { dark ? self.dark : light }
    }

    public enum ColorName: String, CaseIterable, Sendable {
        /// A keycap, a pressed one and what is written on them.
        case key, keyPressed = "key_pressed", keyText = "key_text"
        /// The balloon over a pressed key.
        case popup
        /// Return when it is an action key, such as Go or Send, and its label.
        case primary, onPrimary = "on_primary"
        /// Prompts and icons in search and text fields.
        case hint
        /// The Talk Button and the other filled round buttons. What is on them takes the accent of
        /// the other appearance.
        case accent
        /// The Suggestions' text, the hairlines between them, and the fill of a highlighted
        /// Suggestion and of the bar's capsule buttons.
        case suggestion, divider, pill
    }

    /// The sizes that are the same on every device, in points.
    public enum Size: String, CaseIterable, Sendable {
        /// The bar and Suggestions. Older keyboards still read hide_button_height from the signed list.
        case barHeight = "bar_height", hideButtonHeight = "hide_button_height", controlHeight = "control_height"
        /// The Keyboard Bar and Dictation Screen share a size. The emoji and Options Screens keep their own.
        case barButtonSize = "bar_button_size", roundButtonSize = "round_button_size"
        /// The icons on round buttons, the Talk Button's microphone and the Options Button's plus.
        case iconSize = "icon_size", talkIconSize = "talk_icon_size", optionsIconSize = "options_icon_size"
        /// A Suggestion's corners.
        case slotCornerRadius = "slot_corner_radius"
        case suggestionFont = "suggestion_font", suggestionEmojiFont = "suggestion_emoji_font"
        /// A message in the bar, such as why Talk cannot dictate.
        case messageFont = "message_font"
        /// The bar's capsule buttons, such as Undo dictation and Paste, and the gap between two.
        case pillHeight = "pill_height", pillGap = "pill_gap"
        /// The Dictation Screen's two lines, and the gap between the Send and Done Buttons.
        case dictationTitleFont = "dictation_title_font", dictationDetailFont = "dictation_detail_font"
        case dictationButtonGap = "dictation_button_gap"
        /// An emoji in the emoji keyboard's grid, and in its search results.
        case emojiFont = "emoji_font", emojiSearchFont = "emoji_search_font"
        /// An Options Screen: its list, the row under it, a row, a Shortcut's row, a row's text and
        /// the smaller line in it, a row's corners and the Shortcut Screen's fields' corners.
        case optionsListHeight = "options_list_height", optionsNavHeight = "options_nav_height"
        case optionsRowHeight = "options_row_height", optionsShortcutRowHeight = "options_shortcut_row_height"
        case optionsFont = "options_font", optionsDetailFont = "options_detail_font"
        case optionsRowRadius = "options_row_radius", optionsFieldRadius = "options_field_radius"

        /// What a published look may set it to. The bar's row and an Options Screen's rows stay at
        /// least Apple's 44 points tall, and the Hide Keyboard Button never gets lower than the
        /// built-in 18. A round button always fits its row: the bar is never lower than the
        /// tallest button. The upper ends keep the keyboard a sensible share of the screen: with
        /// an Options Screen open, under four fifths of the shortest iPhone TalkMate runs on (667
        /// points), whatever else a look sets (`KeyboardLookTests`).
        public var range: ClosedRange<Double> {
            switch self {
            case .barHeight: 44...60
            case .barButtonSize: 36...44
            case .hideButtonHeight: 18...24
            case .controlHeight: 34...44
            case .roundButtonSize: 36...48
            case .iconSize: 18...28
            case .talkIconSize: 16...28
            case .optionsIconSize: 20...34
            case .slotCornerRadius: 0...20
            case .suggestionFont: 14...20
            case .suggestionEmojiFont: 18...26
            case .messageFont: 13...17
            case .pillHeight: 30...40
            case .pillGap: 2...12
            case .dictationTitleFont: 17...24
            case .dictationDetailFont: 13...17
            case .dictationButtonGap: 4...16
            case .emojiFont: 24...32
            case .emojiSearchFont: 28...40
            case .optionsListHeight: 200...244
            case .optionsNavHeight: 48...54
            case .optionsRowHeight: 44...56
            case .optionsShortcutRowHeight: 44...60
            case .optionsFont: 14...18
            case .optionsDetailFont: 11...14
            case .optionsRowRadius: 0...20
            case .optionsFieldRadius: 0...20
            }
        }
    }

    /// Which of Apple's keyboards the keys follow: the iPhone's, the iPad mini's, an 11-inch
    /// iPad's or a 13-inch iPad's.
    public enum Family: String, CaseIterable, Sendable {
        case phone, padMini = "pad_mini", pad, padLarge = "pad_large"
    }

    /// The keys' sizes, which differ by family, in points. A family has only the ones its keys use.
    public enum KeySize: String, CaseIterable, Sendable {
        /// One row of keys. `rowHeightOlder` is the iPhone's before iOS 27, whose rows are taller.
        case rowHeight = "row_height", rowHeightOlder = "row_height_ios26"
        /// The 13-inch iPad's shorter number row.
        case numberRowHeight = "number_row_height"
        /// The space between two keys in a row, and on an iPad between two rows.
        case keyGap = "key_gap", rowGap = "row_gap"
        case cornerRadius = "corner_radius"
        /// An uppercase letter, a lowercase one, and a word such as "return" or "123".
        case letterFont = "letter_font", lowercaseFont = "lowercase_font", utilityFont = "utility_font"
        /// The symbol on a key such as Shift or Delete.
        case symbolSize = "symbol_size"
        /// iPad: the character drawn above a letter, and the pair on a punctuation key.
        case secondaryFont = "secondary_font", stackedFont = "stacked_font"

        /// What a published look may set it to on `family`. A row is never lower than Apple's 44
        /// points. The ends are chosen together, so that the largest characters still fit the
        /// smallest keycap, upright and sideways, and the tallest keys leave the app its share of
        /// the screen (`KeyboardLookTests`): change one only with the others in mind.
        public func range(_ family: Family) -> ClosedRange<Double> {
            switch self {
            case .rowHeight: family == .phone ? 48...56 : 62...70
            case .rowHeightOlder: 48...58
            case .numberRowHeight: 52...64
            case .keyGap: 4...14
            case .rowGap: 5...9
            case .cornerRadius: 0...16
            case .letterFont: 18...26
            case .lowercaseFont: family == .phone ? 20...26 : 20...27
            case .utilityFont: 13...20
            case .symbolSize: 16...24
            case .secondaryFont: 10...15
            case .stackedFont: 14...17
            }
        }
    }

    /// The buttons whose icon a look names. The Options menu's two are also what `optionsRow` orders.
    public enum Button: String, CaseIterable, Sendable {
        case options, back, talk
        case recentDictations = "recent_dictations", shortcuts, clipboard
        /// The Dictation Screen's Cancel and Done Buttons, Retry, and Open.
        case cancel, done, retry, open

        /// The bundled icons the button may show: the built-in one and others that say the same,
        /// so a look can never make a button read as another. No icon is on two lists.
        public var icons: [String] {
            switch self {
            case .options: ["add"]
            case .back: ["chevron-left"]
            case .talk: ["mic"]
            case .recentDictations: ["clock", "history"]
            case .shortcuts: ["bolt"]
            case .clipboard: ["clipboard", "copy"]
            case .cancel: ["dismiss", "dismiss-circle"]
            case .done: ["checkmark", "checkmark-circle"]
            case .retry: ["refresh", "arrow-counterclockwise"]
            case .open: ["open", "arrow-right"]
            }
        }
    }

    /// The day the look was made, as `2026-12-23`. Raise it in the built-in file when that changes.
    public private(set) var updated: String
    public private(set) var colors: [ColorName: Shade]
    public private(set) var sizes: [Size: Double]
    public private(set) var keys: [Family: [KeySize: Double]]
    /// The name of the bundled icon each button shows.
    public private(set) var icons: [Button: String]
    /// The Options menu's buttons, from top to bottom.
    public private(set) var optionsRow: [Button]

    public func color(_ name: ColorName) -> Shade { colors[name] ?? Shade(light: Self.black, dark: Self.white) }
    public func size(_ size: Size) -> Double { sizes[size] ?? size.range.lowerBound }
    /// Nil for a size `family`'s keys do not use.
    public func key(_ family: Family, _ size: KeySize) -> Double? { keys[family]?[size] }
    public func icon(_ button: Button) -> String { icons[button] ?? "" }

    /// The look TalkMate is built with. The file is part of the app, and
    /// `KeyboardLookTests` checks that it is whole.
    public static let builtIn: KeyboardLook = {
        guard let url = Bundle.module.url(forResource: "keyboard-look", withExtension: "json"),
              let data = try? Data(contentsOf: url), let look = KeyboardLook(builtIn: data) else {
            fatalError("keyboard-look.json is missing or incomplete")
        }
        return look
    }()

    /// The built-in file, which must hold every colour, size, icon and the order. Its values are
    /// taken as they are: the tests hold them to the ranges and the contrast.
    init?(builtIn data: Data) {
        guard let file = File(data), file.format?.value == 1, let updated = file.updated?.value, Self.isDay(updated) else { return nil }
        (self.updated, colors, sizes, keys, icons, optionsRow) = (updated, [:], [:], [:], [:], [])
        for name in ColorName.allCases {
            guard let shade = file.colors?.value?[name.rawValue]?.value, let light = shade.light?.color(), let dark = shade.dark?.color() else { return nil }
            colors[name] = Shade(light: light, dark: dark)
        }
        for size in Size.allCases {
            guard let value = file.sizes?.value?[size.rawValue]?.value else { return nil }
            sizes[size] = value
        }
        for family in Family.allCases {
            guard let listed = file.keys?.value?[family.rawValue]?.value else { return nil }
            var read: [KeySize: Double] = [:]
            for (name, value) in listed {
                guard let size = KeySize(rawValue: name), let value = value.value else { return nil }
                read[size] = value
            }
            keys[family] = read
        }
        for button in Button.allCases {
            guard let icon = file.icons?.value?[button.rawValue]?.value else { return nil }
            icons[button] = icon
        }
        // Recents includes clipboard entries. Keep the existing wire name for its clock icon.
        optionsRow = (file.optionsRow?.value ?? []).compactMap(Button.init(rawValue:))
        guard optionsRow.count == 2, Set(optionsRow) == [.recentDictations, .shortcuts] else { return nil }
    }

    /// The day the signed list's `keyboard_look` was made, when it is a look this app can read.
    /// For telling whether one is newer than the built-in look without reading the rest.
    public static func day(ofRemote remote: String) -> String? {
        guard remote.utf8.count <= largestRemote, let file = File(Data(remote.utf8)), file.format?.value == 1,
              let day = file.updated?.value, isDay(day) else { return nil }
        return day
    }

    /// More than a look ever is. Nothing larger is read.
    static let largestRemote = 64 << 10

    /// This look with what `remote`, the signed list's `keyboard_look` as JSON, changes. This look
    /// itself when `remote` cannot be read, is not format 1 or is not newer. `isIcon` says whether
    /// the app carries an icon of that name.
    public func taking(remote: String, isIcon: (String) -> Bool) -> KeyboardLook {
        guard remote.utf8.count <= Self.largestRemote, let file = File(Data(remote.utf8)), file.format?.value == 1,
              let day = file.updated?.value, Self.isDay(day), day > updated else { return self }
        var look = self
        look.updated = day
        for (name, shade) in file.colors?.value ?? [:] {
            guard let name = ColorName(rawValue: name), var mine = look.colors[name], let shade = shade.value else { continue }
            if let light = shade.light?.color() { mine.light = light }
            if let dark = shade.dark?.color() { mine.dark = dark }
            look.colors[name] = mine
        }
        look.colors = Self.readable(look.colors, else: colors)
        for (name, value) in file.sizes?.value ?? [:] {
            guard let size = Size(rawValue: name), let value = value.value, size.range.contains(value) else { continue }
            look.sizes[size] = value
        }
        for (family, listed) in file.keys?.value ?? [:] {
            guard let family = Family(rawValue: family), let mine = look.keys[family], let listed = listed.value else { continue }
            for (name, value) in listed {
                // Only a size this family's keys use.
                guard let size = KeySize(rawValue: name), mine[size] != nil, let value = value.value,
                      size.range(family).contains(value) else { continue }
                look.keys[family]?[size] = value
            }
        }
        for (name, icon) in file.icons?.value ?? [:] {
            guard let button = Button(rawValue: name), look.icons[button] != nil, let icon = icon.value,
                  button.icons.contains(icon), isIcon(icon) else { continue }
            look.icons[button] = icon
        }
        // An order holds exactly the buttons the row has: none added, none left out, none twice.
        if let order = file.optionsRow?.value, order.count == optionsRow.count {
            let buttons = order.compactMap(Button.init(rawValue:))
            if buttons.count == order.count, Set(buttons) == Set(optionsRow) { look.optionsRow = buttons }
        }
        return look
    }

    // MARK: Contrast

    /// What has to stay readable: `text` on `on`, at least `least` to one (WCAG's 4.5 for text).
    /// A keycap and a pill let the keyboard's panel through, so each is judged as it shows over it.
    private enum Layer {
        case name(ColorName)
        /// What sits on the accent: the other appearance's accent.
        case onAccent
        /// The system's text colour, and the keyboard's panel behind everything.
        case label, panel
    }

    private static let pairs: [(text: Layer, on: Layer, least: Double)] = [
        (.name(.keyText), .name(.key), 4.5),
        (.name(.keyText), .name(.keyPressed), 4.5),
        (.name(.keyText), .name(.popup), 4.5),
        // A key without a keycap, such as the number pad's Delete.
        (.name(.keyText), .panel, 4.5),
        (.name(.onPrimary), .name(.primary), 4.5),
        // A Shortcut Screen's field has the keycap's colour; a Search Field is nearly the panel's.
        (.name(.hint), .name(.key), 4.5),
        (.name(.hint), .panel, 4.5),
        (.onAccent, .name(.accent), 4.5),
        // The Talk Button's circle has to stand out from the panel (WCAG's 3 for a shape).
        (.name(.accent), .panel, 3),
        (.name(.suggestion), .panel, 4.5),
        (.label, .name(.pill), 4.5)
    ]

    private static let black = Color(red: 0, green: 0, blue: 0)
    private static let white = Color(red: 1, green: 1, blue: 1)
    /// The panel iOS draws behind a keyboard, as measured: it follows the app behind it a little.
    private static let lightPanel = Color(red: 225 / 255, green: 226 / 255, blue: 231 / 255)
    private static let darkPanel = Color(red: 35 / 255, green: 35 / 255, blue: 36 / 255)

    /// How far apart `text` and what it is on are, from 1 (the same) to 21 (black on white).
    static func contrast(_ text: Color, on: Color, dark: Bool) -> Double {
        let under = on.over(dark ? darkPanel : lightPanel)
        let (first, second) = (text.over(under).luminance, under.luminance)
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    /// The named colours of the pairs that are too close to read, in either appearance.
    static func unreadable(_ colors: [ColorName: Shade]) -> Set<ColorName> {
        var names: Set<ColorName> = []
        for dark in [false, true] {
            func color(_ layer: Layer) -> Color? {
                switch layer {
                case .name(let name): colors[name]?.color(dark: dark)
                case .onAccent: colors[.accent]?.color(dark: !dark)
                case .label: dark ? white : black
                case .panel: dark ? darkPanel : lightPanel
                }
            }
            for pair in pairs {
                guard let text = color(pair.text), let on = color(pair.on) else { continue }
                // A hair under the least still passes, so that a ratio at exactly the limit does.
                if contrast(text, on: on, dark: dark) >= pair.least - 1e-9 { continue }
                for layer in [pair.text, pair.on] {
                    switch layer {
                    case .name(let name): names.insert(name)
                    case .onAccent: names.insert(.accent)
                    case .label, .panel: break
                    }
                }
            }
        }
        return names
    }

    /// `colors`, with every colour of a pair that is too close to read put back to `builtIn`'s.
    /// Putting one back can leave another pair too close, so this repeats until all read.
    private static func readable(_ colors: [ColorName: Shade], else builtIn: [ColorName: Shade]) -> [ColorName: Shade] {
        var colors = colors
        for _ in ColorName.allCases {
            let names = unreadable(colors).filter { colors[$0] != builtIn[$0] }
            if names.isEmpty { break }
            for name in names { colors[name] = builtIn[name] }
        }
        return colors
    }

    // MARK: Reading

    /// A day written as `2026-12-23`, so that two compare as text.
    static func isDay(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 10 else { return false }
        return bytes.enumerated().allSatisfy { index, byte in
            index == 4 || index == 7 ? byte == UInt8(ascii: "-") : (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
        }
    }

    /// A value that reads as nil when it is not what was expected, so that one wrong value does
    /// not lose the rest of the file.
    private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? decoder.singleValueContainer().decode(Value.self) }
        /// The colour a file's parts make, when they make one.
        func color() -> Color? where Value == [Double] { value.flatMap(Color.init(parts:)) }
    }

    private struct FileShade: Decodable {
        let light, dark: Lenient<[Double]>?
    }

    private struct File: Decodable {
        let format: Lenient<Int>?
        let updated: Lenient<String>?
        let colors: Lenient<[String: Lenient<FileShade>]>?
        let sizes: Lenient<[String: Lenient<Double>]>?
        let keys: Lenient<[String: Lenient<[String: Lenient<Double>]>]>?
        let icons: Lenient<[String: Lenient<String>]>?
        let optionsRow: Lenient<[String]>?

        enum CodingKeys: String, CodingKey {
            case format, updated, colors, sizes, keys, icons, optionsRow = "options_row"
        }

        init?(_ data: Data) {
            guard let file = try? JSONDecoder().decode(File.self, from: data) else { return nil }
            self = file
        }
    }
}

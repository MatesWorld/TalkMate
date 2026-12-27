import UIKit
import TalkMateCore

/// Which of Apple's keyboards the keys follow. iPads choose by screen size, as Apple's keyboard
/// does, so a 13-inch iPad keeps its number row when turned sideways:
/// - `padMini`: the iPad mini's four rows.
/// - `pad`: 11-inch iPads' four rows, with Tab and Caps Lock.
/// - `padLarge`: 13-inch iPads' five rows, with a number row.
/// Pulling a key down types the second character drawn on it: on the smaller iPads' letters,
/// numbers and punctuation, and on the 13-inch iPad's number row and punctuation.
enum KeyboardFamily: Equatable {
    case phone, padMini, pad, padLarge

    /// The family for a screen whose shorter side is `shortSide` points.
    static func current(idiom: UIUserInterfaceIdiom, shortSide: CGFloat) -> KeyboardFamily {
        guard idiom == .pad else { return .phone }
        // The iPad mini is 744 points across, 11-inch iPads 820 to 834, and 13-inch iPads 1024 to 1032.
        if shortSide < 800 { return .padMini }
        return shortSide < 1000 ? .pad : .padLarge
    }

    /// Key proportions, measured from Apple's iOS 27 keyboards on an iPad mini, an 11-inch and a
    /// 13-inch iPad Pro. Sideways the rows are taller, as measured on the iPad mini.
    func metrics(landscape: Bool) -> KeyboardMetrics {
        var metrics = KeyboardMetrics()
        let family: KeyboardLook.Family
        switch self {
        case .phone: return .phone
        case .padMini:
            // 54.5-point caps on a 66.5-point pitch, 744 points across.
            metrics.horizontalInset = 0
            metrics.rowUnits = 11.195
            family = .padMini
        case .pad:
            // 56-point caps on a 66-point pitch, 834 points across.
            metrics.horizontalInset = 4
            metrics.rowUnits = 12.5
            family = .pad
        case .padLarge:
            // 64-point caps on a 71-point pitch, 1032 points across.
            metrics.horizontalInset = 0
            metrics.rowUnits = 14.535
            family = .padLarge
        }
        metrics.symbolsKeyScale = 1
        metrics.take(family)
        // Apple's docked rows measured on iPadOS 27.2. The 13-inch layout
        // also keeps its separate, shorter number row.
        let large = self == .padLarge
        if landscape {
            let pitch: CGFloat = large ? 88 : 85.84
            metrics.rowHeight *= pitch / (large ? 68 : 64.5)
            metrics.numberRowHeight = metrics.numberRowHeight.map { ($0 * pitch / 68).rounded() }
            let gap: CGFloat = large ? 9 : (self == .padMini ? 11.17 : 12.17)
            metrics.rowGap = metrics.rowGap.map { $0 * gap / (large ? 7 : 9) }
            let keyGap: CGFloat = large ? 10 : 14
            metrics.keyGap *= keyGap / (large ? 7 : (self == .padMini ? 12 : 10))
            metrics.horizontalInset = self == .pad ? 8 : 0
            metrics.padBottomInset = large ? 4 : (self == .padMini ? 9.83 : 10.83)
        } else {
            if large { metrics.rowHeight += 0.17 }
            metrics.padBottomInset = large ? 3.83 : 8
        }
        return metrics
    }

    func keysHeight(landscape: Bool, phoneRows: PhoneKeyboardRows) -> CGFloat {
        if self == .phone { return phoneRows.height }
        let metrics = metrics(landscape: landscape)
        return metrics.rowHeight * 4 + (metrics.numberRowHeight ?? 0) + metrics.padBottomInset - (metrics.rowGap ?? 0) / 2
    }
}

extension TypingKeyboardView {
    /// Apple's iPad rows for `configuration`. The pages of the smaller iPads hold the same
    /// characters their letters carry: the numbers page's keys carry the symbols page.
    static func padRows(for configuration: Configuration) -> [[KeyModel]] {
        let family = configuration.family
        let upper = configuration.page == .letters && (configuration.shifted || configuration.capsLock)
        let corners = family != .padMini
        func place(_ placement: KeyModel.Placement) -> KeyModel.Placement { corners ? placement : .center }
        /// Characters, each optionally carrying the one at the same place in `secondaries`.
        func characters(_ text: String, _ secondaries: String? = nil) -> [KeyModel] {
            let pulled = secondaries.map { Array($0).map(String.init) }
            return Array(text).enumerated().map { index, character in
                let value = upper ? String(character).uppercased() : String(character)
                return KeyModel(kind: .character(value), label: value, alternates: alternates(for: value),
                                units: 1, secondary: pulled?[index])
            }
        }
        /// Punctuation keys drawn as pairs, the upper character first in `pairs`. Shift the person
        /// chose types the upper one.
        func stacked(_ pairs: String) -> [KeyModel] {
            let characters = Array(pairs).map(String.init)
            return stride(from: 0, to: characters.count, by: 2).map { index in
                let top = characters[index], bottom = characters[index + 1]
                let typed = configuration.symbolShift ? top : bottom
                return KeyModel(kind: .character(typed), label: bottom, alternates: alternates(for: typed),
                                units: 1, secondary: top, stacked: true)
            }
        }
        func gap(_ units: CGFloat) -> KeyModel { KeyModel(kind: .gap, label: "", style: .hidden, units: units) }
        func control(_ kind: KeyKind, _ label: String, symbol: String? = nil, latched: Bool = false,
                     units: CGFloat, _ placement: KeyModel.Placement) -> KeyModel {
            KeyModel(kind: kind, label: label, symbol: symbol, style: .utility, latched: latched,
                     units: units, placement: place(placement))
        }
        let widths = PadWidths(family)
        let shiftSymbol = configuration.capsLock ? "capslock.fill" : (configuration.shifted ? "shift.fill" : "shift")
        func shift(_ units: CGFloat, _ placement: KeyModel.Placement) -> KeyModel {
            control(.shift, "Shift", symbol: shiftSymbol, latched: configuration.shifted || configuration.capsLock,
                    units: units, placement)
        }
        let delete = control(.delete, "Delete", symbol: "delete.left", units: widths.delete, .bottomTrailing)
        let tab = control(.tab, "Tab", symbol: "arrow.right.to.line", units: widths.delete, .bottomLeading)
        let capsLock = control(.capsLock, "Caps Lock", symbol: configuration.capsLock ? "capslock.fill" : "capslock",
                               latched: configuration.capsLock, units: widths.capsLock, .bottomLeading)
        var enter = returnKey(configuration)
        enter.units = widths.enter
        enter.placement = place(.bottomTrailing)
        func page(_ target: KeyboardPage, _ label: String, units: CGFloat, _ placement: KeyModel.Placement) -> KeyModel {
            control(.page(target), label, units: units, placement)
        }
        let punctuation = stacked("!,?.")

        var rows: [[KeyModel]]
        switch (family, configuration.page) {
        case (.padLarge, .letters):
            rows = [stacked("~`!1@2#3$4%5^6&7*8(9)0_-+=") + [delete],
                    [tab] + characters("qwertyuiop") + stacked("{[}]|\\"),
                    [capsLock] + characters("asdfghjkl") + stacked(":;\"'") + [enter],
                    [shift(widths.leftShift, .bottomLeading)] + characters("zxcvbnm") + stacked("<,>.?/")
                        + [shift(widths.rightShift, .bottomTrailing)]]
        case (.padLarge, _):
            // One page holds every symbol; its empty places are Apple's undo and redo keys.
            rows = [characters("`1234567890<>") + [delete],
                    [tab] + characters("[]{}#%^*+=\\|~"),
                    [gap(widths.capsLock)] + characters("-/:;()$&@€¥") + [enter],
                    [gap(widths.leftShift), gap(1)] + characters("….,?!'\"_£") + [gap(widths.rightShift)]]
        case (_, .letters):
            rows = [characters("qwertyuiop", "1234567890") + [delete],
                    characters("asdfghjkl", "@#$&*()'\"") + [enter],
                    [shift(widths.leftShift, .bottomLeading)] + characters("zxcvbnm", "%-+=/;:") + punctuation
                        + [shift(widths.rightShift, .bottomTrailing)]]
        case (_, .numbers):
            rows = [characters("1234567890") + [delete],
                    characters("@#$&*()'\"", "£€¥_^[]{}") + [enter],
                    [page(.symbols, "#+=", units: widths.leftShift, .bottomLeading)] + characters("%-+=/;:", "§|~…\\<>")
                        + punctuation + [page(.symbols, "#+=", units: widths.rightShift, .bottomTrailing)]]
        case (_, .symbols):
            rows = [characters("1234567890") + [delete],
                    characters("£€¥_^[]{}") + [enter],
                    [page(.numbers, "123", units: widths.leftShift, .bottomLeading)] + characters("§|~…\\<>!?")
                        + [page(.numbers, "123", units: widths.rightShift, .bottomTrailing)]]
        }
        // The 11-inch iPad starts its first two rows with Tab and Caps Lock; the iPad mini
        // indents its second row instead.
        if family == .pad {
            rows[0].insert(tab, at: 0)
            rows[1].insert(configuration.page == .letters ? capsLock : gap(widths.capsLock), at: 0)
        } else if family == .padMini {
            rows[1].insert(gap(widths.capsLock), at: 0)
        }

        // The bottom row: the globe when needed, Emoji and the pages key, the space bar, any keys
        // the field's type adds, the pages key again, and Hide keyboard in place of Apple's.
        let toPage: KeyboardPage = configuration.page == .letters ? .numbers : .letters
        let pageLabel = toPage == .letters ? "ABC" : (family == .padMini ? "123" : ".?123")
        let emoji = control(.emoji, "Emoji", symbol: "face.smiling", units: widths.small, .bottomLeading)
        var bottom: [KeyModel] = []
        if configuration.needsGlobe {
            bottom += [control(.nextKeyboard, "Next keyboard", symbol: "globe", units: widths.small, .bottomLeading),
                       page(toPage, pageLabel, units: widths.small, .bottomLeading), emoji]
        } else {
            bottom += [emoji, page(toPage, pageLabel, units: widths.small, .bottomLeading)]
        }
        bottom.append(KeyModel(kind: .space, label: "space"))
        func key(_ text: String) -> KeyModel {
            KeyModel(kind: .character(text), label: text, alternates: alternates(for: text), units: text.count > 1 ? 1.4 : 1)
        }
        switch configuration.variant {
        case .email: bottom += [key("@"), key(".")]
        case .twitter: bottom += [key("@"), key("#")]
        case .url: bottom += [key("/"), key(".com")]
        case .standard, .webSearch, .emojiSearch: break
        }
        var hide = control(.dismiss, "Hide keyboard", symbol: "keyboard.chevron.compact.down", units: widths.rightPage, .bottomTrailing)
        if configuration.dictating { hide.style = .disabled }
        bottom += [page(toPage, pageLabel, units: widths.rightPage, .bottomTrailing), hide]
        rows.append(bottom)
        // Rows without a space bar or gap to stretch must fill the keyboard exactly.
        assert(rows.allSatisfy { row in
            row.contains { $0.units == nil }
                || abs(row.compactMap(\.units).reduce(0, +) - family.metrics(landscape: false).rowUnits) < 0.01
        }, "An iPad row does not fill the keyboard")
        return rows
    }
}

/// Key widths in pitches for each iPad family, measured with the key gap included.
private struct PadWidths {
    /// Delete, and Tab below it on 11- and 13-inch iPads.
    let delete: CGFloat
    /// Caps Lock, or the iPad mini's second-row indent.
    let capsLock: CGFloat
    let enter: CGFloat
    let leftShift: CGFloat
    let rightShift: CGFloat
    /// The bottom row's keys left of the space bar.
    let small: CGFloat
    /// The bottom row's keys right of the space bar.
    let rightPage: CGFloat

    init(_ family: KeyboardFamily) {
        switch family {
        case .padMini:
            delete = 1.195; capsLock = 0.4; enter = 1.795; leftShift = 1; rightShift = 1.195
            small = 1.038; rightPage = 1.556
        case .padLarge:
            delete = 1.535; capsLock = 1.7675; enter = 1.7675; leftShift = 2.2675; rightShift = 2.2675
            small = 1.415; rightPage = 2.137
        case .pad, .phone:
            delete = 1.25; capsLock = 1.55; enter = 1.95; leftShift = 2; rightShift = 1.5
            small = 1.05; rightPage = 1.5
        }
    }
}

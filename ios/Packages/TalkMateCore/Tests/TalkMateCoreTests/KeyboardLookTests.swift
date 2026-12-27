import Foundation
import Testing
@testable import TalkMateCore

@Suite struct KeyboardLookTests {
    private typealias Color = KeyboardLook.Color
    private let builtIn = KeyboardLook.builtIn
    private static let ink = Color(red: 32 / 255, green: 29 / 255, blue: 29 / 255)
    private static let cream = Color(red: 253 / 255, green: 252 / 255, blue: 252 / 255)
    private static func gray(_ white: Double, _ alpha: Double = 1) -> Color { Color(red: white, green: white, blue: white, alpha: alpha) }

    /// A published look dated after the built-in one, with `body` as its other fields.
    private func look(_ body: String, updated: String = "2099-01-01", missing: Set<String> = []) -> KeyboardLook {
        builtIn.taking(remote: #"{"format":1,"updated":"\#(updated)"\#(body.isEmpty ? "" : ",")\#(body)}"#) { !missing.contains($0) }
    }

    /// The colours, sizes, icons and order the keyboard had in its code before the file held them.
    @Test func theBuiltInFileIsTheLookTheKeyboardHad() {
        let colors: [KeyboardLook.ColorName: KeyboardLook.Shade] = [
            .key: .init(light: Self.cream, dark: Self.gray(250 / 255, 0.133)),
            .keyPressed: .init(light: Color(red: 0.74, green: 0.75, blue: 0.78), dark: Self.gray(105 / 255)),
            .keyText: .init(light: Self.ink, dark: Self.cream),
            .popup: .init(light: Self.cream, dark: Self.gray(77 / 255)),
            .primary: .init(light: Self.ink, dark: Self.cream),
            .onPrimary: .init(light: Self.cream, dark: Self.ink),
            .hint: .init(light: Color(red: 86 / 255, green: 87 / 255, blue: 93 / 255), dark: Self.gray(190 / 255)),
            .accent: .init(light: Self.ink, dark: Self.cream),
            .suggestion: .init(light: Color(red: 74 / 255, green: 74 / 255, blue: 76 / 255), dark: Self.gray(163 / 255)),
            .divider: .init(light: Self.gray(0, 0.16), dark: Self.gray(1, 0.18)),
            .pill: .init(light: Self.gray(1, 0.85), dark: Self.gray(1, 0.16))
        ]
        #expect(builtIn.colors == colors)
        #expect(builtIn.sizes == [
            .barHeight: 52, .hideButtonHeight: 18, .controlHeight: 40, .roundButtonSize: 42,
            .iconSize: 24, .talkIconSize: 22, .optionsIconSize: 29, .slotCornerRadius: 8,
            .suggestionFont: 17, .suggestionEmojiFont: 22, .messageFont: 15, .pillHeight: 34, .pillGap: 6,
            .dictationTitleFont: 20, .dictationDetailFont: 15, .dictationButtonGap: 10,
            .emojiFont: 30, .emojiSearchFont: 35,
            .optionsListHeight: 236, .optionsNavHeight: 52, .optionsRowHeight: 46, .optionsShortcutRowHeight: 50,
            .optionsFont: 16, .optionsDetailFont: 12.5, .optionsRowRadius: 12, .optionsFieldRadius: 10
        ])
        #expect(builtIn.keys == [
            .phone: [.rowHeight: 54, .rowHeightOlder: 58, .keyGap: 6, .cornerRadius: 8.5, .letterFont: 22,
                     .lowercaseFont: 24.75, .utilityFont: 18, .symbolSize: 19],
            .padMini: [.rowHeight: 64.5, .keyGap: 12, .rowGap: 9, .cornerRadius: 10, .letterFont: 23, .lowercaseFont: 25.5,
                       .utilityFont: 18, .symbolSize: 21, .secondaryFont: 12.5, .stackedFont: 17],
            .pad: [.rowHeight: 64.5, .keyGap: 10, .rowGap: 9, .cornerRadius: 10, .letterFont: 23, .lowercaseFont: 25.5,
                   .utilityFont: 15, .symbolSize: 20, .secondaryFont: 12.5, .stackedFont: 17],
            .padLarge: [.rowHeight: 68, .numberRowHeight: 52.5, .keyGap: 7, .rowGap: 7, .cornerRadius: 11.5, .letterFont: 24,
                        .lowercaseFont: 26.5, .utilityFont: 16, .symbolSize: 20, .secondaryFont: 13, .stackedFont: 16]
        ])
        #expect(builtIn.icons == [
            .options: "grid", .back: "chevron-left", .talk: "mic", .recentDictations: "clock", .shortcuts: "bolt",
            .clipboard: "clipboard", .cancel: "dismiss", .done: "checkmark", .retry: "refresh", .open: "open"
        ])
        #expect(builtIn.optionsRow == [.recentDictations, .shortcuts, .clipboard])
    }

    /// The limits a published look is held to never refuse the built-in one, and keep what a
    /// finger has to find at Apple's 44 points or more.
    @Test func theBuiltInLookIsWithinItsOwnLimits() {
        for size in KeyboardLook.Size.allCases { #expect(size.range.contains(builtIn.size(size)), "\(size)") }
        for (family, sizes) in builtIn.keys {
            for (size, value) in sizes { #expect(size.range(family).contains(value), "\(family) \(size)") }
        }
        #expect(KeyboardLook.unreadable(builtIn.colors).isEmpty)
        let heights: [KeyboardLook.Size] = [.barHeight, .optionsNavHeight, .optionsRowHeight, .optionsShortcutRowHeight]
        for height in heights { #expect(height.range.lowerBound >= 44) }
        // The Hide Keyboard Button's target never gets smaller than the built-in one.
        #expect(KeyboardLook.Size.hideButtonHeight.range.lowerBound >= builtIn.size(.hideButtonHeight))
        for family in KeyboardLook.Family.allCases {
            for size in [KeyboardLook.KeySize.rowHeight, .rowHeightOlder, .numberRowHeight] { #expect(size.range(family).lowerBound >= 44) }
        }
        // A round button and a Suggestion always fit the bar's row.
        #expect(KeyboardLook.Size.roundButtonSize.range.upperBound <= KeyboardLook.Size.barHeight.range.lowerBound)
        #expect(KeyboardLook.Size.controlHeight.range.upperBound <= KeyboardLook.Size.barHeight.range.lowerBound)
        #expect(KeyboardLook.Size.optionsIconSize.range.upperBound <= KeyboardLook.Size.roundButtonSize.range.lowerBound)
    }

    @Test func aNewerLookChangesOnlyWhatItNames() {
        let changed = look(#""sizes":{"bar_height":56},"keys":{"pad":{"key_gap":8}},"icons":{"options":"more-horizontal"},"# +
            #""colors":{"suggestion":{"dark":[200,200,200]}},"options_row":["clipboard","recent_dictations","shortcuts"]"#)
        #expect(changed.updated == "2099-01-01")
        #expect(changed.size(.barHeight) == 56)
        #expect(changed.key(.pad, .keyGap) == 8)
        #expect(changed.icon(.options) == "more-horizontal")
        #expect(changed.color(.suggestion).dark == Self.gray(200 / 255))
        #expect(changed.optionsRow == [.clipboard, .recentDictations, .shortcuts])

        var expected = builtIn.sizes
        expected[.barHeight] = 56
        #expect(changed.sizes == expected)
        #expect(changed.color(.suggestion).light == builtIn.color(.suggestion).light)
        #expect(changed.keys[.phone] == builtIn.keys[.phone])
        #expect(changed.key(.pad, .rowHeight) == 64.5)
        #expect(look("").sizes == builtIn.sizes)
    }

    @Test func aLookThatIsNotNewerOrNotFormatOneIsNotUsed() {
        let body = #""sizes":{"bar_height":56}"#
        #expect(look(body, updated: builtIn.updated) == builtIn)
        #expect(look(body, updated: "2020-01-01") == builtIn)
        for day in ["2099-1-1", "20990101", "tomorrow", "2099-01-01T00:00", ""] { #expect(look(body, updated: day) == builtIn, "\(day)") }
        let take = { (json: String) in self.builtIn.taking(remote: json) { _ in true } }
        #expect(take(#"{"format":2,"updated":"2099-01-01",\#(body)}"#) == builtIn)
        #expect(take(#"{"format":"1","updated":"2099-01-01",\#(body)}"#) == builtIn)
        #expect(take(#"{"updated":"2099-01-01",\#(body)}"#) == builtIn)
        #expect(take(#"{"format":1,\#(body)}"#) == builtIn)
        #expect(take(#"{"format":1,"updated":20990101,\#(body)}"#) == builtIn)
    }

    @Test func aFileThatCannotBeReadIsNotUsed() {
        let take = { (json: String) in self.builtIn.taking(remote: json) { _ in true } }
        for json in ["", "null", "[]", "7", "{", #"{"format":1,"updated":"2099-01-01","sizes":{"bar_height":56}"#, "\u{0}"] {
            #expect(take(json) == builtIn, "\(json)")
        }
        let padding = String(repeating: " ", count: KeyboardLook.largestRemote)
        #expect(take(#"{"format":1,"updated":"2099-01-01","sizes":{"bar_height":56}}"# + padding) == builtIn)
    }

    @Test func aSizeOutsideItsRangeIsIgnoredByItself() {
        let changed = look(#""sizes":{"bar_height":20,"icon_size":26,"pill_height":1e999,"message_font":-3,"pill_gap":0},"# +
            #""keys":{"phone":{"row_height":30,"key_gap":5},"pad":{"row_height":50}}"#)
        #expect(changed.size(.barHeight) == 52)
        #expect(changed.size(.iconSize) == 26)
        #expect(changed.size(.pillHeight) == 34)
        #expect(changed.size(.messageFont) == 15)
        #expect(changed.size(.pillGap) == 6)
        #expect(changed.key(.phone, .rowHeight) == 54)
        #expect(changed.key(.phone, .keyGap) == 5)
        // 50 is a row height for an iPhone, not for an iPad.
        #expect(changed.key(.pad, .rowHeight) == 64.5)
        #expect(look(#""keys":{"phone":{"row_height":50}}"#).key(.phone, .rowHeight) == 50)
    }

    @Test func aValueOfTheWrongKindIsIgnoredByItself() {
        let changed = look(#""sizes":{"bar_height":"56","icon_size":true,"talk_icon_size":null,"pill_gap":[4],"control_height":44},"# +
            #""keys":{"phone":7,"pad":{"key_gap":"8","row_gap":8}},"icons":{"talk":5,"options":"more-vertical"},"# +
            #""colors":{"suggestion":"red","hint":{"light":"black","dark":[200,200,200]},"divider":{"dark":[1,2]}}"#)
        var sizes = builtIn.sizes
        sizes[.controlHeight] = 44
        #expect(changed.sizes == sizes)
        #expect(changed.keys[.phone] == builtIn.keys[.phone])
        #expect(changed.key(.pad, .keyGap) == 10)
        #expect(changed.key(.pad, .rowGap) == 8)
        #expect(changed.icon(.talk) == "mic")
        #expect(changed.icon(.options) == "more-vertical")
        #expect(changed.color(.suggestion) == builtIn.color(.suggestion))
        #expect(changed.color(.hint) == .init(light: builtIn.color(.hint).light, dark: Self.gray(200 / 255)))
        #expect(changed.color(.divider) == builtIn.color(.divider))
        // A whole part of the wrong kind loses only that part.
        let parts = look(#""sizes":[52],"keys":"none","icons":[],"colors":3,"options_row":"clipboard","unknown":{"a":1}"#)
        #expect(parts.updated == "2099-01-01")
        #expect(parts.sizes == builtIn.sizes && parts.keys == builtIn.keys && parts.icons == builtIn.icons)
        #expect(parts.colors == builtIn.colors && parts.optionsRow == builtIn.optionsRow)
    }

    @Test func nothingCanBeAddedThatTheBuiltInLookLacks() {
        let changed = look(#""sizes":{"new_size":40},"keys":{"watch":{"row_height":50},"phone":{"row_gap":9,"number_row_height":50}},"# +
            #""icons":{"delete":"mic","talk":"trash","done":"openai"},"colors":{"glow":{"light":[1,2,3],"dark":[1,2,3]}}"#)
        #expect(changed.sizes == builtIn.sizes)
        // An iPhone's keys have no row gap and no number row.
        #expect(changed.keys == builtIn.keys)
        // Only a button that has an icon.
        #expect(changed.icons == builtIn.icons)
        #expect(changed.colors == builtIn.colors)
    }

    /// A look cannot make a button read as another: each takes only icons that say the same.
    @Test func aButtonOnlyTakesAnIconThatMeansTheSame() {
        let changed = look(#""icons":{"talk":"bolt","shortcuts":"clock","recent_dictations":"history","cancel":"checkmark","# +
            #""done":"checkmark-circle","retry":"open","clipboard":"openai","back":"arrow-right"}"#)
        var icons = builtIn.icons
        icons[.recentDictations] = "history"
        icons[.done] = "checkmark-circle"
        #expect(changed.icons == icons)
        // An icon this app does not carry is not shown, though the button may take it.
        #expect(look(#""icons":{"recent_dictations":"history"}"#, missing: ["history"]).icons == builtIn.icons)
        var seen: [String: KeyboardLook.Button] = [:]
        for button in KeyboardLook.Button.allCases {
            #expect(button.icons.contains(builtIn.icon(button)), "\(button)")
            // No icon on two buttons' lists, so no two buttons can ever show the same one.
            for icon in button.icons { #expect(seen.updateValue(button, forKey: icon) == nil, "\(icon)") }
        }
    }

    @Test func theDayOfAPublishedLookReadsWithoutTheRest() {
        #expect(KeyboardLook.day(ofRemote: #"{"format":1,"updated":"2099-01-01","sizes":7}"#) == "2099-01-01")
        for json in [#"{"format":2,"updated":"2099-01-01"}"#, #"{"format":1,"updated":"soon"}"#, #"{"format":1}"#, "[]", ""] {
            #expect(KeyboardLook.day(ofRemote: json) == nil, "\(json)")
        }
    }

    @Test func aPublishedRowHeightKeepsTheBottomEdgeInPlace() {
        let changed = look(#""keys":{"phone":{"row_height":50,"row_height_ios26":56}}"#)
        for older in [false, true] {
            let rows = PhoneKeyboardRows(longSide: 852, landscape: false, iOS26: older, look: changed)
            let space = rows.row(3, in: rows.height)
            #expect(space.capHeight == (older ? 41 : 38))
            #expect(rows.height - space.capY - space.capHeight == (older ? 3 : 0))
        }
    }

    @Test func phoneRowsMatchTheAvailableSpaceAboveTheGlobe() {
        func check(_ screen: CGFloat?, older: Bool, sideways: Bool, height: CGFloat, cap: CGFloat, gap: CGFloat, bottom: CGFloat) {
            let rows = PhoneKeyboardRows(longSide: screen, landscape: sideways, iOS26: older, look: builtIn)
            #expect(abs(rows.height - height) < 0.001)
            for available in [height, height * 0.9] {
                let scale = available / height
                var edge: CGFloat = 0
                for index in 0..<4 {
                    let row = rows.row(index, in: available)
                    #expect(abs(row.top - edge) < 0.001)
                    #expect(abs(row.capY - CGFloat(index) * (cap + gap) * scale) < 0.001)
                    #expect(abs(row.capHeight - cap * scale) < 0.001)
                    let below = index == 3 ? bottom : gap / 2
                    #expect(abs(row.bottom - row.capY - row.capHeight - below * scale) < 0.001)
                    edge = row.bottom
                }
                #expect(abs(edge - available) < 0.001)
            }
        }
        check(nil, older: false, sideways: false, height: 201, cap: 42, gap: 11, bottom: 0)
        check(852, older: false, sideways: false, height: 201, cap: 42, gap: 11, bottom: 0)
        check(844, older: true, sideways: false, height: 208, cap: 43, gap: 11, bottom: 3)
        check(932, older: false, sideways: false, height: 220, cap: 45, gap: 11, bottom: 7)
        check(932, older: true, sideways: false, height: 218, cap: 45, gap: 11, bottom: 5)
        check(667, older: true, sideways: false, height: 208, cap: 42, gap: 12, bottom: 4)
        check(667, older: false, sideways: true, height: 156, cap: 32, gap: 8, bottom: 4)
        check(874, older: false, sideways: true, height: 154, cap: 32, gap: 8, bottom: 2)
        check(874, older: true, sideways: true, height: 412.0 / 3, cap: 82.0 / 3, gap: 8, bottom: 4)
    }

    /// The keys' layout (`TypingKeyboardView`, `PadKeyboardLayout`): the smallest keycap a look
    /// can make still holds the largest characters it can ask for, a line being about 1.2 times
    /// its font's size.
    @Test func theLargestCharactersFitTheSmallestKeycap() {
        typealias KeySize = KeyboardLook.KeySize
        let line = 1.2
        for family in KeyboardLook.Family.allCases {
            let sizes = builtIn.keys[family] ?? [:]
            func least(_ size: KeySize) -> Double { size.range(family).lowerBound }
            func most(_ size: KeySize) -> Double { sizes[size] == nil ? 0 : size.range(family).upperBound }
            let letter = max(most(.letterFont), most(.lowercaseFont))
            if family == .phone {
                let smallest = look(#""keys":{"phone":{"row_height":48,"row_height_ios26":48}}"#)
                for side: CGFloat in [667, 852, 932] {
                    for older in [false, true] {
                        for sideways in [false, true] {
                            let rows = PhoneKeyboardRows(longSide: side, landscape: sideways, iOS26: older, look: smallest)
                            #expect(line * letter * Double(rows.fontScale) <= Double(rows.capHeight))
                        }
                    }
                }
                continue
            }
            for sideways in [false, true] {
                func cap(_ height: Double) -> Double {
                    // An iPad's caps fill their row but for the gap. Sideways, rows and gaps grow.
                    let gap = most(.rowGap)
                    return sideways ? (height * 86 / 64.5).rounded() - (gap * 11 / 9).rounded() : height - gap
                }
                var rows = [cap(least(.rowHeight))]
                for cap in rows {
                    let note = "\(family) sideways \(sideways) cap \(cap)"
                    #expect(line * letter <= cap, "letter, \(note)")
                    // A small character above a letter that sits below the middle, at 0.69 of the cap.
                    #expect(line * (letter + most(.secondaryFont)) <= cap, "secondary, \(note)")
                    if sizes[.secondaryFont] != nil { #expect(0.69 * cap + line * letter / 2 <= cap, "letter under secondary, \(note)") }
                }
                // A punctuation key's pair, the lower one at 0.71 of the cap. The 13-inch iPad's
                // shorter number row holds only pairs.
                if sizes[.numberRowHeight] != nil { rows.append(cap(least(.numberRowHeight))) }
                for cap in rows {
                    let note = "\(family) sideways \(sideways) cap \(cap)"
                    #expect(2 * line * most(.stackedFont) <= cap, "stacked, \(note)")
                    #expect(0.71 * cap + line * most(.stackedFont) / 2 <= cap, "lower stacked, \(note)")
                }
            }
        }
        // An emoji in its 38.4-point cell.
        #expect(line * KeyboardLook.Size.emojiFont.range.upperBound <= 38.4)
    }

    /// The tallest keyboard a look can make leaves the app its share of the screen.
    @Test func theTallestKeyboardLeavesRoomForTheApp() {
        typealias Size = KeyboardLook.Size
        func most(_ size: Size) -> Double { size.range.upperBound }
        // An Options Screen over the keys on the shortest iPhone TalkMate runs on, 667 points tall.
        // iOS 27 adds 8 points above; older rows have their own height.
        let screen = most(.optionsListHeight) + most(.optionsNavHeight)
        let tallest = look(#""keys":{"phone":{"row_height":56,"row_height_ios26":58}}"#)
        for older in [false, true] {
            let rows = PhoneKeyboardRows(longSide: 667, landscape: false, iOS26: older, look: tallest)
            #expect(screen + (older ? 0 : 8) + Double(rows.height) <= 0.8 * 667)
        }
        // The bar and four rows on an iPad mini held sideways, 744 points tall.
        let row = (KeyboardLook.KeySize.rowHeight.range(.padMini).upperBound * 86 / 64.5).rounded()
        #expect(8 + most(.barHeight) + 4 * row <= 0.6 * 744)
    }

    @Test func aColourThatIsNotOneIsIgnored() {
        for parts in ["[300,0,0]", "[-1,0,0]", "[0,0,0,2]", "[0,0,0,-0.1]", "[0,0]", "[0,0,0,1,1]", "[]", #"["a","b","c"]"#] {
            let changed = look(#""colors":{"divider":{"light":\#(parts)}}"#)
            #expect(changed.colors == builtIn.colors, "\(parts)")
        }
        // The divider is only a hairline: any colour is allowed.
        #expect(look(#""colors":{"divider":{"light":[255,0,0,0.5]}}"#).color(.divider).light == Color(red: 1, green: 0, blue: 0, alpha: 0.5))
    }

    @Test func aColourThatCannotBeReadKeepsTheBuiltInPair() {
        // Pale text on a cream key: both go back, and the suggestion's new gray stays.
        let pale = look(#""colors":{"key_text":{"light":[200,200,200]},"suggestion":{"light":[60,60,60]}}"#)
        #expect(pale.color(.keyText) == builtIn.color(.keyText))
        #expect(pale.color(.key) == builtIn.color(.key))
        #expect(pale.color(.suggestion).light == Color(red: 60 / 255, green: 60 / 255, blue: 60 / 255))

        // A dark key with white text reads, though neither would with the built-in other.
        let swapped = look(#""colors":{"key":{"light":[40,40,60]},"key_text":{"light":[255,255,255]},"key_pressed":{"light":[90,90,110]},"# +
            #""popup":{"light":[40,40,60]},"hint":{"light":[40,40,60]}}"#)
        // White text does not read on the light panel, where a key without a keycap draws it.
        #expect(swapped.colors == builtIn.colors)

        // Text that hides nothing is judged as what shows: a clear colour cannot pass.
        #expect(look(#""colors":{"suggestion":{"dark":[255,255,255,0.1]}}"#).colors == builtIn.colors)
        // A key that lets the panel through is judged over it.
        #expect(look(#""colors":{"key":{"dark":[255,255,255,0.9]}}"#).colors == builtIn.colors)
        #expect(look(#""colors":{"key":{"dark":[255,255,255,0.15]}}"#).color(.key).dark == Self.gray(1, 0.15))
        // The accent carries the other appearance's accent, so the two must stay apart.
        #expect(look(#""colors":{"accent":{"dark":[60,60,60]}}"#).colors == builtIn.colors)
        #expect(look(#""colors":{"accent":{"light":[0,60,160]}}"#).color(.accent).light == Color(red: 0, green: 60 / 255, blue: 160 / 255))
        // The Talk Button's circle has to stand out from the panel behind it.
        #expect(look(#""colors":{"accent":{"light":[150,150,160]}}"#).colors == builtIn.colors)
        // The system's text has to read on a pill.
        #expect(look(#""colors":{"pill":{"light":[0,0,0,0.9]}}"#).colors == builtIn.colors)
    }

    @Test func anOrderMustHoldExactlyTheSameButtons() {
        for order in [#"["clipboard","shortcuts"]"#, #"["clipboard","shortcuts","shortcuts"]"#,
                      #"["clipboard","shortcuts","recent_dictations","talk"]"#, #"["clipboard","shortcuts","talk"]"#,
                      #"["clipboard","shortcuts","settings"]"#, "[]", #"["clipboard","shortcuts",3]"#] {
            #expect(look(#""options_row":\#(order)"#).optionsRow == builtIn.optionsRow, "\(order)")
        }
        #expect(look(#""options_row":["shortcuts","clipboard","recent_dictations"]"#).optionsRow == [.shortcuts, .clipboard, .recentDictations])
    }

    @Test func contrastFollowsWCAG() {
        let black = Color(red: 0, green: 0, blue: 0), white = Color(red: 1, green: 1, blue: 1)
        #expect(abs(KeyboardLook.contrast(black, on: white, dark: false) - 21) < 1e-9)
        #expect(abs(KeyboardLook.contrast(white, on: white, dark: false) - 1) < 1e-9)
        // #767676 on white is the well-known 4.54 to one.
        #expect(abs(KeyboardLook.contrast(Self.gray(118 / 255), on: white, dark: false) - 4.54) < 0.01)
    }
}

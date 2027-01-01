import UIKit
import CoreText
import TalkMateCore

enum KeyboardPage { case letters, numbers, symbols }

/// Host text traits that change Apple's bottom row. `emojiSearch` is the row under the emoji
/// keyboard's search field: the usual keys around the space bar, with Done for Return.
enum KeyboardVariant: Equatable { case standard, email, url, webSearch, twitter, emojiSearch }

/// What a key does. Characters insert text; the rest are editing and layout controls. A gap is
/// an empty place in an iPad row, which draws nothing and takes no touches.
enum KeyKind: Equatable {
    case character(String)
    case shift, delete, space, enter, emoji, nextKeyboard
    case tab, capsLock, dismiss, gap
    case page(KeyboardPage)
}

/// One laid-out key. `frame` tiles the keyboard with no dead zones, as Apple's does; `cap` is the visible keycap.
struct KeyModel {
    enum Style { case character, utility, primary, bluePrimary, disabled, hidden }
    /// Where a label sits on its cap. Apple's 11- and 13-inch iPad keyboards set each control's
    /// label in the bottom corner nearest the keyboard's edge.
    enum Placement { case center, bottomLeading, bottomTrailing }
    let kind: KeyKind
    let label: String
    var symbol: String? = nil
    var alternates: [String] = []
    var style = Style.character
    var latched = false
    var selectsText = false
    /// iPad keys: the frame's width in key pitches. Nil takes the rest of the row, as the space bar does.
    var units: CGFloat? = nil
    /// The character typed by pulling the key down, drawn above the label.
    var secondary: String? = nil
    /// Draws the secondary as large as the label, one above the other, as on Apple's punctuation keys.
    var stacked = false
    /// Phone letters drawn under digits 2-9 on the iPhone number pad ("ABC"..."WXYZ").
    var phoneLetters: String? = nil
    /// Drawn without a resting keycap background (number pad Delete, decimal separator, and Globe).
    var capless = false
    /// Digit key on the iPhone 3x4 number/decimal pad.
    var isNumberPadDigit = false
    var placement = Placement.center
    var frame = CGRect.zero
    var cap = CGRect.zero
}

/// Apple's iPhone keyboard proportions, measured from the iOS 27 keyboard on a 393-point-wide
/// iPhone. Horizontal values are fractions of the key pitch; vertical values derive from the row
/// height. The iPad presets are in `PadKeyboardLayout.swift`. The sizes a Keyboard look names (row
/// heights, gaps, the corner radius, fonts and the symbol size) come from it through `take`; the
/// values written here are the iPhone's, and stand only until then.
struct KeyboardMetrics {
    /// Outer margin beyond each edge key's half gap.
    var horizontalInset: CGFloat = 3.5
    var keyGap: CGFloat = 6
    var cornerRadius: CGFloat = 8.5
    /// Only the regular typing pages use the system key appearance.
    var mainKeys = false
    var phoneLandscape = false
    var returnRatio: CGFloat = 2.5
    /// Return beside the web search layout's period key, measured in Safari's address bar.
    var webSearchReturnRatio: CGFloat = 1.75
    var letterFont: CGFloat = 21.5
    /// Apple draws lowercase letters larger so their x-height reads clearly.
    var lowercaseFont: CGFloat = 24.25
    var utilityFont: CGFloat = 18
    var symbolSize: CGFloat = 19
    /// How many key pitches fit across the keyboard inside its insets.
    var rowUnits: CGFloat = 10
    /// iPad: the space between rows; caps fill the rest of their row.
    var rowGap: CGFloat?
    var padBottomInset: CGFloat = 0
    /// iPad rows. PhoneKeyboardRows handles the iPhone's four rows.
    var rowHeight: CGFloat = 54
    var numberRowHeight: CGFloat?
    /// iPad: the character drawn above a letter, and the pair on a stacked key.
    var secondaryFont: CGFloat = 12.5
    var stackedFont: CGFloat = 17
    /// Apple sets the iPhone's symbols page key ("#+=") smaller than "123" and "ABC"; the iPad's is the same size.
    var symbolsKeyScale: CGFloat = 0.75
    /// The outer edge of a row's first and last keycaps, from the keyboard's sides. The emoji
    /// keyboard and Options Screens line their controls up with it.
    var edgeInset: CGFloat { horizontalInset + keyGap / 2 }
    static let phone: KeyboardMetrics = {
        var metrics = KeyboardMetrics()
        metrics.take(.phone)
        return metrics
    }()

    /// Takes the sizes the Keyboard look gives `family`'s keys. A size the family does not use
    /// stays as it is.
    mutating func take(_ family: KeyboardLook.Family) {
        func size(_ size: KeyboardLook.KeySize) -> CGFloat? { KeyboardAppearance.look.key(family, size).map { CGFloat($0) } }
        rowHeight = size(.rowHeight) ?? rowHeight
        numberRowHeight = size(.numberRowHeight) ?? numberRowHeight
        keyGap = size(.keyGap) ?? keyGap
        rowGap = size(.rowGap) ?? rowGap
        cornerRadius = size(.cornerRadius) ?? cornerRadius
        letterFont = size(.letterFont) ?? letterFont
        lowercaseFont = size(.lowercaseFont) ?? lowercaseFont
        utilityFont = size(.utilityFont) ?? utilityFont
        symbolSize = size(.symbolSize) ?? symbolSize
        secondaryFont = size(.secondaryFont) ?? secondaryFont
        stackedFont = size(.stackedFont) ?? stackedFont
    }
}

/// The Keyboard look in use (`KeyboardLook`): the one TalkMate is built with, or a newer one from
/// the signed list. It is read once, the first time the keyboard needs it, and stays for as long
/// as iOS keeps the keyboard running, so nothing changes while the keyboard is on screen and
/// nothing is read while typing. A newer look shows the next time iOS starts the keyboard.
enum KeyboardAppearance {
    static let look: KeyboardLook = {
        let builtIn = KeyboardLook.builtIn
        guard let remote = SignedListStore.savedKeyboardLook() else { return builtIn }
        return builtIn.taking(remote: remote) { IconName(rawValue: $0) != nil }
    }()

    static func phoneRows(longSide: CGFloat?, landscape: Bool) -> PhoneKeyboardRows {
        let older: Bool = if #available(iOS 27, *) { false } else { true }
        return PhoneKeyboardRows(longSide: longSide, landscape: landscape, iOS26: older, look: look)
    }

    static func size(_ size: KeyboardLook.Size) -> CGFloat { CGFloat(look.size(size)) }

    static func color(_ name: KeyboardLook.ColorName, dark: Bool) -> UIColor {
        let color = look.color(name).color(dark: dark)
        // A gray is made as the keyboard always made its grays, so the built-in look draws as before.
        if color.red == color.green, color.green == color.blue { return UIColor(white: color.red, alpha: color.alpha) }
        return UIColor(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
    }

    /// The icon a button shows. A look only ever names an icon the app carries.
    static func icon(_ button: KeyboardLook.Button) -> IconName { IconName(rawValue: look.icon(button)) ?? .circle }
}

/// The typing surface owns key geometry, touch tracking, and appearance; the controller owns editing.
/// Touches are tracked directly rather than through buttons so the keyboard can match Apple's
/// behavior: keys commit on release, a new touch commits the previous key, a finger can slide to
/// a neighboring key, and Shift and 123 act on touch down so a finger can slide onto a character.
@MainActor
final class TypingKeyboardView: UIView, UIInputViewAudioFeedback {
    enum Action {
        /// `literal` is a long-press alternate, typed exactly as chosen.
        case text(String), literal(String), shift, shiftReleased, capsLock, page(KeyboardPage), space, enter, emoji, dismiss
    }
    /// A finger holding the emoji key, where it is, and where it lifted (nil when cancelled).
    enum EmojiHold { case began(CGPoint), moved(CGPoint), ended(CGPoint?) }
    struct Configuration: Equatable {
        var family = KeyboardFamily.phone
        var page = KeyboardPage.letters
        var shifted = false
        var capsLock = false
        /// Shift chosen by the person rather than by automatic capitalization: an iPad's stacked
        /// keys then type their upper character, as a hardware keyboard's do.
        var symbolShift = false
        var returnTitle = "return"
        var returnEnabled = true
        var returnSelectionEnabled = false
        var needsGlobe = false
        var variant = KeyboardVariant.standard
        /// Field kind driving the iPhone 3x4 number/decimal pad.
        var fieldKind = KeyboardFieldKind.text
        /// While dictating, an iPad's Hide keyboard key waits, as the iPhone bar's swipe does:
        /// text reaches the field only while the keyboard is open.
        var dictating = false
        var holdForNumbers = false
    }

    var onAction: ((Action) -> Void)?
    /// Where a letter key was tapped, sent just before its `.text` action, for Spatial
    /// autocorrect and Adaptive touch.
    var onLetterTap: ((KeyTap) -> Void)?
    /// Where the space bar was tapped, just before its `onAction`.
    var onSpaceTap: ((CGPoint) -> Void)?
    /// Dynamic hit targets: the letter a touch going down at a point on a letter's key types, that
    /// letter or a neighbour (`LetterHitTargets`). Nil types the key under the finger.
    var letterTarget: ((_ point: CGPoint, _ under: Character, _ layout: LetterLayout) -> Character)?
    /// The letters page as last laid out. Kept while another page shows, so a mark typed from the
    /// 123 page still reads the word's taps.
    private(set) var letterLayout: LetterLayout?
    var onDeleteBegan: (() -> Void)?
    var onDeleteEnded: (() -> Void)?
    var onDeleteSwipeBegan: ((_ startX: CGFloat, _ step: CGFloat) -> Void)?
    var onDeleteSwipeMoved: ((_ x: CGFloat) -> Void)?
    var onSwipeBegan: (() -> Void)?
    /// A swipe's path in the keys' own points, when the finger lifted.
    var onSwipe: (([CGPoint]) -> Void)?
    /// The swipe's path so far, as the finger moves, for the bar's preview.
    var onSwipeMoved: (([CGPoint]) -> Void)?
    var onCursorDragBegan: ((_ selecting: Bool) -> Bool)?
    /// The trackpad moved the cursor by characters (positive is forward) and lines
    /// (positive is down).
    var onCursorMove: ((_ characters: Int, _ lines: Int) -> Void)?
    var onCursorDragEnded: ((_ cancelled: Bool) -> Void)?
    /// Holding the emoji key hides the keys and reports the finger until it lifts.
    var onEmojiHold: ((EmojiHold) -> Void)?
    /// Keeps the keys hidden through any relayout while the emoji key is held.
    private var holdingEmoji = false { didSet { setNeedsLayout() } }
    var configureKeyboardSwitch: ((UIButton) -> Void)?
    var onNextKeyboard: (() -> Void)?
    var cursorDraggingEnabled = true
    var deleteSwipeEnabled = true
    var swipeEnabled = true
    /// Haptics need Full Access. Clicks also follow the system Keyboard Clicks setting.
    var hapticsEnabled = false {
        didSet { if !hapticsEnabled { tearDownHaptics() } }
    }
    var hapticStrength: KeyHapticStrength = .light
    var soundsEnabled = true
    /// Whether a tapped letter pops up above the finger. Long-press alternates show either way.
    var previewEnabled = true {
        didSet { if !previewEnabled { dismissPreview() } }
    }
    private var preview: KeyPopupView?
    private var previewDismissal: Task<Void, Never>?
    var metrics = KeyboardMetrics.phone { didSet { setNeedsLayout() } }
    var phoneRows = KeyboardAppearance.phoneRows(longSide: nil, landscape: false) {
        didSet { if phoneRows != oldValue { setNeedsLayout() } }
    }
    /// Space above this view that popups may draw into: the suggestion bar.
    var popupHeadroom: CGFloat = 0
    private(set) var isDraggingCursor = false
    private(set) var isSelectingText = false
    var isTouching: Bool { !tracks.isEmpty }
    private var lastInput: ContinuousClock.Instant?

    /// Include the gaps between taps, even after a hold, swipe or cancelled gesture.
    func idle(for interval: Duration, now: ContinuousClock.Instant = .now) -> Bool {
        !isTouching && (lastInput.map { now - $0 >= interval } ?? true)
    }
    /// True while a finger rests on Shift, so letters typed meanwhile stay uppercase.
    var isShiftHeld: Bool { tracks.values.contains { $0.origin == .shift && $0.key.kind == .shift && !$0.consumed } }

    private var configuration: Configuration?
    var isShifted: Bool { configuration?.shifted == true }
    private var rows: [[KeyModel]] = []
    private var caps: [KeyCapView] = []
    private var globe: UIButton?
    private var tracks: [ObjectIdentifier: TouchTrack] = [:]
    private let trail = CAShapeLayer()
    private var hapticDriver: CoreHapticsKeyTickDriver?
    private(set) var selectionHaptic: UISelectionFeedbackGenerator?
    var enableInputClicksWhenVisible: Bool { true }

    private var isNumberPad: Bool {
        guard let configuration else { return false }
        return KeyboardFieldRouting.showsNumberPad(
            field: configuration.fieldKind,
            isPhone: configuration.family == .phone,
            overlayOpen: configuration.variant == .emojiSearch
        )
    }

    /// The panel behind the keys, measured from Apple's iOS 27 keyboard.
    static let background = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 23 / 255, green: 24 / 255, blue: 26 / 255, alpha: 1)
            : UIColor(red: 223 / 255, green: 225 / 255, blue: 230 / 255, alpha: 1)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        clipsToBounds = false
        trail.fillColor = UIColor.clear.cgColor
        trail.strokeColor = UIColor.systemBlue.withAlphaComponent(0.55).cgColor
        trail.lineWidth = 5; trail.lineCap = .round; trail.lineJoin = .round
        trail.zPosition = 10
        layer.addSublayer(trail)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ next: Configuration) {
        guard next != configuration else { return }
        let previous = configuration
        configuration = next
        let nextRows = Self.rows(for: next)
        // Shift and Return changes keep every key in place, so the keycaps are updated rather than
        // rebuilt; rebuilding them all on each Shift change delayed the next key.
        if let previous, previous.needsGlobe == next.needsGlobe, previous.variant == next.variant,
           previous.family == next.family, previous.fieldKind == next.fieldKind,
           nextRows.map(\.count) == rows.map(\.count) {
            rows = nextRows
            for (cap, model) in zip(caps, rows.flatMap { $0 }) { cap.activate = { [weak self] in self?.activate(model.kind) } }
            setNeedsLayout()
            layoutIfNeeded()
            // An iPad page can turn a key into a gap in the same place.
            if next.family != .phone { updateAccessibilityElements() }
            return
        }
        rows = nextRows
        for cap in caps { cap.removeFromSuperview() }
        globe?.removeFromSuperview(); globe = nil
        caps = rows.flatMap { $0 }.map { model in
            let cap = KeyCapView(model: model)
            cap.activate = { [weak self] in self?.activate(model.kind) }
            insertSubview(cap, belowSubview: popupLayerAnchor)
            return cap
        }
        if next.needsGlobe, let index = rows.last?.firstIndex(where: { $0.kind == .nextKeyboard }) {
            let button = UIButton(type: .custom)
            button.isAccessibilityElement = true
            button.accessibilityLabel = "Next keyboard"
            button.accessibilityTraits = [.keyboardKey]
            button.accessibilityHint = "Touch and hold to choose another keyboard"
            configureKeyboardSwitch?(button)
            addSubview(button)
            globe = button
            caps[caps.count - rows[rows.count - 1].count + index].isGlobe = true
        }
        updateAccessibilityElements()
        setNeedsLayout()
        layoutIfNeeded()
    }

    private func updateAccessibilityElements() {
        accessibilityElements = caps.filter { $0.model.style != .hidden }.map { $0.isGlobe ? (globe as Any) : $0 }
    }

    /// Popups and the swipe trail draw above every keycap.
    private lazy var popupLayerAnchor: UIView = {
        let anchor = UIView()
        anchor.isUserInteractionEnabled = false
        addSubview(anchor)
        return anchor
    }()

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !rows.isEmpty, bounds.width > 0 else { return }
        layoutKeys()
        let numberPadLandscape = isNumberPad && bounds.width > 500
        var capMetrics = metrics
        capMetrics.mainKeys = configuration?.variant != .emojiSearch && !isNumberPad
        if family != .phone && capMetrics.mainKeys {
            capMetrics.cornerRadius = 7.9
            capMetrics.stackedFont = 18
            capMetrics.symbolSize = 19
        }
        if family == .phone && !isNumberPad {
            capMetrics.phoneLandscape = phoneRows.landscape
            if capMetrics.mainKeys {
                capMetrics.cornerRadius = 7.9
                capMetrics.symbolSize = phoneRows.landscape ? 18 : 19
            } else {
                capMetrics.letterFont *= phoneRows.fontScale
                capMetrics.lowercaseFont *= phoneRows.fontScale
                capMetrics.utilityFont *= phoneRows.fontScale
            }
        }
        var index = 0
        for row in rows {
            for model in row {
                caps[index].update(model: model, metrics: capMetrics, numberPadLandscape: numberPadLandscape)
                if holdingEmoji { caps[index].isHidden = true }
                if caps[index].isGlobe { globe?.frame = model.frame }
                index += 1
            }
        }
        trail.frame = bounds
        if configuration?.page == .letters, !isNumberPad { letterLayout = currentLetterLayout() }
    }

    /// The letter keys as drawn, on any iPhone or iPad layout.
    private func currentLetterLayout() -> LetterLayout? {
        var keys: [LetterKey] = []
        var space: CGRect?
        for (row, models) in rows.enumerated() {
            for model in models {
                if model.kind == .space { space = model.cap }
                guard let letter = Self.letter(of: model) else { continue }
                keys.append(LetterKey(letter: letter, cap: model.cap, hitArea: model.frame, row: row))
            }
        }
        guard !keys.isEmpty else { return nil }
        let context = "\(family)|\(Int((bounds.width / 10).rounded()))|\(Int((bounds.height / 4).rounded()))"
        return LetterLayout(keys: keys, space: space, context: context)
    }

    /// The lowercase letter a key types, or nil for any other key.
    private static func letter(of key: KeyModel) -> Character? {
        guard case .character(let text) = key.kind, text.count == 1, let letter = text.lowercased().first,
              letter.isASCII, letter.isLetter else { return nil }
        return letter
    }

    private var inset: CGFloat {
        guard family == .phone, configuration?.variant != .emojiSearch else { return metrics.horizontalInset }
        if !phoneRows.landscape && bounds.width < 370 { return 0 }
        return max(0, phoneRows.sideInset - metrics.keyGap / 2)
    }
    private var pitch: CGFloat { (bounds.width - inset * 2) / metrics.rowUnits }
    private var rowHeight: CGFloat { bounds.height / CGFloat(max(1, rows.count)) }
    private var family: KeyboardFamily { configuration?.family ?? .phone }

    /// Each row's height: equal, except for the 13-inch iPad's shorter number row.
    private var rowHeights: [CGFloat] {
        let extra = metrics.padBottomInset - (metrics.rowGap ?? 0) / 2
        let available = max(0, bounds.height - extra)
        guard let number = metrics.numberRowHeight, rows.count == 5 else {
            return Array(repeating: available / CGFloat(rows.count), count: rows.count)
        }
        let row = available / (4 + number / metrics.rowHeight)
        return [row * number / metrics.rowHeight] + Array(repeating: row, count: 4)
    }

    /// Use the actual touch areas, including the outer rows and any space below them.
    private func row(at y: CGFloat) -> Int {
        rows.firstIndex { y < ($0.first?.frame.maxY ?? 0) } ?? max(0, rows.count - 1)
    }

    private func placePhoneKey(_ row: Int, _ index: Int, x: CGFloat, width: CGFloat,
                               capX: CGFloat? = nil, capWidth: CGFloat? = nil) {
        let band = phoneRows.row(row, in: bounds.height)
        let left = index == 0 ? 0 : x
        let right = index == rows[row].count - 1 ? bounds.width : x + width
        rows[row][index].frame = CGRect(x: left, y: band.top, width: right - left, height: band.bottom - band.top)
        rows[row][index].cap = CGRect(x: capX ?? x + metrics.keyGap / 2, y: band.capY,
                                     width: capWidth ?? width - metrics.keyGap, height: band.capHeight)
    }

    private func layoutKeys() {
        if family != .phone { return layoutPadKeys() }
        if isNumberPad { return layoutNumberPadKeys() }
        let width = bounds.width, pitch = pitch
        for row in 0..<2 {
            let start = (width - pitch * CGFloat(rows[row].count)) / 2
            for index in rows[row].indices {
                placePhoneKey(row, index, x: start + CGFloat(index) * pitch, width: pitch)
            }
        }
        // Shift and Delete sit at the edges, with the characters centered between them.
        let third = rows[2].count - 2
        let characterPitch = rows[2][0].kind == .shift ? pitch : pitch * 7 / CGFloat(third)
        let start = (width - characterPitch * CGFloat(third)) / 2
        for index in 1...third {
            placePhoneKey(2, index, x: start + CGFloat(index - 1) * characterPitch, width: characterPitch)
        }
        let edge = inset + metrics.keyGap / 2
        let edgeCap = phoneRows.landscape ? 1.33 * (pitch - metrics.keyGap) : 1.227 * pitch - 3
        placePhoneKey(2, 0, x: 0, width: start, capX: edge, capWidth: edgeCap)
        placePhoneKey(2, third + 1, x: width - start, width: start, capX: width - edge - edgeCap, capWidth: edgeCap)
        layoutBottomRow(3)
    }

    /// 3x4 iPhone number and decimal pad laid out inside the exact same keys height.
    private func layoutNumberPadKeys() {
        let width = bounds.width, height = bounds.height
        let gap = KeyboardNumberPad.gap
        let top = gap / 2
        let keyHeight = max(1, (height - 4 * gap) / 4)
        let columns: [(x: CGFloat, w: CGFloat)]
        if width > 500 {
            let w = min(KeyboardNumberPad.landscapeKeyWidth, (width - 2 * gap - 12) / 3)
            let x0 = ((width - 3 * w - 2 * gap) / 2).rounded()
            columns = (0..<3).map { (x0 + CGFloat($0) * (w + gap), w) }
        } else {
            let left: CGFloat = 14.0 / 3
            let right: CGFloat = 6
            let avail = max(0, width - left - right - 2 * gap)
            let pixel = max(1, traitCollection.displayScale)
            let side = (avail / 3 * pixel).rounded(.down) / pixel
            columns = [(left, side), (left + side + gap, avail - 2 * side), (width - right - side, side)]
        }

        for r in 0..<min(4, rows.count) {
            let y = top + CGFloat(r) * (keyHeight + gap)
            let y0 = r == 0 ? 0 : y - gap / 2
            let y1 = r == 3 ? height : y + keyHeight + gap / 2
            if r == 3, rows[r].count == 4 {
                // Decimal pad with Globe: 50/50 split of column 0.
                let col0 = columns[0]
                let halfW = (col0.w - gap) / 2
                let cap0 = CGRect(x: col0.x, y: y, width: halfW, height: keyHeight)
                let splitX = cap0.maxX + gap / 2
                rows[r][0].cap = cap0
                rows[r][0].frame = CGRect(x: 0, y: y0, width: splitX, height: y1 - y0)

                let cap1 = CGRect(x: cap0.maxX + gap, y: y, width: col0.w - halfW - gap, height: keyHeight)
                let col0Right = col0.x + col0.w + gap / 2
                rows[r][1].cap = cap1
                rows[r][1].frame = CGRect(x: splitX, y: y0, width: col0Right - splitX, height: y1 - y0)

                for (offset, colIndex) in [(2, 1), (3, 2)] {
                    let col = columns[colIndex]
                    let x0 = col.x - gap / 2
                    let x1 = colIndex == 2 ? width : col.x + col.w + gap / 2
                    rows[r][offset].cap = CGRect(x: col.x, y: y, width: col.w, height: keyHeight)
                    rows[r][offset].frame = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                }
            } else {
                for c in 0..<min(3, rows[r].count) {
                    let col = columns[c]
                    let x0 = c == 0 ? 0 : col.x - gap / 2
                    let x1 = c == 2 ? width : col.x + col.w + gap / 2
                    rows[r][c].cap = CGRect(x: col.x, y: y, width: col.w, height: keyHeight)
                    rows[r][c].frame = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                }
            }
        }
    }

    /// iPad rows: each key is `units` pitches wide and the space bar takes the rest of its row.
    /// Caps keep the key gap between them and the row gap above and below.
    private func layoutPadKeys() {
        let width = bounds.width, pitch = pitch, inset = metrics.horizontalInset, gap = metrics.keyGap
        var y: CGFloat = 0
        for (row, height) in rowHeights.enumerated() {
            let fixed = rows[row].compactMap(\.units).reduce(0, +) * pitch
            let flexible = rows[row].filter { $0.units == nil }.count
            let remaining = max(0, width - inset * 2 - fixed) / CGFloat(max(1, flexible))
            let capHeight = max(0, height - (metrics.rowGap ?? 0))
            let touchHeight = row == rows.count - 1 ? max(0, bounds.height - y) : height
            var x = inset
            for index in rows[row].indices {
                let w = rows[row][index].units.map { $0 * pitch } ?? remaining
                let frame = CGRect(x: x, y: y, width: w, height: touchHeight)
                rows[row][index].frame = frame
                rows[row][index].cap = CGRect(x: frame.minX + gap / 2, y: y + (height - capHeight) / 2,
                                              width: frame.width - gap, height: capHeight)
                x += w
            }
            // Keys at the row's ends absorb the outer margins, so the screen edge stays touchable.
            if let first = rows[row].indices.first, rows[row][first].style != .hidden {
                rows[row][first].frame = rows[row][first].frame.union(CGRect(x: 0, y: y, width: 1, height: touchHeight))
            }
            if let last = rows[row].indices.last, rows[row][last].style != .hidden {
                rows[row][last].frame = rows[row][last].frame.union(CGRect(x: width - 1, y: y, width: 1, height: touchHeight))
            }
            y += height
        }
    }

    /// Bottom row: small utility keys, a flexible space or character keys, and Return.
    private func layoutBottomRow(_ row: Int) {
        let width = bounds.width, pitch = pitch, inset = inset
        let bottom = rows[row]
        // In portrait the first two keys span the same 2.5 columns as Return.
        // That lines the space bar up with X through N. Sideways they span two.
        let returnRatio = phoneRows.landscape ? 2 : metrics.returnRatio
        let small = pitch * returnRatio / 2
        let returnWidth = pitch * (configuration?.variant == .webSearch ? metrics.webSearchReturnRatio : returnRatio)
        var widths = bottom.map { model -> CGFloat? in
            switch model.kind {
            case .page, .nextKeyboard: return small
            case .emoji: return configuration?.needsGlobe == true ? pitch : small
            case .enter: return returnWidth
            case .space: return nil
            case .character(let text): return text.count > 1 ? small * 1.4 : pitch
            default: return small
            }
        }
        let fixed = widths.compactMap { $0 }.reduce(0, +)
        let flexible = widths.filter { $0 == nil }.count
        // URL layouts have no space bar; their character keys share the remainder.
        if flexible == 0, let first = bottom.firstIndex(where: { if case .character = $0.kind { true } else { false } }) {
            let characters = bottom.indices.filter { if case .character = bottom[$0].kind { true } else { false } }
            let share = (width - inset * 2 - fixed + characters.reduce(0) { $0 + (widths[$1] ?? 0) }) / CGFloat(characters.count)
            for index in characters { widths[index] = share }
            _ = first
        }
        let remaining = max(0, width - inset * 2 - widths.compactMap { $0 }.reduce(0, +)) / CGFloat(max(1, flexible))
        var x = inset
        for (index, width) in widths.enumerated() {
            let w = width ?? remaining
            placePhoneKey(row, index, x: x, width: w)
            x += w
        }
    }

    // MARK: Layout content

    static func rows(for configuration: Configuration) -> [[KeyModel]] {
        if configuration.family != .phone { return padRows(for: configuration) }
        if KeyboardFieldRouting.showsNumberPad(
            field: configuration.fieldKind,
            isPhone: true,
            overlayOpen: configuration.variant == .emojiSearch
        ) {
            return numberPadRows(decimal: configuration.fieldKind == .decimalPad, needsGlobe: configuration.needsGlobe)
        }
        let upper = configuration.page == .letters && (configuration.shifted || configuration.capsLock)
        func characters(_ text: String) -> [KeyModel] {
            text.map { character in
                let value = upper ? String(character).uppercased() : String(character)
                return KeyModel(kind: .character(value), label: value, alternates: alternates(for: value))
            }
        }
        let delete = KeyModel(kind: .delete, label: "Delete", symbol: "delete.left", style: .utility)
        let globe = KeyModel(kind: .nextKeyboard, label: "Next keyboard", symbol: "globe", style: .utility)
        let symbol = configuration.capsLock ? "capslock.fill" : (configuration.shifted ? "shift.fill" : "shift")
        let shift = KeyModel(kind: .shift, label: "Shift", symbol: symbol, style: .utility,
                             latched: configuration.shifted || configuration.capsLock)
        var rows: [[KeyModel]]
        switch configuration.page {
        case .letters:
            rows = [characters("qwertyuiop"), characters("asdfghjkl"), [shift] + characters("zxcvbnm") + [delete]]
            if configuration.holdForNumbers {
                for (index, digit) in "1234567890".enumerated() {
                    rows[0][index].secondary = String(digit)
                    // The letter stays beside its digit, even when it has no accents.
                    if rows[0][index].alternates.isEmpty { rows[0][index].alternates = [rows[0][index].label] }
                    rows[0][index].alternates.insert(String(digit), at: 0)
                }
            }
        case .numbers:
            rows = [characters("1234567890"), characters("-/:;()$&@\""),
                    [KeyModel(kind: .page(.symbols), label: "#+=", style: .utility)] + characters(".,?!'") + [delete]]
        case .symbols:
            rows = [characters("[]{}#%^*+="), characters("_\\|~<>€£¥•"),
                    [KeyModel(kind: .page(.numbers), label: "123", style: .utility)] + characters(".,?!'") + [delete]]
        }
        let pageKey = configuration.page == .letters
            ? KeyModel(kind: .page(.numbers), label: "123", style: .utility)
            : KeyModel(kind: .page(.letters), label: "ABC", style: .utility)
        var bottom = [pageKey]
        if configuration.needsGlobe { bottom.append(globe) }
        bottom.append(KeyModel(kind: .emoji, label: "Emoji", symbol: "face.smiling", style: .utility))
        let space = KeyModel(kind: .space, label: "space")
        func key(_ text: String) -> KeyModel { KeyModel(kind: .character(text), label: text, alternates: alternates(for: text)) }
        switch configuration.variant {
        case .standard, .emojiSearch: bottom.append(space)
        case .email: bottom += [space, key("@"), key(".")]
        case .webSearch: bottom += [space, key(".")]
        case .twitter: bottom += [space, key("@"), key("#")]
        case .url: bottom += [key("."), key("/"), key(".com")]
        }
        bottom.append(returnKey(configuration))
        rows.append(bottom)
        return rows
    }

    private static func numberPadRows(decimal: Bool, needsGlobe: Bool) -> [[KeyModel]] {
        func digit(_ d: String) -> KeyModel {
            KeyModel(kind: .character(d), label: d, phoneLetters: KeyboardNumberPad.letters(for: d), isNumberPadDigit: true)
        }
        let delete = KeyModel(kind: .delete, label: "Delete", symbol: "delete.left", style: .utility, capless: true)
        let globe = KeyModel(kind: .nextKeyboard, label: "Next keyboard", symbol: "globe", style: .utility, capless: true)
        let separator = KeyboardNumberPad.decimalSeparator()
        let decimalKey = KeyModel(kind: .character(separator), label: separator, style: .utility, capless: true)
        let blank = KeyModel(kind: .gap, label: "", style: .hidden)
        let bottomLeft: [KeyModel] = if decimal {
            needsGlobe ? [globe, decimalKey] : [decimalKey]
        } else {
            needsGlobe ? [globe] : [blank]
        }
        return [
            [digit("1"), digit("2"), digit("3")],
            [digit("4"), digit("5"), digit("6")],
            [digit("7"), digit("8"), digit("9")],
            bottomLeft + [digit("0"), delete]
        ]
    }

    /// iOS 27 shows Return as a glyph: blue for actions, plain for return and next.
    static func returnKey(_ configuration: Configuration) -> KeyModel {
        let symbol: String?
        switch configuration.returnTitle {
        case "return": symbol = "return"
        case "next", "continue": symbol = "chevron.right"
        case "search": symbol = "magnifyingglass"
        case "send": symbol = "arrow.up"
        case "done": symbol = "checkmark"
        case "go", "join", "route": symbol = "arrow.right"
        case "SOS": symbol = "phone"
        default: symbol = nil
        }
        let primary = !["return", "next", "continue"].contains(configuration.returnTitle)
        let style: KeyModel.Style = if !configuration.returnEnabled {
            .disabled
        } else if configuration.variant == .emojiSearch, configuration.returnTitle == "done" {
            .bluePrimary
        } else {
            primary ? .primary : .utility
        }
        // Dictation covers the keys. The controller checks its live state
        // when a hold begins, so a cached Return key never loses the gesture.
        let selectsText = configuration.returnSelectionEnabled && configuration.returnEnabled
            && configuration.variant != .emojiSearch
        return KeyModel(kind: .enter, label: configuration.returnTitle, symbol: symbol, style: style, selectsText: selectsText)
    }

    /// Long-press alternatives from Apple's iOS 27 English (US) keyboard, in the order they spread
    /// out from the key. The base character comes first.
    private static let alternateCharacters = [
        "a": "aàáâäǎæãåāăą", "c": "cçćčċ", "d": "dḏďð", "e": "eèéêëěẽēėę", "g": "gğġ", "h": "hħ",
        "i": "iìîíǐïĩīıį", "k": "kķ", "l": "lḻłļ", "n": "nṉŋñńņ", "o": "oòôóöǒœøõōő", "r": "rṟř",
        "s": "sßşșśš", "t": "tṯțťþ", "u": "uùûúǔüūũűůų", "w": "wŵ", "y": "yýŷÿ", "z": "zźžż",
        "0": "0°", "-": "-–—•", "/": "/\\", "$": "$¢€£¥₩₽", "&": "&§", "\"": "\"”“„»«",
        ".": ".…", "?": "?¿", "!": "!¡", "'": "'’‘`", "%": "%‰", "=": "=≠≈"
    ]

    static func alternates(for key: String) -> [String] {
        if key == ".com" { return [".com", ".net", ".org", ".edu", ".us"] }
        let lower = key.lowercased()
        guard let options = alternateCharacters[lower] else { return [] }
        let isUpper = key != lower
        guard isUpper else { return options.map(String.init) }
        // Swift writes these two as "SS" and a second plain "I".
        return options.map { $0 == "ß" ? "ẞ" : $0 == "ı" ? "İ" : String($0).uppercased() }
    }

    #if DEBUG
    /// Shows a key's popup without a touch, for layout checks.
    func debugShowPopup(for character: String, alternates: Bool) {
        guard let key = rows.flatMap({ $0 }).first(where: { $0.kind == .character(character) }) else { return }
        let popup = KeyPopupView(key: key, alternates: alternates ? key.alternates : [], in: bounds, headroom: popupHeadroom, metrics: metrics, traits: traitCollection)
        insertSubview(popup, aboveSubview: popupLayerAnchor)
    }
    #endif

    // MARK: Touch tracking

    private final class TouchTrack {
        var key: KeyModel
        let origin: KeyKind
        let start: CGPoint
        var points: [CGPoint]
        var swiping = false
        var deleteSwiping = false
        var consumed = false
        var trackpad = false
        var emojiHold = false
        /// Pulled down far enough to type the key's secondary character.
        var flicked = false
        /// Set when dynamic hit targets gave this touch a neighbour of the key under the finger:
        /// how far from that neighbour's frame it went down.
        var claimReach: CGFloat?
        var trackpadAnchor = CGPoint.zero
        var alternates: [String] = []
        var selected = 0
        var pageToRestore: KeyboardPage?
        var timer: Task<Void, Never>?
        var popup: KeyPopupView?
        init(key: KeyModel, start: CGPoint) {
            self.key = key; origin = key.kind; self.start = start; points = [start]
        }
    }

    private func key(at point: CGPoint) -> KeyModel? {
        guard rowHeight > 0 else { return nil }
        let row = row(at: point.y)
        guard rows.indices.contains(row) else { return nil }
        // A gap a key wide or wider, where Apple's iPad keyboard has undo and redo, takes no touch;
        // in a narrower one, such as the iPad mini's indent, the nearest key does.
        if rows[row].contains(where: { $0.style == .hidden && ($0.units ?? .infinity) >= 1 && $0.frame.contains(point) }) {
            return nil
        }
        let keys = rows[row].filter { $0.style != .hidden }
        return keys.min { abs($0.frame.midX - point.x) - $0.frame.width / 2 < abs($1.frame.midX - point.x) - $1.frame.width / 2 }
    }

    /// The neighbouring letter key dynamic hit targets read a touch going down at `point` on
    /// `key` as, or nil to type `key`. Only a new touch on the letters page is read this way.
    private func claimedKey(at point: CGPoint, under key: KeyModel) -> KeyModel? {
        guard let letterTarget, configuration?.page == .letters, !isNumberPad, let layout = letterLayout,
              let under = Self.letter(of: key) else { return nil }
        let letter = letterTarget(point, under, layout)
        guard letter != under else { return nil }
        return rows.joined().first { $0.style != .hidden && Self.letter(of: $0) == letter }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Neither a held emoji nor an active selection should type through hidden keys.
        guard !tracks.values.contains(where: { $0.emojiHold || ($0.trackpad && $0.origin == .enter) }) else { return }
        for touch in touches {
            dismissPreview()
            let point = touch.location(in: self)
            // Rollover: a new touch commits keys still held by other fingers, preserving typing order.
            // It runs before the new key is looked up, because a commit can change Shift or the page.
            // A swipe under way ends first, so its word goes in before the new key's letter.
            for track in tracks.values where track.swiping && !track.consumed {
                track.consumed = true
                trail.path = nil
                onSwipe?(track.points)
            }
            for track in tracks.values where !track.consumed && !track.swiping && !track.trackpad && track.alternates.isEmpty {
                switch track.key.kind {
                case .character, .space, .tab:
                    track.consumed = true
                    commit(track)
                    finishVisuals(track)
                    restorePage(after: track)
                default: break
                }
            }
            guard var key = key(at: point), key.kind != .nextKeyboard else { continue }
            let claimed = claimedKey(at: point, under: key)
            if let claimed { key = claimed }
            let track = TouchTrack(key: key, start: point)
            track.claimReach = claimed.map { LetterHitTargets.distance(from: point, to: $0.frame) }
            tracks[ObjectIdentifier(touch)] = track
            if key.style != .disabled {
                feedback()
                setHighlighted(key, true)
            }
            switch key.kind {
            case .character:
                showPopup(for: track)
                scheduleLongPress(track)
            case .shift:
                onAction?(.shift)
            case .page(let page):
                track.pageToRestore = configuration?.page
                onAction?(.page(page))
            case .delete:
                onDeleteBegan?()
            case .space:
                if cursorDraggingEnabled { scheduleTrackpad(track) }
            case .enter where key.selectsText:
                if cursorDraggingEnabled { scheduleTrackpad(track) }
            case .emoji:
                scheduleEmojiHold(track)
            default: break
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let track = tracks[ObjectIdentifier(touch)], !track.consumed else { continue }
            let point = touch.location(in: self)
            for sample in event?.coalescedTouches(for: touch) ?? [touch] {
                let location = sample.location(in: self)
                if let last = track.points.last, hypot(location.x - last.x, location.y - last.y) < 2 { continue }
                track.points.append(location)
            }
            // Bound retained samples even when a finger is dragged for a long time.
            if track.points.count > 512 { track.points = track.points.enumerated().filter { $0.offset % 2 == 0 }.map(\.element) }
            if track.trackpad {
                moveTrackpad(track, to: point)
                continue
            }
            if track.emojiHold {
                onEmojiHold?(.moved(point))
                continue
            }
            if track.origin == .delete {
                if deleteSwipeEnabled {
                    let step = max(1, pitch)
                    let wanted = max(0, Int(((track.start.x - point.x) / step).rounded(.down)))
                    if !track.deleteSwiping, wanted >= 1 {
                        track.deleteSwiping = true
                        onDeleteSwipeBegan?(track.start.x, step)
                    }
                    if track.deleteSwiping {
                        onDeleteSwipeMoved?(point.x)
                    }
                }
                continue
            }
            if !track.alternates.isEmpty {
                track.popup?.select(at: convert(point, to: track.popup))
                track.selected = track.popup?.selected ?? 0
                continue
            }
            // A downward pull on the starting key types its hint. A word swipe
            // already in progress can cross the same key without becoming a digit.
            if !track.swiping, let secondary = track.key.secondary, track.key.kind == track.origin {
                let across = abs(point.x - track.start.x), down = point.y - track.start.y
                let flicked = down > Self.flickDistance && down > across
                if flicked != track.flicked {
                    track.flicked = flicked
                    if flicked { track.timer?.cancel() }
                    cap(for: track.key)?.flicked = flicked
                    track.popup?.showLetter(flicked ? secondary : track.key.label)
                }
                if down > across { continue }
            }
            if track.swiping {
                drawTrail(track)
                onSwipeMoved?(track.points)
                continue
            }
            // A swipe starts a key's width away, so a fast tap that slides a little still types its key.
            if canSwipe(track), hypot(point.x - track.start.x, point.y - track.start.y) >= pitch {
                track.swiping = true
                track.timer?.cancel()
                setHighlighted(track.key, false)
                track.popup?.removeFromSuperview(); track.popup = nil
                onSwipeBegan?()
                drawTrail(track)
                continue
            }
            // A claimed key keeps its touch through a small roll from where the finger went down.
            if let reach = track.claimReach, track.key.kind == track.origin,
               LetterHitTargets.distance(from: point, to: track.key.frame) < reach + LetterHitTargets.reach { continue }
            // Retarget to the key under the finger: letters slide freely, and Shift or 123 slide onto characters.
            guard let target = key(at: point), target.kind != track.key.kind else { continue }
            switch (track.origin, target.kind) {
            case (.character, .character), (.shift, .character), (.page, .character):
                setHighlighted(track.key, false)
                track.key = target
                setHighlighted(target, true)
                track.timer?.cancel()
                showPopup(for: track)
                scheduleLongPress(track)
            case (.space, _):
                track.timer?.cancel()
            default: break
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        lastInput = .now
        for touch in touches {
            guard let track = tracks.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            guard !track.consumed else { continue }
            defer { finishVisuals(track) }
            let point = touch.location(in: self)
            if track.trackpad {
                if track.origin == .enter { moveTrackpad(track, to: point) }
                endTrackpad(cancelled: false)
                continue
            }
            if track.emojiHold {
                endEmojiHold(at: point)
                continue
            }
            if track.swiping {
                trail.path = nil
                track.points.append(point)
                onSwipe?(track.points)
                continue
            }
            switch track.key.kind {
            case .character, .space, .tab:
                commit(track)
            case .enter, .emoji, .capsLock, .dismiss:
                if track.key.frame.insetBy(dx: -12, dy: -12).contains(point) { commit(track) }
            case .delete:
                onDeleteEnded?()
            case .shift:
                onAction?(.shiftReleased)
            default: break
            }
            restorePage(after: track)
        }
    }

    /// Sliding off 123 onto a character types it and returns to the previous page.
    private func restorePage(after track: TouchTrack) {
        guard case .page = track.origin, case .character = track.key.kind, let page = track.pageToRestore else { return }
        track.pageToRestore = nil
        onAction?(.page(page))
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        lastInput = .now
        for touch in touches {
            guard let track = tracks.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            cancel(track)
        }
    }

    /// Cancels in-flight gestures when the controller must discard them, such as on keyboard dismissal.
    func cancelTouches() {
        dismissPreview()
        // Emptied first: Shift counts as held while its track remains.
        let cancelled = tracks.values
        tracks.removeAll()
        for track in cancelled { cancel(track) }
    }

    /// Ends a gesture without acting on it. `track` is already out of `tracks`.
    private func cancel(_ track: TouchTrack) {
        guard !track.consumed else { return }
        if track.trackpad { endTrackpad(cancelled: true) }
        if track.emojiHold { endEmojiHold(at: nil) }
        if track.origin == .delete { onDeleteEnded?() }
        if track.key.kind == .shift { onAction?(.shiftReleased) }
        restorePage(after: track)
        trail.path = nil
        finishVisuals(track)
    }

    private func commit(_ track: TouchTrack) {
        if !track.alternates.isEmpty, track.alternates.indices.contains(track.selected) {
            onAction?(.literal(track.alternates[track.selected]))
            return
        }
        if track.flicked, let secondary = track.key.secondary {
            onAction?(.text(secondary))
            return
        }
        // The layout may have changed since touch down (Shift toggled by another key, or Return
        // enabled), so use the key now shown at the same place when it is the same key.
        let current = key(at: CGPoint(x: track.key.frame.midX, y: track.key.frame.midY))
        if case .character(let held) = track.key.kind, case .character(let shown)? = current?.kind,
           held.lowercased() == shown.lowercased() {
            keepLetterPreview(track, letter: shown)
            reportTap(track, letter: shown)
            onAction?(.text(shown))
            return
        }
        let live = current?.kind == track.key.kind ? current ?? track.key : track.key
        guard live.style != .disabled else { return }
        switch track.key.kind {
        case .character(let text):
            keepLetterPreview(track, letter: text)
            reportTap(track, letter: text)
            onAction?(.text(text))
        case .space:
            if configuration?.page == .letters, track.origin == .space { onSpaceTap?(track.start) }
            onAction?(.space)
        case .enter: onAction?(.enter)
        case .emoji: onAction?(.emoji)
        case .tab: onAction?(.text("\t"))
        case .capsLock: onAction?(.capsLock)
        case .dismiss: onAction?(.dismiss)
        default: break
        }
    }

    /// Reports where a letter was tapped: where the finger went down, or, after sliding onto
    /// this key from another, where it lifted.
    private func reportTap(_ track: TouchTrack, letter: String) {
        guard configuration?.page == .letters else { return }
        let slid = track.key.kind != track.origin
        let point = slid ? track.points.last ?? track.start : track.start
        let tap = KeyTap(letter: letter, point: point, down: track.start, slid: slid, claimed: track.claimReach != nil)
        if let tap { onLetterTap?(tap) }
    }

    private func activate(_ kind: KeyKind) {
        lastInput = .now
        switch kind {
        case .character(let text): onAction?(.text(text))
        case .space: onAction?(.space)
        case .enter: onAction?(.enter)
        case .emoji: onAction?(.emoji)
        case .shift: onAction?(.shift)
        case .page(let page): onAction?(.page(page))
        case .delete: onDeleteBegan?(); onDeleteEnded?()
        case .nextKeyboard: onNextKeyboard?()
        case .tab: onAction?(.text("\t"))
        case .capsLock: onAction?(.capsLock)
        case .dismiss: onAction?(.dismiss)
        case .gap: break
        }
    }

    private func canSwipe(_ track: TouchTrack) -> Bool {
        guard !isNumberPad, swipeEnabled, configuration?.page == .letters, !UIAccessibility.isVoiceOverRunning,
              case .character(let text) = track.origin, text.count == 1, text.first?.isLetter == true else { return false }
        return true
    }

    private func scheduleLongPress(_ track: TouchTrack) {
        track.timer?.cancel()
        guard !isNumberPad, !track.key.alternates.isEmpty else { return }
        track.timer = Task { [weak self, weak track] in
            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled, let self, let track, !track.consumed, !track.swiping else { return }
            track.alternates = track.key.alternates
            track.selected = 0
            track.popup?.removeFromSuperview()
            let popup = KeyPopupView(key: track.key, alternates: track.alternates, in: self.bounds, headroom: self.popupHeadroom, metrics: self.metrics, traits: self.traitCollection)
            self.insertSubview(popup, aboveSubview: self.popupLayerAnchor)
            track.popup = popup
            popup.restingX = self.convert(track.points.last ?? track.start, to: popup).x
            self.feedback()
        }
    }

    private func scheduleTrackpad(_ track: TouchTrack) {
        track.timer = Task { [weak self, weak track] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, let track, !track.consumed, self.cursorDraggingEnabled else { return }
            let selecting = track.origin == .enter
            // A held action key must never send on lift, even in a field
            // that cannot support selection.
            let otherKeyHeld = self.tracks.values.contains { $0 !== track && !$0.consumed }
            if (selecting && otherKeyHeld) || self.onCursorDragBegan?(selecting) == false {
                track.consumed = true
                self.finishVisuals(track)
                return
            }
            track.trackpad = true
            track.trackpadAnchor = track.points.last ?? track.start
            self.isDraggingCursor = true
            self.isSelectingText = selecting
            for cap in self.caps { cap.blank = true }
            self.selectionFeedback()
        }
    }

    private func moveTrackpad(_ track: TouchTrack, to point: CGPoint) {
        let characters = Int((point.x - track.trackpadAnchor.x) / Self.trackpadColumn)
        let lines = Int((point.y - track.trackpadAnchor.y) / Self.trackpadLine)
        guard characters != 0 || lines != 0 else { return }
        track.trackpadAnchor.x += CGFloat(characters) * Self.trackpadColumn
        track.trackpadAnchor.y += CGFloat(lines) * Self.trackpadLine
        onCursorMove?(characters, lines)
    }

    private func scheduleEmojiHold(_ track: TouchTrack) {
        guard configuration?.variant != .emojiSearch else { return }
        track.timer = Task { [weak self, weak track] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, let track, !track.consumed else { return }
            track.emojiHold = true
            self.setHighlighted(track.key, false)
            self.holdingEmoji = true
            self.layoutIfNeeded()
            self.feedback()
            self.onEmojiHold?(.began(track.points.last ?? track.start))
        }
    }
    private func endEmojiHold(at point: CGPoint?) {
        holdingEmoji = false
        layoutIfNeeded()
        onEmojiHold?(.ended(point))
    }

    /// Finger travel per character and per line on the space-bar trackpad, close to a line of
    /// body text, so the cursor keeps pace with the finger.
    private static let trackpadColumn: CGFloat = 9
    private static let trackpadLine: CGFloat = 22
    /// How far a key is pulled down before it types its secondary character.
    private static let flickDistance: CGFloat = 18

    private func endTrackpad(cancelled: Bool) {
        guard isDraggingCursor else { return }
        isDraggingCursor = false
        isSelectingText = false
        for cap in caps { cap.blank = false }
        onCursorDragEnded?(cancelled)
    }

    private func showPopup(for track: TouchTrack) {
        if previewDismissal != nil { dismissPreview() }
        track.popup?.removeFromSuperview(); track.popup = nil
        guard !isNumberPad, previewEnabled, traitCollection.userInterfaceIdiom == .phone, case .character = track.key.kind else { return }
        // A held Shift can slide onto a letter while a second finger is typing.
        // Only reuse a balloon that no other touch is displaying.
        let popup: KeyPopupView
        if let preview, preview.superview == nil {
            popup = preview
        } else {
            popup = KeyPopupView(frame: .zero)
            preview = popup
        }
        popup.configure(key: track.key, alternates: [], in: bounds, headroom: popupHeadroom, metrics: metrics, traits: traitCollection)
        insertSubview(popup, aboveSubview: popupLayerAnchor)
        track.popup = popup
    }

    /// The letter is committed now. Only its balloon survives, until the next touch or 70 ms.
    private func keepLetterPreview(_ track: TouchTrack, letter: String) {
        guard !track.consumed, letter.count == 1, letter.first?.isLetter == true,
              let popup = track.popup, popup === preview, popup.superview != nil else { return }
        track.popup = nil
        popup.showLetter(letter)
        let deadline = ContinuousClock.now + .milliseconds(70)
        previewDismissal?.cancel()
        previewDismissal = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.dismissPreview()
        }
    }

    private func dismissPreview() {
        previewDismissal?.cancel()
        previewDismissal = nil
        preview?.removeFromSuperview()
    }

    private func finishVisuals(_ track: TouchTrack) {
        track.timer?.cancel()
        track.popup?.removeFromSuperview(); track.popup = nil
        if track.flicked { cap(for: track.key)?.flicked = false }
        setHighlighted(track.key, false)
    }

    private func cap(for key: KeyModel) -> KeyCapView? { caps.first { $0.model.frame == key.frame } }

    private func setHighlighted(_ key: KeyModel, _ highlighted: Bool) {
        cap(for: key)?.highlighted = highlighted
    }

    private func activeHapticDriver() -> CoreHapticsKeyTickDriver {
        if let existing = hapticDriver { return existing }
        let created = CoreHapticsKeyTickDriver()
        hapticDriver = created
        return created
    }

    /// Warms up Core Haptics asynchronously when the keyboard appears.
    func prepareHaptics() {
        guard hapticsEnabled else { return }
        activeHapticDriver().prepare()
    }

    /// A key's click and haptic, as the settings allow. The bar's buttons give it too.
    func feedback() {
        if hapticsEnabled {
            activeHapticDriver().tick(strength: hapticStrength)
        }
        if soundsEnabled { UIDevice.current.playInputClick() }
    }

    /// Crisp selection tick used per word boundary during slide-on-delete.
    func selectionFeedback() {
        guard hapticsEnabled else { return }
        let generator = selectionHaptic ?? UISelectionFeedbackGenerator()
        selectionHaptic = generator
        generator.selectionChanged()
        generator.prepare()
    }

    /// Releases Core Haptics and UIKit generators on disappear, memory warning, or when haptics are off.
    func tearDownHaptics() {
        hapticDriver?.tearDown()
        hapticDriver = nil
        selectionHaptic = nil
    }

    private func drawTrail(_ track: TouchTrack) {
        let path = UIBezierPath()
        if let first = track.points.first {
            path.move(to: first)
            for point in track.points.dropFirst() { path.addLine(to: point) }
        }
        trail.path = path.cgPath
    }
}

/// A keycap. It does not take touches; `TypingKeyboardView` tracks them for every key.
@MainActor
private final class KeyCapView: UIView {
    private(set) var model: KeyModel
    private var metrics = KeyboardMetrics.phone
    private var numberPadLandscape = false
    private let face = UIView()
    private let label = UILabel()
    // Most keys only need the main label. A reused cap can gain a hint or symbol on a page change.
    private var secondary: UILabel?
    private var sublabel: UILabel?
    private var icon: UIImageView?
    var activate: (() -> Void)?
    var isGlobe = false
    var highlighted = false {
        didSet {
            if model.kind == .delete { updateDeleteSymbol() }
            updateColors()
        }
    }
    var blank = false {
        didSet {
            label.isHidden = blank
            icon?.isHidden = blank
            secondary?.isHidden = blank || model.secondary == nil
            sublabel?.isHidden = blank || model.phoneLetters == nil
        }
    }
    /// While pulled down, the key shows only the character it will type, as Apple's does.
    var flicked = false { didSet { if flicked != oldValue { layoutLabels() } } }

    init(model: KeyModel) {
        self.model = model
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        face.layer.cornerCurve = .continuous
        addSubview(face)
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.6
        face.addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = [.keyboardKey]
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (cap: KeyCapView, _: UITraitCollection) in
            cap.updateColors()
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(model: KeyModel, metrics: KeyboardMetrics, numberPadLandscape: Bool = false) {
        self.model = model
        self.metrics = metrics
        self.numberPadLandscape = numberPadLandscape
        frame = model.frame
        isHidden = model.style == .hidden
        isAccessibilityElement = !isHidden
        face.frame = CGRect(origin: CGPoint(x: model.cap.minX - model.frame.minX, y: model.cap.minY - model.frame.minY),
                            size: model.cap.size)
        face.layer.cornerRadius = metrics.cornerRadius
        if model.symbol != nil, icon == nil {
            let image = UIImageView()
            image.contentMode = .center
            image.isHidden = blank
            face.addSubview(image)
            icon = image
        }
        if model.secondary != nil, secondary == nil { secondary = makeDetailLabel() }
        if model.phoneLetters != nil, sublabel == nil { sublabel = makeDetailLabel() }
        if model.kind == .delete {
            updateDeleteSymbol()
        } else {
            icon?.image = model.symbol.flatMap {
                UIImage(systemName: $0, withConfiguration: UIImage.SymbolConfiguration(pointSize: metrics.symbolSize, weight: model.style == .primary ? .medium : .regular))
            }
        }
        layoutLabels()
        accessibilityLabel = Self.accessibilityLabel(for: model)
        accessibilityHint = model.selectsText ? "Hold and slide to select text" : nil
        if metrics.rowUnits == 10, let digit = model.secondary {
            accessibilityHint = "Hold or swipe down for \(digit)"
        }
        accessibilityValue = switch model.kind {
        case .shift: model.symbol == "capslock.fill" ? "Caps Lock" : (model.latched ? "On" : "Off")
        case .capsLock: model.latched ? "On" : "Off"
        default: nil
        }
        accessibilityTraits = model.style == .disabled ? [.keyboardKey, .notEnabled] : [.keyboardKey]
        updateColors()
    }

    private func makeDetailLabel() -> UILabel {
        let detail = UILabel()
        detail.textAlignment = .center
        detail.isAccessibilityElement = false
        face.addSubview(detail)
        return detail
    }

    private func updateDeleteSymbol() {
        let name = highlighted ? "delete.left.fill" : "delete.left"
        icon?.image = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: model.capless ? 20 : metrics.symbolSize, weight: .regular))
    }

    private func layoutLabels() {
        // Apple's iOS 27 space bar has no label.
        label.text = model.symbol == nil && model.kind != .space ? model.label : nil
        secondary?.text = model.secondary
        sublabel?.isHidden = model.phoneLetters == nil || blank
        let bounds = face.bounds
        if model.isNumberPadDigit {
            secondary?.isHidden = true
            let digitFont = UIFont.systemFont(ofSize: 22, weight: .regular)
            label.font = digitFont
            label.textAlignment = .center
            if numberPadLandscape {
                label.frame = bounds
                if let letters = model.phoneLetters, let sublabel {
                    let digitWidth = (model.label as NSString).size(withAttributes: [.font: digitFont]).width
                    let attributed = NSAttributedString(
                        string: letters,
                        attributes: [.font: UIFont.systemFont(ofSize: 10, weight: .semibold), .kern: 2.0]
                    )
                    sublabel.attributedText = attributed
                    sublabel.textAlignment = .left
                    let size = attributed.size()
                    sublabel.frame = CGRect(
                        x: bounds.midX + digitWidth / 2 + 8,
                        y: bounds.midY - size.height / 2,
                        width: max(0, bounds.maxX - (bounds.midX + digitWidth / 2 + 8)),
                        height: size.height
                    )
                }
            } else {
                let scale = bounds.height / 48
                if let letters = model.phoneLetters, let sublabel {
                    let digitCenterY = 19 * scale
                    label.frame = CGRect(x: 2, y: digitCenterY - 14, width: bounds.width - 4, height: 28)
                    let attributed = NSAttributedString(
                        string: letters,
                        attributes: [.font: UIFont.systemFont(ofSize: 10, weight: .semibold), .kern: 2.0]
                    )
                    sublabel.attributedText = attributed
                    sublabel.textAlignment = .center
                    let size = attributed.size()
                    // Kern adds space after the last letter too; offset by 1pt so ink stays centered.
                    sublabel.frame = CGRect(
                        x: 2 + 1,
                        y: 38.5 * scale - size.height / 2,
                        width: bounds.width - 4,
                        height: size.height
                    )
                } else {
                    // Digits 1 and 0: 1 sits at row height 19*scale beside 2 & 3; 0 sits centered.
                    let centerY = model.label == "0" ? bounds.midY : 19 * scale
                    label.frame = CGRect(x: 2, y: centerY - 14, width: bounds.width - 4, height: 28)
                }
            }
            icon?.frame = bounds
            return
        }
        if model.capless, model.symbol == nil {
            secondary?.isHidden = true
            label.font = .systemFont(ofSize: 24, weight: .medium)
            label.textAlignment = .center
            label.frame = bounds
            icon?.frame = bounds
            return
        }
        let isCharacter: Bool = { if case .character(let text) = model.kind { return text.count == 1 } else { return false } }()
        let isLowercase = isCharacter && model.label.lowercased() == model.label && model.label.first?.isLetter == true
        if metrics.mainKeys && metrics.rowUnits == 10 {
            let style = phoneLabelStyle()
            label.font = style.font
            label.frame = bounds.insetBy(dx: 1, dy: 0).offsetBy(dx: 0, dy: style.offset)
        } else {
            let size = isLowercase ? metrics.lowercaseFont : (isCharacter ? metrics.letterFont : metrics.utilityFont)
            label.font = .systemFont(ofSize: model.label == "#+=" ? size * metrics.symbolsKeyScale : size)
            label.frame = bounds.insetBy(dx: 2, dy: 0).offsetBy(dx: 0, dy: isLowercase ? -2 : (isCharacter ? -1 : -0.7))
        }
        label.textAlignment = .center
        icon?.frame = bounds
        icon?.contentMode = .center
        secondary?.isHidden = model.secondary == nil || blank
        if flicked, let character = model.secondary {
            // Pulled down: only the character it will type, in the label's place.
            secondary?.isHidden = true
            label.text = character
            label.font = .systemFont(ofSize: metrics.letterFont)
        } else if let secondary, model.secondary != nil, metrics.rowUnits == 10 {
            secondary.font = .systemFont(ofSize: metrics.phoneLandscape ? 8 : 10)
            secondary.frame = CGRect(x: bounds.width - 10, y: 0, width: 9, height: 12)
        } else if let secondary, model.secondary != nil, model.stacked {
            // Apple's punctuation keys: the pulled character above the tapped one, the same size.
            label.font = .systemFont(ofSize: metrics.stackedFont)
            secondary.font = label.font
            label.frame = CGRect(x: 2, y: bounds.height * 0.71 - 12, width: bounds.width - 4, height: 24)
            secondary.frame = CGRect(x: 2, y: bounds.height * 0.33 - 12, width: bounds.width - 4, height: 24)
        } else if let secondary, model.secondary != nil {
            // Apple's letter keys: a small gray character near the top, the letter below the middle.
            secondary.font = .systemFont(ofSize: metrics.secondaryFont)
            label.frame = CGRect(x: 2, y: bounds.height * 0.69 - 15, width: bounds.width - 4, height: 30)
            secondary.frame = CGRect(x: 2, y: bounds.height * 0.27 - 9, width: bounds.width - 4, height: 18)
        } else if model.placement != .center {
            // Controls on 11- and 13-inch iPads: the label in the bottom corner nearest the edge.
            let leading = model.placement == .bottomLeading
            label.textAlignment = leading ? .left : .right
            label.frame = CGRect(x: 9, y: bounds.height - 26, width: bounds.width - 18, height: 24)
            icon?.contentMode = leading ? .left : .right
            icon?.frame = CGRect(x: 8, y: bounds.height - 31, width: bounds.width - 16, height: 30)
        }
    }

    /// The displayed quotes differ from what the keys insert. Apple's brackets and
    /// dashes use the forms aligned to capitals, even when Shift is off.
    private func phoneLabelStyle() -> (font: UIFont, offset: CGFloat) {
        let sideways = metrics.phoneLandscape
        func style(_ size: CGFloat, _ weight: CGFloat, _ offset: CGFloat, symbols: Bool = false) -> (UIFont, CGFloat) {
            let font = UIFont.systemFont(ofSize: size, weight: .init(rawValue: weight))
            guard symbols else { return (font, offset) }
            let features: [[UIFontDescriptor.FeatureKey: Int]] = [[.type: kCaseSensitiveLayoutType, .selector: kCaseSensitiveLayoutOnSelector]]
            return (UIFont(descriptor: font.fontDescriptor.addingAttributes([.featureSettings: features]), size: size), offset)
        }
        if case .page(let target) = model.kind {
            if target == .symbols { return style(12.25, 0.2, sideways ? -1.33 : -0.33) }
            if model.label == "123" && (sideways || model.frame.maxY < (superview?.bounds.height ?? 0)) {
                return style(15.5, -0.05, 0)
            }
            return style(17.75, 0.06, -1)
        }
        guard case .character(let text) = model.kind, text.count == 1, let char = text.first else {
            return style(metrics.utilityFont, 0, -0.7)
        }
        if char.isLowercase { return sideways ? style(21.5, -0.05, -2.17) : style(24.5, 0, -2.33) }
        if char.isUppercase { return sideways ? style(18.75, 0.08, -0.17) : style(21, 0.12, -1.33) }
        if char == "\"" { label.text = "”" }
        if char == "'" { label.text = "’" }
        if char == "•" { label.text = "⦁" }
        if sideways {
            let values = Self.landscapeSymbols[char] ?? (18.75, 0.08, -0.17)
            return style(values.0, values.1, values.2, symbols: true)
        }
        let values = Self.portraitSymbols[char] ?? (21.5, 0.08, -1.33)
        return style(values.0, values.1, values.2, symbols: !":#=".contains(char))
    }

    // Point size, font weight and baseline adjustment measured by Hex on iOS 27.2.
    private static let portraitSymbols: [Character: (CGFloat, CGFloat, CGFloat)] = [
        "/": (20.25, 0.08, -1), "\\": (20.25, 0.08, -1), "|": (20.25, 0.08, -1.33),
        ":": (25.5, 0.08, -1.66), ".": (22.25, 0.23, 1.66), ",": (26.75, -0.05, -0.34),
        "#": (25.5, -0.05, -1.67), "*": (20, 0.04, -1.33), "=": (20, -0.05, -2.67),
        "~": (22.25, 0.23, -3), "_": (20.5, 0.08, 2.33), "•": (25.25, 0.12, -3)
    ]
    private static let landscapeSymbols: [Character: (CGFloat, CGFloat, CGFloat)] = [
        "-": (19.5, 0, -0.5), "/": (16.5, 0.2, -0.5), "\\": (16.5, 0.2, -0.5),
        ":": (21.75, 0.04, 2.17), ";": (16.75, 0.2, 0.17), "@": (19, -0.05, 0.5),
        "\"": (17.5, 0.12, -1), ".": (19.75, 0.16, 2.5), ",": (19.5, 0.23, 2.16),
        "'": (16.75, 0.23, -1), "#": (26, -0.2, -0.66), "*": (16.75, 0.08, -0.5),
        "+": (19.25, -0.12, -0.5), "=": (15.75, 0.16, -0.67), "_": (17.75, 0.12, 3.5),
        "|": (17, 0.16, -0.17), "~": (19.25, 0.23, -1.67), "^": (15.75, 0.16, -1),
        "•": (29, 0.23, -0.5)
    ]

    override func accessibilityActivate() -> Bool {
        guard model.style != .disabled else { return false }
        activate?()
        return true
    }

    private static func accessibilityLabel(for model: KeyModel) -> String {
        switch model.kind {
        case .character(let text): return text
        case .page(let page): return page == .letters ? "Letters" : (page == .numbers ? "Numbers" : "Symbols")
        case .space: return "Space"
        case .enter: return model.label == "return" ? "Return" : model.label.capitalized
        case .tab: return "Tab"
        case .capsLock: return "Caps Lock"
        case .dismiss: return "Hide keyboard"
        default: return model.label
        }
    }

    private func updateColors() {
        let palette = KeyPalette(traits: traitCollection)
        let background: UIColor
        let foreground: UIColor
        if metrics.mainKeys {
            (background, foreground) = TypingKeyColors.colors(for: model, dark: traitCollection.userInterfaceStyle == .dark, pressed: highlighted)
        } else if model.capless {
            background = highlighted ? palette.pressed : .clear
            foreground = palette.text
        } else {
            switch model.style {
            case .character, .utility:
                background = highlighted ? palette.pressed : palette.key
                foreground = palette.text
            case .primary, .bluePrimary:
                background = highlighted ? palette.pressed : (model.style == .bluePrimary ? .systemBlue : palette.primary)
                foreground = highlighted ? palette.text : (model.style == .bluePrimary ? .white : palette.onPrimary)
            case .disabled, .hidden:
                background = palette.key
                foreground = palette.text.withAlphaComponent(0.3)
            }
        }
        face.backgroundColor = background
        label.textColor = foreground
        sublabel?.textColor = foreground
        icon?.tintColor = foreground
        // A letter's pulled character is a gray hint; a punctuation key's is a full label.
        secondary?.textColor = model.stacked ? foreground : foreground.withAlphaComponent(0.4)
    }
}

/// The main keyboard uses the system glass under its caps. Keep the separate
/// TalkMate palette for the emoji, numeric pad, options and dictation surfaces.
enum TypingKeyColors {
    static let action = UIColor(red: 0, green: 122 / 255, blue: 1, alpha: 1)
    static let actionPressed = UIColor(red: 0, green: 98 / 255, blue: 204 / 255, alpha: 1)

    static func colors(for key: KeyModel, dark: Bool, pressed: Bool) -> (fill: UIColor, ink: UIColor) {
        let ink: UIColor = dark ? .white : .black
        let fill: UIColor = dark ? UIColor(white: 1, alpha: 0.16) : .white
        switch key.style {
        case .primary, .bluePrimary:
            return (pressed ? actionPressed : action, .white)
        case .disabled, .hidden:
            guard key.kind == .enter else { return (fill, ink.withAlphaComponent(0.3)) }
            let disabled = dark ? UIColor(white: 1, alpha: 0.39) : UIColor(red: 191 / 255, green: 192 / 255, blue: 197 / 255, alpha: 1)
            let plain = ["return", "next", "continue"].contains(key.label)
            return (plain ? fill : disabled, ink.withAlphaComponent(0.1))
        case .character, .utility:
            guard pressed else { return (fill, ink) }
            switch key.kind {
            case .space:
                return (dark ? UIColor(white: 1, alpha: 0.1) : UIColor(red: 242 / 255, green: 242 / 255, blue: 247 / 255, alpha: 1), ink)
            case .character, .page:
                return (dark ? UIColor(white: 1, alpha: 0.32) : UIColor(white: 222 / 255, alpha: 1), ink)
            default:
                return (dark ? UIColor(white: 1, alpha: 0.44) : UIColor(red: 197 / 255, green: 197 / 255, blue: 201 / 255, alpha: 1), ink)
            }
        }
    }
}

/// The Keyboard look for TalkMate's other surfaces and their controls.
struct KeyPalette {
    let key: UIColor
    let pressed: UIColor
    let text: UIColor
    let popup: UIColor
    /// Return when it is an action key, such as Go or Send: the accent, and the label on it.
    let primary: UIColor
    let onPrimary: UIColor
    /// Prompts and icons in search and text fields, at least 4.5:1 against them.
    let hint: UIColor
    init(traits: UITraitCollection) { self.init(dark: traits.userInterfaceStyle == .dark) }
    init(dark: Bool) { self = dark ? Self.dark : Self.light }

    /// Made once from the Keyboard look. In the built-in one the dark key is translucent, so the
    /// keys follow the app behind the keyboard: Raycast's measure 61 on a 32 panel over black, 81
    /// on a 55 panel over white, and (101, 58, 57) on a (79, 30, 28) panel over red. The Liquid
    /// Glass setting changes neither keys nor panel. Pressed keys and balloons are opaque, the
    /// same on every background.
    private static let light = KeyPalette(shades: false)
    private static let dark = KeyPalette(shades: true)

    private init(shades dark: Bool) {
        func color(_ name: KeyboardLook.ColorName) -> UIColor { KeyboardAppearance.color(name, dark: dark) }
        key = color(.key)
        pressed = color(.keyPressed)
        text = color(.keyText)
        popup = color(.popup)
        primary = color(.primary)
        onPrimary = color(.onPrimary)
        hint = color(.hint)
    }
}

/// The balloon floating above a pressed character key, as on Raycast's keyboard, or the panel of
/// the key's long-press alternatives, as on Apple's.
@MainActor
private final class KeyPopupView: UIView {
    private let shape = CAShapeLayer()
    private var labels: [UILabel] = []
    private let highlight = UIView()
    /// The chosen alternative, and where each one sits.
    private(set) var selected = 0
    private var slots: [CGRect] = []
    /// How far a finger sliding straight up can drift.
    private static let straightUp: CGFloat = 10
    /// Where the finger rests on the held key, which can be well off the first slot's centre.
    var restingX: CGFloat = 0
    /// Whether the finger has chosen another alternative. From then on only its position counts.
    private var hasSlid = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        shape.shadowColor = UIColor.black.cgColor
        layer.addSublayer(shape)
        highlight.layer.cornerCurve = .continuous
        addSubview(highlight)
    }

    convenience init(key: KeyModel, alternates: [String], in bounds: CGRect, headroom: CGFloat, metrics: KeyboardMetrics, traits: UITraitCollection) {
        self.init(frame: .zero)
        configure(key: key, alternates: alternates, in: bounds, headroom: headroom, metrics: metrics, traits: traits)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func showLetter(_ letter: String) { labels.first?.text = letter }

    func configure(key: KeyModel, alternates: [String], in bounds: CGRect, headroom: CGFloat, metrics: KeyboardMetrics, traits: UITraitCollection) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // A popup follows the keyboard's appearance, which can differ from the system's.
        let palette = KeyPalette(traits: traits)
        let holding = !alternates.isEmpty
        let radius: CGFloat
        if holding {
            let panel = AlternatesPanel(key: key, options: alternates, in: bounds, headroom: headroom, pad: traits.userInterfaceIdiom == .pad)
            frame = panel.frame
            slots = panel.slots
            radius = AlternatesPanel.highlightRadius + panel.padding
            highlight.backgroundColor = UIColor.systemFill.resolvedColor(with: traits)
            highlight.layer.cornerRadius = AlternatesPanel.highlightRadius
            shape.shadowOpacity = 0.09
            shape.shadowRadius = 16
            shape.shadowOffset = CGSize(width: 0, height: 6)
        } else {
            let cap = key.cap
            let width = min(cap.width + 24, bounds.width - 4)
            // A keyboard extension cannot draw above its own view, so top-row balloons shrink to fit.
            let height = min(cap.height + 11, cap.minY + headroom - 8)
            frame = CGRect(x: min(max(cap.midX - width / 2, 2), bounds.width - 2 - width), y: cap.minY - height - 6,
                           width: width, height: height)
            slots = [CGRect(x: 0, y: 4, width: width, height: height - 8)]
            radius = 13
            shape.shadowOpacity = 0.25
            shape.shadowRadius = 4
            shape.shadowOffset = CGSize(width: 0, height: 1)
        }
        highlight.isHidden = !holding
        shape.path = UIBezierPath(roundedRect: self.bounds, cornerRadius: radius).cgPath
        // An explicit shadow path avoids an offscreen render for every popup.
        shape.shadowPath = shape.path
        shape.fillColor = palette.popup.cgColor
        for (index, text) in (holding ? alternates : [key.label]).enumerated() {
            if index == labels.count {
                let label = UILabel()
                label.textAlignment = .center
                label.adjustsFontSizeToFitWidth = true
                label.minimumScaleFactor = 0.5
                addSubview(label)
                labels.append(label)
            }
            let label = labels[index]
            label.text = text
            label.font = .systemFont(ofSize: metrics.letterFont + (holding ? 0 : 15.5), weight: .regular)
            label.textColor = palette.text
            label.frame = slots[index]
        }
        hasSlid = false
        setSelected(0)
    }

    /// Selects the alternative nearest `point`. The first one holds until the finger moves half a
    /// slot sideways or reaches the second row. Sliding straight up never changes it.
    func select(at point: CGPoint) {
        let first = slots[0], reach = first.width / 2
        var x = point.x
        let sideways = abs(x - restingX)
        var holds = !hasSlid && sideways <= reach
        if point.y < bounds.height {
            // On the panel, the alternative under the finger wins, as on Apple's. The neighbour's
            // centre is two reaches away, so the first one lets go before the finger gets there.
            holds = holds && (sideways <= Self.straightUp || abs(x - first.midX) <= reach * 1.75)
        } else {
            // On the keys, a press well off the first slot still moves to the next one, not past it,
            // and sliding back to where it began finds the first one again.
            let offset = restingX - first.midX
            x -= offset - min(max(offset, -reach / 2), reach / 2)
        }
        func distance(_ slot: CGRect) -> CGFloat { hypot(slot.midX - x, slot.midY - point.y) }
        guard let nearest = slots.indices.min(by: { distance(slots[$0]) < distance(slots[$1]) }) else { return }
        setSelected(holds && slots[nearest].minY == first.minY ? 0 : nearest)
        hasSlid = hasSlid || selected != 0
    }

    private func setSelected(_ index: Int) {
        selected = index
        highlight.frame = slots[index]
    }
}

/// Where a held key's alternatives sit, measured from Apple's iOS 27 keyboard: a panel floating
/// over the key, with the first alternative over the key itself and the rest beside it.
private struct AlternatesPanel {
    static let highlightRadius: CGFloat = 10
    /// Letters whose alternatives open to the left, as on Apple's keyboard. All others open right.
    private static let opensLeft = Set("yuiopklnm")
    private static let longestRow = 11

    let frame: CGRect
    let padding: CGFloat
    /// One per option, in the panel's own coordinates.
    let slots: [CGRect]

    init(key: KeyModel, options: [String], in bounds: CGRect, headroom: CGFloat, pad: Bool) {
        let cap = key.cap
        // A keyboard extension cannot draw above its own view, so Apple's height shrinks to fit there.
        let bottom = cap.minY - 3
        let room = bottom + headroom - 2
        // A second row covers the keys above. The top row of keys has none, so it keeps to one.
        let rows = options.count > Self.longestRow && cap.minY > cap.height && room >= cap.height * 2 ? 2 : 1
        let columns = (options.count + rows - 1) / rows
        let rowHeight = min(cap.height + (pad ? 17 : 25), room / CGFloat(rows))
        let padding = min(10, max(4, (rowHeight - cap.height - (pad ? -3 : 5)) / 2))
        // iPhone's slots follow the key's width; iPad's wider keys keep narrow ones.
        let slotWidth = min(pad ? 31 : cap.width + 4, (bounds.width - padding * 2) / CGFloat(columns))
        let width = slotWidth * CGFloat(columns) + padding * 2

        // The panel opens to one side of the key. Once it reaches the keyboard's edge, the
        // alternatives left over go on the key's other side.
        var typed = ""
        if case .character(let text) = key.kind { typed = text }
        let left = typed.count == 1 && typed.lowercased().allSatisfy(Self.opensLeft.contains)
        let overKey = slotWidth / 2 + padding
        let furthest = bounds.width - width
        var x = min(max(left ? cap.midX + overKey - width : cap.midX - overKey, 0), furthest)
        let first = min(columns - 1, max(0, Int((cap.midX - x - padding) / slotWidth)))
        // Centre that slot over the key where the edge leaves room.
        let centred = cap.midX - overKey - CGFloat(first) * slotWidth
        if (0...max(0, furthest)).contains(centred) { x = centred }
        let toLeft = Array((0..<first).reversed()), toRight = Array((first + 1)..<columns)
        var near = left ? toLeft : toRight, far = left ? toRight : toLeft
        var order = [first]
        // A digit takes the place over the key, and the letter stays next to it.
        if options.first != typed, !near.isEmpty { order.append(near.removeFirst()) }
        while !near.isEmpty || !far.isEmpty {
            if !near.isEmpty { order.append(near.removeFirst()) }
            if !far.isEmpty { order.append(far.removeFirst()) }
        }

        self.padding = padding
        frame = CGRect(x: x, y: bottom - rowHeight * CGFloat(rows), width: width, height: rowHeight * CGFloat(rows))
        slots = options.indices.map { index in
            // The first row is the one nearest the key.
            CGRect(x: padding + CGFloat(order[index % columns]) * slotWidth,
                   y: rowHeight * CGFloat(rows - 1 - index / columns) + padding,
                   width: slotWidth, height: rowHeight - padding * 2)
        }
    }
}

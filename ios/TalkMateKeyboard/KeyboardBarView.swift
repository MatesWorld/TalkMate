import UIKit
import TalkMateCore

/// The Keyboard Bar: the row above the keys, in place of Apple's suggestion bar. It holds the Options
/// Button, the Suggestions, and the Talk Button. A tap on the Options Button shows the Options Row
/// (the Recent Dictations, Shortcuts and Clipboard Buttons) in place of the Suggestions, and the
/// Options Button turns into the Back Button, which brings the Suggestions back. A finger can also hold
/// the Options Button and slide to an Options Row button, lifting to open its Options Screen. Opening
/// an Options Screen or starting a dictation brings the Suggestions back.
/// On iPhone the Hide Keyboard Button above the row shows that a swipe down on the bar, or a tap on
/// it, hides the keyboard. On iPad the keys have their own Hide keyboard key, as Apple's do, so there
/// is no Hide Keyboard Button.
/// While a dictation is active, the Dictation Screen covers the bar and the keys (`DictationScreenView`).
/// When Talk cannot dictate, a message in the row says why. An open Options Screen hides the bar;
/// see `OptionsScreenView`.
///
/// Its buttons answer like the keys: each shows its pressed look and gives the keys' click and haptic
/// the moment a finger lands; the Talk Button gives none of the three while its tap does nothing. A
/// tap on the Talk Button starts a hands-free dictation; holding it dictates until the finger lifts.
/// The bar stays under the Dictation Screen, unseen, so a finger holding Talk keeps its touch.
@MainActor
final class KeyboardBarView: UIView, UIInputViewAudioFeedback, UIGestureRecognizerDelegate {
    struct Suggestion: Equatable {
        enum Kind { case typed, correction, normal, revert, emoji, shortcut }
        let title: String
        let kind: Kind
        var accessibilityLabel: String? = nil
    }

    var onSuggestion: ((Int) -> Void)?
    var onPage: ((OptionsScreenModel.Page) -> Void)?
    var onHide: (() -> Void)?
    var onUndoDictation: (() -> Void)?
    var onPaste: (() -> Void)?
    var onNextKeyboard: (() -> Void)?
    var onKeyboardListTouch: ((UIButton, UIEvent) -> Void)?
    var onNoticeAction: (() -> Void)?
    /// A finger landed on Talk.
    var onTalkDown: (() -> Void)?
    /// The finger left Talk: `inside` when it lifted over the button, not when it slid off or iOS
    /// took the touch.
    var onTalkUp: ((_ inside: Bool) -> Void)?
    /// A finger landed on one of the bar's buttons: the keys' click and haptic.
    var onPress: (() -> Void)?
    /// The iPhone's Hide Keyboard Button above the row. Its height is `height(hideKeyboardButton:)`.
    var showsHideKeyboardButton = true {
        didSet {
            guard showsHideKeyboardButton != oldValue else { return }
            for constraint in rowTopConstraints { constraint.constant = rowTop }
            for constraint in rowCenterConstraints { constraint.constant = rowTop + Self.rowHeight / 2 }
            hideKeyboardButton.isHidden = !showsHideKeyboardButton
        }
    }
    /// How far the row's controls sit from the bar's sides: the outer edges of the keycaps below,
    /// which differ by device.
    var edgeInset = KeyboardMetrics.phone.edgeInset {
        didSet {
            guard edgeInset != oldValue else { return }
            leadingEdge?.constant = edgeInset
            trailingEdge?.constant = -edgeInset
            talkWidth?.constant = Self.talkSize + edgeInset
        }
    }
    private var leadingEdge: NSLayoutConstraint?
    private var trailingEdge: NSLayoutConstraint?
    private var talkWidth: NSLayoutConstraint?
    /// Where the row is centered, from the bar's top; the Dictation Screen lines its buttons up with it.
    var rowCenter: CGFloat { rowTop + Self.rowHeight / 2 }
    /// Where the row starts: below the Hide Keyboard Button on iPhone.
    private var rowTop: CGFloat { Self.topSpace + (showsHideKeyboardButton ? Self.hideKeyboardButtonHeight : 0) }
    private var rowTopConstraints: [NSLayoutConstraint] = []
    private var rowCenterConstraints: [NSLayoutConstraint] = []

    /// A dictation started: an earlier message does not carry past it, and the Options Row closes.
    func dictationStarted() {
        messageTask?.cancel()
        flashText = nil
        actionNotice = nil
        showsUndo = false
        optionsRowShown = false
        updateVisibility()
    }

    private let hideKeyboardButton = HideKeyboardButton()
    /// The Options Button, which is the Back Button while the Options Row shows.
    private let optionsButton = BarButton()
    /// The Options Row, in place of the Suggestions while shown.
    private let optionsRow = UIStackView()
    private var optionsRowButtons: [BarButton] = []
    private var optionDividers: [UIView] = []
    /// The Options Row shows in place of the Suggestions.
    private var optionsRowShown = false {
        didSet {
            guard optionsRowShown != oldValue else { return }
            optionsButton.setIcon(optionsRowShown ? KeyboardAppearance.icon(.back).image(size: Self.iconSize) : KeyboardAppearance.icon(.options).image(size: Self.optionsIconSize))
            optionsButton.accessibilityLabel = optionsRowShown ? "Back" : "Options"
            updateVisibility()
            updateColors()
        }
    }
    /// The press on the Options Button that is under way showed the Options Row, so lifting keeps it.
    private var pressOpened = false
    /// The Options Button.
    private let leading = UIStackView()
    private let slots = UIStackView()
    private var buttons: [UIButton] = []
    private var dividers: [UIView] = []
    private var equalSlotWidths: [NSLayoutConstraint] = []
    private var shortcutWidths: [NSLayoutConstraint] = []
    private var showingShortcut = false
    private var announcedShortcut: String?
    private let message = UILabel()
    private var flashText: String?
    /// Actionable two-line notice with a trailing pill button (such as Allow Paste › Settings).
    var actionNotice: KeyboardClipboardNotice? {
        didSet {
            guard actionNotice != oldValue else { return }
            actionNoticeTitle.text = actionNotice?.title
            actionNoticeDetail.text = actionNotice?.detail
            if let title = actionNotice?.buttonTitle {
                var config = actionNoticeButton.configuration ?? .plain()
                config.title = title
                actionNoticeButton.configuration = config
            }
            updateVisibility()
            updateColors()
        }
    }
    /// Centered "Undo dictation" pill offered briefly after inserting a dictation.
    var showsUndo = false {
        didSet {
            guard showsUndo != oldValue else { return }
            updateVisibility()
        }
    }
    /// Empty-field clipboard / one-time-code buttons ("Paste" and/or "Code from Messages").
    var clipboardOffer: KeyboardClipboardOffer? {
        didSet {
            guard clipboardOffer != oldValue else { return }
            updateClipboardControls()
            updateVisibility()
        }
    }
    /// What last stopped Talk, shown in place of the suggestions until a dictation starts; a flashed
    /// message takes its place for a moment.
    var notice: String? {
        didSet {
            guard notice != oldValue else { return }
            updateVisibility()
        }
    }
    private var messageTask: Task<Void, Never>?
    private let middleBand = UILayoutGuide()
    private let undoButton = UIButton(type: .custom)
    private let clipboardRow = UIStackView()
    private let pasteButton = UIButton(type: .custom)
    private let codeButton = UIButton(type: .custom)
    private let actionNoticeRow = UIStackView()
    private let actionNoticeTitle = UILabel()
    private let actionNoticeDetail = UILabel()
    private let actionNoticeButton = UIButton(type: .custom)
    private let trailing: TalkButtonDrawingView
    private let talkButton: TalkButton

    /// Draws the Talk Button purely with UIKit from `state`; the bar lays its own button over it for touches.
    init(state: DictationButtonState) {
        trailing = TalkButtonDrawingView(state: state)
        talkButton = TalkButton(state: state)
        super.init(frame: .zero)
        // The drawing takes no touches and VoiceOver reads the button over it.
        trailing.isUserInteractionEnabled = false
        trailing.accessibilityElementsHidden = true
        hideKeyboardButton.onActivate = { [weak self] in self?.hide() }
        // A swipe down anywhere on the bar hides the keyboard, as the Hide Keyboard Button shows.
        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped))
        swipe.direction = .down
        swipe.delegate = self
        // Taps on the suggestions and Cancel land at once, not after the swipe gives up.
        swipe.delaysTouchesEnded = false
        addGestureRecognizer(swipe)
        optionsButton.setIcon(KeyboardAppearance.icon(.options).image(size: Self.optionsIconSize))
        optionsButton.accessibilityLabel = "Options"
        // The Options Row shows as the finger lands; sliding to one of its buttons and lifting opens its Options Screen.
        optionsButton.addAction(UIAction { [weak self] _ in self?.optionsDown() }, for: .touchDown)
        optionsButton.addTarget(self, action: #selector(optionsMoved(_:event:)), for: [.touchDragInside, .touchDragOutside])
        optionsButton.addTarget(self, action: #selector(optionsUp(_:event:)), for: [.touchUpInside, .touchUpOutside])
        optionsButton.addAction(UIAction { [weak self] _ in self?.highlightOption(at: nil) }, for: .touchCancel)
        // VoiceOver may activate it without a touch landing, so it toggles the Options Row directly.
        optionsButton.onAccessibilityActivate = { [weak self] in
            guard let self else { return }
            if optionsRowShown {
                optionsRowShown = false
                UIAccessibility.post(notification: .layoutChanged, argument: optionsButton)
            } else {
                optionsDown()
            }
        }
        for page in Self.optionsOrder {
            let button = BarButton()
            button.setIcon(page.icon.image(filled: true, size: Self.iconSize))
            button.accessibilityLabel = page.title
            button.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
            button.addAction(UIAction { [weak self] _ in self?.open(page) }, for: .touchUpInside)
            optionsRowButtons.append(button)
        }
        optionDividers = Self.arrangeSlots(optionsRowButtons, in: optionsRow)
        talkButton.addAction(UIAction { [weak self] _ in self?.onTalkDown?() }, for: .touchDown)
        talkButton.addAction(UIAction { [weak self] _ in self?.onTalkUp?(true) }, for: .touchUpInside)
        talkButton.addAction(UIAction { [weak self] _ in self?.onTalkUp?(false) }, for: [.touchUpOutside, .touchCancel])
        optionsButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        // Talk stays quiet while its tap does nothing.
        talkButton.addAction(UIAction { [weak self] _ in
            guard let self, self.talkButton.acts else { return }
            self.onPress?()
        }, for: .touchDown)
        leading.axis = .horizontal
        leading.alignment = .center
        leading.addArrangedSubview(optionsButton)
        for index in 0..<3 {
            let button = UIButton(type: .custom)
            button.titleLabel?.font = Self.suggestionFont
            button.titleLabel?.lineBreakMode = .byTruncatingTail
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.7
            button.addAction(UIAction { [weak self] _ in self?.onSuggestion?(index) }, for: .touchUpInside)
            buttons.append(button)
        }
        dividers = Self.arrangeSlots(buttons, in: slots, equalWidths: false)
        equalSlotWidths = buttons.dropFirst().map { $0.widthAnchor.constraint(equalTo: buttons[0].widthAnchor) }
        NSLayoutConstraint.activate(equalSlotWidths)
        // Keep the quoted phrase compact and leave the rest of the band for the expansion.
        shortcutWidths = [
            buttons[0].widthAnchor.constraint(equalToConstant: 0).withPriority(.init(999)),
            buttons[0].widthAnchor.constraint(lessThanOrEqualTo: slots.widthAnchor, multiplier: 0.4)
        ]
        // Up to two lines, such as why Talk cannot dictate. It follows the text size up to what the
        // row holds, and shrinks a long message rather than cut it.
        message.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: KeyboardAppearance.size(.messageFont)), maximumPointSize: 19)
        message.adjustsFontForContentSizeCategory = true
        message.numberOfLines = 2
        message.lineBreakMode = .byTruncatingTail
        message.textAlignment = .center
        message.adjustsFontSizeToFitWidth = true
        message.minimumScaleFactor = 0.6
        message.isAccessibilityElement = true
        message.accessibilityTraits = .staticText

        var undoConfig = UIButton.Configuration.plain()
        undoConfig.image = UIImage(
            systemName: "arrow.uturn.backward",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        )
        undoConfig.imagePadding = 6
        undoConfig.title = "Undo dictation"
        undoConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .systemFont(ofSize: 14.5, weight: .medium)
            return attributes
        }
        undoConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 13, bottom: 0, trailing: 13)
        undoConfig.cornerStyle = .capsule
        undoButton.configuration = undoConfig
        undoButton.accessibilityLabel = "Undo dictation"
        undoButton.accessibilityHint = "Removes the dictation just inserted"
        undoButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        undoButton.addAction(UIAction { [weak self] _ in self?.onUndoDictation?() }, for: .touchUpInside)

        var pasteConfig = UIButton.Configuration.plain()
        pasteConfig.image = UIImage(
            systemName: "doc.on.clipboard",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        )
        pasteConfig.imagePadding = 5
        pasteConfig.title = "Paste"
        pasteConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .systemFont(ofSize: 15, weight: .medium)
            return attributes
        }
        pasteConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        pasteConfig.cornerStyle = .capsule
        pasteButton.configuration = pasteConfig
        pasteButton.accessibilityLabel = "Paste"
        pasteButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        pasteButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        pasteButton.addAction(UIAction { [weak self] _ in self?.onPaste?() }, for: .touchUpInside)

        var codeConfig = UIButton.Configuration.plain()
        codeConfig.image = UIImage(
            systemName: "keyboard",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        )
        codeConfig.imagePadding = 6
        codeConfig.title = "Code from Messages"
        codeConfig.titleLineBreakMode = .byTruncatingTail
        codeConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .systemFont(ofSize: 14, weight: .medium)
            return attributes
        }
        codeConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        codeConfig.cornerStyle = .capsule
        codeButton.configuration = codeConfig
        codeButton.accessibilityLabel = "Code from Messages"
        codeButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        codeButton.addTarget(self, action: #selector(codeNextTapped), for: .touchUpInside)
        codeButton.addTarget(self, action: #selector(codeListTouch(_:with:)), for: .allTouchEvents)

        clipboardRow.axis = .horizontal
        clipboardRow.alignment = .center
        clipboardRow.spacing = KeyboardAppearance.size(.pillGap)
        clipboardRow.addArrangedSubview(pasteButton)
        clipboardRow.addArrangedSubview(codeButton)

        actionNoticeTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        actionNoticeTitle.lineBreakMode = .byTruncatingTail
        actionNoticeTitle.adjustsFontSizeToFitWidth = true
        actionNoticeTitle.minimumScaleFactor = 0.75
        actionNoticeDetail.font = .systemFont(ofSize: 11.5, weight: .regular)
        actionNoticeDetail.lineBreakMode = .byTruncatingTail
        actionNoticeDetail.adjustsFontSizeToFitWidth = true
        actionNoticeDetail.minimumScaleFactor = 0.75
        let noticeLines = UIStackView(arrangedSubviews: [actionNoticeTitle, actionNoticeDetail])
        noticeLines.axis = .vertical
        noticeLines.alignment = .leading
        noticeLines.spacing = 1
        noticeLines.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var noticeBtnConfig = UIButton.Configuration.plain()
        noticeBtnConfig.title = "Settings"
        noticeBtnConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .systemFont(ofSize: 13, weight: .semibold)
            return attributes
        }
        noticeBtnConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        noticeBtnConfig.cornerStyle = .capsule
        actionNoticeButton.configuration = noticeBtnConfig
        actionNoticeButton.setContentHuggingPriority(.required, for: .horizontal)
        actionNoticeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionNoticeButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        actionNoticeButton.addAction(UIAction { [weak self] _ in self?.onNoticeAction?() }, for: .touchUpInside)

        actionNoticeRow.axis = .horizontal
        actionNoticeRow.alignment = .center
        actionNoticeRow.spacing = 8
        actionNoticeRow.addArrangedSubview(noticeLines)
        actionNoticeRow.addArrangedSubview(actionNoticeButton)

        addLayoutGuide(middleBand)
        for view in [hideKeyboardButton, leading, slots, optionsRow, message, actionNoticeRow, undoButton, clipboardRow, trailing, talkButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let edge = edgeInset, height = Self.controlHeight, pillHeight = KeyboardAppearance.size(.pillHeight)
        let rowTop = self.rowTop, center = rowTop + Self.rowHeight / 2
        let leadingEdge = leading.leadingAnchor.constraint(equalTo: leadingAnchor, constant: edge)
        let trailingEdge = trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -edge)
        let talkWidth = talkButton.widthAnchor.constraint(equalToConstant: Self.talkSize + edge)
        (self.leadingEdge, self.trailingEdge, self.talkWidth) = (leadingEdge, trailingEdge, talkWidth)
        rowTopConstraints = [
            trailing.topAnchor.constraint(equalTo: topAnchor, constant: rowTop),
            talkButton.topAnchor.constraint(equalTo: topAnchor, constant: rowTop)
        ]
        rowCenterConstraints = [leading, slots, optionsRow, message, actionNoticeRow, undoButton, clipboardRow].map {
            $0.centerYAnchor.constraint(equalTo: topAnchor, constant: center)
        }
        NSLayoutConstraint.activate(rowTopConstraints + rowCenterConstraints + [leadingEdge, trailingEdge, talkWidth] + [
            middleBand.leadingAnchor.constraint(equalTo: leading.trailingAnchor),
            middleBand.trailingAnchor.constraint(equalTo: talkButton.leadingAnchor),
            middleBand.topAnchor.constraint(equalTo: topAnchor),
            middleBand.bottomAnchor.constraint(equalTo: bottomAnchor),
            hideKeyboardButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            hideKeyboardButton.topAnchor.constraint(equalTo: topAnchor, constant: Self.topSpace),
            hideKeyboardButton.heightAnchor.constraint(equalToConstant: Self.hideKeyboardButtonHeight),
            hideKeyboardButton.widthAnchor.constraint(equalToConstant: 120),
            // Below required, so the stack can collapse whichever of these is hidden.
            // Circles the size of Talk, so the row's buttons share one shape.
            optionsButton.widthAnchor.constraint(equalToConstant: Self.talkSize).withPriority(.init(999)),
            optionsButton.heightAnchor.constraint(equalToConstant: Self.talkSize),
            trailing.bottomAnchor.constraint(equalTo: bottomAnchor),
            trailing.widthAnchor.constraint(equalToConstant: Self.talkSize),
            // Talk fills its row's height and reaches the screen's edge, so a tap just below or
            // beside the button still lands on it.
            talkButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            talkButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            slots.leadingAnchor.constraint(equalTo: middleBand.leadingAnchor, constant: 2),
            slots.trailingAnchor.constraint(equalTo: middleBand.trailingAnchor, constant: -4),
            slots.heightAnchor.constraint(equalToConstant: height),
            optionsRow.leadingAnchor.constraint(equalTo: slots.leadingAnchor),
            optionsRow.trailingAnchor.constraint(equalTo: slots.trailingAnchor),
            optionsRow.heightAnchor.constraint(equalTo: slots.heightAnchor),
            message.leadingAnchor.constraint(equalTo: middleBand.leadingAnchor, constant: 4),
            message.trailingAnchor.constraint(equalTo: middleBand.trailingAnchor, constant: -8),
            message.heightAnchor.constraint(lessThanOrEqualToConstant: Self.rowHeight - 4),
            actionNoticeRow.leadingAnchor.constraint(equalTo: middleBand.leadingAnchor, constant: 6),
            actionNoticeRow.trailingAnchor.constraint(equalTo: middleBand.trailingAnchor, constant: -6),
            actionNoticeRow.heightAnchor.constraint(lessThanOrEqualToConstant: Self.rowHeight - 4),
            actionNoticeButton.heightAnchor.constraint(equalToConstant: 32),
            undoButton.centerXAnchor.constraint(equalTo: middleBand.centerXAnchor),
            undoButton.leadingAnchor.constraint(greaterThanOrEqualTo: middleBand.leadingAnchor, constant: 4),
            undoButton.trailingAnchor.constraint(lessThanOrEqualTo: middleBand.trailingAnchor, constant: -4),
            undoButton.heightAnchor.constraint(equalToConstant: pillHeight),
            clipboardRow.centerXAnchor.constraint(equalTo: middleBand.centerXAnchor),
            clipboardRow.leadingAnchor.constraint(greaterThanOrEqualTo: middleBand.leadingAnchor, constant: 4),
            clipboardRow.trailingAnchor.constraint(lessThanOrEqualTo: middleBand.trailingAnchor, constant: -4),
            clipboardRow.heightAnchor.constraint(equalToConstant: pillHeight),
            pasteButton.heightAnchor.constraint(equalToConstant: pillHeight),
            codeButton.heightAnchor.constraint(equalToConstant: pillHeight)
        ])
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (bar: KeyboardBarView, _: UITraitCollection) in
            bar.updateColors()
        }
        show([])
        updateVisibility()
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The Suggestions and Options Row share the same button widths, corners and hairlines.
    private static func arrangeSlots(_ buttons: [UIButton], in row: UIStackView, equalWidths: Bool = true) -> [UIView] {
        row.axis = .horizontal
        row.alignment = .center
        var dividers: [UIView] = []
        for (index, button) in buttons.enumerated() {
            if index > 0 {
                let divider = UIView()
                divider.isUserInteractionEnabled = false
                row.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalToConstant: 1 / UITraitCollection.current.displayScale).isActive = true
                divider.heightAnchor.constraint(equalToConstant: 24).isActive = true
                dividers.append(divider)
            }
            button.layer.cornerRadius = KeyboardAppearance.size(.slotCornerRadius)
            button.layer.cornerCurve = .continuous
            row.addArrangedSubview(button)
            button.heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true
            if equalWidths && index > 0 { button.widthAnchor.constraint(equalTo: buttons[0].widthAnchor).isActive = true }
        }
        return dividers
    }

    /// The bar's buttons click with the keys.
    var enableInputClicksWhenVisible: Bool { true }

    // The sizes, colors, icons and order below are the Keyboard look's (`KeyboardAppearance`).

    /// The row, with the Hide Keyboard Button above it on iPhone.
    nonisolated static func height(hideKeyboardButton: Bool) -> CGFloat { topSpace + (hideKeyboardButton ? hideKeyboardButtonHeight : 0) + rowHeight }
    var height: CGFloat { Self.height(hideKeyboardButton: showsHideKeyboardButton) }
    /// The row. Built in, 52 points: a little taller than Apple's 44-point suggestion bar, for
    /// TalkMate's large round buttons.
    nonisolated static let rowHeight = KeyboardAppearance.size(.barHeight)
    /// The iPhone's Hide Keyboard Button, above the row.
    nonisolated static let hideKeyboardButtonHeight = KeyboardAppearance.size(.hideButtonHeight)
    /// The Suggestions and the Options Row.
    nonisolated static let controlHeight = KeyboardAppearance.size(.controlHeight)
    /// The Talk Button, Options Button, emoji Back Button and the Dictation Screen's round buttons.
    nonisolated static let talkSize = KeyboardAppearance.size(.roundButtonSize)
    /// TalkMate's ink-and-cream accent in pure UIKit so cold keyboard launch never loads SwiftUI.
    static func accentColor(dark: Bool) -> UIColor {
        KeyboardAppearance.color(.accent, dark: dark)
    }
    static func onAccentColor(dark: Bool) -> UIColor {
        accentColor(dark: !dark)
    }
    /// The fill of the round buttons other than Talk, such as an Options Screen's Cancel and the
    /// Dictation Screen's Cancel: the keys' own color, and their pressed color. The Keyboard Bar's
    /// own buttons are bare, and take only the pressed color.
    static func quietFill(dark: Bool) -> (rest: UIColor, pressed: UIColor) {
        let palette = KeyPalette(traits: UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
        return (palette.key, palette.pressed)
    }
    /// The icons on the bar's buttons.
    nonisolated static let iconSize = KeyboardAppearance.size(.iconSize)
    /// The Talk Button's microphone, a little smaller to sit well in its circle.
    nonisolated static let talkIconSize = KeyboardAppearance.size(.talkIconSize)
    /// The Options Button's icon, bare: drawn larger, so the built-in four squares weigh as much as
    /// the Talk Button's circle at the other end. They fill about half the circle's width.
    nonisolated static let optionsIconSize = KeyboardAppearance.size(.optionsIconSize)
    /// iOS 27 sometimes draws an empty strip above third-party keyboards and sometimes not, so
    /// there the bar's content sits near its top with just enough space above for when it is missing.
    nonisolated static var topSpace: CGFloat {
        if #available(iOS 27, *) { 8 } else { 0 }
    }

    /// The Options Row's pages, from the leading end: the Keyboard look's order, which always
    /// holds exactly these three.
    private static let optionsOrder: [OptionsScreenModel.Page] = KeyboardAppearance.look.optionsRow.compactMap { button in
        switch button {
        case .recentDictations: return .history
        case .shortcuts: return .shortcuts
        case .clipboard: return .clipboard
        default: return nil
        }
    }
    private static let suggestionFont = UIFont.systemFont(ofSize: KeyboardAppearance.size(.suggestionFont))
    private static let emojiSuggestionFont = UIFont.systemFont(ofSize: KeyboardAppearance.size(.suggestionEmojiFont))

    private static let revertIcon = UIImage(
        systemName: "arrow.uturn.backward",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
    )

    /// Up to three suggestions. A typed word appears in quotes; a pending autocorrection or
    /// retroactive revert pill is highlighted; an emoji uses a larger font.
    func show(_ suggestions: [Suggestion]) {
        let shortcut = suggestions.last?.kind == .shortcut
        if showingShortcut != shortcut {
            showingShortcut = shortcut
            NSLayoutConstraint.deactivate(shortcut ? equalSlotWidths : shortcutWidths)
            buttons[2].isHidden = shortcut
            NSLayoutConstraint.activate(shortcut ? shortcutWidths : equalSlotWidths)
        }
        for (index, button) in buttons.enumerated() {
            let suggestion = index < suggestions.count ? suggestions[index] : nil
            let isRevert = suggestion?.kind == .revert
            let isEmoji = suggestion?.kind == .emoji
            let title = suggestion.map {
                switch $0.kind {
                case .typed: "“\($0.title)”"
                case .revert: " \($0.title)"
                case .correction, .normal, .emoji: $0.title
                case .shortcut: $0.title.replacingOccurrences(of: "\n", with: " ")
                }
            }
            button.titleLabel?.font = isEmoji ? Self.emojiSuggestionFont : Self.suggestionFont
            button.titleLabel?.adjustsFontSizeToFitWidth = !shortcut
            button.setTitle(title, for: .normal)
            button.setImage(isRevert ? Self.revertIcon : nil, for: .normal)
            button.isEnabled = suggestion != nil
            button.accessibilityLabel = suggestion.map {
                switch $0.kind {
                case .typed: "Keep \($0.title)"
                case .correction: "\($0.title), autocorrection"
                case .revert: "Undo, restore \($0.title)"
                case .normal, .shortcut: $0.title
                case .emoji: $0.accessibilityLabel ?? $0.title
                }
            }
            button.tag = (suggestion?.kind == .correction || suggestion?.kind == .shortcut || isRevert) ? 1 : 0
        }
        if shortcut {
            shortcutWidths[0].constant = buttons[0].intrinsicContentSize.width + 16
        }
        // Keep the divider widths, even when only two slots are shown.
        for (index, divider) in dividers.enumerated() { divider.alpha = !shortcut && suggestions.count > index + 1 ? 1 : 0 }
        updateVisibility()
        updateColors()
        let announcement = shortcut ? suggestions.last?.title : nil
        if let announcement, announcement != announcedShortcut, !slots.isHidden, UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: announcement)
        }
        announcedShortcut = announcement
    }

    /// A short message in place of the suggestions, such as "Still transcribing. Try again in a moment.".
    func flash(_ text: String, seconds: Double = 2.5) {
        messageTask?.cancel()
        flashText = text
        optionsRowShown = false
        UIAccessibility.post(notification: .announcement, argument: text)
        updateVisibility()
        messageTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.flashText = nil
            self?.updateVisibility()
        }
    }

    /// A touch between the controls goes to the one in line with it across the row's center.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        var hit = super.hitTest(point, with: event)
        if hit === self {
            hit = super.hitTest(CGPoint(x: max(point.x, leading.frame.minX), y: rowTop + Self.rowHeight / 2), with: event)
        }
        // A gap between the Options Row's buttons goes to the nearest one.
        guard hit === optionsRow, let index = nearestOption(to: point) else { return hit }
        return optionsRowButtons[index]
    }

    /// Tapping or lifting a slide on a divider selects the closer button.
    private func nearestOption(to point: CGPoint) -> Int? {
        let x = optionsRow.convert(point, from: self).x
        return optionsRowButtons.indices.min { abs(optionsRowButtons[$0].center.x - x) < abs(optionsRowButtons[$1].center.x - x) }
    }

    @objc private func swiped() { hide() }

    /// A finger landed on the Options Button: the Options Row shows if it was hidden.
    private func optionsDown() {
        pressOpened = !optionsRowShown
        guard pressOpened else { return }
        // The Options Row takes the message's place.
        messageTask?.cancel()
        flashText = nil
        actionNotice = nil
        optionsRowShown = true
        UIAccessibility.post(notification: .layoutChanged, argument: optionsRowButtons.first)
    }

    /// The finger slid while holding the Options Button: the Options Row button under it shows its pressed look.
    @objc private func optionsMoved(_ sender: UIControl, event: UIEvent) {
        // Options keeps its pressed look well past its edges; only the button under the finger shows it.
        if highlightOption(at: event.touches(for: sender)?.first?.location(in: self)) { optionsButton.isHighlighted = false }
    }

    /// The finger lifted from the Options Button: over an Options Row button, it opens that Options Screen.
    /// Otherwise a press that found the Options Row showing hides it.
    @objc private func optionsUp(_ sender: UIControl, event: UIEvent) {
        let point = event.touches(for: sender)?.first?.location(in: self)
        highlightOption(at: nil)
        if let index = optionIndex(at: point) {
            open(Self.optionsOrder[index])
        } else if !pressOpened {
            optionsRowShown = false
            UIAccessibility.post(notification: .layoutChanged, argument: optionsButton)
        }
    }

    /// The shown Options Row button under `point`, in the bar's coordinates.
    private func optionIndex(at point: CGPoint?) -> Int? {
        guard let point, !optionsRow.isHidden else { return nil }
        if optionsRow.frame.contains(point) { return nearestOption(to: point) }
        return optionsRowButtons.firstIndex { $0.point(inside: $0.convert(point, from: self), with: nil) }
    }

    /// Gives the Options Row button under `point` its pressed look, and returns whether there was one.
    @discardableResult
    private func highlightOption(at point: CGPoint?) -> Bool {
        let index = optionIndex(at: point)
        for (i, button) in optionsRowButtons.enumerated() { button.isHighlighted = i == index }
        return index != nil
    }

    /// Opens an Options Screen. The Suggestions are back when it closes.
    private func open(_ page: OptionsScreenModel.Page) {
        optionsRowShown = false
        onPage?(page)
    }

    /// The Dictation Screen covers the bar during a dictation, so this never hides the keyboard under one.
    private func hide() {
        guard showsHideKeyboardButton else { return }
        onHide?()
    }

    /// The swipe only runs where it can hide, so elsewhere it never swallows a tap.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer is UISwipeGestureRecognizer ? showsHideKeyboardButton : super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    /// The swipe leaves Talk, Options, and the keyboard-list Code button alone.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let view = touch.view else { return true }
        if clipboardOffer?.opensList == true, view.isDescendant(of: codeButton) { return false }
        return !view.isDescendant(of: talkButton) && !view.isDescendant(of: optionsButton)
    }

    @objc private func codeNextTapped() {
        guard clipboardOffer?.opensList == false else { return }
        onNextKeyboard?()
    }

    @objc private func codeListTouch(_ sender: UIButton, with event: UIEvent) {
        guard clipboardOffer?.opensList == true else { return }
        onKeyboardListTouch?(sender, event)
    }

    private func updateClipboardControls() {
        pasteButton.isHidden = clipboardOffer?.canPaste != true
        codeButton.isHidden = clipboardOffer?.showsCodeFromMessages != true
        codeButton.accessibilityHint = clipboardOffer?.opensList == true
            ? "Shows your keyboards: pick Apple's, where iOS offers codes from Messages and Mail"
            : "Switches to the next keyboard, where iOS offers codes from Messages and Mail"
    }

    private enum Middle {
        case options, flash, actionNotice, notice, undo, clipboard, slots, empty
    }

    private var activeMiddle: Middle {
        if optionsRowShown { return .options }
        if flashText != nil { return .flash }
        if actionNotice != nil { return .actionNotice }
        if notice != nil { return .notice }
        if showsUndo { return .undo }
        if clipboardOffer != nil { return .clipboard }
        if buttons[0].isEnabled { return .slots }
        return .empty
    }

    private func updateVisibility() {
        let active = activeMiddle
        message.text = switch active {
        case .flash: flashText
        case .notice: notice
        default: nil
        }
        optionsRow.isHidden = active != .options
        message.isHidden = active != .flash && active != .notice
        actionNoticeRow.isHidden = active != .actionNotice
        undoButton.isHidden = active != .undo
        clipboardRow.isHidden = active != .clipboard
        slots.isHidden = active != .slots
    }

    private func updateColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        let line = KeyboardAppearance.color(.divider, dark: dark)
        for divider in dividers + optionDividers { divider.backgroundColor = line }
        // Built in, Apple's gray suggestion text: (74, 74, 76) in light, (163, 163, 164) in dark.
        let suggestion = KeyboardAppearance.color(.suggestion, dark: dark)
        let pillFill = KeyboardAppearance.color(.pill, dark: dark)
        for button in buttons {
            let color = button.tag == 1 ? UIColor.label : suggestion
            button.setTitleColor(color, for: .normal)
            button.tintColor = color
            button.backgroundColor = button.tag == 1 ? pillFill : .clear
        }
        for button in [undoButton, pasteButton, codeButton] {
            var config = button.configuration ?? .plain()
            config.baseForegroundColor = .label
            config.background.backgroundColor = pillFill
            button.configuration = config
        }
        actionNoticeTitle.textColor = .label
        actionNoticeDetail.textColor = .secondaryLabel
        var noticeBtnConfig = actionNoticeButton.configuration ?? .plain()
        noticeBtnConfig.baseForegroundColor = Self.onAccentColor(dark: dark)
        noticeBtnConfig.background.backgroundColor = Self.accentColor(dark: dark)
        actionNoticeButton.configuration = noticeBtnConfig
        // The bar's buttons other than Talk are bare icons, so the Talk Button keeps the eye. Their
        // shape, in the keys' pressed color, shows only under a finger.
        let quiet = Self.quietFill(dark: dark)
        for button in optionsRowButtons + [optionsButton] { button.setFills(rest: .clear, pressed: quiet.pressed) }
        message.textColor = .label
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ priority: UILayoutPriority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}

/// An icon button that takes its pressed color the moment a finger lands, as a key does.
final class BarButton: UIButton {
    /// Replaces VoiceOver's simulated tap, for a button that acts as a finger lands.
    var onAccessibilityActivate: (() -> Void)?
    private let icon = UIImageView()
    private var rest = UIColor.clear
    private var pressed = UIColor.clear

    init() {
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityTraits = .button
        tintColor = .label
        layer.cornerRadius = KeyboardBarView.talkSize / 2
        addSubview(icon)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setIcon(_ image: UIImage?) {
        icon.image = image?.withRenderingMode(.alwaysTemplate)
        icon.sizeToFit()
        setNeedsLayout()
    }

    func setFills(rest: UIColor, pressed: UIColor) {
        self.rest = rest
        self.pressed = pressed
        backgroundColor = isHighlighted ? pressed : rest
    }

    override var isHighlighted: Bool { didSet { backgroundColor = isHighlighted ? pressed : rest } }

    override func accessibilityActivate() -> Bool {
        guard let onAccessibilityActivate else { return super.accessibilityActivate() }
        onAccessibilityActivate()
        return true
    }

    /// Keep a finger-sized target even when the button is smaller.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: min(0, (bounds.width - 44) / 2), dy: min(0, (bounds.height - 44) / 2)).contains(point)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        icon.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

/// The iPhone's Hide Keyboard Button: a short plain bar, as on a sheet, showing the bar can be swiped down.
/// A tap on it also hides the keyboard, and VoiceOver reads it as a Hide keyboard button. Its tap
/// area reaches up through the space above it, so a finger finds it easily.
private final class HideKeyboardButton: UIView {
    var onActivate: (() -> Void)?
    private let bar = CALayer()

    init() {
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityLabel = "Hide keyboard"
        accessibilityTraits = .button
        bar.cornerRadius = 1.5
        layer.addSublayer(bar)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: HideKeyboardButton, _: UITraitCollection) in
            view.updateColor()
        }
        updateColor()
    }

    private func updateColor() { bar.backgroundColor = UIColor.label.resolvedColor(with: traitCollection).withAlphaComponent(0.3).cgColor }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.inset(by: UIEdgeInsets(top: -KeyboardBarView.topSpace, left: 0, bottom: 0, right: 0)).contains(point)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped() { onActivate?() }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Placed at once: a layer would otherwise glide to its place.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bar.frame = CGRect(x: bounds.midX - 18, y: bounds.midY - 1.5, width: 36, height: 3)
        CATransaction.commit()
    }

    override func accessibilityActivate() -> Bool {
        onActivate?()
        return true
    }
}

/// Pure UIKit drawing for the Talk Button at the end of the Keyboard Bar: TalkMate's solid accent
/// circle with the microphone icon and non-animated press shading.
@MainActor
private final class TalkButtonDrawingView: UIView {
    private let state: DictationButtonState
    private let circle = UIView()
    private let icon = UIImageView()
    private let pressedShade = UIView()

    init(state: DictationButtonState) {
        self.state = state
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        circle.isUserInteractionEnabled = false
        pressedShade.isUserInteractionEnabled = false
        icon.image = KeyboardAppearance.icon(.talk).image(filled: true, size: KeyboardBarView.talkIconSize)
        icon.sizeToFit()
        icon.isUserInteractionEnabled = false
        addSubview(circle)
        circle.addSubview(icon)
        circle.addSubview(pressedShade)
        state.onChange = { [weak self] in self?.update() }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: TalkButtonDrawingView, _: UITraitCollection) in
            view.update()
        }
        update()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = KeyboardBarView.talkSize
        circle.frame = CGRect(x: (bounds.width - size) / 2, y: (bounds.height - size) / 2, width: size, height: size)
        circle.layer.cornerRadius = size / 2
        pressedShade.frame = circle.bounds
        pressedShade.layer.cornerRadius = size / 2
        icon.center = CGPoint(x: circle.bounds.midX, y: circle.bounds.midY)
    }

    private func update() {
        let dark = traitCollection.userInterfaceStyle == .dark
        circle.backgroundColor = KeyboardBarView.accentColor(dark: dark)
        circle.alpha = state.mode == .ready ? 1 : 0.7
        icon.isHidden = false
        icon.tintColor = KeyboardBarView.onAccentColor(dark: dark)
        pressedShade.backgroundColor = dark ? .black : .white
        pressedShade.alpha = state.pressed ? 0.3 : 0
    }
}

/// The button over Talk's drawing. UIKit's own button, so Talk shows its pressed look the moment a
/// finger lands; `state` carries that to the drawing under it. While a tap does nothing, it shows no
/// pressed look.
private final class TalkButton: UIButton {
    private let talk: DictationButtonState

    init(state: DictationButtonState) {
        talk = state
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Whether a tap does anything now.
    var acts: Bool { talk.talkActs }

    override var isHighlighted: Bool {
        didSet {
            let pressed = isHighlighted && acts
            if talk.pressed != pressed { talk.pressed = pressed }
        }
    }
    override var accessibilityLabel: String? {
        get { talk.talkLabel }
        set {}
    }
    override var accessibilityHint: String? {
        get { talk.phase == nil && talk.mode == .ready ? "Hold to talk while holding" : nil }
        set {}
    }
}

/// The waveform on the Dictation Screen, in the text color: the desktop Dictation Capsule's ten bars
/// (`src/components/ui/AudioWaveform.tsx`), 30% larger, each an under-damped spring chasing the
/// voice with a ripple from the center, so they overshoot and settle. They rest as dots: still and
/// dim while the microphone starts, and pulsing slowly while TalkMate processes. Drawn with Core Graphics
/// on a display link that sleeps once the bars settle: SwiftUI drawing sometimes stopped reaching
/// the screen after the keyboard had been in the background.
final class WaveformView: UIView {
    enum Mode { case idle, listening, processing }
    var mode = Mode.idle {
        didSet {
            guard mode != oldValue else { return }
            target = 0
            wake()
            setNeedsDisplay()
        }
    }

    /// Each bar's share of the voice: the desktop's flat-topped envelope.
    private static let shape: [CGFloat] = [0.77, 0.87, 0.93, 0.98, 1, 1, 0.98, 0.93, 0.87, 0.77]
    private static let barWidth: CGFloat = 4.5
    private static let gap: CGFloat = 2.8
    private static let maxHeight: CGFloat = 32
    /// Where the bars rest, as dots.
    private static let rest: CGFloat = barWidth
    private static let stiffness: CGFloat = 180
    private static let damping: CGFloat = 12 // under-damped: bars overshoot and settle
    /// How strongly the dots show: dim while starting, pulsing while processing.
    private var pulse: CGFloat = 1
    /// The latest microphone level while listening, 0...1.
    private var target: CGFloat = 0
    /// Each bar's spring: its height, and its velocity.
    private var heights = [CGFloat](repeating: rest, count: shape.count)
    private var velocities = [CGFloat](repeating: 0, count: shape.count)
    private var last: CFTimeInterval?
    private var link: CADisplayLink?

    init() {
        super.init(frame: .zero)
        isOpaque = false
        contentMode = .redraw
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        // The bars take the text color, which changes with light and dark.
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: WaveformView, _: UITraitCollection) in
            view.setNeedsDisplay()
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: CGSize {
        CGSize(width: CGFloat(Self.shape.count) * (Self.barWidth + Self.gap) - Self.gap, height: Self.maxHeight)
    }

    /// The keyboard polls the level a few times a second; the springs smooth between readings.
    func push(_ input: Float) {
        guard mode == .listening else { return }
        target = CGFloat(max(0, min(1, input)))
        wake()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { sleep() } else { wake(); setNeedsDisplay() }
    }

    /// The link retains this view until invalidated, which sleeping or leaving the window does.
    private func wake() {
        guard link == nil, window != nil else { return }
        last = nil
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func sleep() {
        link?.invalidate()
        link = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        let elapsed = CGFloat(last.map { min(0.05, link.timestamp - $0) } ?? 0)
        last = link.timestamp
        let time = CGFloat(link.timestamp)
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        // Square-root response lifts typical speech toward the peak; faint noise stays at rest.
        let voice = mode == .listening && target > 0.03 ? target.squareRoot() : 0
        let center = CGFloat(Self.shape.count - 1) / 2
        var settled = true
        for index in heights.indices {
            let bar = CGFloat(index)
            let goal: CGFloat
            switch mode {
            case .idle: goal = Self.rest
            case .listening:
                let ripple = reduceMotion ? 1 : 0.72 + 0.28 * sin(time * 7 - abs(bar - center) * 0.8)
                goal = Self.rest + voice * (Self.maxHeight - Self.rest) * Self.shape[index] * ripple
            case .processing: goal = Self.rest
            }
            if reduceMotion {
                // No bounce or ripple: bars track the goal directly.
                heights[index] = goal
                velocities[index] = 0
            } else {
                velocities[index] += (Self.stiffness * (goal - heights[index]) - Self.damping * velocities[index]) * elapsed
                heights[index] += velocities[index] * elapsed
            }
            if abs(goal - heights[index]) > 0.01 || abs(velocities[index]) > 0.05 { settled = false }
        }
        // While processing, the dots pulse, dim, about once every two seconds.
        pulse = mode == .processing && !reduceMotion ? 0.3 + 0.25 * (1 + sin(time * 3)) : 1
        setNeedsDisplay()
        // Ripples and the processing pulse move on their own; otherwise the link sleeps until the
        // next reading or mode change.
        let moving = !reduceMotion && (mode == .processing || voice > 0)
        if settled, !moving { sleep() }
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let strength: CGFloat = mode == .idle ? 0.35 : mode == .processing ? pulse : 1
        context.setFillColor(UIColor.label.resolvedColor(with: traitCollection).withAlphaComponent(strength).cgColor)
        let size = intrinsicContentSize
        var x = (bounds.width - size.width) / 2
        for height in heights {
            // The springs overshoot; the bars stop at the view's height.
            let bar = min(Self.maxHeight, max(Self.barWidth, height))
            context.addPath(UIBezierPath(roundedRect: CGRect(x: x, y: (bounds.height - bar) / 2, width: Self.barWidth, height: bar),
                                         cornerRadius: Self.barWidth / 2).cgPath)
            x += Self.barWidth + Self.gap
        }
        context.fillPath()
    }
}

// MARK: Dictation Screen

/// The Dictation Screen: while a dictation is active it takes the whole keyboard, at the keyboard's
/// height, in place of the keys and the Keyboard Bar. The Cancel Button sits top left in every
/// state. Top right, one round button follows the dictation: a spinner while the microphone starts
/// and while the text is processed, the Done Button while listening, Talk to try again after
/// a message, Retry to transcribe the same recording again after the speech model failed on it,
/// or Open, which opens TalkMate at a setup step. While listening in a field whose Return key
/// sends, the Send Button sits beside the Done Button. In the middle the waveform's ten dots,
/// and two lines under them: what is happening, then a detail. The globe sits bottom left where
/// iOS shows none.
///
/// Its top buttons sit on the bar's row, the Done Button exactly over the Talk Button, which stays
/// under the screen: a finger holding Talk keeps its touch, so holding still dictates until it lifts.
@MainActor
final class DictationScreenView: UIView {
    /// What the top right button does now.
    /// `retry` is Talk, which records again; `replay` is Retry, which transcribes the same recording again.
    enum Action: Equatable { case spinner, done, retry, replay, open }
    struct Content: Equatable {
        var action: Action
        var waveform: WaveformView.Mode
        var title: String
        var detail: String?
        /// A state on its way, such as Starting…, reads dimmer than a result or a message.
        var dim = false
        /// Shows the Send Button beside the Done Button.
        var send = false

        /// `message`, written "What happened - What to do", as its two lines.
        init(action: Action, waveform: WaveformView.Mode = .idle, message: String, dim: Bool = false) {
            let parts = message.components(separatedBy: " - ")
            self.action = action
            self.waveform = waveform
            title = parts[0]
            detail = parts.count > 1 ? parts.dropFirst().joined(separator: " - ") : nil
            self.dim = dim
        }

        init(action: Action, waveform: WaveformView.Mode, title: String, detail: String?, dim: Bool = false) {
            self.action = action
            self.waveform = waveform
            self.title = title
            self.detail = detail
            self.dim = dim
        }
    }

    var onCancel: (() -> Void)?
    /// The top right button, while it is Done, Talk, Retry or Open.
    var onAction: (() -> Void)?
    /// The Send Button: stop the dictation, insert the text and press Return.
    var onSend: (() -> Void)?
    /// A finger landed on one of its buttons: the keys' click and haptic.
    var onPress: (() -> Void)?
    /// The globe, which the keyboard wires to iOS's keyboard list.
    let globe = UIButton(type: .system)
    /// The bar's `edgeInset`, so the top buttons sit where the bar's do.
    var edgeInset = KeyboardMetrics.phone.edgeInset {
        didSet {
            for constraint in leadingEdges { constraint.constant = edgeInset }
            trailingEdge?.constant = -edgeInset
        }
    }
    private var leadingEdges: [NSLayoutConstraint] = []
    private var trailingEdge: NSLayoutConstraint?
    /// Where the bar's row is centered, from the top, so the top buttons line up with it.
    var rowCenter: CGFloat = 0 { didSet { for constraint in rowConstraints { constraint.constant = rowCenter } } }

    var content: Content? {
        didSet {
            guard content != oldValue else { return }
            guard let content else {
                spinner.stopAnimating()
                waveform.mode = .idle
                return
            }
            show(content, announce: content.title != oldValue?.title || content.detail != oldValue?.detail)
        }
    }

    private let cancelButton = BarButton()
    private let actionButton = BarButton()
    private let sendButton = BarButton()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let waveform = WaveformView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private var rowConstraints: [NSLayoutConstraint] = []

    init() {
        super.init(frame: .zero)
        cancelButton.setIcon(KeyboardAppearance.icon(.cancel).image(filled: true, size: KeyboardBarView.iconSize))
        cancelButton.accessibilityLabel = "Cancel"
        // Acts as the finger lifts, even slid off: a cancel cannot be undone, and this way it is never half-done.
        cancelButton.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: [.touchUpInside, .touchUpOutside])
        actionButton.addAction(UIAction { [weak self] _ in
            guard self?.content?.action != .spinner else { return }
            self?.onAction?()
        }, for: .touchUpInside)
        for button in [cancelButton, actionButton] {
            let isCancel = button === cancelButton
            button.addAction(UIAction { [weak self] _ in
                guard isCancel || self?.content?.action != .spinner else { return }
                self?.onPress?()
            }, for: .touchDown)
        }
        // Apple's send arrow, as in Messages.
        sendButton.setIcon(UIImage(systemName: "arrow.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)))
        sendButton.accessibilityLabel = "Send"
        sendButton.isHidden = true
        sendButton.addAction(UIAction { [weak self] _ in self?.onSend?() }, for: .touchUpInside)
        sendButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        spinner.isUserInteractionEnabled = false
        spinner.hidesWhenStopped = true
        titleLabel.font = UIFontMetrics(forTextStyle: .title3).scaledFont(for: .systemFont(ofSize: KeyboardAppearance.size(.dictationTitleFont), weight: .bold), maximumPointSize: 26)
        detailLabel.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: KeyboardAppearance.size(.dictationDetailFont)), maximumPointSize: 20)
        detailLabel.textColor = .secondaryLabel
        for label in [titleLabel, detailLabel] {
            label.adjustsFontForContentSizeCategory = true
            label.textAlignment = .center
            label.numberOfLines = 2
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.7
        }
        globe.setImage(UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20)), for: .normal)
        globe.tintColor = .label
        globe.accessibilityLabel = "Next keyboard"
        let lines = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        lines.axis = .vertical
        lines.alignment = .center
        lines.spacing = 4
        for view in [cancelButton, actionButton, sendButton, spinner, waveform, lines, globe] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let size = KeyboardBarView.talkSize
        rowConstraints = [cancelButton, actionButton, sendButton].map { $0.centerYAnchor.constraint(equalTo: topAnchor, constant: rowCenter) }
        leadingEdges = [cancelButton, globe].map { $0.leadingAnchor.constraint(equalTo: leadingAnchor, constant: edgeInset) }
        let trailingEdge = actionButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -edgeInset)
        self.trailingEdge = trailingEdge
        NSLayoutConstraint.activate(rowConstraints + leadingEdges + [trailingEdge] + [
            cancelButton.widthAnchor.constraint(equalToConstant: size),
            cancelButton.heightAnchor.constraint(equalToConstant: size),
            actionButton.widthAnchor.constraint(equalToConstant: size),
            actionButton.heightAnchor.constraint(equalToConstant: size),
            sendButton.widthAnchor.constraint(equalToConstant: size),
            sendButton.heightAnchor.constraint(equalToConstant: size),
            sendButton.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -KeyboardAppearance.size(.dictationButtonGap)),
            spinner.centerXAnchor.constraint(equalTo: actionButton.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: actionButton.centerYAnchor),
            waveform.centerXAnchor.constraint(equalTo: centerXAnchor),
            waveform.bottomAnchor.constraint(equalTo: centerYAnchor, constant: -4),
            lines.topAnchor.constraint(equalTo: waveform.bottomAnchor, constant: 18),
            lines.centerXAnchor.constraint(equalTo: centerXAnchor),
            lines.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            lines.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            globe.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -6),
            globe.widthAnchor.constraint(equalToConstant: 44),
            globe.heightAnchor.constraint(equalToConstant: 44)
        ])
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (screen: DictationScreenView, _: UITraitCollection) in
            if let content = screen.content { screen.show(content, announce: false) }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The microphone level while listening, 0...1, for the waveform.
    func push(level: Float) { waveform.push(level) }

    private func show(_ content: Content, announce: Bool) {
        let dark = traitCollection.userInterfaceStyle == .dark
        let quiet = KeyboardBarView.quietFill(dark: dark)
        cancelButton.setFills(rest: quiet.rest, pressed: quiet.pressed)
        sendButton.setFills(rest: quiet.rest, pressed: quiet.pressed)
        sendButton.isHidden = !(content.action == .done && content.send)
        waveform.mode = content.waveform
        titleLabel.text = content.title
        titleLabel.textColor = content.dim ? .secondaryLabel : .label
        detailLabel.text = content.detail
        detailLabel.isHidden = content.detail == nil
        // Done, Talk, Retry and Open take Talk's accent: ink in light and cream in dark.
        let accent = KeyboardBarView.accentColor(dark: dark)
        let onAccent = KeyboardBarView.onAccentColor(dark: dark)
        switch content.action {
        case .spinner:
            actionButton.setIcon(nil)
            actionButton.setFills(rest: UIColor.label.withAlphaComponent(dark ? 0.12 : 0.07), pressed: UIColor.label.withAlphaComponent(dark ? 0.12 : 0.07))
            actionButton.accessibilityLabel = content.waveform == .processing ? "Processing dictation" : "Starting dictation"
            actionButton.accessibilityTraits = [.button, .notEnabled]
            spinner.startAnimating()
        case .done:
            actionButton.setIcon(KeyboardAppearance.icon(.done).image(filled: true, size: KeyboardBarView.iconSize))
            actionButton.tintColor = onAccent
            actionButton.setFills(rest: accent, pressed: accent.withAlphaComponent(0.7))
            actionButton.accessibilityLabel = "Done"
            actionButton.accessibilityTraits = .button
            spinner.stopAnimating()
        case .retry, .replay, .open:
            let button: KeyboardLook.Button = switch content.action { case .retry: .talk; case .replay: .retry; default: .open }
            actionButton.setIcon(KeyboardAppearance.icon(button).image(filled: true, size: KeyboardBarView.iconSize))
            actionButton.tintColor = onAccent
            actionButton.setFills(rest: accent, pressed: accent.withAlphaComponent(0.7))
            actionButton.accessibilityLabel = switch content.action { case .retry: "Talk"; case .replay: "Retry"; default: "Open TalkMate" }
            actionButton.accessibilityTraits = .button
            spinner.stopAnimating()
        }
        guard announce else { return }
        UIAccessibility.post(notification: .announcement, argument: [content.title, content.detail].compactMap(\.self).joined(separator: ". "))
    }
}

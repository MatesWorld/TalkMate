import UIKit
import TalkMateCore

/// Swipe down here to dismiss the keyboard on iPhone. On iPad, use the Hide keyboard key.
/// Tap Talk for hands-free dictation or hold it to dictate until the finger lifts.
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
    var onCancelWriting: (() -> Void)?
    var onDeselect: (() -> Void)?
    var showsDeselect = false {
        didSet { if showsDeselect != oldValue { updateVisibility() } }
    }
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
    /// The iPad has its own Hide keyboard key.
    var isPhone = true {
        didSet { if isPhone != oldValue { updateDismissal() } }
    }
    /// Talk on the left and Options on the right. The suggestions mirror with them, so words still
    /// start beside Options and emoji beside Talk.
    var leftHanded = false {
        didSet {
            guard leftHanded != oldValue else { return }
            closeOptions()
            NSLayoutConstraint.deactivate(leftHanded ? talkRight : talkLeft)
            NSLayoutConstraint.activate(leftHanded ? talkLeft : talkRight)
            slots.semanticContentAttribute = leftHanded ? .forceRightToLeft : .unspecified
            endEmojiSearch()
        }
    }
    private var talkRight: [NSLayoutConstraint] = []
    private var talkLeft: [NSLayoutConstraint] = []
    private let swipe = UISwipeGestureRecognizer()

    /// A dictation started: an earlier message does not carry past it.
    func dictationStarted() {
        closeOptions()
        messageTask?.cancel()
        flashText = nil
        actionNotice = nil
        undoState = nil
        updateVisibility()
    }

    private let optionsButton = BarButton()
    private var optionsMenu: KeyboardDropdown?
    private let slots = UIStackView()
    private var emojiStrip: InlineEmojiStrip?
    /// The three slots, from Options to Talk, and which suggestion each one shows.
    private var buttons: [UIButton] = []
    private var shown: [Int?] = [nil, nil, nil]
    private var dividers: [UIView] = []
    private var equalSlotWidths: [NSLayoutConstraint] = []
    private var shortcutWidths: [NSLayoutConstraint] = []
    private var showingShortcut = false
    private var announcedShortcut: String?
    private let message = UILabel()
    private let autoFillHint = UIStackView()
    private let autoFillLabel = UILabel()
    var showsAutoFillHint = false {
        didSet { if showsAutoFillHint != oldValue { updateVisibility() } }
    }
    private var flashText: String?
    private var isSetupHint = false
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
    /// Progress and both kinds of undo share the existing centered button.
    enum UndoState: Equatable {
        case dictation, writing, processing(String)
    }

    var undoState: UndoState? {
        didSet {
            guard undoState != oldValue else { return }
            var config = undoButton.configuration ?? .plain()
            config.showsActivityIndicator = false
            switch undoState {
            case .processing(let label):
                messageTask?.cancel()
                flashText = nil
                config.title = label
                config.showsActivityIndicator = true
                undoButton.accessibilityHint = "Cancel editing"
                UIAccessibility.post(notification: .announcement, argument: label)
            case .writing:
                config.title = "Undo"
                undoButton.accessibilityHint = "Restores the original text"
            case .dictation, nil:
                config.title = "Undo dictation"
                undoButton.accessibilityHint = "Removes the dictation just inserted"
            }
            undoButton.configuration = config
            undoButton.accessibilityLabel = config.title
            updateVisibility()
        }
    }

    var showsUndo: Bool { undoState == .dictation || undoState == .writing }
    var onWrite: ((WritingAction) -> Void)?
    var lastTranslation: String?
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
    private lazy var middleTop = middleBand.topAnchor.constraint(equalTo: topAnchor)
    var coveredTop: CGFloat {
        get { middleTop.constant }
        set { middleTop.constant = newValue }
    }
    private let undoButton = UIButton(type: .custom)
    private let deselectButton = UIButton(type: .custom)
    private let clipboardRow = UIStackView()
    private let pasteButton = UIButton(type: .custom)
    private let codeButton = UIButton(type: .custom)
    private let actionNoticeRow = UIStackView()
    private let actionNoticeTitle = UILabel()
    private let actionNoticeDetail = UILabel()
    private let actionNoticeButton = UIButton(type: .custom)
    private let talkFace = BarButton()
    private let talkButton: TalkButton

    /// Draws the Talk Button purely with UIKit from `state`; the bar lays its own button over it for touches.
    init(state: DictationButtonState) {
        talkButton = TalkButton(state: state)
        super.init(frame: .zero)
        // The drawing takes no touches and VoiceOver reads the button over it.
        talkFace.isUserInteractionEnabled = false
        talkFace.isAccessibilityElement = false
        talkFace.setIcon(Self.talkIcon)
        state.onChange = { [weak self, weak state] in
            guard let self, let state else { return }
            talkFace.isHighlighted = state.pressed
            talkFace.alpha = state.mode == .ready ? 1 : 0.7
        }
        state.onChange?()
        swipe.addTarget(self, action: #selector(swiped))
        swipe.direction = .down
        swipe.delegate = self
        // Taps on the suggestions and Cancel land at once, not after the swipe gives up.
        swipe.delaysTouchesEnded = false
        addGestureRecognizer(swipe)
        updateDismissal()
        updateOptionsButton()
        optionsButton.addAction(UIAction { [weak self] _ in self?.toggleOptions() }, for: .touchUpInside)
        talkButton.addAction(UIAction { [weak self] _ in self?.onTalkDown?() }, for: .touchDown)
        talkButton.addAction(UIAction { [weak self] _ in self?.onTalkUp?(true) }, for: .touchUpInside)
        talkButton.addAction(UIAction { [weak self] _ in self?.onTalkUp?(false) }, for: [.touchUpOutside, .touchCancel])
        optionsButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        // Talk stays quiet while its tap does nothing.
        talkButton.addAction(UIAction { [weak self] _ in
            guard let self, self.talkButton.acts else { return }
            self.onPress?()
        }, for: .touchDown)
        for index in 0..<3 {
            let button = UIButton(type: .custom)
            button.titleLabel?.font = Self.suggestionFont
            button.titleLabel?.lineBreakMode = .byTruncatingTail
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.7
            button.addAction(UIAction { [weak self] _ in
                guard let self, let suggestion = self.shown[index] else { return }
                self.onSuggestion?(suggestion)
            }, for: .touchUpInside)
            buttons.append(button)
        }
        dividers = Self.arrangeSlots(buttons, in: slots)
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

        autoFillLabel.text = "Hold field for AutoFill"
        autoFillLabel.font = message.font
        autoFillLabel.adjustsFontForContentSizeCategory = true
        autoFillLabel.adjustsFontSizeToFitWidth = true
        autoFillLabel.minimumScaleFactor = 0.7
        let key = UIImageView(image: UIImage(systemName: "key"))
        key.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: message.font)
        key.isAccessibilityElement = false
        autoFillHint.alignment = .center
        autoFillHint.spacing = 6
        autoFillHint.addArrangedSubview(key)
        autoFillHint.addArrangedSubview(autoFillLabel)

        var undoConfig = Self.capsule("Undo dictation", font: .systemFont(ofSize: 14.5, weight: .medium),
                                      symbol: "arrow.uturn.backward", inset: 13)
        undoConfig.titleLineBreakMode = .byTruncatingTail
        undoButton.configuration = undoConfig
        undoButton.accessibilityLabel = "Undo dictation"
        undoButton.accessibilityHint = "Removes the dictation just inserted"
        undoButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        undoButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if case .processing = undoState { onCancelWriting?() } else { onUndoDictation?() }
        }, for: .touchUpInside)

        var deselectConfig = undoConfig
        deselectConfig.title = "Deselect"
        deselectConfig.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .medium))
        deselectButton.configuration = deselectConfig
        deselectButton.accessibilityLabel = "Deselect"
        deselectButton.accessibilityHint = "Keeps the text and places the cursor after it"
        deselectButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        deselectButton.addAction(UIAction { [weak self] _ in self?.onDeselect?() }, for: .touchUpInside)

        pasteButton.configuration = Self.capsule("Paste", font: .systemFont(ofSize: 15, weight: .medium),
                                                 symbol: "doc.on.clipboard", symbolSize: 13, padding: 5)
        pasteButton.accessibilityLabel = "Paste"
        pasteButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        pasteButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        pasteButton.addAction(UIAction { [weak self] _ in self?.onPaste?() }, for: .touchUpInside)

        var codeConfig = Self.capsule("Code from Messages", font: .systemFont(ofSize: 14, weight: .medium),
                                      symbol: "keyboard")
        codeConfig.titleLineBreakMode = .byTruncatingTail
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

        actionNoticeButton.configuration = Self.capsule("Settings", font: .systemFont(ofSize: 13, weight: .semibold))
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
        for view in [optionsButton, slots, message, autoFillHint, actionNoticeRow, undoButton, deselectButton, clipboardRow, talkFace, talkButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let height = Self.controlHeight, pillHeight = KeyboardAppearance.size(.pillHeight)
        // Taller suggestions and notices can extend above the buttons. Move just those
        // controls down far enough to clear the edge of the keyboard extension.
        let centered = [slots, message, autoFillHint, actionNoticeRow, undoButton, deselectButton, clipboardRow].flatMap { control in
            [control.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.rowCenter).withPriority(.init(749)),
             control.topAnchor.constraint(greaterThanOrEqualTo: middleBand.topAnchor),
             control.bottomAnchor.constraint(lessThanOrEqualTo: middleBand.bottomAnchor).withPriority(.init(998))]
        }
        // Keep Talk easy to hit right up to the edge, without enlarging its drawing.
        talkRight = [
            optionsButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.buttonInset),
            middleBand.leadingAnchor.constraint(equalTo: optionsButton.trailingAnchor),
            middleBand.trailingAnchor.constraint(equalTo: talkFace.leadingAnchor),
            talkFace.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.buttonInset),
            talkButton.leadingAnchor.constraint(equalTo: talkFace.leadingAnchor, constant: -4),
            talkButton.trailingAnchor.constraint(equalTo: trailingAnchor)
        ]
        talkLeft = [
            talkButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            talkButton.trailingAnchor.constraint(equalTo: talkFace.trailingAnchor, constant: 4),
            talkFace.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.buttonInset),
            middleBand.leadingAnchor.constraint(equalTo: talkFace.trailingAnchor),
            middleBand.trailingAnchor.constraint(equalTo: optionsButton.leadingAnchor),
            optionsButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.buttonInset)
        ]
        NSLayoutConstraint.activate(centered + talkRight + [
            middleTop,
            middleBand.bottomAnchor.constraint(equalTo: bottomAnchor),
            optionsButton.topAnchor.constraint(equalTo: topAnchor, constant: Self.buttonInset),
            talkFace.topAnchor.constraint(equalTo: optionsButton.topAnchor),
            optionsButton.widthAnchor.constraint(equalToConstant: Self.buttonSize),
            optionsButton.heightAnchor.constraint(equalToConstant: Self.buttonSize),
            talkFace.widthAnchor.constraint(equalToConstant: Self.buttonSize),
            talkFace.heightAnchor.constraint(equalToConstant: Self.buttonSize),
            talkButton.topAnchor.constraint(equalTo: topAnchor),
            talkButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            // Left and right, as left-handed mode swaps the row's own leading and trailing.
            slots.leftAnchor.constraint(equalTo: middleBand.leftAnchor, constant: 4),
            slots.rightAnchor.constraint(equalTo: middleBand.rightAnchor, constant: -4),
            slots.heightAnchor.constraint(equalToConstant: height),
            message.leadingAnchor.constraint(equalTo: middleBand.leadingAnchor, constant: 4),
            message.trailingAnchor.constraint(equalTo: middleBand.trailingAnchor, constant: -4),
            message.heightAnchor.constraint(lessThanOrEqualToConstant: Self.rowHeight - 4),
            autoFillHint.centerXAnchor.constraint(equalTo: middleBand.centerXAnchor),
            autoFillHint.widthAnchor.constraint(lessThanOrEqualTo: middleBand.widthAnchor, constant: -8),
            actionNoticeRow.leadingAnchor.constraint(equalTo: middleBand.leadingAnchor, constant: 6),
            actionNoticeRow.trailingAnchor.constraint(equalTo: middleBand.trailingAnchor, constant: -6),
            actionNoticeRow.heightAnchor.constraint(lessThanOrEqualToConstant: Self.rowHeight - 4),
            actionNoticeButton.heightAnchor.constraint(equalToConstant: 32),
            undoButton.centerXAnchor.constraint(equalTo: middleBand.centerXAnchor),
            undoButton.leadingAnchor.constraint(greaterThanOrEqualTo: middleBand.leadingAnchor, constant: 4),
            undoButton.trailingAnchor.constraint(lessThanOrEqualTo: middleBand.trailingAnchor, constant: -4),
            undoButton.heightAnchor.constraint(equalToConstant: pillHeight),
            deselectButton.centerXAnchor.constraint(equalTo: middleBand.centerXAnchor),
            deselectButton.widthAnchor.constraint(lessThanOrEqualTo: middleBand.widthAnchor, constant: -8),
            deselectButton.heightAnchor.constraint(equalToConstant: pillHeight),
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

    private static func capsule(_ title: String, font: UIFont, symbol: String? = nil,
                                symbolSize: CGFloat = 12.5, padding: CGFloat = 6, inset: CGFloat = 12) -> UIButton.Configuration {
        var config = UIButton.Configuration.plain()
        config.title = title
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = font
            return attributes
        }
        if let symbol {
            config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: symbolSize, weight: .medium))
            config.imagePadding = padding
        }
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: inset, bottom: 0, trailing: inset)
        config.cornerStyle = .capsule
        return config
    }

    private static func arrangeSlots(_ buttons: [UIButton], in row: UIStackView) -> [UIView] {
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
        }
        return dividers
    }

    /// The bar's buttons click with the keys.
    var enableInputClicksWhenVisible: Bool { true }

    // The sizes, colors, icons and order below are the Keyboard look's (`KeyboardAppearance`).

    /// Options and Talk align with Cancel and Done during dictation.
    nonisolated static let buttonInset: CGFloat = 17
    nonisolated static let buttonSize = KeyboardAppearance.size(.barButtonSize)
    nonisolated static let rowCenter = buttonInset + buttonSize / 2
    nonisolated static let rowHeight = KeyboardAppearance.size(.barHeight)
    /// The first row of iPhone keycaps starts at the bottom of the bar.
    nonisolated static let height = max(rowHeight, buttonInset + buttonSize + 11)
    nonisolated static let controlHeight = KeyboardAppearance.size(.controlHeight)
    /// Search fields on the emoji keyboard and Options Screens.
    nonisolated static let roundButtonSize = KeyboardAppearance.size(.roundButtonSize)
    /// TalkMate's ink-and-cream accent in pure UIKit so cold keyboard launch never loads SwiftUI.
    static func accentColor(dark: Bool) -> UIColor {
        KeyboardAppearance.color(.accent, dark: dark)
    }
    static func onAccentColor(dark: Bool) -> UIColor {
        accentColor(dark: !dark)
    }
    /// Options, Talk and the Dictation Screen use the same icon size as Done.
    nonisolated static let iconSize = KeyboardAppearance.size(.iconSize)
    static let closeSymbol = "xmark"
    static let talkIcon = UIImage(systemName: "waveform", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium))
        ?? KeyboardAppearance.icon(.talk).image(filled: true, size: iconSize)
    /// Extra padding on the emoji keyboard and Options Screens.
    nonisolated static var topSpace: CGFloat {
        if #available(iOS 27, *) { 8 } else { 0 }
    }

    private static let suggestionFont = UIFont.systemFont(ofSize: KeyboardAppearance.size(.suggestionFont))
    private static let emojiSuggestionFont = UIFont.systemFont(ofSize: KeyboardAppearance.size(.suggestionEmojiFont))

    private static let revertIcon = UIImage(
        systemName: "arrow.uturn.backward",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
    )

    func endEmojiSearch() {
        if emojiStrip != nil { show([]) }
    }

    /// Which suggestion each slot shows, from Options to Talk. Words start beside Options. Emoji
    /// start beside Talk, best first, so they are always in the same place.
    static func arrange(_ suggestions: [Suggestion]) -> [Int?] {
        var places = [Int?](repeating: nil, count: 3)
        let emoji = suggestions.indices.filter { suggestions[$0].kind == .emoji }
        let words = suggestions.indices.filter { suggestions[$0].kind != .emoji }
        for (place, index) in zip(places.indices.reversed(), emoji) { places[place] = index }
        for (place, index) in zip(places.indices.filter { places[$0] == nil }, words) { places[place] = index }
        return places
    }

    /// A colon search uses the whole row. Ordinary suggestions keep their three slots.
    func show(_ suggestions: [Suggestion], emojiSearch: Bool = false) {
        if emojiSearch, !suggestions.isEmpty {
            // Only the passive hint from keyboard launch yields to an explicit search.
            if isSetupHint {
                messageTask?.cancel()
                flashText = nil
                isSetupHint = false
            }
            if emojiStrip == nil {
                let strip = InlineEmojiStrip(startsAtRight: !leftHanded)
                strip.onSelect = { [weak self] index in
                    self?.onPress?()
                    self?.onSuggestion?(index)
                }
                strip.translatesAutoresizingMaskIntoConstraints = false
                addSubview(strip)
                NSLayoutConstraint.activate([
                    strip.leftAnchor.constraint(equalTo: slots.leftAnchor),
                    strip.rightAnchor.constraint(equalTo: slots.rightAnchor),
                    strip.topAnchor.constraint(equalTo: slots.topAnchor),
                    strip.bottomAnchor.constraint(equalTo: slots.bottomAnchor)
                ])
                emojiStrip = strip
            }
            emojiStrip?.matches = suggestions
            updateVisibility()
            return
        }
        emojiStrip?.removeFromSuperview()
        emojiStrip = nil
        let shortcut = suggestions.last?.kind == .shortcut
        if showingShortcut != shortcut {
            showingShortcut = shortcut
            NSLayoutConstraint.deactivate(shortcut ? equalSlotWidths : shortcutWidths)
            buttons[2].isHidden = shortcut
            NSLayoutConstraint.activate(shortcut ? shortcutWidths : equalSlotWidths)
        }
        shown = Self.arrange(suggestions)
        for (index, button) in buttons.enumerated() {
            let suggestion = shown[index].map { suggestions[$0] }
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
        // Keep the divider widths. A line shows only between two suggestions.
        for (index, divider) in dividers.enumerated() {
            divider.alpha = !shortcut && shown[index] != nil && shown[index + 1] != nil ? 1 : 0
        }
        updateVisibility()
        updateColors()
        let announcement = shortcut ? suggestions.last?.title : nil
        if let announcement, announcement != announcedShortcut, !slots.isHidden, UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: announcement)
        }
        announcedShortcut = announcement
    }

    /// A short message in place of the suggestions, such as "Still transcribing. Try again in a moment.".
    func flash(_ text: String, seconds: Double = 2.5, setupHint: Bool = false) {
        closeOptions()
        messageTask?.cancel()
        isSetupHint = setupHint
        flashText = text
        UIAccessibility.post(notification: .announcement, argument: text)
        updateVisibility()
        messageTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.flashText = nil
            self?.updateVisibility()
        }
    }

    private func updateOptionsButton() {
        let open = optionsMenu != nil
        optionsButton.accessibilityLabel = open ? "Close options" : "Options"
        optionsButton.setSymbol(open ? Self.closeSymbol : "square.grid.2x2")
    }

    func closeOptions() {
        guard let optionsMenu else { return }
        optionsMenu.removeFromSuperview()
        self.optionsMenu = nil
        updateOptionsButton()
    }

    private enum Menu { case options, rewrite, translate, languages }

    private func toggleOptions() {
        guard optionsMenu == nil else { closeOptions(); return }
        showMenu(.options)
    }

    private func write(_ action: WritingAction) {
        closeOptions()
        onWrite?(action)
    }

    private func showMenu(_ page: Menu) {
        guard let keyboard = superview else { return }
        closeOptions()
        let menu = KeyboardDropdown()
        optionsMenu = menu
        menu.onDismiss = { [weak self] in
            guard let self else { return }
            closeOptions()
            UIAccessibility.post(notification: .layoutChanged, argument: optionsButton)
        }
        menu.onPress = onPress
        switch page {
        case .options:
            for item in KeyboardAppearance.look.optionsRow {
                let screen: OptionsScreenModel.Page = item == .shortcuts ? .shortcuts : .recents
                menu.addItem(screen.title, icon: screen.icon) { [weak self] in
                    self?.closeOptions()
                    self?.onPage?(screen)
                }
            }
            menu.addItem("Polish", icon: .sparkle) { [weak self] in self?.write(.polish) }
            menu.addItem("Translate", symbol: "translate", next: true) { [weak self] in self?.showMenu(.translate) }
            menu.addItem("Rewrite", icon: .edit, next: true) { [weak self] in self?.showMenu(.rewrite) }
        case .rewrite:
            menu.back("Rewrite") { [weak self] in self?.showMenu(.options) }
            let symbols = ["Formal": "briefcase", "Friendly": "face.smiling", "Email": "envelope", "List": "list.bullet"]
            for preset in WritingPreset.all {
                menu.addItem(preset.name, symbol: symbols[preset.name]) { [weak self] in self?.write(.rewrite(preset)) }
            }
        case .translate, .languages:
            let recent = KeyboardPreferences.store?.stringArray(forKey: "keyboard.translationRecents") ?? []
            let all = page == .languages || recent.isEmpty
            menu.back(page == .languages ? "More languages" : "Translate") { [weak self] in
                self?.showMenu(page == .languages ? .translate : .options)
            }
            let preferred = Locale(identifier: "en").localizedString(forLanguageCode: Locale.current.language.languageCode?.identifier ?? "en") ?? "English"
            let suggested = lastTranslation != nil && lastTranslation != preferred && !all ? [preferred] : []
            if !suggested.isEmpty { menu.heading("Suggested") }
            for language in suggested {
                menu.addItem(language) { [weak self] in self?.write(.translate(language)) }
            }
            let choices = all ? Self.languages : recent.filter { !suggested.contains($0) && $0 != lastTranslation }
            if !choices.isEmpty { menu.heading(all ? "All languages" : "Recent") }
            for language in choices {
                menu.addItem(language) { [weak self] in self?.write(.translate(language)) }
            }
            if !all {
                menu.addItem("More languages", symbol: "globe", next: true) { [weak self] in self?.showMenu(.languages) }
            }
        }
        menu.present(in: keyboard, below: optionsButton.convert(optionsButton.bounds, to: keyboard))
        updateOptionsButton()
    }

    private static let languages = [
        "Arabic", "Bengali", "Bulgarian", "Catalan", "Chinese (Simplified)", "Chinese (Traditional)",
        "Croatian", "Czech", "Danish", "Dutch", "English", "Estonian", "Filipino", "Finnish", "French",
        "German", "Greek", "Gujarati", "Hebrew", "Hindi", "Hungarian", "Indonesian", "Irish", "Italian",
        "Japanese", "Kannada", "Korean", "Latvian", "Lithuanian", "Malay", "Malayalam", "Marathi", "Nepali",
        "Norwegian", "Persian", "Polish", "Portuguese", "Punjabi", "Romanian", "Russian", "Serbian",
        "Slovak", "Slovenian", "Spanish", "Swahili", "Swedish", "Tamil", "Telugu", "Thai", "Turkish",
        "Ukrainian", "Urdu", "Vietnamese", "Welsh"
    ]

    /// Keep the margin beside Options tappable. A gap above or below a suggestion
    /// goes to the control in line with it.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        guard hit === self else { return hit }
        let besideOptions = leftHanded ? point.x > optionsButton.frame.minX - 4 : point.x < optionsButton.frame.maxX + 4
        if besideOptions { return optionsButton }
        return super.hitTest(CGPoint(x: point.x, y: Self.rowCenter), with: event)
    }

    private func updateDismissal() {
        swipe.isEnabled = isPhone
        // The bar is a container. Put the alternate dismissal action on its first focusable button.
        optionsButton.accessibilityCustomActions = isPhone ? [
            UIAccessibilityCustomAction(name: "Hide keyboard") { [weak self] _ in
                self?.accessibilityPerformEscape() ?? false
            }
        ] : nil
    }

    @objc private func swiped() { onHide?() }

    override func accessibilityPerformEscape() -> Bool {
        guard isPhone, let onHide else { return false }
        onHide()
        return true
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
        case deselect, flash, actionNotice, notice, undo, clipboard, slots, emoji, autoFill, empty
    }

    private var activeMiddle: Middle {
        if case .processing = undoState { return .undo }
        if showsDeselect { return .deselect }
        if flashText != nil { return .flash }
        if undoState == .writing { return .undo }
        if actionNotice != nil { return .actionNotice }
        if notice != nil { return .notice }
        if undoState == .dictation { return .undo }
        if clipboardOffer != nil { return .clipboard }
        if emojiStrip != nil { return .emoji }
        if buttons.contains(where: \.isEnabled) { return .slots }
        if showsAutoFillHint { return .autoFill }
        return .empty
    }

    private func updateVisibility() {
        let active = activeMiddle
        message.text = switch active {
        case .flash: flashText
        case .notice: notice
        default: nil
        }
        message.isHidden = active != .flash && active != .notice
        actionNoticeRow.isHidden = active != .actionNotice
        deselectButton.isHidden = active != .deselect
        undoButton.isHidden = active != .undo
        clipboardRow.isHidden = active != .clipboard
        autoFillHint.isHidden = active != .autoFill
        emojiStrip?.isHidden = active != .emoji
        slots.isHidden = active != .slots
    }

    private func updateColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        let line = KeyboardAppearance.color(.divider, dark: dark)
        for divider in dividers { divider.backgroundColor = line }
        // Built in, Apple's gray suggestion text: (74, 74, 76) in light, (163, 163, 164) in dark.
        let suggestion = KeyboardAppearance.color(.suggestion, dark: dark)
        autoFillHint.tintColor = suggestion
        autoFillLabel.textColor = suggestion
        let pillFill = KeyboardAppearance.color(.pill, dark: dark)
        for button in buttons {
            let color = button.tag == 1 ? UIColor.label : suggestion
            button.setTitleColor(color, for: .normal)
            button.tintColor = color
            button.backgroundColor = button.tag == 1 ? pillFill : .clear
        }
        for button in [undoButton, deselectButton, pasteButton, codeButton] {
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
        optionsButton.setQuietColors(dark: dark)
        talkFace.setQuietColors(dark: dark)
        message.textColor = .label
    }
}

/// The live results for :name fit between Options and Talk, without moving the keys. The best
/// match is beside Talk.
@MainActor
final class InlineEmojiStrip: UICollectionView, UICollectionViewDataSource, UICollectionViewDelegate {
    var onSelect: ((Int) -> Void)?
    var matches: [KeyboardBarView.Suggestion] = [] {
        didSet {
            guard matches != oldValue else { return }
            reloadData()
            layoutIfNeeded()
            if !matches.isEmpty { scrollToItem(at: [0, 0], at: startsAtRight ? .right : .left, animated: false) }
        }
    }
    private let startsAtRight: Bool

    private final class Layout: UICollectionViewFlowLayout {
        override var flipsHorizontallyInOppositeLayoutDirection: Bool { true }
    }

    init(startsAtRight: Bool) {
        self.startsAtRight = startsAtRight
        let layout = Layout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        layout.itemSize = CGSize(width: 40, height: KeyboardBarView.controlHeight)
        super.init(frame: .zero, collectionViewLayout: layout)
        semanticContentAttribute = startsAtRight ? .forceRightToLeft : .forceLeftToRight
        backgroundColor = .clear
        showsHorizontalScrollIndicator = false
        topEdgeEffect.isHidden = true
        register(UICollectionViewCell.self, forCellWithReuseIdentifier: "emoji")
        dataSource = self
        delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        matches.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = dequeueReusableCell(withReuseIdentifier: "emoji", for: indexPath)
        let match = matches[indexPath.item]
        var content = UIListContentConfiguration.cell()
        content.directionalLayoutMargins = .zero
        content.textProperties.alignment = .center
        content.textProperties.font = .systemFont(ofSize: KeyboardAppearance.size(.suggestionEmojiFont))
        content.text = match.title
        cell.contentConfiguration = content
        cell.isAccessibilityElement = true
        cell.accessibilityTraits = .button
        cell.accessibilityLabel = match.accessibilityLabel
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        deselectItem(at: indexPath, animated: false)
        onSelect?(indexPath.item)
    }
}

/// The backdrop consumes the dismissing tap so a key underneath cannot type.
final class KeyboardDropdown: UIControl {
    var onDismiss: (() -> Void)?
    var onPress: (() -> Void)?
    private let rows = UIStackView()

    private var header: UIButton?

    func back(_ title: String, action: @escaping () -> Void) {
        var config = UIButton.Configuration.plain()
        config.title = title
        config.image = UIImage(systemName: "chevron.left")
        config.imagePadding = 12
        config.baseForegroundColor = .label
        let button = UIButton(configuration: config)
        button.accessibilityHint = "Back to the previous menu"
        button.contentHorizontalAlignment = .leading
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        header = button
    }

    func heading(_ title: String) {
        let label = UILabel()
        label.text = "    " + title
        label.font = .preferredFont(forTextStyle: .caption1)
        label.textColor = .secondaryLabel
        label.accessibilityTraits = .header
        label.heightAnchor.constraint(equalToConstant: 28).isActive = true
        rows.addArrangedSubview(label)
    }

    func addItem(_ title: String, icon: IconName? = nil, symbol: String? = nil, selected: Bool = false,
                 next: Bool = false, action: @escaping () -> Void) {
        var config = UIButton.Configuration.plain()
        config.image = icon?.image(filled: true, size: 22) ?? symbol.flatMap {
            UIImage(systemName: $0) ?? UIImage(systemName: "pencil")
        }
        config.title = title
        config.baseForegroundColor = .label
        config.imagePadding = 12
        config.contentInsets = .init(top: 0, leading: 18, bottom: 0, trailing: selected || next ? 36 : 12)
        let item = UIButton(configuration: config)
        item.accessibilityLabel = title
        item.contentHorizontalAlignment = .leading
        item.titleLabel?.lineBreakMode = .byTruncatingTail
        if selected || next {
            if selected { item.accessibilityTraits.insert(.selected) }
            let check = UIImageView(image: (next ? IconName.chevronRight : .checkmark).image(filled: true, size: 18))
            check.isAccessibilityElement = false
            check.tintColor = .label
            check.translatesAutoresizingMaskIntoConstraints = false
            item.addSubview(check)
            NSLayoutConstraint.activate([
                check.trailingAnchor.constraint(equalTo: item.trailingAnchor, constant: -16),
                check.centerYAnchor.constraint(equalTo: item.centerYAnchor)
            ])
        }
        item.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        item.addAction(UIAction { _ in action() }, for: .touchUpInside)
        item.heightAnchor.constraint(equalToConstant: 46).isActive = true
        rows.addArrangedSubview(item)
    }

    /// Align the outside edge with the button on either side of the keyboard.
    func present(in keyboard: UIView, below anchor: CGRect) {
        frame = keyboard.bounds
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        keyboard.addSubview(self)
        backgroundColor = UIColor.black.withAlphaComponent(0.001)
        isAccessibilityElement = false
        accessibilityViewIsModal = true
        addAction(UIAction { [weak self] _ in self?.onDismiss?() }, for: .touchUpInside)

        let panel = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        panel.layer.cornerRadius = 23
        panel.layer.cornerCurve = .continuous
        panel.clipsToBounds = true
        panel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panel)
        rows.axis = .vertical
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView.addSubview(scroll)
        let content = scroll.contentLayoutGuide
        rows.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(rows)
        if let header {
            header.translatesAutoresizingMaskIntoConstraints = false
            panel.contentView.addSubview(header)
            NSLayoutConstraint.activate([
                header.topAnchor.constraint(equalTo: panel.contentView.topAnchor),
                header.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor, constant: 6),
                header.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor),
                header.heightAnchor.constraint(equalToConstant: 44)
            ])
        }

        let left = anchor.midX < bounds.midX
        let edge = left
            ? panel.leftAnchor.constraint(equalTo: leftAnchor, constant: anchor.minX - 3)
            : panel.rightAnchor.constraint(equalTo: rightAnchor, constant: anchor.maxX - bounds.width + 3)
        NSLayoutConstraint.activate([
            edge,
            panel.topAnchor.constraint(equalTo: topAnchor, constant: anchor.maxY + 7),
            panel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            panel.widthAnchor.constraint(equalToConstant: header == nil ? 204 : 244),
            scroll.topAnchor.constraint(equalTo: header?.bottomAnchor ?? panel.contentView.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor),
            scroll.heightAnchor.constraint(equalTo: rows.heightAnchor, constant: 12).withPriority(.init(999)),
            rows.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            rows.topAnchor.constraint(equalTo: content.topAnchor, constant: 6),
            rows.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -6),
            rows.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        ])
        layoutIfNeeded()
        UIAccessibility.post(notification: .layoutChanged, argument: header ?? rows.arrangedSubviews.first)
        scroll.flashScrollIndicators()
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        panel.transform = CGAffineTransform(translationX: left ? -14 : 14, y: -12).scaledBy(x: 0.8, y: 0.8)
        UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0,
                       options: .allowUserInteraction) { panel.transform = .identity }
    }

    override func accessibilityPerformEscape() -> Bool {
        onDismiss?()
        return true
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ priority: UILayoutPriority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}

/// An icon button that takes its pressed color the moment a finger lands, as a key does.
class BarButton: UIButton {
    private let icon = UIImageView()
    private var rest = UIColor.clear
    private var pressed = UIColor.clear

    init() {
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityTraits = .button
        tintColor = .label
        addSubview(icon)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setIcon(_ image: UIImage?) {
        icon.image = image?.withRenderingMode(.alwaysTemplate)
        let size = KeyboardBarView.iconSize
        icon.contentMode = .scaleAspectFit
        icon.bounds.size = CGSize(width: size, height: size)
        setNeedsLayout()
    }

    func setCloseIcon() {
        setSymbol(KeyboardBarView.closeSymbol)
    }

    func setSymbol(_ name: String) {
        setIcon(UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)))
        // Keep the symbol at its native size, as SwiftUI does alongside Search and Filter.
        icon.contentMode = .center
    }

    func setQuietColors(dark: Bool) {
        let palette = KeyPalette(dark: dark)
        tintColor = .label
        setFills(rest: palette.key, pressed: palette.pressed)
    }

    func setFills(rest: UIColor, pressed: UIColor) {
        self.rest = rest
        self.pressed = pressed
        backgroundColor = isHighlighted ? pressed : rest
    }

    override var isHighlighted: Bool { didSet { backgroundColor = isHighlighted ? pressed : rest } }

    /// Keep a finger-sized target even when the button is smaller.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: min(0, (bounds.width - 44) / 2), dy: min(0, (bounds.height - 44) / 2)).contains(point)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        icon.center = CGPoint(x: bounds.midX, y: bounds.midY)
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

/// Done sits directly over Talk. Keep the Keyboard Bar mounted underneath so a finger
/// holding Talk keeps its touch until it lifts.
@MainActor
final class DictationScreenView: UIView {
    /// What the button over Talk does now.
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
    /// The button over Talk, while it is Done, Talk, Retry or Open.
    var onAction: (() -> Void)?
    /// The Send Button: stop the dictation, insert the text and press Return.
    var onSend: (() -> Void)?
    /// A finger landed on one of its buttons: the keys' click and haptic.
    var onPress: (() -> Void)?
    /// The globe, which the keyboard wires to iOS's keyboard list.
    let globe = BarButton()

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

    /// Mirrors the top buttons with the Keyboard Bar, so Done stays over Talk and Cancel over Options.
    var leftHanded = false {
        didSet {
            guard leftHanded != oldValue else { return }
            NSLayoutConstraint.deactivate(leftHanded ? talkRight : talkLeft)
            NSLayoutConstraint.activate(leftHanded ? talkLeft : talkRight)
        }
    }
    private var talkRight: [NSLayoutConstraint] = []
    private var talkLeft: [NSLayoutConstraint] = []

    private let cancelButton = BarButton()
    private let actionButton = BarButton()
    private let sendButton = BarButton()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let waveform = WaveformView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()

    init() {
        super.init(frame: .zero)
        cancelButton.setCloseIcon()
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
        globe.setIcon(UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)))
        globe.accessibilityLabel = "Next keyboard"
        let lines = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        lines.axis = .vertical
        lines.alignment = .center
        lines.spacing = 4
        for view in [cancelButton, actionButton, sendButton, spinner, waveform, lines, globe] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let size = KeyboardBarView.buttonSize, inset = KeyboardBarView.buttonInset
        let aligned = [cancelButton, actionButton, sendButton].flatMap { button in
            [button.topAnchor.constraint(equalTo: topAnchor, constant: inset),
             button.widthAnchor.constraint(equalToConstant: size),
             button.heightAnchor.constraint(equalToConstant: size)]
        }
        let gap = KeyboardAppearance.size(.dictationButtonGap)
        talkRight = [
            cancelButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            sendButton.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -gap),
            actionButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset)
        ]
        talkLeft = [
            actionButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            sendButton.leadingAnchor.constraint(equalTo: actionButton.trailingAnchor, constant: gap),
            cancelButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset)
        ]
        NSLayoutConstraint.activate(aligned + talkRight + [
            globe.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            spinner.centerXAnchor.constraint(equalTo: actionButton.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: actionButton.centerYAnchor),
            waveform.centerXAnchor.constraint(equalTo: centerXAnchor),
            waveform.bottomAnchor.constraint(equalTo: centerYAnchor, constant: -4),
            lines.topAnchor.constraint(equalTo: waveform.bottomAnchor, constant: 18),
            lines.centerXAnchor.constraint(equalTo: centerXAnchor),
            lines.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            lines.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            globe.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -6),
            globe.widthAnchor.constraint(equalToConstant: size),
            globe.heightAnchor.constraint(equalToConstant: size)
        ])
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (screen: DictationScreenView, _: UITraitCollection) in
            if let content = screen.content { screen.show(content, announce: false) }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // When iOS supplies the top margin, the part of a button's touch area above its
    // circle falls outside the extension. Give it the missing points below the circle.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        guard hit === self, frame.minY < 0, point.y + frame.minY < 44 else { return hit }
        return super.hitTest(CGPoint(x: point.x, y: KeyboardBarView.rowCenter), with: event)
    }

    /// The microphone level while listening, 0...1, for the waveform.
    func push(level: Float) { waveform.push(level) }

    private func show(_ content: Content, announce: Bool) {
        let dark = traitCollection.userInterfaceStyle == .dark
        cancelButton.setQuietColors(dark: dark)
        sendButton.setQuietColors(dark: dark)
        globe.setQuietColors(dark: dark)
        sendButton.isHidden = !(content.action == .done && content.send)
        waveform.mode = content.waveform
        titleLabel.text = content.title
        titleLabel.textColor = content.dim ? .secondaryLabel : .label
        detailLabel.text = content.detail
        detailLabel.isHidden = content.detail == nil
        // The primary action stays distinct from the surrounding buttons.
        let accent = KeyboardBarView.accentColor(dark: dark)
        let onAccent = KeyboardBarView.onAccentColor(dark: dark)
        switch content.action {
        case .spinner:
            actionButton.setIcon(nil)
            actionButton.setFills(rest: UIColor.label.withAlphaComponent(dark ? 0.12 : 0.07), pressed: UIColor.label.withAlphaComponent(dark ? 0.12 : 0.07))
            actionButton.accessibilityLabel = content.waveform == .processing ? "Processing dictation" : "Starting dictation"
            actionButton.accessibilityTraits = [.button, .notEnabled]
            spinner.startAnimating()
        case .done, .retry, .replay, .open:
            switch content.action {
            case .done:
                actionButton.setSymbol("checkmark")
                actionButton.accessibilityLabel = "Done"
            case .retry:
                actionButton.setIcon(KeyboardBarView.talkIcon)
                actionButton.accessibilityLabel = "Talk"
            case .replay:
                actionButton.setSymbol("arrow.clockwise")
                actionButton.accessibilityLabel = "Retry"
            default:
                actionButton.setSymbol("arrow.up.right.square")
                actionButton.accessibilityLabel = "Open TalkMate"
            }
            actionButton.tintColor = onAccent
            actionButton.setFills(rest: accent, pressed: accent.withAlphaComponent(0.7))
            actionButton.accessibilityTraits = .button
            spinner.stopAnimating()
        }
        guard announce else { return }
        UIAccessibility.post(notification: .announcement, argument: [content.title, content.detail].compactMap(\.self).joined(separator: ". "))
    }
}

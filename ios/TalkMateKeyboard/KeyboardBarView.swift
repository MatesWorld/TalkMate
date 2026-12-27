import UIKit
import TalkMateCore

/// The Keyboard Bar: the row above the keys, in place of Apple's suggestion bar. It holds the Options
/// Button, the Suggestions, and the Talk Button. The Options menu floats over the keys.
/// On iPhone a downward swipe on the bar hides the keyboard. On iPad the keys have their own Hide
/// keyboard key, as Apple's do.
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
    /// The iPad has its own Hide keyboard key.
    var isPhone = true {
        didSet { if isPhone != oldValue { updateDismissal() } }
    }
    private let swipe = UISwipeGestureRecognizer()

    /// A dictation started: an earlier message does not carry past it.
    func dictationStarted() {
        closeOptions()
        messageTask?.cancel()
        flashText = nil
        actionNotice = nil
        showsUndo = false
        updateVisibility()
    }

    private let optionsButton = BarButton()
    private var optionsMenu: OptionsMenu?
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
        swipe.addTarget(self, action: #selector(swiped))
        swipe.direction = .down
        swipe.delegate = self
        // Taps on the suggestions and Cancel land at once, not after the swipe gives up.
        swipe.delaysTouchesEnded = false
        addGestureRecognizer(swipe)
        updateDismissal()
        optionsButton.setIcon(KeyboardAppearance.icon(.options).image(size: Self.optionsIconSize))
        optionsButton.accessibilityLabel = "Options"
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
            button.addAction(UIAction { [weak self] _ in self?.onSuggestion?(index) }, for: .touchUpInside)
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
        for view in [optionsButton, slots, message, actionNoticeRow, undoButton, clipboardRow, trailing, talkButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let height = Self.controlHeight, pillHeight = KeyboardAppearance.size(.pillHeight)
        let centered = [slots, message, actionNoticeRow, undoButton, clipboardRow].map {
            $0.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.rowCenter)
        }
        NSLayoutConstraint.activate(centered + [
            middleBand.leadingAnchor.constraint(equalTo: optionsButton.trailingAnchor),
            middleBand.trailingAnchor.constraint(equalTo: trailing.leadingAnchor),
            middleBand.topAnchor.constraint(equalTo: topAnchor),
            middleBand.bottomAnchor.constraint(equalTo: bottomAnchor),
            optionsButton.topAnchor.constraint(equalTo: topAnchor, constant: Self.buttonInset),
            trailing.topAnchor.constraint(equalTo: optionsButton.topAnchor),
            optionsButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.buttonInset),
            optionsButton.widthAnchor.constraint(equalToConstant: Self.buttonSize),
            optionsButton.heightAnchor.constraint(equalToConstant: Self.buttonSize),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.buttonInset),
            trailing.widthAnchor.constraint(equalToConstant: Self.buttonSize),
            trailing.heightAnchor.constraint(equalToConstant: Self.buttonSize),
            // Keep Talk easy to hit right up to the edge, without enlarging its drawing.
            talkButton.leadingAnchor.constraint(equalTo: trailing.leadingAnchor, constant: -4),
            talkButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            talkButton.topAnchor.constraint(equalTo: topAnchor),
            talkButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            slots.leadingAnchor.constraint(equalTo: middleBand.leadingAnchor, constant: 4),
            slots.trailingAnchor.constraint(equalTo: middleBand.trailingAnchor, constant: -4),
            slots.heightAnchor.constraint(equalToConstant: height),
            message.leadingAnchor.constraint(equalTo: middleBand.leadingAnchor, constant: 4),
            message.trailingAnchor.constraint(equalTo: middleBand.trailingAnchor, constant: -4),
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
    /// Round controls on the emoji keyboard and Options Screens.
    nonisolated static let roundButtonSize = KeyboardAppearance.size(.roundButtonSize)
    /// TalkMate's ink-and-cream accent in pure UIKit so cold keyboard launch never loads SwiftUI.
    static func accentColor(dark: Bool) -> UIColor {
        KeyboardAppearance.color(.accent, dark: dark)
    }
    static func onAccentColor(dark: Bool) -> UIColor {
        accentColor(dark: !dark)
    }
    /// The fill of the round buttons other than Talk, such as an Options Screen's Cancel and the
    /// Dictation Screen's Cancel: the keys' own color, and their pressed color.
    static func quietFill(dark: Bool) -> (rest: UIColor, pressed: UIColor) {
        let palette = KeyPalette(traits: UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
        return (palette.key, palette.pressed)
    }
    /// The icons on the bar's buttons.
    nonisolated static let iconSize = KeyboardAppearance.size(.iconSize)
    /// The Talk Button's microphone, a little smaller to sit well in its circle.
    nonisolated static let talkIconSize = KeyboardAppearance.size(.talkIconSize)
    nonisolated static let optionsIconSize = KeyboardAppearance.size(.optionsIconSize)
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
        closeOptions()
        messageTask?.cancel()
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
        let changes = {
            self.optionsButton.transform = open
                ? CGAffineTransform(rotationAngle: .pi * 0.75).scaledBy(x: 0.9, y: 0.9)
                : .identity
            self.updateOptionsColors()
        }
        if UIAccessibility.isReduceMotionEnabled { changes() }
        else {
            UIView.animate(withDuration: 0.4, delay: 0, usingSpringWithDamping: 0.68, initialSpringVelocity: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState], animations: changes)
        }
    }

    func closeOptions() {
        guard let optionsMenu else { return }
        optionsMenu.removeFromSuperview()
        self.optionsMenu = nil
        updateOptionsButton()
    }

    private func toggleOptions() {
        guard optionsMenu == nil, let keyboard = superview else { closeOptions(); return }
        let menu = OptionsMenu(frame: keyboard.bounds)
        optionsMenu = menu
        menu.onDismiss = { [weak self] in
            guard let self else { return }
            closeOptions()
            UIAccessibility.post(notification: .layoutChanged, argument: optionsButton)
        }
        menu.onSelect = { [weak self] page in
            self?.closeOptions()
            self?.onPage?(page)
        }
        menu.onPress = onPress
        keyboard.addSubview(menu)
        menu.present(below: self)
        updateOptionsButton()
    }

    /// Keep the margin beside Options tappable. A gap above or below a suggestion
    /// goes to the control in line with it.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        guard hit === self else { return hit }
        if point.x < optionsButton.frame.maxX + 4 { return optionsButton }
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
        case flash, actionNotice, notice, undo, clipboard, slots, empty
    }

    private var activeMiddle: Middle {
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
        message.isHidden = active != .flash && active != .notice
        actionNoticeRow.isHidden = active != .actionNotice
        undoButton.isHidden = active != .undo
        clipboardRow.isHidden = active != .clipboard
        slots.isHidden = active != .slots
    }

    private func updateColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        let line = KeyboardAppearance.color(.divider, dark: dark)
        for divider in dividers { divider.backgroundColor = line }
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
        updateOptionsColors()
        message.textColor = .label
    }

    private func updateOptionsColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        let accent = Self.accentColor(dark: dark)
        optionsButton.tintColor = optionsMenu == nil ? Self.onAccentColor(dark: dark) : .label
        optionsButton.setFills(rest: optionsMenu == nil ? accent : .systemGray5,
                               pressed: accent.withAlphaComponent(0.7))
    }
}

/// The backdrop consumes the dismissing tap so a key underneath cannot type.
private final class OptionsMenu: UIControl {
    var onDismiss: (() -> Void)?
    var onSelect: ((OptionsScreenModel.Page) -> Void)?
    var onPress: (() -> Void)?

    func present(below bar: KeyboardBarView) {
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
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
        let rows = UIStackView()
        rows.axis = .vertical
        rows.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView.addSubview(rows)
        for itemID in KeyboardAppearance.look.optionsRow {
            let page: OptionsScreenModel.Page = itemID == .shortcuts ? .shortcuts : .recents
            var config = UIButton.Configuration.plain()
            config.image = page.icon.image(filled: true, size: 22)
            config.title = page.title
            config.baseForegroundColor = .label
            config.imagePadding = 12
            config.contentInsets = .init(top: 0, leading: 18, bottom: 0, trailing: 18)
            let item = UIButton(configuration: config)
            item.contentHorizontalAlignment = .leading
            item.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
            item.addAction(UIAction { [weak self] _ in self?.onSelect?(page) }, for: .touchUpInside)
            item.heightAnchor.constraint(equalToConstant: 46).isActive = true
            rows.addArrangedSubview(item)
        }
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
            panel.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: -4),
            panel.widthAnchor.constraint(equalToConstant: 204),
            rows.topAnchor.constraint(equalTo: panel.contentView.topAnchor, constant: 6),
            rows.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor, constant: -6),
            rows.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor)
        ])
        layoutIfNeeded()
        UIAccessibility.post(notification: .layoutChanged, argument: rows.arrangedSubviews.first)
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        panel.transform = CGAffineTransform(translationX: -14, y: -12).scaledBy(x: 0.8, y: 0.8)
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
final class BarButton: UIButton {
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
        icon.sizeToFit()
        setNeedsLayout()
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
        circle.frame = bounds
        circle.layer.cornerRadius = bounds.height / 2
        pressedShade.frame = circle.bounds
        pressedShade.layer.cornerRadius = bounds.height / 2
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
        let size = KeyboardBarView.buttonSize, inset = KeyboardBarView.buttonInset
        let aligned = [cancelButton, actionButton, sendButton].map {
            $0.topAnchor.constraint(equalTo: topAnchor, constant: inset)
        }
        NSLayoutConstraint.activate(aligned + [
            cancelButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            actionButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            globe.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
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

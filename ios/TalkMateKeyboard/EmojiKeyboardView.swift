import UIKit
import TalkMateCore

/// Browsing replaces the keys. Tapping Search emoji brings them back under one row of matches.
/// The keyboard controller routes typing to the search field and inserts emoji into the host app.
@MainActor
final class EmojiKeyboardView: UIView, UICollectionViewDataSource, UICollectionViewDelegate, UIGestureRecognizerDelegate {
    enum Mode: Equatable { case browse, search }

    private struct BrowseSection {
        let group: EmojiGroup
        var emoji: [String]
    }

    var onSelect: ((_ emoji: String, _ preferredBase: String?) -> Void)?
    var onBeginSearch: (() -> Void)?
    var onClose: (() -> Void)?
    var onClear: (() -> Void)?
    var onDeleteBegan: (() -> Void)?
    var onDeleteEnded: (() -> Void)?
    var onDismissKeyboard: (() -> Void)?
    var onPress: (() -> Void)?
    var onSelectionHaptic: (() -> Void)?
    var configureKeyboardSwitch: ((UIButton) -> Void)? {
        didSet { wireGlobeIfNeeded() }
    }

    var mode = Mode.browse {
        didSet {
            guard mode != oldValue else { return }
            dismissSkinTonePopup()
            updateModeVisibility()
            setNeedsLayout()
        }
    }

    /// Number of emoji rows in browse mode: 5 on portrait iPhone and iPad, 3 on landscape iPhone.
    var browseRows = 5 {
        didSet {
            guard browseRows != oldValue else { return }
            browseLayout.rows = browseRows
            browseLayout.invalidateLayout()
            setNeedsLayout()
        }
    }

    var isCompactLandscape = false {
        didSet {
            guard isCompactLandscape != oldValue else { return }
            setNeedsLayout()
        }
    }

    /// True on devices without an iOS-owned globe dock below the keyboard.
    var needsGlobe = false {
        didSet {
            guard needsGlobe != oldValue else { return }
            globeButton.isHidden = !needsGlobe
            setNeedsLayout()
            updateAccessibilityOrder()
        }
    }

    /// True on iPad in browse mode, matching Apple's iPad emoji keyboard hide key.
    var showsHideKeyboard = false {
        didSet {
            guard showsHideKeyboard != oldValue else { return }
            hideKeyboardButton.isHidden = !showsHideKeyboard
            setNeedsLayout()
            updateAccessibilityOrder()
        }
    }

    /// The Keyboard Bar's `edgeInset`, so the Back Button sits where an Options Screen's does.
    var edgeInset = KeyboardMetrics.phone.edgeInset {
        didSet {
            guard edgeInset != oldValue else { return }
            setNeedsLayout()
        }
    }

    /// Measured iOS 27 dimensions (402pt iPhone portrait width).
    static let searchInset: CGFloat = 9
    /// The Back Button's row: as tall as the round buttons, as on an Options Screen.
    static let searchFieldHeight = KeyboardBarView.roundButtonSize
    static let browseCellSize = CGSize(width: 46, height: 38.4)
    /// The Keyboard look's emoji sizes: built in, 30 points in the grid and 35 in search results.
    static let browseEmojiFontSize = KeyboardAppearance.size(.emojiFont)
    static let headingHeight: CGFloat = 18
    static let searchStripPitch: CGFloat = 53
    static let searchEmojiFontSize = KeyboardAppearance.size(.emojiSearchFont)

    static func topInset(compactLandscape: Bool) -> CGFloat {
        compactLandscape ? 4 : max(6, KeyboardBarView.topSpace)
    }

    static func browseHeight(rows: Int, compactLandscape: Bool) -> CGFloat {
        let top = topInset(compactLandscape: compactLandscape)
        let searchGap: CGFloat = compactLandscape ? 4 : 6
        let bottomGap: CGFloat = 2
        let barHeight: CGFloat = compactLandscape ? 38 : 42
        return top + searchFieldHeight + searchGap + headingHeight + browseCellSize.height * CGFloat(rows) + bottomGap + barHeight
    }

    static func searchHeight(compactLandscape: Bool) -> CGFloat {
        let top = topInset(compactLandscape: compactLandscape)
        let searchGap: CGFloat = compactLandscape ? 2 : 4
        let stripHeight: CGFloat = compactLandscape ? 44 : 48
        let bottomGap: CGFloat = 2
        return top + searchFieldHeight + searchGap + stripHeight + bottomGap
    }

    private let backButton = BarButton()
    private let field = EmojiSearchField()
    private let browseLayout = EmojiBrowseLayout()
    private lazy var browseGrid = makeBrowseGrid()
    private let searchStripLayout = UICollectionViewFlowLayout()
    private lazy var searchStrip = makeSearchStrip()
    private let emptyLabel = UILabel()

    private let bottomBar = UIView()
    private let abcButton = UIButton(type: .custom)
    private let globeButton = UIButton(type: .custom)
    private let categoryBar = EmojiCategoryBar()
    private let deleteButton = EmojiDeleteButton()
    private let hideKeyboardButton = UIButton(type: .custom)
    private var globeWired = false

    private var recents: [String] = []
    private var catalogSections: [(group: EmojiGroup, emoji: [String])] = []
    private var browseSections: [BrowseSection] = []
    /// Flat catalog starting with Smileys & People (faces), shown in search mode when query is empty.
    private var facesFirstCatalog: [String] = []
    private var found: [EmojiLibrary.SearchResult] = []
    private var query = ""
    private var searching = false
    private var showsEmptyQueryCatalog: Bool { query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var selectedGroup: EmojiGroup = .recent
    private var suppressingScrollSync = false
    private var skinTonePopup: EmojiSkinTonePopup?
    private var skinToneBase: String?
    private weak var skinToneCollection: UICollectionView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false

        field.onTap = { [weak self] in
            guard let self, self.mode == .browse else { return }
            self.onPress?()
            self.onBeginSearch?()
        }
        field.clear.addAction(UIAction { [weak self] _ in
            self?.onPress?()
            self?.onClear?()
        }, for: .touchUpInside)
        addSubview(field)

        backButton.setIcon(KeyboardAppearance.icon(.back).image(size: KeyboardBarView.iconSize))
        backButton.accessibilityLabel = "Back"
        backButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        backButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        addSubview(backButton)

        addSubview(browseGrid)
        addSubview(searchStrip)

        emptyLabel.text = "No results"
        emptyLabel.font = .systemFont(ofSize: 15)
        emptyLabel.textAlignment = .center
        emptyLabel.isHidden = true
        addSubview(emptyLabel)

        setupBottomBar()
        addSubview(bottomBar)

        for grid in [browseGrid, searchStrip] {
            let press = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            press.minimumPressDuration = 0.35
            press.delegate = self
            grid.addGestureRecognizer(press)
        }

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: EmojiKeyboardView, _: UITraitCollection) in
            view.updateColors()
        }
        updateModeVisibility()
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setupBottomBar() {
        abcButton.setTitle("ABC", for: .normal)
        abcButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        abcButton.layer.cornerRadius = 8
        abcButton.layer.cornerCurve = .continuous
        abcButton.accessibilityLabel = "Letters"
        abcButton.accessibilityTraits = [.keyboardKey]
        abcButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        abcButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        bottomBar.addSubview(abcButton)

        let globeConfig = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        globeButton.setImage(UIImage(systemName: "globe", withConfiguration: globeConfig), for: .normal)
        globeButton.accessibilityLabel = "Next keyboard"
        globeButton.accessibilityHint = "Touch and hold to choose another keyboard"
        globeButton.accessibilityTraits = [.keyboardKey]
        globeButton.isHidden = true
        bottomBar.addSubview(globeButton)

        categoryBar.onSelect = { [weak self] group, feedback in
            if feedback { self?.onPress?() }
            self?.jump(to: group)
        }
        bottomBar.addSubview(categoryBar)

        deleteButton.accessibilityLabel = "Delete"
        deleteButton.accessibilityTraits = [.keyboardKey]
        deleteButton.onTouchDown = { [weak self] in
            self?.onPress?()
            self?.onDeleteBegan?()
        }
        deleteButton.onTouchEnd = { [weak self] in
            self?.onDeleteEnded?()
        }
        deleteButton.onAccessibilityActivate = { [weak self] in
            self?.onPress?()
            self?.onDeleteBegan?()
            self?.onDeleteEnded?()
        }
        bottomBar.addSubview(deleteButton)

        let hideConfig = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        hideKeyboardButton.setImage(UIImage(systemName: "keyboard.chevron.compact.down", withConfiguration: hideConfig), for: .normal)
        hideKeyboardButton.accessibilityLabel = "Hide keyboard"
        hideKeyboardButton.accessibilityTraits = [.keyboardKey]
        hideKeyboardButton.isHidden = true
        hideKeyboardButton.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchDown)
        hideKeyboardButton.addAction(UIAction { [weak self] _ in self?.onDismissKeyboard?() }, for: .touchUpInside)
        bottomBar.addSubview(hideKeyboardButton)
    }

    private func wireGlobeIfNeeded() {
        guard !globeWired, let configureKeyboardSwitch else { return }
        globeWired = true
        configureKeyboardSwitch(globeButton)
    }

    // MARK: Public state updates

    func configure(query: String) {
        guard query != self.query else { return }
        self.query = query
        field.query = query
        searching = !showsEmptyQueryCatalog
        if !searching { found = [] }
        reloadSearchStrip(resetScroll: true)
    }

    /// Populates Frequently Used (30 items) and the eight catalog sections.
    func show(recents: [String], sections: [(group: EmojiGroup, emoji: [String])]) {
        self.recents = recents
        self.catalogSections = sections
        rebuildBrowseSections()
        browseGrid.reloadData()
        if showsEmptyQueryCatalog { reloadSearchStrip(resetScroll: false) }
        syncSelectedCategoryFromScroll()
    }

    /// Updates a single base emoji to its newly chosen skin-tone variant across catalog sections and
    /// active search results without disturbing scroll position or Frequently Used order.
    func updatePreferredSkinTone(base: String, variant: String) {
        let library = EmojiLibrary.shared
        for sectionIndex in catalogSections.indices {
            catalogSections[sectionIndex].emoji = catalogSections[sectionIndex].emoji.map { symbol in
                let entryBase = library?.baseEmoji(for: symbol) ?? symbol
                return entryBase == base ? variant : symbol
            }
        }
        found = found.map { item in
            let entryBase = library?.baseEmoji(for: item.symbol) ?? item.symbol
            return entryBase == base ? EmojiLibrary.SearchResult(symbol: variant, name: item.name) : item
        }
        rebuildBrowseSections()
        browseGrid.reloadData()
        searchStrip.reloadData()
    }

    func showResults(_ entries: [EmojiLibrary.SearchResult]) {
        found = entries
        searching = false
        if !showsEmptyQueryCatalog { reloadSearchStrip(resetScroll: true) }
    }

    func resetPosition() {
        dismissSkinTonePopup()
        browseGrid.setContentOffset(.zero, animated: false)
        searchStrip.setContentOffset(.zero, animated: false)
        selectedGroup = .recent
        categoryBar.selected = .recent
    }

    private func rebuildBrowseSections() {
        var sections: [BrowseSection] = []
        if !recents.isEmpty {
            sections.append(BrowseSection(group: .recent, emoji: recents))
        }
        for section in catalogSections where !section.emoji.isEmpty {
            sections.append(BrowseSection(group: section.group, emoji: section.emoji))
        }
        browseSections = sections
        facesFirstCatalog = catalogSections.flatMap(\.emoji)
        browseLayout.titles = sections.map { $0.group.title }
        browseLayout.invalidateLayout()
    }

    private func reloadSearchStrip(resetScroll: Bool) {
        searchStrip.reloadData()
        if resetScroll {
            searchStrip.setContentOffset(.zero, animated: false)
        }
        updateEmptyVisibility()
    }

    private func updateModeVisibility() {
        let isSearch = mode == .search
        field.editing = isSearch
        browseGrid.isHidden = isSearch
        bottomBar.isHidden = isSearch
        searchStrip.isHidden = !isSearch
        updateEmptyVisibility()
        updateAccessibilityOrder()
    }

    private func updateEmptyVisibility() {
        let wasHidden = emptyLabel.isHidden
        emptyLabel.isHidden = mode != .search || showsEmptyQueryCatalog || searching || !found.isEmpty
        if emptyLabel.isHidden != wasHidden { updateAccessibilityOrder() }
    }

    private func updateAccessibilityOrder() {
        if mode == .search {
            accessibilityElements = [backButton, field, emptyLabel.isHidden ? searchStrip : emptyLabel]
        } else {
            accessibilityElements = [backButton, field, browseGrid, bottomBar]
        }
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        guard width > 0 else { return }

        let top = Self.topInset(compactLandscape: isCompactLandscape)
        // The Back Button and the field, 6 points apart, as on an Options Screen.
        backButton.frame = CGRect(x: edgeInset, y: top, width: KeyboardBarView.roundButtonSize, height: Self.searchFieldHeight)
        let fieldX = backButton.frame.maxX + 6
        field.frame = CGRect(x: fieldX, y: top, width: max(0, width - fieldX - edgeInset), height: Self.searchFieldHeight)

        if mode == .search {
            let gap: CGFloat = isCompactLandscape ? 2 : 4
            let stripHeight: CGFloat = isCompactLandscape ? 44 : 48
            searchStripLayout.itemSize = CGSize(width: Self.searchStripPitch, height: stripHeight)
            searchStrip.frame = CGRect(x: 0, y: field.frame.maxY + gap, width: width, height: stripHeight)
            emptyLabel.frame = searchStrip.frame
            return
        }

        let searchGap: CGFloat = isCompactLandscape ? 4 : 6
        let bottomGap: CGFloat = 2
        let barHeight: CGFloat = isCompactLandscape ? 38 : 42
        let gridTop = field.frame.maxY + searchGap
        let availableGridHeight = max(Self.headingHeight + Self.browseCellSize.height * CGFloat(browseRows),
                                      bounds.height - gridTop - bottomGap - barHeight)

        // Keep exact 46 x 38.4pt cells on iPhone; on iPad gently scale cell height to fill keyboard height.
        let rows = max(1, browseRows)
        let rowHeight: CGFloat = showsHideKeyboard
            ? max(Self.browseCellSize.height, min(52, (availableGridHeight - Self.headingHeight) / CGFloat(rows)))
            : Self.browseCellSize.height
        let cellWidth: CGFloat = showsHideKeyboard
            ? max(Self.browseCellSize.width, (rowHeight * 1.12).rounded())
            : Self.browseCellSize.width

        if browseLayout.cellSize != CGSize(width: cellWidth, height: rowHeight) || browseLayout.rows != rows {
            browseLayout.cellSize = CGSize(width: cellWidth, height: rowHeight)
            browseLayout.rows = rows
            browseLayout.invalidateLayout()
        }

        let gridHeight = Self.headingHeight + rowHeight * CGFloat(rows)
        let extraSpace = max(0, availableGridHeight - gridHeight)
        browseGrid.frame = CGRect(x: 0, y: gridTop + extraSpace / 2, width: width, height: gridHeight)

        bottomBar.frame = CGRect(x: 0, y: bounds.height - barHeight, width: width, height: barHeight)
        layoutBottomBar()
    }

    private func layoutBottomBar() {
        let width = bottomBar.bounds.width
        let height = bottomBar.bounds.height
        let buttonHeight = min(38, height)
        let y = (height - buttonHeight) / 2
        let inset = Self.searchInset

        let abcWidth: CGFloat = width < 385 && needsGlobe ? 40 : 44
        abcButton.frame = CGRect(x: inset, y: y, width: abcWidth, height: buttonHeight)

        var leftEdge = abcButton.frame.maxX + 2
        if needsGlobe {
            let globeWidth: CGFloat = width < 385 ? 32 : 36
            globeButton.frame = CGRect(x: leftEdge, y: y, width: globeWidth, height: buttonHeight)
            leftEdge = globeButton.frame.maxX + 2
        }

        var rightEdge = width - inset
        if showsHideKeyboard {
            let hideWidth: CGFloat = 40
            hideKeyboardButton.frame = CGRect(x: rightEdge - hideWidth, y: y, width: hideWidth, height: buttonHeight)
            rightEdge = hideKeyboardButton.frame.minX - 4
        }

        let deleteWidth: CGFloat = width < 385 && needsGlobe ? 38 : 44
        deleteButton.frame = CGRect(x: rightEdge - deleteWidth, y: y, width: deleteWidth, height: buttonHeight)
        rightEdge = deleteButton.frame.minX - 4

        let available = max(0, rightEdge - leftEdge)
        // On wide screens (iPad / landscape), keep the nine section icons grouped comfortably in the center.
        let maxCategoryWidth: CGFloat = 396
        let categoryWidth = min(available, maxCategoryWidth)
        let categoryX = leftEdge + (available - categoryWidth) / 2
        categoryBar.frame = CGRect(x: categoryX, y: 0, width: categoryWidth, height: height)
    }

    // MARK: Collection Views

    private func makeBrowseGrid() -> UICollectionView {
        browseLayout.rows = browseRows
        browseLayout.cellSize = Self.browseCellSize
        browseLayout.headerHeight = Self.headingHeight
        browseLayout.leadingInset = Self.searchInset
        browseLayout.trailingInset = Self.searchInset
        let collection = UICollectionView(frame: .zero, collectionViewLayout: browseLayout)
        collection.backgroundColor = .clear
        collection.showsHorizontalScrollIndicator = false
        collection.showsVerticalScrollIndicator = false
        collection.alwaysBounceHorizontal = true
        collection.alwaysBounceVertical = false
        collection.isDirectionalLockEnabled = true
        // iOS fades a scroll view's top edge inside a keyboard, which hid the headings and top row.
        collection.topEdgeEffect.isHidden = true
        collection.dataSource = self
        collection.delegate = self
        collection.register(EmojiCell.self, forCellWithReuseIdentifier: EmojiCell.reuseID)
        collection.register(EmojiSectionHeaderView.self,
                            forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                            withReuseIdentifier: EmojiSectionHeaderView.reuseID)
        return collection
    }

    private func makeSearchStrip() -> UICollectionView {
        searchStripLayout.scrollDirection = .horizontal
        searchStripLayout.minimumLineSpacing = 0
        searchStripLayout.minimumInteritemSpacing = 0
        searchStripLayout.sectionInset = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        searchStripLayout.itemSize = CGSize(width: Self.searchStripPitch, height: 48)
        let collection = UICollectionView(frame: .zero, collectionViewLayout: searchStripLayout)
        collection.backgroundColor = .clear
        collection.showsHorizontalScrollIndicator = false
        collection.showsVerticalScrollIndicator = false
        collection.alwaysBounceHorizontal = true
        collection.topEdgeEffect.isHidden = true
        collection.dataSource = self
        collection.delegate = self
        collection.register(EmojiCell.self, forCellWithReuseIdentifier: EmojiCell.reuseID)
        return collection
    }

    func numberOfSections(in collectionView: UICollectionView) -> Int {
        collectionView === browseGrid ? browseSections.count : 1
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        if collectionView === browseGrid {
            return browseSections[section].emoji.count
        }
        return showsEmptyQueryCatalog ? facesFirstCatalog.count : found.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: EmojiCell.reuseID, for: indexPath) as! EmojiCell
        let library = EmojiLibrary.shared
        let symbol = symbolAt(indexPath, in: collectionView)
        let fontSize = collectionView === browseGrid ? Self.browseEmojiFontSize : Self.searchEmojiFontSize
        let name = collectionView === searchStrip && !showsEmptyQueryCatalog
            ? found[indexPath.item].name : library?.name(for: symbol)
        let tones = library?.skinTones(for: symbol) ?? []
        let base = tones.first
        cell.configure(symbol, name: name, size: fontSize, tones: tones) { [weak self] variant in
            self?.onPress?()
            self?.onSelect?(variant, base)
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView,
                        viewForSupplementaryElementOfKind kind: String,
                        at indexPath: IndexPath) -> UICollectionReusableView {
        let header = collectionView.dequeueReusableSupplementaryView(
            ofKind: kind,
            withReuseIdentifier: EmojiSectionHeaderView.reuseID,
            for: indexPath
        ) as! EmojiSectionHeaderView
        header.configure(title: browseSections[indexPath.section].group.title)
        return header
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        let symbol = symbolAt(indexPath, in: collectionView)
        onPress?()
        onSelect?(symbol, nil)
    }

    // MARK: Category navigation & scroll sync

    private func jump(to group: EmojiGroup) {
        guard let index = browseSections.firstIndex(where: { $0.group == group }),
              let originX = browseLayout.originX(forSection: index) else { return }
        selectedGroup = group
        categoryBar.selected = group
        let maxOffset = max(0, browseGrid.contentSize.width - browseGrid.bounds.width)
        let targetX = max(0, min(maxOffset, originX - browseLayout.leadingInset))
        suppressingScrollSync = true
        browseGrid.setContentOffset(CGPoint(x: targetX, y: 0), animated: false)
        suppressingScrollSync = false
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === browseGrid, !suppressingScrollSync else { return }
        syncSelectedCategoryFromScroll()
    }

    private func syncSelectedCategoryFromScroll() {
        guard !browseSections.isEmpty else { return }
        let maxOffset = max(0, browseGrid.contentSize.width - browseGrid.bounds.width)
        let sectionIndex: Int
        if maxOffset > 0, browseGrid.contentOffset.x >= maxOffset - 2 {
            sectionIndex = browseSections.count - 1
        } else {
            let probeX = browseGrid.contentOffset.x + browseLayout.leadingInset + 16
            sectionIndex = browseLayout.sectionIndex(at: probeX)
        }
        guard browseSections.indices.contains(sectionIndex) else { return }
        let group = browseSections[sectionIndex].group
        if group != selectedGroup {
            selectedGroup = group
            categoryBar.selected = group
        }
    }

    // MARK: Long-press skin tones

    // Reject the gesture before it can cancel a slow tap on a regular emoji.
    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer.delegate === self, let grid = recognizer.view as? UICollectionView else {
            return super.gestureRecognizerShouldBegin(recognizer)
        }
        guard let index = grid.indexPathForItem(at: recognizer.location(in: grid)) else { return false }
        return EmojiLibrary.shared?.skinTones(for: symbolAt(index, in: grid)).isEmpty == false
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard let collection = recognizer.view as? UICollectionView else { return }
        let locationInCollection = recognizer.location(in: collection)
        let locationInSelf = recognizer.location(in: self)

        switch recognizer.state {
        case .began:
            guard let indexPath = collection.indexPathForItem(at: locationInCollection),
                  let cell = collection.cellForItem(at: indexPath) else { return }
            let symbol = symbolAt(indexPath, in: collection)
            let tones = EmojiLibrary.shared?.skinTones(for: symbol) ?? []
            guard tones.count > 1 else { return }
            onPress?()
            collection.isScrollEnabled = false
            skinToneCollection = collection
            skinToneBase = tones[0]
            let anchor = cell.convert(cell.bounds, to: self)
            let initial = tones.firstIndex(of: symbol) ?? 0
            let popup = EmojiSkinTonePopup(options: tones, initial: initial, anchor: anchor, in: bounds, traits: traitCollection)
            addSubview(popup)
            skinTonePopup = popup
        case .changed:
            guard let popup = skinTonePopup else { return }
            let previous = popup.selected
            popup.select(at: convert(locationInSelf, to: popup))
            if popup.selected != previous { onSelectionHaptic?() }
        case .ended:
            if let popup = skinTonePopup, let base = skinToneBase {
                let chosen = popup.selectedSymbol
                dismissSkinTonePopup()
                onSelect?(chosen, base)
            } else {
                dismissSkinTonePopup()
            }
        case .cancelled, .failed:
            dismissSkinTonePopup()
        default:
            break
        }
    }

    private func symbolAt(_ indexPath: IndexPath, in collection: UICollectionView) -> String {
        if collection === browseGrid {
            return browseSections[indexPath.section].emoji[indexPath.item]
        }
        return showsEmptyQueryCatalog ? facesFirstCatalog[indexPath.item] : found[indexPath.item].symbol
    }

    private func dismissSkinTonePopup() {
        skinTonePopup?.removeFromSuperview()
        skinTonePopup = nil
        skinToneBase = nil
        skinToneCollection?.isScrollEnabled = true
        skinToneCollection = nil
    }

    // MARK: Colors

    private func updateColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        field.updateColors(dark: dark)
        // A Back Button is a bare icon everywhere; its circle shows only under a finger.
        backButton.setFills(rest: .clear, pressed: KeyboardBarView.quietFill(dark: dark).pressed)
        emptyLabel.textColor = .secondaryLabel
        abcButton.setTitleColor(.label, for: .normal)
        abcButton.setTitleColor(UIColor.label.withAlphaComponent(0.5), for: .highlighted)
        globeButton.tintColor = .label
        hideKeyboardButton.tintColor = .label
        categoryBar.updateColors(dark: dark)
    }
}

// MARK: - Horizontal column-major browse layout with sticky headings

@MainActor
private final class EmojiBrowseLayout: UICollectionViewLayout {
    struct SectionMetric {
        let originX: CGFloat
        let width: CGFloat
        let columns: Int
        let itemCount: Int
        let headerWidth: CGFloat
        var maxX: CGFloat { originX + width }
    }

    var rows = 5
    var cellSize = EmojiKeyboardView.browseCellSize
    var headerHeight = EmojiKeyboardView.headingHeight
    var leadingInset: CGFloat = EmojiKeyboardView.searchInset
    var trailingInset: CGFloat = EmojiKeyboardView.searchInset
    var sectionSpacing: CGFloat = 12
    var titles: [String] = []

    private var metrics: [SectionMetric] = []
    private var totalWidth: CGFloat = 0

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        let sectionCount = collectionView.numberOfSections
        metrics.removeAll(keepingCapacity: true)
        var x = leadingInset
        let rowCount = max(1, rows)
        let headerFont = EmojiSectionHeaderView.font

        for section in 0..<sectionCount {
            let count = collectionView.numberOfItems(inSection: section)
            let columns = count > 0 ? (count + rowCount - 1) / rowCount : 0
            let width = CGFloat(columns) * cellSize.width
            let title = section < titles.count ? titles[section] : ""
            let measured = ceil((title as NSString).size(withAttributes: [.font: headerFont]).width) + 8
            let headerWidth = min(max(width, 0), measured)
            metrics.append(SectionMetric(originX: x, width: width, columns: columns, itemCount: count, headerWidth: headerWidth))
            x += width + (section + 1 < sectionCount ? sectionSpacing : 0)
        }
        totalWidth = sectionCount > 0 ? x + trailingInset : 0
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: totalWidth, height: headerHeight + cellSize.height * CGFloat(max(1, rows)))
    }

    func originX(forSection section: Int) -> CGFloat? {
        metrics.indices.contains(section) ? metrics[section].originX : nil
    }

    func sectionIndex(at x: CGFloat) -> Int {
        for (index, metric) in metrics.enumerated() {
            if x < metric.maxX + sectionSpacing / 2 { return index }
        }
        return max(0, metrics.count - 1)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !metrics.isEmpty else { return [] }
        var result: [UICollectionViewLayoutAttributes] = []
        let rowCount = max(1, rows)

        for (section, metric) in metrics.enumerated() {
            guard metric.maxX >= rect.minX, metric.originX <= rect.maxX else { continue }
            if let header = layoutAttributesForSupplementaryView(ofKind: UICollectionView.elementKindSectionHeader,
                                                                 at: IndexPath(item: 0, section: section)) {
                result.append(header)
            }
            guard metric.itemCount > 0 else { continue }
            let firstCol = max(0, Int(floor((rect.minX - metric.originX) / cellSize.width)))
            let lastCol = min(metric.columns - 1, Int(floor((rect.maxX - metric.originX) / cellSize.width)))
            guard firstCol <= lastCol else { continue }
            for col in firstCol...lastCol {
                for row in 0..<rowCount {
                    let item = col * rowCount + row
                    guard item < metric.itemCount else { break }
                    if let attributes = layoutAttributesForItem(at: IndexPath(item: item, section: section)) {
                        result.append(attributes)
                    }
                }
            }
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard metrics.indices.contains(indexPath.section) else { return nil }
        let metric = metrics[indexPath.section]
        let rowCount = max(1, rows)
        let col = indexPath.item / rowCount
        let row = indexPath.item % rowCount
        let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attributes.frame = CGRect(
            x: metric.originX + CGFloat(col) * cellSize.width,
            y: headerHeight + CGFloat(row) * cellSize.height,
            width: cellSize.width,
            height: cellSize.height
        )
        return attributes
    }

    override func layoutAttributesForSupplementaryView(ofKind elementKind: String, at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard elementKind == UICollectionView.elementKindSectionHeader,
              metrics.indices.contains(indexPath.section) else { return nil }
        let metric = metrics[indexPath.section]
        let attributes = UICollectionViewLayoutAttributes(forSupplementaryViewOfKind: elementKind, with: indexPath)
        let offsetX = collectionView?.contentOffset.x ?? 0
        let maxX = max(metric.originX, metric.maxX - metric.headerWidth)
        let stickyX = min(max(offsetX + leadingInset, metric.originX), maxX)
        attributes.frame = CGRect(x: stickyX, y: 0, width: metric.headerWidth, height: headerHeight)
        attributes.zIndex = 2
        return attributes
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        true
    }

    override func invalidationContext(forBoundsChange newBounds: CGRect) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forBoundsChange: newBounds)
        guard let collectionView else { return context }
        // Re-pin headers on scroll without recomputing every cell.
        if newBounds.size == collectionView.bounds.size, !metrics.isEmpty {
            let paths = metrics.indices.map { IndexPath(item: 0, section: $0) }
            context.invalidateSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader, at: paths)
        }
        return context
    }
}

@MainActor
private final class EmojiSectionHeaderView: UICollectionReusableView {
    static let reuseID = "header"
    static let font = UIFont.systemFont(ofSize: 12, weight: .semibold)
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = Self.font
        label.textColor = .secondaryLabel
        label.lineBreakMode = .byClipping
        addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = [.header]
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String) {
        label.text = title
        accessibilityLabel = title
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = CGRect(x: 2, y: 0, width: max(0, bounds.width - 2), height: bounds.height)
    }
}

// MARK: - Section icon bar

@MainActor
private final class EmojiCategoryBar: UIView {
    var onSelect: ((EmojiGroup, _ feedback: Bool) -> Void)?
    var selected: EmojiGroup = .recent {
        didSet {
            guard selected != oldValue else { return }
            updateSelection()
        }
    }

    private let groups = EmojiGroup.allCases
    private let highlight = UIView()
    private var items: [CategoryIconView] = []
    private var scrubbing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = false
        highlight.isUserInteractionEnabled = false
        addSubview(highlight)

        for group in groups {
            let imageView = CategoryIconView()
            imageView.contentMode = .center
            imageView.isUserInteractionEnabled = false
            imageView.isAccessibilityElement = true
            imageView.accessibilityLabel = group.title
            imageView.accessibilityTraits = [.button]
            imageView.onActivate = { [weak self] in self?.onSelect?(group, true) }
            addSubview(imageView)
            items.append(imageView)
        }
        updateSelection()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let count = groups.count
        guard count > 0, bounds.width > 0 else { return }
        let slotWidth = bounds.width / CGFloat(count)
        let circle = min(30, min(slotWidth - 2, bounds.height - 8))
        let symbolSize: CGFloat = slotWidth < 30 ? 14 : 15.5
        let config = UIImage.SymbolConfiguration(pointSize: symbolSize, weight: .medium)

        for (index, item) in items.enumerated() {
            let frame = CGRect(x: CGFloat(index) * slotWidth, y: 0, width: slotWidth, height: bounds.height)
            item.frame = frame
            let group = groups[index]
            let isSelected = group == selected
            item.image = UIImage(systemName: Self.symbolName(for: group, selected: isSelected), withConfiguration: config)
            if isSelected {
                highlight.frame = CGRect(x: frame.midX - circle / 2, y: frame.midY - circle / 2, width: circle, height: circle)
                highlight.layer.cornerRadius = circle / 2
            }
        }
    }

    func updateColors(dark: Bool) {
        highlight.backgroundColor = dark ? UIColor(white: 1, alpha: 0.18) : UIColor(white: 0, alpha: 0.10)
        updateSelection()
    }

    private func updateSelection() {
        for (index, item) in items.enumerated() {
            let isSelected = groups[index] == selected
            item.tintColor = isSelected ? .label : .secondaryLabel
            item.accessibilityTraits = isSelected ? [.button, .selected] : [.button]
        }
        setNeedsLayout()
    }

    private static func symbolName(for group: EmojiGroup, selected: Bool) -> String {
        switch group {
        case .recent: selected ? "clock.fill" : "clock"
        case .smileys: "face.smiling"
        case .animals: selected ? "pawprint.fill" : "pawprint"
        case .food: selected ? "cup.and.saucer.fill" : "cup.and.saucer"
        case .activity: "soccerball"
        case .travel: selected ? "car.fill" : "car"
        case .objects: selected ? "lightbulb.fill" : "lightbulb"
        case .symbols: "number"
        case .flags: selected ? "flag.fill" : "flag"
        }
    }

    private func group(at point: CGPoint) -> EmojiGroup? {
        guard !groups.isEmpty, bounds.width > 0 else { return nil }
        let slot = bounds.width / CGFloat(groups.count)
        let index = min(groups.count - 1, max(0, Int(point.x / slot)))
        return groups[index]
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let point = touches.first?.location(in: self), let group = group(at: point) else { return }
        scrubbing = true
        onSelect?(group, true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard scrubbing, let point = touches.first?.location(in: self), let group = group(at: point) else { return }
        if group != selected { onSelect?(group, false) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        scrubbing = false
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        scrubbing = false
    }

    // VoiceOver activates individual section icons directly.
    override func accessibilityElementCount() -> Int { items.count }
    override func accessibilityElement(at index: Int) -> Any? { items.indices.contains(index) ? items[index] : nil }
    override func index(ofAccessibilityElement element: Any) -> Int {
        guard let view = element as? CategoryIconView else { return NSNotFound }
        return items.firstIndex(of: view) ?? NSNotFound
    }
}

@MainActor
private final class CategoryIconView: UIImageView {
    var onActivate: (() -> Void)?
    override func accessibilityActivate() -> Bool {
        onActivate?()
        return true
    }
}

// MARK: - Host-text backspace button

@MainActor
private final class EmojiDeleteButton: UIControl {
    var onTouchDown: (() -> Void)?
    var onTouchEnd: (() -> Void)?
    var onAccessibilityActivate: (() -> Void)?

    private let icon = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        icon.contentMode = .center
        icon.isUserInteractionEnabled = false
        addSubview(icon)
        isAccessibilityElement = true
        addAction(UIAction { [weak self] _ in self?.onTouchDown?() }, for: .touchDown)
        addAction(UIAction { [weak self] _ in self?.onTouchEnd?() }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        updateSymbol()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            updateSymbol()
        }
    }

    private func updateSymbol() {
        let name = isHighlighted ? "delete.left.fill" : "delete.left"
        let config = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        icon.image = UIImage(systemName: name, withConfiguration: config)
        icon.tintColor = .label
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        icon.frame = bounds
    }

    override func accessibilityActivate() -> Bool {
        onAccessibilityActivate?()
        return true
    }
}

// MARK: - Skin-tone popover

@MainActor
private final class EmojiSkinTonePopup: UIView {
    private let options: [String]
    private let backgroundShape = CAShapeLayer()
    private let highlight = UIView()
    private var labels: [UILabel] = []
    private var optionWidth: CGFloat = 42
    private var optionsOriginX: CGFloat = 4
    private(set) var selected: Int

    var selectedSymbol: String { options[selected] }

    init(options: [String], initial: Int, anchor: CGRect, in containerBounds: CGRect, traits: UITraitCollection) {
        self.options = options
        self.selected = min(max(0, initial), max(0, options.count - 1))

        let pad: CGFloat = 4
        let height: CGFloat = 48
        let maxTotalWidth = max(120, containerBounds.width - 12)
        let widthPerOption = min(42, floor((maxTotalWidth - pad * 2) / CGFloat(max(1, options.count))))
        let totalWidth = widthPerOption * CGFloat(options.count) + pad * 2

        let desiredX = anchor.midX - totalWidth / 2
        let x = min(max(6, desiredX), max(6, containerBounds.width - 6 - totalWidth))
        let y = max(2, anchor.minY - height - 4)

        super.init(frame: CGRect(x: x, y: y, width: totalWidth, height: height))
        isUserInteractionEnabled = false
        optionWidth = widthPerOption
        optionsOriginX = pad

        let palette = KeyPalette(traits: traits)
        let path = UIBezierPath(roundedRect: bounds, cornerRadius: 12)
        backgroundShape.path = path.cgPath
        backgroundShape.shadowPath = path.cgPath
        backgroundShape.fillColor = palette.popup.cgColor
        backgroundShape.shadowColor = UIColor.black.cgColor
        backgroundShape.shadowOpacity = 0.25
        backgroundShape.shadowRadius = 6
        backgroundShape.shadowOffset = CGSize(width: 0, height: 2)
        layer.addSublayer(backgroundShape)

        highlight.backgroundColor = .systemBlue
        highlight.layer.cornerRadius = 8
        highlight.layer.cornerCurve = .continuous
        addSubview(highlight)

        for (index, symbol) in options.enumerated() {
            let label = UILabel()
            label.text = symbol
            label.font = .systemFont(ofSize: 30)
            label.textAlignment = .center
            label.frame = CGRect(x: pad + CGFloat(index) * widthPerOption, y: 4, width: widthPerOption, height: height - 8)
            addSubview(label)
            labels.append(label)
        }
        updateHighlight()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func select(at point: CGPoint) {
        guard !labels.isEmpty, optionWidth > 0 else { return }
        let index = min(labels.count - 1, max(0, Int((point.x - optionsOriginX) / optionWidth)))
        guard index != selected else { return }
        selected = index
        updateHighlight()
    }

    private func updateHighlight() {
        guard labels.indices.contains(selected) else { return }
        highlight.frame = labels[selected].frame.insetBy(dx: 1, dy: 1)
    }
}

// MARK: - Emoji hold recents

/// The emoji shown while the emoji key is held, in the keys' place: rows of up to four tiles that
/// stretch to fill it, as on Raycast's keyboard. The tile under the finger is highlighted, and the
/// controller types it when the finger lifts.
@MainActor
final class EmojiRecentsView: UIView {
    private static let inset = CGSize(width: 14, height: 4)
    private static let gap: CGFloat = 5
    private let highlight = UIView()
    private var labels: [UILabel] = []
    private var emoji: [String] = []
    private var selectedIndex: Int? { didSet { if selectedIndex != oldValue { setNeedsLayout() } } }
    var selected: String? { selectedIndex.map { emoji[$0] } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        // Reached only by touch and hold, which VoiceOver users do with the emoji keyboard instead.
        accessibilityElementsHidden = true
        highlight.backgroundColor = .systemBlue
        highlight.layer.cornerRadius = 10
        highlight.layer.cornerCurve = .continuous
        addSubview(highlight)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ emoji: [String]) {
        self.emoji = emoji
        for label in labels { label.removeFromSuperview() }
        labels = emoji.map { symbol in
            let label = UILabel()
            label.text = symbol
            label.font = .systemFont(ofSize: 34)
            label.textAlignment = .center
            addSubview(label)
            return label
        }
        selectedIndex = nil
        setNeedsLayout()
    }

    /// Highlights the tile under `point`, or none when it is off the tiles.
    func select(at point: CGPoint) {
        selectedIndex = tiles().firstIndex { $0.insetBy(dx: -Self.gap / 2, dy: -Self.gap / 2).contains(point) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let frames = tiles()
        for (label, frame) in zip(labels, frames) { label.frame = frame }
        highlight.isHidden = selectedIndex == nil
        if let selectedIndex, frames.indices.contains(selectedIndex) { highlight.frame = frames[selectedIndex] }
    }

    /// One row for up to four emoji, each as wide as the row allows; two rows of four columns for more.
    private func tiles() -> [CGRect] {
        guard !emoji.isEmpty else { return [] }
        let columns = min(emoji.count, 4), rows = emoji.count > 4 ? 2 : 1
        let width = (bounds.width - 2 * Self.inset.width - Self.gap * CGFloat(columns - 1)) / CGFloat(columns)
        let height = (bounds.height - 2 * Self.inset.height - Self.gap * CGFloat(rows - 1)) / CGFloat(rows)
        return emoji.indices.map { index in
            let column = CGFloat(index % 4), row = CGFloat(index / 4)
            return CGRect(x: Self.inset.width + column * (width + Self.gap), y: Self.inset.height + row * (height + Self.gap),
                          width: width, height: height)
        }
    }
}

// MARK: - Search emoji field

/// The `Search emoji` field: a capsule beside the Back Button, with a leading magnifier. The controller
/// supplies its text; it never becomes a host text field.
@MainActor
private final class EmojiSearchField: UIView {
    var onTap: (() -> Void)?
    let clear = UIButton(type: .custom)
    private let magnifier = UIImageView()
    private let label = UILabel()
    private let caret = UIView()
    private var placeholderColor = UIColor.secondaryLabel

    /// Shows a blinking caret and clear control while in emoji search mode.
    var editing = false {
        didSet {
            guard editing != oldValue else { return }
            caret.isHidden = !editing
            clear.isHidden = !editing || query.isEmpty
            blink()
            updateAccessibility()
            setNeedsLayout()
        }
    }

    var query = "" {
        didSet {
            label.text = query.isEmpty ? "Search emoji" : query
            label.textColor = query.isEmpty ? placeholderColor : .label
            clear.isHidden = !editing || query.isEmpty
            updateAccessibility()
            setNeedsLayout()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = EmojiKeyboardView.searchFieldHeight / 2

        let searchIcon = UIImage(systemName: "magnifyingglass",
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        magnifier.image = searchIcon
        magnifier.contentMode = .center
        magnifier.isUserInteractionEnabled = false

        label.font = .systemFont(ofSize: 17)
        label.text = "Search emoji"
        label.isUserInteractionEnabled = false

        caret.layer.cornerRadius = 1
        caret.isHidden = true
        caret.isUserInteractionEnabled = false

        clear.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        clear.accessibilityLabel = "Clear search"
        clear.isHidden = true

        addSubview(magnifier)
        addSubview(label)
        addSubview(caret)
        addSubview(clear)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        addGestureRecognizer(tap)

        isAccessibilityElement = true
        accessibilityLabel = "Search emoji"
        updateAccessibility()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped() {
        onTap?()
    }

    override func accessibilityActivate() -> Bool {
        if !editing {
            onTap?()
            return true
        }
        return super.accessibilityActivate()
    }

    /// Core Animation drops the blink when the keyboard leaves the screen, so it restarts on return.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { blink() }
    }

    private func blink() {
        caret.layer.removeAllAnimations()
        guard editing else { return }
        let blink = CABasicAnimation(keyPath: "opacity")
        blink.fromValue = 1
        blink.toValue = 0
        blink.duration = 0.5
        blink.autoreverses = true
        blink.repeatCount = .infinity
        blink.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        caret.layer.add(blink, forKey: "blink")
    }

    private func updateAccessibility() {
        accessibilityTraits = editing ? [.searchField] : [.searchField, .button]
        accessibilityHint = editing ? nil : "Double-tap to search emoji"
        accessibilityValue = query
        accessibilityCustomActions = editing && !query.isEmpty
            ? [UIAccessibilityCustomAction(name: "Clear search") { [weak self] _ in
                self?.clear.sendActions(for: .touchUpInside)
                return true
            }]
            : nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let iconSize: CGFloat = 20
        magnifier.frame = CGRect(x: 11, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize)
        let labelX = magnifier.frame.maxX + 6
        let trailing: CGFloat = editing ? 38 : 12
        label.frame = CGRect(x: labelX, y: 0, width: max(0, bounds.width - labelX - trailing), height: bounds.height)
        clear.frame = CGRect(x: bounds.width - 38, y: 0, width: 38, height: bounds.height)
        let textWidth = query.isEmpty ? 0 : min(label.bounds.width, label.sizeThatFits(label.bounds.size).width)
        caret.frame = CGRect(x: label.frame.minX + textWidth + (query.isEmpty ? -1 : 1),
                             y: (bounds.height - 22) / 2, width: 2, height: 22)
    }

    func updateColors(dark: Bool) {
        // An Options Screen's Search Field fill.
        backgroundColor = UIColor.label.withAlphaComponent(dark ? 0.1 : 0.06)
        let palette = KeyPalette(dark: dark)
        caret.backgroundColor = palette.primary
        placeholderColor = palette.hint
        magnifier.tintColor = placeholderColor
        clear.tintColor = placeholderColor
        let current = query
        query = current
    }
}

// MARK: - Emoji cell

@MainActor
private final class EmojiCell: UICollectionViewCell {
    static let reuseID = "emoji"
    private let label = UILabel()
    private var onSelectTone: ((String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.textAlignment = .center
        contentView.addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = [.button]
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ symbol: String, name: String?, size: CGFloat, tones: [String], onSelectTone: @escaping (String) -> Void) {
        label.text = symbol
        label.font = .systemFont(ofSize: size)
        accessibilityLabel = name ?? symbol
        self.onSelectTone = onSelectTone
        if tones.count > 1 {
            accessibilityCustomActions = tones.enumerated().map { index, variant in
                UIAccessibilityCustomAction(name: EmojiLibrary.skinToneLabel(at: index)) { [weak self] _ in
                    self?.onSelectTone?(variant)
                    return true
                }
            }
        } else {
            accessibilityCustomActions = nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = contentView.bounds
    }
}

import SwiftUI
import TalkMateCore

/// Pieces shared by Notes, Vocabulary and Shortcuts: the title with its "New …" button,
/// the search row with sort, a dismissible promo, and a card of rows. The Undo banner and
/// the delete dialog are here too, for every screen.

enum CollectionOrder: String, CaseIterable {
    case newest = "Newest", oldest = "Oldest", alphabetical = "A–Z"

    /// Items are stored oldest first, in the order they were added.
    func apply<Item>(_ items: [Item], name: (Item) -> String) -> [Item] {
        switch self {
        case .newest: items.reversed()
        case .oldest: items
        case .alphabetical: items.sorted { name($0).localizedCaseInsensitiveCompare(name($1)) == .orderedAscending }
        }
    }
}

/// A page's title, lined up with the cards below it. A collection page puts its quiet "New …"
/// button on the same line. It stands in for the navigation bar's large title, whose button sits
/// a line above the title.
struct PageTitle: View {
    let title: String
    /// What the button adds, such as "New shortcut". Without it the title stands alone.
    var action: String?
    /// The button's words where the title leaves no room for `action`, as on an iPhone.
    var compactAction: String?
    var add: () -> Void = {}
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Accessibility text sizes need the width for the title, so the button keeps only its plus.
        let wordless = typeSize.isAccessibilitySize
        HStack(spacing: 12) {
            // 26pt, whole at the default text size. Larger text shrinks it only as far as the line needs.
            Text(title).font(.sans(.largeTitle, .semibold, scale: 26 / 34)).tracking(-0.39).foregroundStyle(Palette.text)
                .lineLimit(1).minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let action {
                Button(action: add) {
                    HStack(spacing: 6) {
                        Icon(.add, size: 16)
                        if !wordless { Text(sizeClass == .compact ? compactAction ?? action : action) }
                    }
                    .font(.sans(.subheadline, .medium)).foregroundStyle(Palette.text)
                    .padding(.leading, 10).padding(.trailing, wordless ? 10 : 14).frame(minHeight: 36)
                    .card(radius: Corner.control)
                    // A finger-sized target around the slim button.
                    .padding(.vertical, 4).contentShape(Rectangle())
                }
                .buttonStyle(.press)
                .accessibilityLabel(action)
            }
        }
        // The same height with or without the button.
        .frame(minHeight: 44)
        .padding(.top, 12)
        // The largest size at which the longest title and its button still share an iPhone's line.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

struct CollectionHeader: View {
    let prompt: String
    @Binding var query: String
    @Binding var order: CollectionOrder
    var body: some View {
        HStack(spacing: 8) {
            SearchField(prompt: prompt, text: $query)
            Menu {
                Picker("Sort", selection: $order) {
                    ForEach(CollectionOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            } label: {
                Icon(.arrowSort, size: 18).foregroundStyle(Palette.secondary).frame(width: 44, height: 44).toolTile()
            }
            .accessibilityLabel("Sort")
        }
    }
}

/// The count over a collection's list, such as "3 shortcuts".
struct CollectionCount: View {
    let text: String
    var body: some View {
        Eyebrow(text: text).padding(.horizontal, 4).padding(.top, 4).padding(.bottom, -8)
    }
}

private extension View {
    /// The box of the search row's parts: the field shade with a field's hairline.
    func toolTile() -> some View {
        background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(Palette.field))
            .overlay(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).strokeBorder(Palette.borderStrong))
            .contentShape(RoundedRectangle(cornerRadius: Corner.control, style: .continuous))
    }
}

/// The boxed search field: a magnifying glass and the words, 44pt tall.
struct SearchField: View {
    let prompt: String
    @Binding var text: String
    var body: some View {
        HStack(spacing: 8) {
            Icon(.search, size: 17).foregroundStyle(Palette.muted)
            TextField(prompt, text: $text, prompt: Text(prompt).font(.sans(.subheadline)).foregroundStyle(Palette.muted))
                .foregroundStyle(Palette.text)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.search)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Icon(.dismissCircle, size: 18).foregroundStyle(Palette.whisper)
                        // A finger-sized target that leaves the field's layout alone.
                        .padding(13).contentShape(Rectangle()).padding(-13)
                }
                .buttonStyle(.pressIcon)
                .accessibilityLabel("Clear search")
            }
        }
        .font(.sans(.subheadline))
        .padding(.horizontal, 12).frame(minHeight: 44)
        .toolTile()
    }
}

/// The desktop's promo over a backdrop, closed with ✕ and reopened from the chip in its place.
struct PromoBanner<Content: View>: View {
    let backdrop: String
    let title: Text
    let close: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                title.font(.sans(.title2, .semibold)).tracking(-0.33).foregroundStyle(Palette.onInk)
                Spacer(minLength: 8)
                Button(action: close) {
                    Icon(.dismiss, size: 14).foregroundStyle(Palette.onInk)
                        .frame(width: 34, height: 34)
                        .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(Color.white.opacity(0.14)))
                        // A finger-sized target around the tile, which stays where it is.
                        .padding(5).contentShape(Rectangle()).padding(-5)
                }
                .buttonStyle(.pressIcon)
                .accessibilityLabel("Hide")
            }
            content.padding(.top, 8)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Backdrop(name: backdrop))
        .clipShape(RoundedRectangle(cornerRadius: Corner.banner, style: .continuous))
    }
}

/// The dashed chip that brings a hidden promo back.
struct PromoReopenChip: View {
    let label: String
    let show: () -> Void
    var body: some View {
        Button(action: show) {
            HStack(spacing: 6) {
                Icon(.info, size: 15)
                Text(label)
            }
            .font(.sans(.footnote, .medium))
            .foregroundStyle(Palette.muted)
            .padding(.leading, 10).padding(.trailing, 14).padding(.vertical, 6).frame(minHeight: 34)
            .overlay(RoundedRectangle(cornerRadius: Corner.control, style: .continuous)
                .strokeBorder(Palette.borderSubtle, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            // A finger-sized target around the slim chip.
            .padding(.vertical, 5).contentShape(Rectangle()).padding(.vertical, -5)
        }
        .buttonStyle(.press)
    }
}

/// A translucent chip on a backdrop, such as an example term.
struct OnInkChip: View {
    let text: String
    var body: some View {
        Text(text).font(.sans(.subheadline, .medium)).foregroundStyle(Palette.onInk)
            .lineLimit(1)
            .padding(.horizontal, 16).padding(.vertical, 10).frame(minHeight: 44)
            .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(Color.white.opacity(0.16)))
    }
}

/// One row of a collection card: tap to edit, with the desktop's trash and, on iPad, its pencil.
/// An iPhone gives the words the pencil's room.
struct CollectionRow<Label: View>: View {
    /// Names the row for VoiceOver: "Edit TalkMate".
    let name: String
    let edit: () -> Void
    let delete: () -> Void
    @ViewBuilder let label: Label
    var body: some View {
        HStack(spacing: 2) {
            Button(action: edit) {
                label.frame(maxWidth: .infinity, minHeight: 54, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Finger-sized targets side by side. The row's trailing space is smaller by what they
            // add, so the bin stays in line with the card's padding.
            HStack(spacing: 0) {
                if UIDevice.current.userInterfaceIdiom == .pad {
                    Button(action: edit) { Icon(.edit, size: 17).frame(width: 44, height: 44).contentShape(Rectangle()) }
                        .buttonStyle(.pressIcon).accessibilityLabel("Edit \(name)")
                }
                Button(action: delete) { Icon(.delete, size: 17).frame(width: 44, height: 44).contentShape(Rectangle()) }
                    .buttonStyle(.pressIcon).accessibilityLabel("Delete \(name)")
            }
        }
        .foregroundStyle(Palette.whisper)
        .padding(.leading, 16).padding(.trailing, 2).padding(.vertical, 4).frame(minHeight: 62)
    }
}

/// A row's two columns either side of an arrow, so every row in a list lines up.
struct MappedRow: View {
    let lead: String
    let trail: String
    var typedVersion: String? = nil
    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let typedVersion {
                    let pad = UIDevice.current.userInterfaceIdiom == .pad
                    let layout = pad ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 1))
                    layout {
                        Text(lead).font(.sans(.subheadline, .medium)).foregroundStyle(Palette.text)
                        HStack(spacing: 4) {
                            Icon(.keyboard, size: 12)
                            Text(typedVersion).font(.sans(.footnote))
                        }
                        .foregroundStyle(Palette.secondary)
                        .padding(.horizontal, pad ? 6 : 0).padding(.vertical, pad ? 2 : 0)
                        .background(RoundedRectangle(cornerRadius: Corner.small).fill(pad ? Palette.tile : .clear))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("When I type, \(typedVersion)")
                    }
                } else {
                    Text(lead).font(.sans(.subheadline, .medium)).foregroundStyle(Palette.text)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Icon(.arrowRight, size: 13).foregroundStyle(Palette.whisper)
            Text(trail).font(.sans(.subheadline)).foregroundStyle(Palette.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .lineLimit(1)
    }
}

/// The desktop's quiet line for a list with nothing to show, with an icon when it never had anything.
struct EmptyState: View {
    let title: String
    var icon: IconName?
    var body: some View {
        VStack(spacing: 0) {
            if let icon {
                Icon(icon, size: 22).foregroundStyle(Palette.secondary)
                    .frame(width: 48, height: 48)
                    .background(RoundedRectangle(cornerRadius: Corner.card, style: .continuous).fill(Palette.tile))
                    .padding(.bottom, 14)
            }
            Text(title).font(.sans(.subheadline)).foregroundStyle(Palette.muted)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 48)
    }
}

/// Offers Undo for the latest delete: what was deleted, then Undo. It floats over the bottom of a
/// screen or a sheet, like the desktop's toast, and goes when `UndoDelete` ends the offer.
private struct UndoBanner: View {
    /// Whether this banner is a sheet's, which is in front of the banners under it.
    let sheet: Bool
    /// This sheet's name among the layers.
    @State private var layer = UUID()
    @EnvironmentObject private var deletes: UndoDelete
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// VoiceOver goes to the banner when it appears, and is free to leave it.
    @AccessibilityFocusState private var focused: UndoDelete.Key?

    var body: some View {
        // Only the layer in front shows the banner and takes VoiceOver: on an iPad the layers under
        // a sheet stay in view.
        let offer = deletes.isFront(sheet ? layer : nil) ? deletes.offer : nil
        ZStack {
            if let offer {
                HStack(spacing: 12) {
                    Text(offer.text).font(.sans(.subheadline, .medium)).foregroundStyle(Palette.text).lineLimit(2)
                    Spacer(minLength: 0)
                    Button("Undo") { deletes.keep(offer.key) }.buttonStyle(CompactButtonStyle(quiet: true))
                }
                .padding(.leading, 16).padding(.trailing, 12).padding(.vertical, 8).frame(minHeight: 48)
                .card(radius: Corner.banner)
                // One shape casts the shadow, rather than every piece inside it.
                .compositingGroup()
                .popupShadow()
                .frame(maxWidth: 480)
                // One button for VoiceOver, so going to it reads the banner once: what was deleted,
                // then Undo.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(offer.text), Undo")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { deletes.keep(offer.key) }
                .accessibilityFocused($focused, equals: offer.key)
                .onAppear { focused = offer.key }
                .padding(.horizontal, 16).padding(.bottom, 8)
                .id(offer.key)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: offer)
        .onAppear { if sheet { deletes.opened(layer) } }
        .onDisappear { if sheet { deletes.closed(layer) } }
    }
}

/// What a toast says is done, such as "Copied". Each one shows for the full time.
struct ConfirmToast: Equatable {
    let id = UUID()
    let text: String
}

/// Says over the bottom of a page that what was asked for is done: a tick and a word or two, for
/// two seconds. It has no button and takes no taps. The screens draw the same one (`Toast.tsx`).
private struct ConfirmToastLayer: ViewModifier {
    @Binding var toast: ConfirmToast?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                ZStack {
                    if let toast {
                        HStack(spacing: 10) {
                            Icon(.checkmark, size: 17).foregroundStyle(Palette.success)
                            Text(toast.text).font(.sans(.subheadline, .medium)).foregroundStyle(Palette.text).lineLimit(1)
                        }
                        .padding(.leading, 16).padding(.trailing, 20).padding(.vertical, 8).frame(minHeight: 48)
                        .card(radius: Corner.banner)
                        .compositingGroup()
                        .popupShadow()
                        // VoiceOver hears the announcement instead.
                        .accessibilityHidden(true)
                        .padding(.horizontal, 16).padding(.bottom, 8)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.snappy(duration: 0.25), value: toast != nil)
                .allowsHitTesting(false)
            }
            .task(id: toast?.id) {
                guard let shown = toast else { return }
                UIAccessibility.post(notification: .announcement, argument: shown.text)
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { toast = nil }
            }
    }
}

extension View {
    /// Shows `toast` over the bottom of this page, then clears it.
    func confirmToast(_ toast: Binding<ConfirmToast?>) -> some View {
        modifier(ConfirmToastLayer(toast: toast))
    }

    /// Shows the Undo banner over the bottom of this sheet. Every sheet needs its own: it covers the
    /// banner of the screen under it. `sheet` is false only for the tabs, which are under every sheet.
    func undoBanner(sheet: Bool = true) -> some View {
        overlay(alignment: .bottom) { UndoBanner(sheet: sheet) }
    }

    /// For what covers the screen and cannot show the Undo banner, such as an alert. The deletes
    /// that wait are taken back when it opens, so nothing is deleted behind it. Not for a menu:
    /// the banner stays in view beside it, and one tap closes the menu.
    func keepsDeletes(when covered: Bool) -> some View {
        modifier(KeepDeletes(covered: covered))
    }
}

private struct KeepDeletes: ViewModifier {
    let covered: Bool
    @EnvironmentObject private var deletes: UndoDelete

    func body(content: Content) -> some View {
        content.onChange(of: covered) { if covered { deletes.keepAll() } }
    }
}

/// What a delete dialog asks, and what happens on yes.
struct DeleteRequest {
    let title: String
    let message: String
    let confirm: () -> Void
}

extension EnvironmentValues {
    /// Shows a delete dialog, which `RootView` draws over everything, the tab bar included.
    @Entry var askToDelete: (DeleteRequest) -> Void = { _ in }
}

/// The confirmation for a delete that Undo cannot take back: what goes and
/// what stops happening, then Cancel and a red confirm. Tapping outside cancels.
struct DeleteDialog: View {
    let request: DeleteRequest
    let close: () -> Void
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        ZStack {
            Palette.scrim.ignoresSafeArea().onTapGesture(perform: close)
            VStack(alignment: .leading, spacing: 24) {
                // Long words scroll, so the buttons always stay on screen.
                ViewThatFits(in: .vertical) {
                    words
                    ScrollView { words }
                }
                // Large text stacks the buttons, where both stay whole.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        Spacer(minLength: 0)
                        cancel(wide: false)
                        delete(wide: false)
                    }
                    VStack(spacing: 12) {
                        delete(wide: true)
                        cancel(wide: true)
                    }
                }
                .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: 480, alignment: .leading)
            .card(radius: Corner.banner)
            // One shape casts the shadow, rather than every piece inside it.
            .compositingGroup()
            .dialogShadow()
            .padding(24)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape, close)
        }
        .onAppear { titleFocused = true }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(request.title).font(.sans(.title2, .medium, scale: 24 / 22)).tracking(-0.19).foregroundStyle(Palette.text)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($titleFocused)
            Text(request.message).font(.sans(.subheadline)).foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cancel(wide: Bool) -> some View {
        Button(action: close) { Text("Cancel").frame(maxWidth: wide ? .infinity : nil) }
            .buttonStyle(SecondaryButtonStyle())
    }

    private func delete(wide: Bool) -> some View {
        Button {
            request.confirm()
            close()
        } label: {
            Text("Yes, delete it").frame(maxWidth: wide ? .infinity : nil)
        }
        .buttonStyle(PrimaryButtonStyle(fill: Palette.error, label: Palette.textOnError))
    }
}

/// The desktop's editor dialog as a sheet: a title, labeled fields, and one primary action.
struct EditorSheet<Fields: View>: View {
    let title: String
    let action: String
    let canSave: Bool
    /// What stopped the last save, shown over the button.
    let error: String?
    /// Saves, and says whether the sheet can close.
    let save: () async -> Bool
    let detent: Binding<PresentationDetent>
    @ViewBuilder let fields: Fields
    @State private var saving = false
    @State private var failedSaves = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) { fields }
                    .padding(20)
            }
            // Above the button, not over it.
            .undoBanner()
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    if let error { Text(error).font(.sans(.footnote)).foregroundStyle(Palette.error) }
                    Button {
                        guard !saving else { return }
                        saving = true
                        Task {
                            if await save() { dismiss() } else { failedSaves += 1 }
                            saving = false
                        }
                    } label: { Text(action).frame(maxWidth: .infinity) }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!canSave)
                }
                .padding(20)
                .background(Palette.sheet)
            }
            // Each failed save is said, also when it fails as the last one did.
            .onChange(of: SaveError(text: error, attempt: failedSaves)) { _, failed in
                if let text = failed.text { AccessibilityNotification.Announcement(text).post() }
            }
            .background(Palette.sheet.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .presentationDetents([.medium, .large], selection: detent)
    }
}

/// An editor sheet's error, and the save it came from.
private struct SaveError: Equatable {
    let text: String?
    let attempt: Int
}

/// A labeled field in an editor sheet, with a hint below it when the field needs one.
struct EditorField<Field: View>: View {
    let label: String
    var hint: String?
    @ViewBuilder let field: Field
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            EditorLabel(text: label)
            field.editorBox()
            if let hint { Text(hint).font(.sans(.footnote)).foregroundStyle(Palette.muted) }
        }
    }
}

/// The label over a field in an editor sheet. The field says it to VoiceOver itself.
struct EditorLabel: View {
    let text: String
    var body: some View {
        Text(text).font(.sans(.subheadline, .medium, scale: 14 / 15)).foregroundStyle(Palette.secondary)
            .accessibilityHidden(true)
    }
}

/// A quiet icon button at the end of a field's box, such as ✕.
struct EditorBoxButton: View {
    let icon: IconName
    let size: CGFloat
    /// What VoiceOver calls it.
    let label: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Icon(icon, size: size).foregroundStyle(Palette.muted)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.pressIcon)
        // A finger-sized target that leaves the box's size alone.
        .padding(.vertical, -13).padding(.leading, -7).padding(.trailing, -13)
        .accessibilityLabel(label)
    }
}

/// The box around a field in an editor sheet. A box of one line is always `height` tall.
struct EditorBox: ViewModifier {
    @ScaledMetric(relativeTo: .subheadline) private var line: CGFloat = EditorBox.line

    static let line: CGFloat = 20

    /// The height around one line of text, where `line` is that line's height at the user's text size.
    static func height(line: CGFloat) -> CGFloat { max(44, line + 22) }

    func body(content: Content) -> some View {
        content
            .font(.sans(.subheadline))
            .padding(.horizontal, 12).padding(.vertical, 11)
            .frame(minHeight: Self.height(line: line))
            .background(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).fill(Palette.field))
            .overlay(RoundedRectangle(cornerRadius: Corner.control, style: .continuous).strokeBorder(Palette.borderStrong))
    }
}

extension View {
    func editorBox() -> some View { modifier(EditorBox()) }
}

/// Lays children left to right, wrapping to new lines, for chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: rows.last.map { $0.y + $0.height } ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }
    private func arrange(width: CGFloat, subviews: Subviews) -> [(indices: [Int], y: CGFloat, width: CGFloat, height: CGFloat)] {
        var rows: [(indices: [Int], y: CGFloat, width: CGFloat, height: CGFloat)] = []
        var y: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            if var last = rows.last, last.width + spacing + size.width <= width {
                last.indices.append(index); last.width += spacing + size.width; last.height = max(last.height, size.height)
                rows[rows.count - 1] = last
            } else {
                if let last = rows.last { y = last.y + last.height + spacing }
                rows.append(([index], y, size.width, size.height))
            }
        }
        return rows
    }
}

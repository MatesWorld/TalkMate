import SwiftUI

/// "Update available": a sheet at the bottom of an iPhone, a dialog in the middle of an iPad.
/// RootView shows it over the tabs when a newer TalkMate is live on the App Store and nothing
/// else is on screen (`UpdatePrompt`). The picture is the desktop's hillside, edge to edge.
struct UpdatePromptView: View {
    /// A wide screen shows the dialog.
    let wide: Bool
    let update: () -> Void
    let later: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var titleFocused: Bool
    @State private var risen = false

    var body: some View {
        ZStack(alignment: wide ? .center : .bottom) {
            Palette.scrim.ignoresSafeArea()
            // A short or crowded screen drops the picture before it scrolls the words.
            ViewThatFits(in: .vertical) {
                panel(picture: true)
                panel(picture: false)
                ScrollView { panel(picture: false) }.scrollBounceBehavior(.basedOnSize)
            }
            .offset(y: risen || reduceMotion ? 0 : 24)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape, later)
        }
        .onAppear {
            titleFocused = true
            withAnimation(.easeOut(duration: 0.25)) { risen = true }
        }
    }

    @ViewBuilder private func panel(picture: Bool) -> some View {
        if wide {
            content(picture: picture, pictureHeight: 236, padding: 20)
                .frame(maxWidth: 440)
                .card(radius: Corner.banner, fill: Palette.surface)
                .clipShape(RoundedRectangle(cornerRadius: Corner.banner, style: .continuous))
                // One shape casts the shadow, rather than every piece inside it.
                .compositingGroup()
                .dialogShadow()
                .padding(24)
        } else {
            let shape = UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28, style: .continuous)
            content(picture: picture, pictureHeight: 250, padding: 24)
                // Only the picture needs its corners cut. The surface behind is not clipped, so
                // it runs under the Home indicator, and it alone casts the shadow.
                .clipShape(shape)
                .background { shape.fill(Palette.surface).dialogShadow().ignoresSafeArea(edges: .bottom) }
        }
    }

    private func content(picture: Bool, pictureHeight: CGFloat, padding: CGFloat) -> some View {
        VStack(spacing: 0) {
            if picture {
                Color.clear.frame(height: pictureHeight)
                    .overlay { Image("UpdateHillside").resizable().scaledToFill() }
                    .clipped()
                    .accessibilityHidden(true)
            }
            VStack(spacing: 8) {
                Text("Update available")
                    .font(.sans(.title2, .semibold, scale: wide ? 1 : 26 / 22)).tracking(-0.3)
                    .foregroundStyle(Palette.text)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                Text("It’s ready when you are.").font(.sans(.subheadline)).foregroundStyle(Palette.secondary)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding([.horizontal, .top], padding)
            buttons.padding(.horizontal, padding).padding(.top, 24).padding(.bottom, wide ? padding : 16)
        }
    }

    /// Side by side in the dialog while both fit. Stacked on an iPhone and for large text, the
    /// update first.
    @ViewBuilder private var buttons: some View {
        let stacked = VStack(spacing: 6) {
            Button(action: update) { Text("Update now").frame(maxWidth: .infinity, minHeight: 30) }
                .buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            Button(action: later) { Text("Not now").frame(maxWidth: .infinity) }
                .buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
        }
        if wide {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Button("Not now", action: later).buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
                    Button("Update now", action: update).buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                }
                stacked
            }
        } else {
            stacked
        }
    }
}

/// A button that is only its words, beside a primary one.
private struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.sans(.subheadline, .medium))
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 16).frame(minHeight: 44)
            .contentShape(RoundedRectangle(cornerRadius: Corner.control, style: .continuous))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .pressFeedback(configuration.isPressed)
    }
}

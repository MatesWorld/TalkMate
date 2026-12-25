import SwiftUI

/// Shown in place of a surface that did not draw. Only that surface is affected. When a newer
/// TalkMate is live, `RootView` also brings up "Update available" over it (`screenFailed`).
struct ScreenFailureView: View {
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text("This page didn’t load")
                .font(.sans(.subheadline)).foregroundStyle(Palette.muted)
                .multilineTextAlignment(.center)
            Button("Try again", action: retry).buttonStyle(SecondaryButtonStyle())
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .canvasBackground()
    }
}

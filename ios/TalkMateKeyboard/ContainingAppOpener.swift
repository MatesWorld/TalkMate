import SwiftUI
import UIKit

/// Opens a URL from the keyboard extension via SwiftUI's public `@Environment(\.openURL)` action.
///
/// The hosting view controller is instantiated lazily only when the user taps an Open or Settings
/// button, so cold keyboard launch pays zero SwiftUI startup cost while avoiding private or
/// extension-unavailable `UIApplication` APIs.
@MainActor
enum ContainingAppOpener {
    private static var activeHost: UIHostingController<TriggerView>?

    @discardableResult
    static func open(_ url: URL, from controller: UIViewController) -> Bool {
        tearDown()
        let host = UIHostingController(rootView: TriggerView(url: url) {
            tearDown()
        })
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        host.view.alpha = 0.01
        controller.addChild(host)
        controller.view.addSubview(host.view)
        host.didMove(toParent: controller)
        activeHost = host
        return true
    }

    private static func tearDown() {
        guard let host = activeHost else { return }
        activeHost = nil
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
    }

    private struct TriggerView: View {
        let url: URL
        let onDone: @MainActor () -> Void
        @Environment(\.openURL) private var openURL

        var body: some View {
            Color.clear
                .frame(width: 1, height: 1)
                .task(id: url) {
                    openURL(url)
                    try? await Task.sleep(for: .milliseconds(50))
                    onDone()
                }
        }
    }
}

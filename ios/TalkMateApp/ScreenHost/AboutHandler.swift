import Foundation
import TalkMateScreenContract

/// `about.*`: the version, the privacy policy's address and the notices that ship in the app.
@MainActor
final class AboutHandler {
    init(_ handlers: BridgeHandlers) {
        handlers.answer(.aboutGet) {
            Wire.About(version: SettingsView.version, policyURL: "https://gettalkmate.com/privacy",
                       notices: Self.notices.map(\.lastPathComponent).sorted())
        }
        handlers.answer(.aboutNotice) { (request: Wire.NoticeName) in
            // Only bundled files are read. The name never becomes a path.
            if request.name == AboutView.licenceTitle, let text = AboutView.licenceText {
                return Wire.Text(text: text)
            }
            guard let file = Self.notices.first(where: { $0.lastPathComponent == request.name }) else { throw BridgeError.notFound }
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { throw BridgeError.failed }
            return Wire.Text(text: text)
        }
    }

    private static var notices: [URL] { Bundle.main.urls(forResourcesWithExtension: nil, subdirectory: "Notices") ?? [] }
}

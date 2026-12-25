import Foundation
import TalkMateScreenContract
import UIKit
import VisionKit
import os

/// `app.*`: what the host is, what the surfaces report, and the two ways out of TalkMate.
/// These need nothing of the app's storage, so they answer from the first surface on.
@MainActor
final class AppHandler {
    init(_ handlers: BridgeHandlers, ready: @escaping @MainActor (String) -> Void) {
        handlers.answer(.appHello) {
            let info = Bundle.main.infoDictionary
            #if DEBUG
            let debug = true
            #else
            let debug = false
            #endif
            return Wire.Hello(appVersion: info?["CFBundleShortVersionString"] as? String ?? "",
                              build: info?["CFBundleVersion"] as? String ?? "",
                              idiom: UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone,
                              device: UIDevice.current.model,
                              canScanCodes: DataScannerViewController.isSupported,
                              debug: debug)
        }
        handlers.run(.appReady) { (report: Wire.Ready) in
            let surface = try Self.surface(report.surface)
            ready(surface)
            // JavaScript's number can be anything; one outside a sane range would stop the app.
            let ms = report.ms.isFinite ? Int(min(max(report.ms, 0), 600_000)) : 0
            Logger.screens.info("app.ready \(surface, privacy: .public) in \(ms) ms")
            #if DEBUG
            ScreenProof.note("ready surface=\(surface) jsMs=\(ms)")
            #endif
        }
        handlers.run(.appJSError) { (error: Wire.JSError) in
            let surface = try Self.surface(error.surface)
            // The message can quote what was on screen, so it stays private in the log.
            Logger.screens.error("app.jsError \(surface, privacy: .public) fatal=\(error.fatal): \(error.message.prefix(2000), privacy: .private)")
            #if DEBUG
            ScreenProof.note("jsError surface=\(surface) fatal=\(error.fatal) message=\(error.message.prefix(2000))")
            #endif
        }
        handlers.run(.appOpenSystemSettings) {
            if let settings = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(settings) }
        }
        handlers.run(.appOpenURL) { (link: Wire.Link) in
            // Only the web, so an update cannot open another app, a file or TalkMate's own links.
            guard link.url.utf8.count <= 2048, let parts = URLComponents(string: link.url), parts.scheme?.lowercased() == "https",
                  parts.host?.isEmpty == false, parts.user == nil, parts.password == nil, let url = parts.url else { throw BridgeError.badParams }
            UIApplication.shared.open(url)
        }
        #if DEBUG
        handlers.run(.proofReport) { (report: Wire.ProofReport) in
            ScreenProof.note("report label=\(report.label) updateId=\(report.updateId ?? "none") embedded=\(report.embedded) updatesOn=\(report.updatesOn) runtime=\(report.runtime ?? "none")")
        }
        #endif
    }

    /// A surface's name goes into the log as it is, so it has to look like one.
    private static func surface(_ name: String) throws -> String {
        guard (1...64).contains(name.utf8.count),
              name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 47 }) else { throw BridgeError.badParams }
        return name
    }
}

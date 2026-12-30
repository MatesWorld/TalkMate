#if DEBUG
import SwiftUI

/// Milestone 0's throwaway page, opened by the `-screenProof` launch argument in DEBUG builds
/// only. `Scripts/prove-screens.sh` launches it in the simulator and reads `note`'s file to see
/// what happened. Deleted with the proof page.
enum ScreenProof {
    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("-screenProof") }
    /// `-launchTiming` notes when the ordinary app has finished preparing dictation, to compare
    /// launch with and without the screens framework in the app.
    /// `-openScreen` notes when each screen has drawn, for `Scripts/shoot-screens.sh`.
    @MainActor private static var notes: Bool {
        isRequested || ProcessInfo.processInfo.arguments.contains("-launchTiming") || ScreenHost.openScreen != nil
    }

    struct Report: Decodable {
        let label: String
        let updateId: String?
        let embedded: Bool
        let updatesOn: Bool
        let runtime: String?
    }

    private static let file = FileManager.default.temporaryDirectory.appendingPathComponent("screens-proof.log")
    /// When iOS started this process, before any library was loaded.
    private static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return Date() }
        // `p_starttime` is a C macro for this field, which Swift does not see.
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
    }()

    /// Adds a line to `tmp/screens-proof.log` in the app's container: the process, milliseconds
    /// since it started, its memory in MB, then the text.
    @MainActor static func note(_ text: String) {
        guard notes else { return }
        let ms = Int(Date().timeIntervalSince(processStart) * 1000)
        let line = "pid=\(ProcessInfo.processInfo.processIdentifier) ms=\(ms) memoryMB=\(memoryMB) \(text)\n"
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: file)
        }
    }

    /// With `-openScreen`, notes whether the field that has the caret can be seen once its
    /// keyboard is up, for `Scripts/shoot-screens.sh`: `field shown=yes keyboard=346 …`.
    @MainActor static func watchField() {
        guard ScreenHost.openScreen != nil else { return }
        Task {
            let frames = NotificationCenter.default.notifications(named: UIResponder.keyboardDidChangeFrameNotification)
                .compactMap { ($0.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect)?.minY }
            for await top in frames { keyboardTop = top }
        }
        Task {
            for _ in 0..<120 {
                try? await Task.sleep(for: .milliseconds(500))
                guard keyboardIsUp else { continue }
                // Until the sheet and the keyboard have come to rest.
                try? await Task.sleep(for: .seconds(3))
                guard keyboardIsUp, let top = keyboardTop, let field = focusedField, let window = field.window else { continue }
                let frame = field.convert(field.bounds, to: window)
                let center = CGPoint(x: frame.midX, y: frame.midY)
                // Nothing for a field that is hidden, or outside the part of a view that shows.
                let hit = window.hitTest(center, with: nil)
                let shown = center.y < top && (hit === field || hit === field.superview || hit?.isDescendant(of: field) == true)
                let found = hit.map { "\(type(of: $0))" } ?? "none"
                note("field shown=\(shown ? "yes" : "no") keyboard=\(Int(window.bounds.maxY - top)) y=\(Int(frame.minY)) height=\(Int(frame.height)) there=\(found)")
                return
            }
        }
    }

    /// Where the top of the keyboard is on the screen, once one has moved. The app fills the
    /// screen, so that is also its place in the window.
    @MainActor private static var keyboardTop: CGFloat?

    /// False until a keyboard covers part of the window: without one, any field would pass.
    @MainActor private static var keyboardIsUp: Bool {
        guard let top = keyboardTop, let window = focusedField?.window else { return false }
        return top < window.bounds.maxY
    }

    @MainActor private static var focusedField: UIView? {
        func focused(in view: UIView) -> UIView? {
            if view.isFirstResponder, view is UITextInput { return view }
            for child in view.subviews { if let found = focused(in: child) { return found } }
            return nil
        }
        for scene in UIApplication.shared.connectedScenes {
            for window in (scene as? UIWindowScene)?.windows ?? [] { if let found = focused(in: window) { return found } }
        }
        return nil
    }

    /// The memory iOS counts against the app, as Xcode's gauge shows it.
    private static var memoryMB: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }
}

/// `-screenFixtures`: the screens are answered from the contract's examples
/// (`ios/AppScreens/contract/examples.json`, in DEBUG builds only) in place of the app, so
/// `Scripts/shoot-screens.sh` pictures every screen with the same data each time.
@MainActor
enum ScreenFixtures {
    /// The examples of each method, by name. Empty unless `-screenFixtures` was given.
    private static let examples: [String: [[String: Any]]] = {
        guard ProcessInfo.processInfo.arguments.contains("-screenFixtures"),
              let file = Bundle.main.url(forResource: "examples", withExtension: "json"),
              let data = try? Data(contentsOf: file),
              let all = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let methods = all["methods"] as? [String: [[String: Any]]] else { return [:] }
        return methods
    }()

    /// The example result of a method as JSON text. Nil without fixtures, or for a method
    /// that answers with nothing.
    static func result(of method: String, params: Any? = nil) -> String? {
        // Match the web harness: prefer the requested parameters, then the first example.
        guard let choices = examples[method] else { return nil }
        let example = choices.first { ($0["params"] as? NSObject)?.isEqual(params) == true } ?? choices.first
        guard let result = example?["result"], !(result is NSNull),
              let data = try? JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed, .sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The response to a request, from the examples. Nil when the app should answer: without
    /// fixtures, for what is not a request, and for `app.` methods, which say what really happened.
    static func answer(to json: String) -> String? {
        guard !examples.isEmpty,
              let request = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              request["t"] as? String == "req", let id = request["id"] as? Int,
              let method = request["m"] as? String, !method.hasPrefix("app.") else { return nil }
        guard examples[method] != nil else { return #"{"t":"res","id":\#(id),"ok":false,"e":{"code":"unknown_method"}}"# }
        return #"{"t":"res","id":\#(id),"ok":true\#(result(of: method, params: request["p"]).map { #","r":\#($0)"# } ?? "")}"#
    }
}

/// The proof surface on the canvas, with nothing else of the app around it.
struct ScreenProofView: View {
    init() {
        ScreenProof.note("launch")
        // Nothing prepares dictation on this page, so the surface need not wait for it.
        ScreenHost.shared.dictationIsPreparing()
    }
    var body: some View {
        // `prove-screens.sh` builds the app once without the screens package, to time a launch
        // without it. That build sets SCREENS_BASELINE and leaves the rest of this folder out.
        #if SCREENS_BASELINE
        Color.clear
        #else
        ScreenSurface("proof")
        #endif
    }
}
#endif

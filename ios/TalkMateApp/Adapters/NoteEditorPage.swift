import SwiftUI
import WebKit

/// A format of the note editor's formatting bar, by the name the editor knows it by.
enum NoteFormat: String, CaseIterable {
    case bold, italic, underline, strike, code, bulletList, orderedList, taskList, blockquote, link

    var title: String {
        switch self {
        case .bold: "Bold"
        case .italic: "Italic"
        case .underline: "Underline"
        case .strike: "Strikethrough"
        case .code: "Code"
        case .bulletList: "Bulleted list"
        case .orderedList: "Numbered list"
        case .taskList: "Checklist"
        case .blockquote: "Quote"
        case .link: "Link"
        }
    }

    var icon: IconName {
        switch self {
        case .bold: .textBold
        case .italic: .textItalic
        case .underline: .textUnderline
        case .strike: .textStrikethrough
        case .code: .code
        case .bulletList: .bulletList
        case .orderedList: .numberList
        case .taskList: .taskList
        case .blockquote: .textQuote
        case .link: .link
        }
    }
}

/// The note editor: the desktop's own editor in a web view, so a note's HTML reads the same on
/// both. The page is `Resources/NoteEditor/index.html`, built from `NoteEditor/`. It reports every
/// edit as the note's whole HTML, and which formats apply at the cursor.
@MainActor
final class NoteEditorPage: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    /// The formats that apply at the cursor.
    @Published private(set) var formats: Set<NoteFormat> = []
    /// Runs with the note's HTML after each edit.
    var onEdit: (String) -> Void = { _ in }

    /// The text on the page, to show again if iOS ends the page's process.
    private var html: String?
    private var focus = false
    private var ready = false

    override init() {
        let listener = Listener()
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(listener, name: "note")
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        listener.receive = { [weak self] in self?.receive($0) }
        // The canvas shows through, in light and dark.
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        // Dragging the note down puts the keyboard away, even when the note is short.
        webView.scrollView.keyboardDismissMode = .interactive
        webView.scrollView.alwaysBounceVertical = true
        webView.navigationDelegate = self
        hideKeyboardBar()
        load()
    }

    /// Shows `html` for editing, once. With `focus` the cursor starts at the end of the text.
    func open(html: String, focus: Bool) {
        guard self.html == nil else { return }
        self.html = html
        self.focus = focus
        if ready { start() }
    }

    /// Replaces the text with another device's copy. It is not reported as an edit.
    func setContent(_ html: String) {
        self.html = html
        call("window.noteEditor.setContent(html)", ["html": html])
    }

    /// Turns a format on or off at the cursor. A link is only ever turned off this way.
    func toggle(_ format: NoteFormat) {
        call("window.noteEditor.toggle(name)", ["name": format.rawValue])
    }

    /// Links the selected text to `address`, or inserts the address as a link when nothing is selected.
    func setLink(_ address: String) {
        guard !address.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        call("window.noteEditor.setLink(href)", ["href": address])
    }

    /// Removes the bar of arrows and a tick that iOS puts over the keyboard for a web page, so the
    /// formatting bar is the only one. The bar belongs to the web view's content view, which is
    /// given a subclass of itself that has no bar.
    private func hideKeyboardBar() {
        guard let content = webView.scrollView.subviews.first(where: { String(describing: type(of: $0)).hasPrefix("WKContent") }),
              let base = object_getClass(content) else { return }
        let name = NSStringFromClass(base) + "_NoKeyboardBar"
        if NSClassFromString(name) == nil, let subclass = objc_allocateClassPair(base, name, 0) {
            let selector = #selector(getter: UIResponder.inputAccessoryView)
            let noBar: @convention(block) (AnyObject) -> UIView? = { _ in nil }
            if let method = class_getInstanceMethod(UIView.self, selector) {
                class_addMethod(subclass, selector, imp_implementationWithBlock(noBar), method_getTypeEncoding(method))
            }
            objc_registerClassPair(subclass)
        }
        if let subclass = NSClassFromString(name) { object_setClass(content, subclass) }
    }

    private func load() {
        guard let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "NoteEditor"),
              let root = Bundle.main.resourceURL else { return }
        // The page reads the app's typefaces from the Fonts folder beside it.
        webView.loadFileURL(page, allowingReadAccessTo: root)
    }

    private func start() {
        guard let html else { return }
        call("window.noteEditor.open(html, placeholder, focus)",
             ["html": html, "placeholder": "Start typing or dictating…", "focus": focus])
    }

    private func call(_ script: String, _ arguments: [String: Any]) {
        guard ready else { return }
        webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page)
    }

    private func receive(_ message: [String: Any]) {
        switch message["type"] as? String {
        case "ready":
            ready = true
            start()
        case "update":
            guard let html = message["html"] as? String else { return }
            self.html = html
            onEdit(html)
        case "formats":
            formats = Set((message["active"] as? [String] ?? []).compactMap(NoteFormat.init))
        default: break
        }
    }

    /// Only the bundled page loads: a link in a note never takes the editor elsewhere.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.request.url?.isFileURL == true ? .allow : .cancel
    }

    /// iOS ended the page's process, which leaves the page blank: show the text again.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        focus = false
        formats = []
        load()
    }

    /// Hears the page's messages without the web view keeping the editor alive.
    private final class Listener: NSObject, WKScriptMessageHandler {
        var receive: ([String: Any]) -> Void = { _ in }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any] { receive(body) }
        }
    }
}

/// The editor's web view in a SwiftUI screen. Disabled, it takes no typing: touches stop and the
/// keyboard goes.
struct NoteEditorWeb: UIViewRepresentable {
    let page: NoteEditorPage
    func makeUIView(context: Context) -> WKWebView { page.webView }
    func updateUIView(_ view: WKWebView, context: Context) {
        view.isUserInteractionEnabled = context.environment.isEnabled
        if !context.environment.isEnabled { view.endEditing(true) }
    }
}

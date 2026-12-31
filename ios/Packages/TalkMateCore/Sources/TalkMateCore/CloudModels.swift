import Foundation
internal import TalkMateBridge

/// One API provider's cleanup models, in the order a picker lists them.
public struct APIModels: Equatable, Sendable {
    public let models: [APIModel]
    /// The model used until the user chooses one.
    public let standard: APIModel

    /// Nil without models. A `standard` that is not one of them reads as the first.
    init?(_ models: [APIModel], standard: String?) {
        guard let first = models.first else { return nil }
        self.models = models
        self.standard = models.first { $0.id == standard } ?? first
    }

    /// The model `chosen` names, or the standard one for none or one no longer listed.
    public func model(_ chosen: String?) -> APIModel {
        models.first { $0.id == chosen } ?? standard
    }
}

/// The signed model list the desktop also follows (https://gettalkmate.com/models/catalogue.json),
/// once its signature is checked against the key built into TalkMate. It brings new cloud models,
/// newer cleanup instructions for chat models and a newer keyboard look (`KeyboardLook`) without
/// an App Store release. The app downloads and saves it in the App Group; the keyboard reads the
/// same file. Nothing here touches the network or storage.
public struct SignedList: Sendable {
    public static let source = URL(string: "https://gettalkmate.com/models/catalogue.json")!
    public static let signatureSource = URL(string: "https://gettalkmate.com/models/catalogue.json.sig")!
    /// How often the app looks for a newer list.
    public static let checkInterval: TimeInterval = 6 * 3600
    /// How soon it looks again after a try that did not end with a list it could trust.
    public static let retryAfter: TimeInterval = 300
    /// Far more than a list and its signature ever are. Nothing larger is read or saved.
    public static let largestList = 1 << 20
    public static let largestSignature = 16 << 10
    /// The saved file holds both, the list as base64.
    public static let largestSaved = largestList * 4 / 3 + largestSignature + 1024

    /// Rises with every published list.
    public let version: UInt32
    /// The day its cloud models were listed, as `2026-12-22`.
    let modelsUpdated: String
    /// By the name ServeMate gives a provider, such as `openai_api`.
    let providers: [String: APIModels]
    let chatInstructions: String?
    /// The keyboard's look as JSON, for `KeyboardLook.taking(remote:isIcon:)`. Nil when the list has none.
    public let keyboardLook: String?
    private let json: Data
    private let signature: String

    static func fitsDownload(json: Data, signature: String) -> Bool {
        json.count <= largestList && signature.utf8.count <= largestSignature
    }

    static func fitsSavedFile(_ data: Data) -> Bool { data.count <= largestSaved }

    /// The list in `json`, when `signature` (the `.sig` file beside it) is the key's.
    public init?(json: Data, signature: String) {
        guard Self.fitsDownload(json: json, signature: signature),
              let list = readSignedModelList(json: json, signature: signature) else { return nil }
        version = list.version
        modelsUpdated = list.modelsUpdated
        var providers: [String: APIModels] = [:]
        for provider in list.providers {
            providers[provider.id] = APIModels(provider.models.map { APIModel($0.id, $0.name, fast: $0.fast) }, standard: provider.default)
        }
        self.providers = providers
        chatInstructions = list.chatInstructions
        keyboardLook = list.keyboardLook
        (self.json, self.signature) = (json, signature)
    }

    /// A list as read, for the rules that follow and their tests.
    init(version: UInt32, modelsUpdated: String, providers: [String: APIModels], chatInstructions: String? = nil) {
        (self.version, self.modelsUpdated, self.providers, self.chatInstructions) = (version, modelsUpdated, providers, chatInstructions)
        keyboardLook = nil
        (json, signature) = (Data(), "")
    }

    private struct Saved: Codable {
        let json: Data
        let signature: String
    }

    /// The file to keep: the list exactly as signed, with its signature, so one write saves both.
    public var saved: Data { (try? JSONEncoder().encode(Saved(json: json, signature: signature))) ?? Data() }

    /// A saved list, checked again as if it were new.
    public init?(saved: Data) {
        guard Self.fitsSavedFile(saved), let saved = try? JSONDecoder().decode(Saved.self, from: saved) else { return nil }
        self.init(json: saved.json, signature: saved.signature)
    }

    /// Whether `json` is this list, byte for byte.
    public func holds(_ json: Data) -> Bool { json == self.json }

    /// Whether a downloaded list takes the place of `saved`: only a later version does.
    public func replaces(_ saved: SignedList?) -> Bool {
        saved.map { version > $0.version } ?? true
    }

    /// Whether it is time to look for a newer list. `last` is when a look last ended with a
    /// list whose signature was right, or with the saved one unchanged. `tried` is the last look
    /// of any kind. A clock set back looks again.
    public static func checkDue(last: Date?, tried: Date? = nil, now: Date = Date()) -> Bool {
        if let tried, (0..<retryAfter).contains(now.timeIntervalSince(tried)) { return false }
        guard let last else { return true }
        return !(0..<checkInterval).contains(now.timeIntervalSince(last))
    }
}

/// The cloud models in use in this process: the ones TalkMate was built with, until `use` is given
/// a signed list with newer ones. The rules are ServeMate's (`src/text/manifest.rs`): only a list
/// newer than the built-in one counts, a provider it leaves out keeps its built-in models, and it
/// keeps the built-in standard model while it still lists it, so a new recommendation moves nobody.
/// A model the user chose stays chosen while it is listed.
public enum CloudModels {
    /// The day the built-in models were listed. Raise it when they change.
    static let builtInUpdated = "2026-12-22"

    /// The built-in models, the standard one first, as ServeMate lists them.
    static func builtIn(_ provider: APIProvider) -> APIModels {
        let models: [APIModel] = switch provider {
        case .openai: [.init("gpt-6.3-astra", "GPT-6.3 Astra", fast: true), .init("gpt-6.2-sol", "GPT-6.2 Sol", fast: true),
                       .init("gpt-6.1-terra", "GPT-6.1 Terra", fast: true)]
        case .claude: [.init("claude-haiku-5-5", "Haiku 5.5"), .init("claude-opus-5-5", "Opus 5.5", fast: true),
                       .init("claude-sonnet-5-5", "Sonnet 5.5"), .init("claude-fable-5-2", "Fable 5.2", fast: true)]
        case .gemini: [.init("gemini-3.8-flash", "Gemini 3.8 Flash"), .init("gemini-3.5-flash-lite", "Gemini 3.5 Flash-Lite")]
        }
        return APIModels(models, standard: nil)!
    }

    static func models(_ provider: APIProvider, signed: SignedList?) -> APIModels {
        let ours = builtIn(provider)
        guard let signed, signed.modelsUpdated > builtInUpdated, let newer = signed.providers[provider.serverID] else { return ours }
        guard newer.models.contains(where: { $0.id == ours.standard.id }) else { return newer }
        return APIModels(newer.models, standard: ours.standard.id) ?? ours
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var signed: SignedList?

    /// The models of `provider` in use.
    public static func current(_ provider: APIProvider) -> APIModels {
        lock.lock()
        defer { lock.unlock() }
        return models(provider, signed: signed)
    }

    /// Puts a checked list in use: its cloud models, and its cleanup instructions for chat models
    /// when `core/` accepts them (newer than the built-in ones and still in the form it reads).
    public static func use(_ list: SignedList) {
        lock.lock()
        signed = list
        lock.unlock()
        if let instructions = list.chatInstructions { _ = useChatInstructions(json: instructions) }
    }
}

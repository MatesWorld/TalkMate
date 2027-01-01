import CryptoKit
import Foundation
import Security

// The Connected Computer: a computer of the user's whose ServeMate runs a dictation's models
// for this device. Everything here is the server's interface as data, with no network or storage.
//
// The computer only runs models. What a dictation is made of (the windows a recording is cut into,
// the cleanup instructions, Vocabulary, Shortcuts) stays in this app, so a dictation
// reads the same whichever device ran its models.
//
// Every request travels over TLS. The server's certificate is its own, so no certificate authority
// vouches for it: this device trusts only the server key whose fingerprint the QR code gave.

/// What the QR code on the computer says: a Pairing Code, and where its ServeMate answers.
public struct PairingLink: Equatable, Sendable, Identifiable {
    /// The code's secret, which works once, for two minutes: 128 random bits as 22 characters of
    /// URL-safe base64. It is sent as it is; the six digits the computer also shows are for
    /// another computer, which types them.
    public let code: String
    /// The server key's fingerprint, the only key this device trusts there.
    public let fingerprint: String
    public let port: Int
    /// The server's id, which stays the same at every address.
    public let server: String
    /// The computer's name, as its owner knows it.
    public let name: String
    /// The computer's IPv4 addresses, the likeliest first: Wi-Fi, a cable, Tailscale.
    public let hosts: [String]

    public var id: String { server + code }

    /// Whether `text` is a computer's code that this TalkMate cannot use, such as one shown by an
    /// older TalkMate before traffic was encrypted: the user shows a new code.
    public static func isOutdated(_ text: String) -> Bool {
        PairingLink(text) == nil && text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("talkmate://pair?")
    }

    /// Reads `talkmate://pair?v=2&code=…&fp=…&port=…&id=…&name=…&host=…&host=…`. Unknown fields
    /// are ignored; any version but 2, or a link without the key's fingerprint, is refused.
    public init?(_ text: String) {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "talkmate", parts.host == "pair" else { return nil }
        // The server writes the query as a form does, where a space is "+" and a real "+" is "%2B".
        let items = (parts.percentEncodedQueryItems ?? []).map { item in
            (item.name, item.value?.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "")
        }
        func first(_ name: String) -> String? { items.first { $0.0 == name }?.1 }
        guard first("v") == "2",
              let code = first("code"), Self.isSecret(code),
              let fingerprint = first("fp"), ServerKey.isFingerprint(fingerprint),
              let port = first("port").flatMap(Int.init), (1...65535).contains(port),
              let server = first("id"), !server.isEmpty,
              let name = first("name"), !name.isEmpty else { return nil }
        let hosts = items.filter { $0.0 == "host" }.map(\.1)
        guard !hosts.isEmpty, hosts.allSatisfy(Self.isIPv4) else { return nil }
        (self.code, self.fingerprint, self.port, self.server, self.name, self.hosts) = (code, fingerprint, port, server, name, hosts)
    }

    /// 16 bytes as 22 characters of URL-safe base64 without padding.
    static func isSecret(_ text: String) -> Bool {
        guard text.count == 22, text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return false }
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "=="
        return Data(base64Encoded: base64)?.count == 16
    }

    /// Only an address: a link cannot send this device's speech to a name someone else answers for.
    static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && part.allSatisfy(\.isASCII) && UInt8(part) != nil
        }
    }
}

/// Settings › Computer › **Use computer**: whether dictations may use the paired Connected Computer.
/// Off for new connections. While off, the pairing stays saved and this device
/// does all the work without asking the computer. Only the user changes it: a computer that does
/// not answer never turns it off.
public enum ComputerUse {
    public static let key = "computer.inUse"

    public static func isOn(in store: UserDefaults?) -> Bool {
        store?.object(forKey: key) as? Bool ?? true
    }

    /// Older pairings without a stored preference remain on. New ones start off.
    public static func reset(in store: UserDefaults?) {
        store?.set(false, forKey: key)
    }

    /// The paired computer when dictations may use it, otherwise nil.
    public static func active(_ computer: ConnectedComputer?, in store: UserDefaults?) -> ConnectedComputer? {
        isOn(in: store) ? computer : nil
    }
}

/// The computer this device is connected to. Its Device Key is kept apart, in the Keychain.
public struct ConnectedComputer: Codable, Equatable, Sendable {
    /// The server's id.
    public let id: String
    public let name: String
    public let port: Int
    public let hosts: [String]
    /// This device's id on the server, which disconnecting names.
    public let device: String
    /// The server key's fingerprint, the only key this device trusts there. A computer saved
    /// before traffic was encrypted has none, so it does not load and the user connects again.
    public let fingerprint: String

    public init(id: String, name: String, port: Int, hosts: [String], device: String, fingerprint: String) {
        (self.id, self.name, self.port, self.hosts, self.device, self.fingerprint) = (id, name, port, hosts, device, fingerprint)
    }

    /// `https://<host>:<port><path>`.
    public func url(_ path: String, host: String) -> URL? { URL(string: "https://\(host):\(port)\(path)") }

    /// The most addresses kept for a computer.
    static let mostHosts = 8

    /// The same computer, with the addresses it says it has now (its status's `addresses`, such as
    /// a new Tailscale one) kept after the one it answered at, so it is found again on another
    /// network. Names are dropped; the oldest addresses go first past `mostHosts`.
    public func adding(_ addresses: [String], answeredAt host: String) -> ConnectedComputer {
        var hosts: [String] = []
        for address in [host] + addresses.filter(PairingLink.isIPv4) + self.hosts where !hosts.contains(address) { hosts.append(address) }
        return ConnectedComputer(id: id, name: name, port: port, hosts: Array(hosts.prefix(Self.mostHosts)), device: device,
                                 fingerprint: fingerprint)
    }

    /// The same computer, found at `host` and `port`: that address is asked first from now on,
    /// and the others are kept for when it moves back.
    public func moved(to host: String, port: Int) -> ConnectedComputer {
        ConnectedComputer(id: id, name: name, port: port, hosts: [host] + hosts.filter { $0 != host }, device: device,
                          fingerprint: fingerprint)
    }
}

/// A ServeMate's key, which its self-signed certificate holds: an ECDSA P-256 key.
public enum ServerKey {
    /// Whether `text` is a fingerprint: 64 lowercase hex digits.
    public static func isFingerprint(_ text: String) -> Bool {
        text.count == 64 && text.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// The DER header of a P-256 key's SubjectPublicKeyInfo, up to its 65-byte point: Security
    /// gives the point alone, and the fingerprint is of the whole structure.
    private static let p256Header: [UInt8] = [
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
    ]

    /// The fingerprint of `key`: the SHA-256 of its SubjectPublicKeyInfo, as 64 lowercase hex
    /// digits. Nil for a key that is not P-256, which no ServeMate has.
    public static func fingerprint(of key: SecKey) -> String? {
        guard let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
              attributes[kSecAttrKeyType] as? String == kSecAttrKeyTypeECSECPrimeRandom as String,
              attributes[kSecAttrKeySizeInBits] as? Int == 256,
              let point = SecKeyCopyExternalRepresentation(key, nil) as Data?, point.count == 65, point.first == 0x04 else { return nil }
        return SHA256.hash(data: Data(p256Header) + point).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether the certificate a server showed holds the key `fingerprint` names. Its name, dates
    /// and issuer do not matter; TLS itself checks that the server holds the key.
    public static func matches(_ trust: SecTrust, fingerprint: String) -> Bool {
        guard let certificate = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              let key = SecCertificateCopyKey(certificate) else { return false }
        return Self.fingerprint(of: key) == fingerprint
    }
}

/// What the computer runs AI Text Cleanup with.
public enum ComputerCleanup: Equatable, Sendable {
    /// One of TalkMate's own cleanup models, which the computer runs as this device would.
    case model(CleanupModel)
    /// A chat model of the user's plan, such as ChatGPT's.
    case chat(provider: String, model: String?)
}

/// What the computer offers now, as its owner set it up: `GET /v1/status`, of which this device
/// reads what a dictation needs and what Settings › Computer shows.
public struct ComputerStatus: Decodable, Equatable, Sendable {
    /// The server interface this app speaks.
    public static let api = 2

    public let api: Int
    public let id: String
    /// The speech model in use there, if one is chosen.
    let speech: String?
    /// Where the computer may be reached now, the likeliest first.
    public let addresses: [String]?
    public let models: [Model]
    let cleanup: Cleanup?
    let cleanupDefaults: [String: String]
    let customizedParts: [String]
    /// The computer's text providers: its AI plans and the API provider it uses, if any.
    public let text: [Provider]
    /// The API provider the owner chose, which every paired device uses. Only the owner changes it.
    let cloud: Cloud?
    /// Only an older computer sends this: it uses an API provider that it keeps from this device.
    private struct OwnerAPI: Decodable, Equatable, Sendable {
        let speech: Bool
        let cleanup: Bool
    }
    private let ownerAPI: OwnerAPI?

    public struct Model: Decodable, Equatable, Sendable {
        public let id: String
        public let name: String
        /// `speech` or `text`.
        public let kind: String
        public let installed: Bool
        /// Speech: whether the model can say when each token was spoken. An audio LLM cannot,
        /// and a computer from before this was reported says nothing, which reads as cannot.
        let tokenTimes: Bool
        /// From 0 to 1 while it downloads.
        public let downloading: Double?
        public let bytes: Int64?
        /// The older models it is newer than.
        public let replaces: [String]

        enum CodingKeys: String, CodingKey { case id, name, kind, installed, downloading, bytes, replaces, tokenTimes = "token_times" }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            name = try values.decodeIfPresent(String.self, forKey: .name) ?? id
            kind = try values.decodeIfPresent(String.self, forKey: .kind) ?? "speech"
            installed = try values.decode(Bool.self, forKey: .installed)
            tokenTimes = try values.decodeIfPresent(Bool.self, forKey: .tokenTimes) ?? false
            downloading = try values.decodeIfPresent(Double.self, forKey: .downloading)
            bytes = try values.decodeIfPresent(Int64.self, forKey: .bytes)
            replaces = try values.decodeIfPresent([String].self, forKey: .replaces) ?? []
        }
    }

    struct Cleanup: Decodable, Equatable, Sendable {
        let provider: String
        let kind: String
        let model: String?
        let ready: Bool
    }

    public struct Provider: Decodable, Equatable, Sendable {
        public let id: String
        public let name: String
        /// `chat` for a plan or an API provider, `completion` for the computer's own text models.
        public let kind: String
        public let ready: Bool
        struct Model: Decodable, Equatable, Sendable { let id: String }
        let models: [Model]?
        let defaultModel: String?
        enum CodingKeys: String, CodingKey { case id, name, kind, ready, models, defaultModel = "default_model" }
    }

    struct Cloud: Decodable, Equatable, Sendable {
        let speech: String?
        let stored: [String]
        let smart: Bool
        let openaiRealtime: Bool

        enum CodingKeys: String, CodingKey { case speech, stored, smart, openaiRealtime = "openai_realtime" }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            speech = try values.decodeIfPresent(String.self, forKey: .speech)
            stored = try values.decodeIfPresent([String].self, forKey: .stored) ?? []
            smart = try values.decodeIfPresent(Bool.self, forKey: .smart) ?? true
            openaiRealtime = try values.decodeIfPresent(Bool.self, forKey: .openaiRealtime) ?? false
        }
    }

    enum CodingKeys: String, CodingKey {
        case api, id, speech, addresses, models, cleanup, text, cloud, ownerAPI = "owner_api"
        case instructions, cleanupDefaults = "own_instructions"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        api = try values.decode(Int.self, forKey: .api)
        id = try values.decode(String.self, forKey: .id)
        speech = try values.decodeIfPresent(String.self, forKey: .speech)
        addresses = try values.decodeIfPresent([String].self, forKey: .addresses)
        models = try values.decode([Model].self, forKey: .models).filter { !$0.id.hasPrefix("custom-") }
        // Imported files are local to the computer that added them.
        let chosen = try values.decodeIfPresent(Cleanup.self, forKey: .cleanup)
        cleanup = chosen?.model?.hasPrefix("custom-") == true ? nil : chosen
        let overrides = try values.decodeIfPresent([String: String?].self, forKey: .instructions)
        customizedParts = overrides?.compactMap { $0.value == nil ? nil : $0.key }.sorted() ?? []
        cleanupDefaults = try values.decodeIfPresent([String: String].self, forKey: .cleanupDefaults) ?? [:]
        text = try values.decodeIfPresent([Provider].self, forKey: .text) ?? []
        cloud = try values.decodeIfPresent(Cloud.self, forKey: .cloud)
        ownerAPI = try values.decodeIfPresent(OwnerAPI.self, forKey: .ownerAPI)
    }

    /// The API provider that transcribes there now: the whole recording goes to the computer,
    /// which sends it to that provider with its own key.
    public var paidSpeech: String? {
        guard let cloud, let route = cloud.speech, Self.paidSpeechProviders.contains(route),
              cloud.stored.contains(route) else { return nil }
        return route
    }

    public var geminiMode: GeminiTranscription? {
        guard paidSpeech == "gemini_api" else { return nil }
        return cloud?.smart == true ? .smart : .verbatim
    }

    public var openaiRealtime: Bool {
        paidSpeech == "openai_api" && cloud?.openaiRealtime == true
    }

    public var usesCombinedSpeech: Bool {
        geminiMode == .smart || openaiRealtime
    }

    static let paidSpeechProviders = ["openai_api", "gemini_api"]

    /// The speech model to send audio to: the one the computer uses, once it is installed there.
    /// None while an API provider transcribes there (`paidSpeech`).
    public var speechModel: String? {
        guard paidSpeech == nil else { return nil }
        return speech.flatMap { chosen in models.contains { $0.id == chosen && $0.installed } ? chosen : nil }
    }

    /// Whether the speech model to send audio to can time its tokens, which decoding a short
    /// recording after recent speech needs.
    public var speechModelTimesTokens: Bool {
        speechModel.map { chosen in models.contains { $0.id == chosen && $0.tokenTimes } } ?? false
    }

    /// What cleans a dictation there now. Nil when the computer cannot clean: nothing is chosen,
    /// the provider is not ready, or the model is not one TalkMate knows.
    public var cleanupChoice: ComputerCleanup? {
        guard !usesCombinedSpeech, let cleanup, cleanup.ready else { return nil }
        if cleanup.kind == "completion" { return cleanup.model.flatMap(CleanupModel.init).map(ComputerCleanup.model) }
        return .chat(provider: cleanup.provider, model: cleanup.model)
    }
}

/// One thing Settings › Computer can choose for the computer's Speech or Cleanup.
public struct ComputerChoice: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        /// A model on the computer, which it may need to download first.
        case model
        /// One of the owner's AI plans.
        case plan
        /// The API provider the owner chose. It is only ever shown: a device cannot choose one.
        case api
        /// No cleanup.
        case none
    }

    /// The model's id, or the provider's; empty for none.
    public let id: String
    public let name: String
    public let kind: Kind
    public let installed: Bool
    public let downloading: Double?
    public let bytes: Int64?

    /// Whether choosing it needs nothing more first.
    public var usable: Bool { kind != .model || installed }
}

extension ComputerStatus {
    /// The models TalkMate's own lists show, as on the desktop (`TALKMATE_MODELS`): these, each
    /// model newer than one of them, and the model in use. The rest are chosen on the computer.
    static let talkMateModels = ["cohere_transcribe_2_nano", "cohere_transcribe_2", "minidictate_01", "s1_mini", "emberon_2"]

    private var shownModels: Set<String> {
        var shown = Set(Self.talkMateModels)
        for _ in models {
            let newer = models.filter { !shown.contains($0.id) && $0.replaces.contains(where: shown.contains) }.map(\.id)
            if newer.isEmpty { break }
            shown.formUnion(newer)
        }
        return shown
    }

    private func modelChoice(_ model: Model) -> ComputerChoice {
        ComputerChoice(id: model.id, name: model.name, kind: .model, installed: model.installed,
                       downloading: model.downloading, bytes: model.bytes)
    }

    private func providerChoice(_ provider: Provider, speech: Bool = false) -> ComputerChoice {
        let title = if speech && openaiRealtime && provider.id == "openai_api" {
            "GPT-Realtime-2.1"
        } else {
            APIProvider(serverID: provider.id).map { "\($0.name) API" } ?? provider.name
        }
        return ComputerChoice(id: provider.id, name: title,
                              kind: APIProvider(serverID: provider.id) == nil ? .plan : .api,
                              installed: true, downloading: nil, bytes: nil)
    }

    /// The computer's Speech: its speech models, then the API provider in use, if any.
    public var speechChoices: [ComputerChoice] {
        let shown = shownModels
        let local = models.filter { $0.kind == "speech" && (shown.contains($0.id) || $0.id == speech) }.map(modelChoice)
        let api = text.filter { $0.id == paidSpeech }.map { providerChoice($0, speech: true) }
        return local + api
    }

    /// Stands for an API model that an older computer does not name (`owner_api`). A display value
    /// only: it is never among the choices.
    public static let ownerAPIModel = "owner_api"
    public var speechChosen: String? { ownerAPI?.speech == true ? Self.ownerAPIModel : paidSpeech ?? speech }
    /// The computer's own speech model, which it keeps while an API provider transcribes.
    public var selectedLocalSpeech: String? { speech }

    /// The computer's Cleanup: none, TalkMate's cleanup models, the owner's AI plans that are ready,
    /// and the API provider in use, if any. A plan in use stays listed.
    public var cleanupChoices: [ComputerChoice] {
        let shown = shownModels
        let none = ComputerChoice(id: "", name: "None", kind: .none, installed: true, downloading: nil, bytes: nil)
        let local = models.filter {
            $0.kind == "text" && !$0.id.hasPrefix("custom-")
                && CleanupModel(rawValue: $0.id) != nil && (shown.contains($0.id) || $0.id == cleanup?.model)
        }
            .map(modelChoice)
        let chat = text.filter { $0.kind == "chat" && ($0.ready || $0.id == cleanup?.provider) }.map { providerChoice($0) }
        return [none] + local + chat.filter { $0.kind == .plan } + chat.filter { $0.kind == .api && $0.id == cleanup?.provider }
    }

    /// What the computer's Cleanup is set to: a model's id, a provider's, or empty for none.
    public var cleanupChosen: String {
        if ownerAPI?.cleanup == true { return Self.ownerAPIModel }
        guard let cleanup else { return "" }
        return cleanup.provider == "local" ? cleanup.model ?? "" : cleanup.provider
    }
}

/// Who does a dictation's work, from the Connected Computer's answer. Never both: the computer
/// does it all, or this device does.
public enum ComputerState: Equatable, Sendable {
    /// No computer answered: this device does the work.
    case away
    /// The computer answered with its speech model ready, and its cleanup ready or not chosen: it
    /// does the work. With no cleanup chosen there, the text stays as transcribed.
    case ready
    /// The computer answered, but its speech model is not ready, or the cleanup chosen there cannot
    /// clean: this device does the work.
    case broken

    public init(_ status: ComputerStatus?) {
        guard let status else { self = .away; return }
        let cleanupWorks = status.usesCombinedSpeech || status.cleanup == nil || status.cleanupChoice != nil
        let speechWorks = status.speechModel != nil || status.paidSpeech != nil
        self = speechWorks && cleanupWorks ? .ready : .broken
    }
}

/// Where a dictation's AI Text Cleanup runs, with the settings of now: as the keyboard decides for
/// a new dictation, and Re-transcribe for an old one.
public enum CleanupPlace: Equatable, Sendable {
    /// Gemini returned finished text. There is no separate raw transcript.
    case included
    /// Not cleaned: AI Text Cleanup is off, or the computer transcribed it with no cleanup chosen there.
    case none
    /// On the computer that transcribed it. Should it not clean, this device does, as when it is away.
    case computer
    /// With the provider of an API key saved on this device, or the ChatGPT plan it is signed in
    /// to, for a dictation this device transcribed. Should it not clean, this device's own model
    /// does, never another paid provider.
    case personalAPI
    /// On this device.
    case device

    public init(cleanupOn: Bool, engine: SpeechEngineRoute?, api: PersonalAPIChoice, computer: ComputerStatus?) {
        if (engine == .personalAPI && api.usesCombined) || (engine == .connectedComputer && computer?.usesCombinedSpeech == true) {
            self = .included
            return
        }
        // A local fallback after Smart or Realtime fails must not spend a hidden cleanup key.
        self.init(cleanupOn: cleanupOn, transcribedOnComputer: engine == .connectedComputer,
                  computerCleans: computer?.cleanupChoice != nil, personalAPI: !api.usesCombined && api.cloudCleanup != nil)
    }

    public init(cleanupOn: Bool, transcribedOnComputer: Bool, computerCleans: Bool, personalAPI: Bool = false) {
        if !cleanupOn { self = .none }
        else if !transcribedOnComputer { self = personalAPI ? .personalAPI : .device }
        else { self = computerCleans ? .computer : .none }
    }
}

/// What the Dictation Screen says when this device does a dictation's work in place of a paired
/// Connected Computer. A computer that does not answer is said once when that switch happens, and
/// again only after the computer has done the work since. A computer that answers but is broken
/// is said on every dictation, until it is put right.
public enum ComputerTakeover {
    /// Why this device does the work. The wording is the owner's.
    public enum Reason: String, Sendable {
        /// The computer does not answer.
        case away
        /// The computer answers, but something chosen there does not work (`ComputerState.broken`).
        case broken

        public var message: String {
            switch self {
            case .away: "Can't reach your computer - Using this device instead"
            case .broken: "Error on connected TalkMate setup on Computer - Using this device instead"
            }
        }
    }

    /// Notes one dictation: whether the computer did any of its work, and why this device took
    /// over from a paired computer, if it did. `said` is what the screen said last since the
    /// computer last did the work. True when the screen says `tookOver`'s message now.
    public static func note(computerWorked: Bool, tookOver: Reason?, said: inout Reason?) -> Bool {
        if computerWorked { said = nil; return false }
        guard let tookOver, tookOver == .broken || said != tookOver else { return false }
        said = tookOver
        return true
    }
}

/// Why the computer refused a request: its `{"error": {"problem", "message"}}`.
public enum ComputerProblem: Error, Equatable, Sendable {
    /// The Pairing Code is wrong, used, cancelled or too old.
    case wrongCode
    /// The computer disconnected this device, so its Device Key no longer works.
    case wrongKey
    /// Only the computer's owner can do this, such as choose an API provider.
    case ownerOnly
    case modelInUse
    case unknownModel
    case other

    public init(body: Data) {
        struct Body: Decodable {
            struct Detail: Decodable { let problem: String }
            let error: Detail
        }
        switch (try? JSONDecoder().decode(Body.self, from: body))?.error.problem {
        case "wrong_code", "too_many_tries": self = .wrongCode
        case "wrong_key": self = .wrongKey
        case "owner_only": self = .ownerOnly
        case "unknown_model": self = .unknownModel
        default: self = .other
        }
    }
}

/// The bodies this device sends, and the replies it reads.
public enum ComputerRequest {
    /// `POST /v1/devices`: trades a Pairing Code for a Device Key.
    public static func pair(code: String, name: String, system: String) -> Data {
        json(["code": code, "name": name, "kind": "phone", "system": system])
    }

    public struct Paired: Decodable, Sendable {
        /// This device's id on the server.
        public let id: String
        /// The Device Key, given this once.
        public let key: String
        public let server: String
        public let computer: String
    }

    /// `POST /v1/speech`: one window of 16 kHz audio, as 16-bit samples in base64. The model
    /// detects the language, as this device's does.
    public static func speech(model: String, samples: [Float], tokenTimes: Bool) -> Data {
        json(["model": model, "audio": WAV.pcm16Samples(samples).base64EncodedString(), "token_times": tokenTimes])
    }

    /// `POST /v1/api/{provider}/dictate`: a whole recording, for the API provider the owner chose
    /// to transcribe.
    public static func paidSpeech(samples: [Float], mode: GeminiTranscription?, realtime: Bool? = nil,
                                  keywords: [String] = [], languages: [String] = [],
                                  instructions: String? = nil) -> Data {
        let hints = VocabularyMatcher.speechKeywords(keywords)
        let languageHints = VocabularyMatcher.speechLanguages(languages)
        let prompt = instructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        return json([
            "audio": WAV.pcm16Samples(samples).base64EncodedString(),
            "smart": mode == .smart,
            "realtime": realtime,
            "keywords": hints.isEmpty ? nil : hints,
            "languages": languageHints.isEmpty ? nil : languageHints,
            "instructions": (prompt?.isEmpty == false) ? prompt : nil,
        ])
    }

    /// `PUT /v1/settings`: a speech model on the computer, for every device that uses it. It also
    /// takes the computer off API speech, which any device may do.
    public static func choose(speech choice: ComputerChoice) -> Data {
        json(["speech_model": choice.id, "cloud": ["speech": "local"]])
    }

    /// `PUT /v1/settings`: the computer's Cleanup, for every device that uses it.
    public static func choose(cleanup choice: ComputerChoice) -> Data {
        switch choice.kind {
        case .none: json(["cleanup_provider": ""])
        case .model: json(["cleanup_provider": "local", "cleanup_model": choice.id])
        case .plan, .api: json(["cleanup_provider": choice.id])
        }
    }

    /// The model's transcript of a window.
    public struct Heard: Decodable, Sendable {
        public let text: String
        let tokens: [Token]?

        struct Token: Decodable, Sendable {
            let text: String
            let start: Int
            private enum CodingKeys: String, CodingKey { case text, start = "t0_ms" }
        }

        /// Each token with the second it starts at, as `RecentSpeech.keptText` reads them.
        public var timedTokens: [(text: String, start: TimeInterval)] {
            (tokens ?? []).map { ($0.text, Double($0.start) / 1000) }
        }
    }

    /// `POST /v1/completions`: what a cleanup model of TalkMate's writes after `prompt`. `draft` is
    /// a text the reply will mostly copy, which lets the computer write it faster.
    public static func completion(model: CleanupModel, prompt: String, draft: String, replySource: String) -> Data {
        // About how many tokens the reply's source is, erring high, as the desktop counts them:
        // English runs near four characters a token, and the limit must not cut a reply short.
        let limit = CleanupPipeline.replyTokenLimit(replySource.count / 3 + 1)
        return json(["model": model.rawValue, "prompt": prompt, "max_tokens": limit,
                     "stop": [CleanupPrompt.endMarker], "draft": draft])
    }

    /// A cleanup model's reply and why it ended: `stop`, `length` or `context`.
    public struct Completed: Decodable, Sendable {
        let text: String
        let finish: String

        /// How the turn ended. The computer writes the whole reply; where this device would have
        /// stopped the model, at the first text `finished` accepts, is found in it afterwards.
        public func end(finished: (String) -> Bool) -> CleanupCompletion {
            var index = text.startIndex
            while index < text.endIndex {
                index = text.index(after: index)
                if finished(String(text[..<index])) { return .finished(String(text[..<index])) }
            }
            switch finish {
            case "stop": return .finished(text)
            case "length": return .ranOn
            default: return .contextLimit
            }
        }
    }

    /// `POST /v1/text`: one turn of a plan's chat model.
    public static func text(provider: String, model: String?, instructions: String, input: String) -> Data {
        json(["provider": provider, "model": model, "instructions": instructions, "input": input])
    }

    public struct Generated: Decodable, Sendable {
        public let text: String
        public let usage: CloudTokens?
        /// What Gemini counted for a recording the computer sent it, which its price needs.
        public let speech: SpeechTokens?

        private enum CodingKeys: CodingKey { case text, usage }
        private struct Recording: Decodable {
            let audio: UInt32
            private enum CodingKeys: String, CodingKey { case audio = "audio_input_tokens" }
        }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            text = try fields.decode(String.self, forKey: .text)
            // A missing or unfamiliar counter must never discard a good dictation.
            let usage = try? fields.decode(CloudTokens.self, forKey: .usage)
            self.usage = usage
            let audio = (try? fields.decode(Recording.self, forKey: .usage))?.audio ?? 0
            speech = usage.flatMap { audio > 0 ? SpeechTokens(audio: Int(audio), text: $0) : nil }
        }
    }

    /// `POST /v1/warm`: gets what a dictation will use ready while the person speaks. For the
    /// speech model the provider is `speech`. For one of TalkMate's cleanup models, `prompt` is how
    /// the next prompt will start, which the model reads ahead.
    public static func warm(provider: String, model: String?, prompt: String? = nil,
                            instructions: String? = nil) -> Data {
        if APIProvider(serverID: provider) != nil {
            return json(["provider": provider, "model": model, "preconnect": true])
        }
        return json(["provider": provider, "model": model, "prompt": prompt, "instructions": instructions])
    }

    /// A field without a value is left out.
    private static func json(_ body: [String: Any?]) -> Data {
        (try? JSONSerialization.data(withJSONObject: body.compactMapValues { $0 })) ?? Data()
    }
}

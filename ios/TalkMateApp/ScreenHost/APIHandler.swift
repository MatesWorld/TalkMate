import Foundation
import TalkMateCore
import TalkMateScreenContract

/// `api.*`: which providers have a key and what each is used for, as API keys and the model
/// pickers show them. A key is typed on a Swift page and never comes here: the screens learn
/// only that a provider has one. The same goes for the ChatGPT plan: the user signs in on a Swift
/// sheet, and the screens learn only whether it is connected, to which address, and its models.
@MainActor
final class APIHandler {
    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        let feed = ChangeFeed(.apiChanged, app) { Self.state() }
        feed.follow(APIKeys.changed)
        feed.follow(ComputerStore.changed)
        // A request's failure is saved there, by the keyboard too.
        feed.follow(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: KeyboardPreferences.store))

        handlers.answer(.apiGet) { () -> Wire.API in
            // The account's models, read again once they are a day old. It sends none of the user's words.
            Task { await ChatGPT.readModels() }
            return feed.value()
        }
        handlers.run(.apiChange) { (change: Wire.APIChange) in
            let patch = change.patch
            // Everything is checked before anything changes.
            let speech = try patch.speech.map(Self.provider)
            let cleanup = try patch.cleanup.map(Self.provider)
            if let speech { guard APIKeys.has(speech), speech.transcribes else { throw BridgeError.badParams } }
            if let cleanup { guard APIKeys.has(cleanup), !cleanup.cleanupModels.isEmpty else { throw BridgeError.badParams } }
            // The plan is chosen, never unchosen: choosing anything else does that.
            let plan = patch.chatgpt != nil
            if plan { guard patch.chatgpt == true, cleanup == nil, ChatGPT.status == .connected else { throw BridgeError.badParams } }
            let planModel = patch.chatgptModel
            if let planModel {
                guard ChatGPT.models?.models.contains(where: { $0.id == planModel }) == true else { throw BridgeError.badParams }
            }
            let model = try patch.cleanupModel.map { choice in
                let provider = try Self.provider(choice.provider)
                guard provider.cleanupModels.contains(where: { $0.id == choice.id }) else { throw BridgeError.badParams }
                return (provider, choice.id)
            }
            let mode = patch.geminiMode.map { $0 == .smart ? GeminiTranscription.smart : .verbatim }
            PersonalAPI.change { choice in
                if let speech { choice.speech = speech }
                if let cleanup { choice.cleanup = cleanup }
                if let live = patch.live { choice.live = live }
                if let mode { choice.geminiMode = mode }
                if let openaiRealtime = patch.openaiRealtime { choice.openaiRealtime = openaiRealtime }
                if let model { choice.cleanupModels[model.0.rawValue] = model.1 }
                if plan { choice.chatGPT = true }
                if let planModel { choice.chatGPTModel = planModel }
            }
            feed.changed()
        }
        handlers.run(.apiConnectChatGPT) {
            // No sign-in starts while a disconnect is finishing.
            guard ChatGPT.offered, ChatGPT.status != .connected, ChatGPT.signOut != .ending else { throw BridgeError.badParams }
            app.presenter.connectChatGPT()
        }
        handlers.run(.apiDisconnectChatGPT) {
            guard ChatGPT.status != .notConnected else { throw BridgeError.notFound }
            // Signed out on this device at once. The answer waits for OpenAI's, which `signOut` tells.
            await ChatGPT.disconnect()
            feed.changed()
        }
        handlers.run(.apiDismissChatGPTSignOut) {
            ChatGPT.dismissSignOut()
            feed.changed()
        }
        handlers.run(.apiAddKey) { (request: Wire.AddKey) in
            app.presenter.addAPIKey(provider: try Self.provider(request.provider),
                                    use: request.use.map { $0 == .speech ? .speech : .cleanup })
        }
        handlers.run(.apiRemoveKey) { (request: Wire.ProviderID) in
            let provider = try Self.provider(request.provider)
            guard APIKeys.has(provider) else { throw BridgeError.notFound }
            APIKeys.remove(provider)
            feed.changed()
        }
    }

    private static func provider(_ wire: Wire.APIProvider) throws -> APIProvider {
        guard let provider = APIProvider(rawValue: wire.rawValue) else { throw BridgeError.badParams }
        return provider
    }

    /// The plan as the pages show it, or nil in a build that does not offer it.
    private static func chatGPT(_ api: PersonalAPIChoice) -> Wire.ChatGPT? {
        guard ChatGPT.offered else { return nil }
        let (status, models, failure) = (ChatGPT.status, ChatGPT.models, ChatGPT.lastFailure)
        let shown: Wire.ChatGPTStatus = switch status {
        case .notConnected: .notConnected
        case .connected: .connected
        case .signInAgain: .signInAgain
        }
        let signOut: Wire.ChatGPTSignOut? = switch ChatGPT.signOut {
        case .ending: .ending
        case .unconfirmed: .unconfirmed
        case nil: nil
        }
        return Wire.ChatGPT(status: shown, signOut: signOut, account: ChatGPT.account?.identity.email, selected: api.chatGPT,
                            model: models?.model(api.chatGPTModel).id ?? "",
                            models: models?.models.map { Wire.Option(id: $0.id, title: $0.name) } ?? [],
                            lastFailure: status == .connected ? failure?.message : nil,
                            limitReached: status == .connected && failure == .usageLimit)
    }

    private static func state() -> Wire.API {
        let api = PersonalAPI.choice
        func wire(_ provider: APIProvider?) -> Wire.APIProvider? { provider.flatMap { Wire.APIProvider(rawValue: $0.rawValue) } }
        // A provider the screens do not know yet is left out, not sent as a name they cannot read.
        let providers = APIProvider.allCases.compactMap { provider in
            wire(provider).map { id in
                Wire.Provider(id: id, name: provider.name, transcribes: provider.transcribes,
                              cleanupModels: provider.cleanupModels.map { Wire.Option(id: $0.id, title: $0.name) })
            }
        }
        // Each provider's cleanup model in use, its default included.
        let models = Dictionary(uniqueKeysWithValues: APIProvider.allCases.filter { !$0.cleanupModels.isEmpty }
            .map { ($0.rawValue, api.cleanupModel(for: $0).id) })
        let writing: Wire.APIProvider?
        if case .api(let provider) = PersonalAPI.writingProvider { writing = wire(provider) } else { writing = nil }
        return Wire.API(choice: Wire.APIChoice(speech: wire(api.speech), live: api.live,
                                               geminiMode: api.geminiMode == .smart ? .smart : .verbatim,
                                               openaiRealtime: api.openaiRealtime,
                                               cleanup: wire(api.cleanup), cleanupModels: models,
                                               usesSmart: api.usesSmart, usesRealtime: api.usesRealtime, writing: writing),
                        saved: APIProvider.allCases.filter(APIKeys.has).compactMap(wire),
                        lastFailure: PersonalAPI.lastFailure, providers: providers, computer: ComputerStore.active?.name,
                        chatgpt: chatGPT(api))
    }
}

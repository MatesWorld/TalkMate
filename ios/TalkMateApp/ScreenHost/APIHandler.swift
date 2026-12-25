import Foundation
import TalkMateCore
import TalkMateScreenContract

/// `api.*`: which providers have a key and what each is used for, as API keys and the model
/// pickers show them. A key is typed on a Swift page and never comes here: the screens learn
/// only that a provider has one.
@MainActor
final class APIHandler {
    private let feed: ChangeFeed<Wire.API>

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        let feed = ChangeFeed(.apiChanged, app) { Self.state() }
        feed.follow(APIKeys.changed)
        feed.follow(ComputerStore.changed)
        // A request's failure is saved there, by the keyboard too.
        feed.follow(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: KeyboardPreferences.store))
        self.feed = feed

        handlers.answer(.apiGet) { feed.value() }
        handlers.run(.apiChange) { (change: Wire.APIChange) in
            let patch = change.patch
            // Everything is checked before anything changes.
            let speech = try patch.speech.map(Self.provider)
            let cleanup = try patch.cleanup.map(Self.provider)
            if let speech { guard APIKeys.has(speech), speech.transcribes else { throw BridgeError.badParams } }
            if let cleanup { guard APIKeys.has(cleanup), !cleanup.cleanupModels.isEmpty else { throw BridgeError.badParams } }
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
                if let model { choice.cleanupModels[model.0.rawValue] = model.1 }
            }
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
        return Wire.API(choice: Wire.APIChoice(speech: wire(api.speech), live: api.live,
                                               geminiMode: api.geminiMode == .smart ? .smart : .verbatim,
                                               cleanup: wire(api.cleanup), cleanupModels: models, usesSmart: api.usesSmart),
                        saved: APIProvider.allCases.filter(APIKeys.has).compactMap(wire),
                        lastFailure: PersonalAPI.lastFailure, providers: providers, computer: ComputerStore.active?.name)
    }
}

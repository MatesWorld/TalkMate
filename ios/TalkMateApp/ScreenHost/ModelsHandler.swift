import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract

/// `models.*`: this device's own speech and cleanup models, as the Model Picker lists, chooses,
/// downloads and deletes them. The providers on the same sheet are `api.*`.
@MainActor
final class ModelsHandler {
    private let app: BridgeApp
    private var feed: ChangeFeed<Wire.AllModels>?

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        self.app = app
        let coordinator = app.coordinator
        let feed = ChangeFeed(.modelsChanged, app) { [unowned self] in
            Wire.AllModels(speech: self.list(.speech), cleanup: self.list(.cleanup))
        }
        feed.follow(coordinator.$installed)
        feed.follow(coordinator.$modelDownload)
        feed.follow(coordinator.$imports)
        feed.follow(coordinator.$importing)
        feed.follow(coordinator.$importProgress)
        feed.follow(coordinator.$progress)
        feed.follow(coordinator.$settings)
        feed.follow(coordinator.$cleanupInUse)
        feed.follow(coordinator.$keyboardModels)
        feed.follow(app.deletes.$hidden)
        feed.follow(APIKeys.changed)
        self.feed = feed

        handlers.answer(.modelsList) { (request: Wire.Kind) in
            let all = feed.value()
            return request.kind == .speech ? all.speech : all.cleanup
        }
        handlers.run(.modelsSelect) { [unowned self] (request: Wire.Model) in
            self.select(try self.model(request.kind, request.id), Self.kind(request.kind))
            feed.changed()
        }
        handlers.run(.modelsDownload) { [unowned self] (request: Wire.Model) in
            let model = try self.model(request.kind, request.id)
            guard coordinator.runsInKeyboard(model) else { throw BridgeError.badParams }
            // One that waits to be deleted is still here, so its delete is taken back instead.
            // Another model's delete keeps waiting, with its Undo.
            if app.deletes.keep(Self.key(model)) { return }
            coordinator.downloadModel(model)
        }
        handlers.run(.modelsCancelDownload) { coordinator.cancelModelDownload() }
        handlers.run(.modelsAdd) { (request: Wire.Kind) in app.presenter.addModel(kind: Self.kind(request.kind)) }
    }

    /// Deletes a model with Undo, for `deletes.delete`.
    func delete(_ kind: Wire.ModelKind, _ id: String, text: String) throws {
        let model = try model(kind, id)
        guard let card = list(kind).cards.first(where: { $0.id == id }), card.deletable, !busy else { throw BridgeError.badParams }
        app.deletes.delete(Self.key(model), text: text) { [coordinator = app.coordinator] in
            await coordinator.deleteModel(model)
            return nil
        }
    }

    // MARK: The Model Picker's rules, as in `ModelPickerSheet`

    private struct Card {
        let model: LocalModel
        let name: String
        let recommended: Bool
        let stats: [Wire.ModelStat]
    }

    private func list(_ wire: Wire.ModelKind) -> Wire.Models {
        let (coordinator, kind, api) = (app.coordinator, Self.kind(wire), PersonalAPI.choice)
        let (own, selected) = (own(kind), selected(kind, api))
        let cards = cards(kind).map { card in
            // A model that waits to be deleted shows as not downloaded.
            let installed = coordinator.installed.contains(card.model) && !app.deletes.hidden.contains(Self.key(card.model))
            let backs = card.model == own ? api.provider(of: kind) : nil
            let download = coordinator.modelDownload?.model == card.model ? coordinator.modelDownload : nil
            return Wire.ModelCard(id: Self.id(card.model), title: card.name, recommended: card.recommended, stats: card.stats,
                                  installed: installed, selected: card.model == selected, backs: backs,
                                  size: coordinator.modelSize(card.model), runsInKeyboard: coordinator.runsInKeyboard(card.model),
                                  deletable: installed && card.model != selected && backs == nil && (download == nil || download?.failure != nil),
                                  download: download.map { Wire.ModelDownload(progress: $0.progress, failure: $0.failure) })
        }
        return Wire.Models(cards: cards, busy: busy,
                           importing: coordinator.importing ? Wire.Importing(progress: coordinator.importProgress) : nil)
    }

    /// A download is running, so no model switches and no delete starts until it's done.
    private var busy: Bool {
        let coordinator = app.coordinator
        return coordinator.importing || (coordinator.modelDownload != nil && coordinator.modelDownload?.failure == nil) || coordinator.progress != nil
    }

    /// This device's own saved model, which does the work when no provider does.
    private func own(_ kind: ModelKind) -> LocalModel {
        switch kind {
        case .speech: .speech(app.coordinator.availableSettings.speechModel)
        case .cleanup: .cleanup(app.coordinator.cleanupInUse ?? app.coordinator.settings.cleanupModel)
        }
    }

    /// The card in use among this device's own models: none while a provider is chosen, or before
    /// the saved one is downloaded.
    private func selected(_ kind: ModelKind, _ api: PersonalAPIChoice) -> LocalModel? {
        let own = own(kind)
        return api.provider(of: kind) == nil && app.coordinator.installed.contains(own) ? own : nil
    }

    /// Uses this device's own `model`, in place of any provider chosen for this job.
    private func select(_ model: LocalModel, _ kind: ModelKind) {
        let (coordinator, deletes, api) = (app.coordinator, app.deletes, PersonalAPI.choice)
        guard coordinator.installed.contains(model), model != selected(kind, api), coordinator.runsInKeyboard(model) else { return }
        // Going back to the saved model switches no model, so a download does not hold it up.
        if model != own(kind) {
            guard !busy else { return }
            // A model that waits to be deleted is still here: choosing it takes the delete back. One
            // whose files go right now cannot be chosen.
            if deletes.hidden.contains(Self.key(model)), !deletes.keep(Self.key(model)) { return }
            switch model {
            case .speech(let speech): coordinator.settings.speechModel = speech
            case .cleanup(let cleanup): coordinator.settings.cleanupModel = cleanup
            }
        }
        // A ChatGPT plan that waits for a new sign-in is given up too, so signing in later does
        // not take this choice back.
        if api.provider(of: kind) != nil || (kind == .cleanup && PersonalAPI.savedChoice.chatGPT) {
            PersonalAPI.change { $0[kind] = nil }
        }
    }

    private var importedCards: [(ModelKind, Card)] {
        app.coordinator.imports.compactMap { info in
            switch info.model {
            case .speech(let speech): (.speech, Card(model: .speech(speech), name: info.name, recommended: false, stats: []))
            case .cleanup(let cleanup): (.cleanup, Card(model: .cleanup(cleanup), name: info.name, recommended: false, stats: []))
            case nil: nil
            }
        }
    }

    /// Accuracy and speed are FluidVoice's ratings. Cohere has no such ratings, so its cards show
    /// its languages, as the desktop's do, and the memory its Core ML weights take.
    private func cards(_ kind: ModelKind) -> [Card] {
        let imported = importedCards.filter { $0.0 == kind }.map(\.1)
        switch kind {
        case .speech: return [
            Card(model: .speech(.cohereNano), name: SpeechModel.cohereNano.title, recommended: true,
                 stats: [.init("Languages", "14"), .init("Memory use", "0.5 GB")]),
            Card(model: .speech(.cohere), name: SpeechModel.cohere.title, recommended: false,
                 stats: [.init("Languages", "14"), .init("Memory use", "4.3 GB")]),
            Card(model: .speech(.balanced), name: SpeechModel.balanced.title, recommended: false,
                 stats: [.init("Accuracy", "98%"), .init("Speed", "99%"), .init("Memory use", "0.7 GB")])
        ] + imported
        case .cleanup:
            let recommended = app.coordinator.runsInKeyboard(.cleanup(.miniDictate)) ? CleanupModel.defaultModel() : .lite
            var options = [CleanupModel.miniDictate, .lite, .precise].map { model in
                let supported = model == .lite ? "No" : "Yes"
                return Card(model: .cleanup(model), name: model.title, recommended: model == recommended,
                            stats: [.init("Creates lists", supported), .init("Writing style", supported)])
            }
            options += imported
            return options.filter(\.recommended) + options.filter { !$0.recommended }
        }
    }

    /// The model a card's id names. Only a model on the list can be asked for.
    private func model(_ kind: Wire.ModelKind, _ id: String) throws -> LocalModel {
        guard let card = cards(Self.kind(kind)).first(where: { Self.id($0.model) == id }) else { throw BridgeError.notFound }
        return card.model
    }

    private static func kind(_ kind: Wire.ModelKind) -> ModelKind { kind == .speech ? .speech : .cleanup }

    private static func id(_ model: LocalModel) -> String {
        switch model {
        case .speech(let speech): speech.rawValue
        case .cleanup(let cleanup): cleanup.rawValue
        }
    }

    private static func key(_ model: LocalModel) -> UndoDelete.Key { .init(.model, id(model)) }
}

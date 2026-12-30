import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract

/// `models.*`: this device's own speech and cleanup models, as the Model Picker lists, chooses,
/// downloads and deletes them. The providers on the same sheet are `api.*`.
@MainActor
final class ModelsHandler {
    private let app: BridgeApp

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        self.app = app
        let coordinator = app.coordinator
        let feed = ChangeFeed(.modelsChanged, app) { [unowned self] in
            Wire.AllModels(speech: self.list(self.picker(.speech)), cleanup: self.list(self.picker(.cleanup)))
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

        handlers.answer(.modelsList) { (request: Wire.Kind) in
            let all = feed.value()
            return request.kind == .speech ? all.speech : all.cleanup
        }
        handlers.run(.modelsSelect) { [unowned self] (request: Wire.Model) in
            let picker = self.picker(request.kind)
            let model = try Self.model(picker, request.id)
            try await picker.select(model)
            feed.changed()
        }
        handlers.run(.modelsDownload) { [unowned self] (request: Wire.Model) in
            let picker = self.picker(request.kind)
            let model = try Self.model(picker, request.id)
            guard coordinator.runsInKeyboard(model) else { throw BridgeError.badParams }
            picker.download(model)
        }
        handlers.run(.modelsCancelDownload) { coordinator.cancelModelDownload() }
        handlers.run(.modelsAdd) { (request: Wire.Kind) in app.presenter.addModel(kind: Self.kind(request.kind)) }
    }

    /// Deletes a model with Undo, for `deletes.delete`.
    func delete(_ kind: Wire.ModelKind, _ id: String, text: String) throws {
        let picker = picker(kind)
        let model = try Self.model(picker, id)
        guard let card = list(picker).cards.first(where: { $0.id == id }), card.deletable, !picker.busy else { throw BridgeError.badParams }
        picker.delete(model, text: text)
    }

    private func picker(_ kind: Wire.ModelKind) -> ModelPickerState {
        ModelPickerState(coordinator: app.coordinator, deletes: app.deletes, kind: Self.kind(kind), api: PersonalAPI.choice)
    }

    private func list(_ picker: ModelPickerState) -> Wire.Models {
        let coordinator = app.coordinator
        let (own, selected) = (picker.own, picker.selected)
        let cards = picker.cards.map { card in
            let installed = picker.installed(card.model)
            let backs = card.model == own ? picker.api.provider(of: picker.kind) : nil
            let download = coordinator.modelDownload?.model == card.model ? coordinator.modelDownload : nil
            return Wire.ModelCard(id: picker.id(card.model), title: card.name, recommended: card.recommended,
                                  stats: card.stats.map { Wire.ModelStat($0.0, $0.1) },
                                  installed: installed, selected: card.model == selected, backs: backs,
                                  size: coordinator.modelSize(card.model), runsInKeyboard: coordinator.runsInKeyboard(card.model),
                                  deletable: installed && card.model != selected && backs == nil && (download == nil || download?.failure != nil),
                                  download: download.map { Wire.ModelDownload(progress: $0.progress, failure: $0.failure) })
        }
        return Wire.Models(cards: cards, busy: picker.busy,
                           importing: coordinator.importing ? Wire.Importing(progress: coordinator.importProgress) : nil)
    }

    /// Only a model on the list can be asked for.
    private static func model(_ picker: ModelPickerState, _ id: String) throws -> LocalModel {
        guard let card = picker.cards.first(where: { picker.id($0.model) == id }) else { throw BridgeError.notFound }
        return card.model
    }

    private static func kind(_ kind: Wire.ModelKind) -> ModelKind { kind == .speech ? .speech : .cleanup }
}

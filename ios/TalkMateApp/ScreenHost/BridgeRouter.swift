import Combine
import Foundation
import Observation
import TalkMateCore
import TalkMateScreenContract
import os

/// Answers the screens' messages. The shapes are in `ios/AppScreens/contract/bridge.ts` and, for
/// Swift, in the `TalkMateScreenContract` package: a request `{"t":"req","id":1,"m":"app.hello"}`
/// gets one response, and the handlers send events when what they showed has changed.
///
/// JavaScript can arrive by update, so nothing it sends is trusted: every parameter is read into
/// its contract type and checked by its handler before anything is done with it.
@MainActor
@Observable
final class BridgeRouter {
    /// Surfaces that have said they have drawn.
    private(set) var ready: Set<String> = []
    /// Sends one JSON text to JavaScript. Set by `ScreenHost`.
    @ObservationIgnored var send: (String) -> Void = { _ in }

    @ObservationIgnored private let handlers = BridgeHandlers()
    /// The handlers of each domain, kept for as long as the router: they watch what they show.
    @ObservationIgnored private var domains: [AnyObject] = []
    @ObservationIgnored private var attached = false

    init() {
        domains.append(AppHandler(handlers, ready: { [weak self] in self?.ready.insert($0) }))
    }

    /// Gives the handlers what they work on. Until then only `app.*` is answered, and the rest
    /// is refused with `not_ready`.
    func attach(coordinator: DictationCoordinator, deletes: UndoDelete, presenter: any NativePresenting) {
        guard !attached else { return }
        attached = true
        let app = BridgeApp(coordinator: coordinator, deletes: deletes, presenter: presenter) { [weak self] event, payload in
            self?.emit(event, payload)
        }
        let history = HistoryHandler(app, handlers)
        let models = ModelsHandler(app, handlers)
        domains += [
            UIHandler(app, handlers), DictationHandler(app, handlers), history, models,
            DeletesHandler(app, handlers, history: history, models: models),
            NotesHandler(app, handlers), VocabularyHandler(app, handlers), ShortcutsHandler(app, handlers),
            SettingsHandler(app, handlers), APIHandler(app, handlers), KeyboardHandler(app, handlers),
            DevicesHandler(app, handlers), ComputerHandler(app, handlers),
            UsageHandler(app, handlers), AboutHandler(handlers)
        ]
    }

    /// The methods this router answers now, for the test that compares them with the contract.
    var methods: Set<BridgeMethod> { Set(handlers.table.keys) }

    /// Takes one JSON text from JavaScript. Anything that is not a request is ignored.
    func receive(_ json: String) {
        guard let request = BridgeRequest(json) else { return }
        Task {
            let reply: String?
            do {
                reply = BridgeReply.success(request.id, try await run(request))
            } catch let error as BridgeError {
                reply = BridgeReply.refusal(request.id, error)
            } catch is DecodingError {
                reply = BridgeReply.refusal(request.id, .badParams)
            } catch {
                reply = BridgeReply.refusal(request.id, .failed)
            }
            if let reply { send(reply) }
        }
    }

    /// The answer to a method as JSON text, for a surface's first props. `params` is JSON text too.
    /// Nil when the method has no answer to give.
    func answer(to method: String, params: String? = nil) async -> String? {
        guard let request = BridgeRequest(#"{"t":"req","id":0,"m":"\#(method)"\#(params.map { #","p":\#($0)"# } ?? "")}"#),
              let result = try? await run(request),
              let data = try? BridgeJSON.encoder().encode(result) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Sends an event to every surface.
    func emit(_ event: BridgeEvent, _ payload: (any Wire.Value)?) {
        if let json = BridgeReply.event(event, payload) { send(json) }
    }

    /// A surface is about to be drawn again, so it has to say it is ready again.
    func forget(_ surface: String) { ready.remove(surface) }

    private func run(_ request: BridgeRequest) async throws -> (any Wire.Value)? {
        guard let method = BridgeMethod(rawValue: request.method) else { throw BridgeError.unknownMethod }
        guard let handler = handlers.table[method] else {
            // The proof page's method is answered by DEBUG builds only.
            throw method == .proofReport ? BridgeError.unknownMethod : BridgeError.notReady
        }
        return try await handler(request)
    }
}

/// The handlers by method. `answer` is for a method with a result and `run` for one without;
/// each comes with and without parameters. The types are the contract's (`BridgeMethod.shape`).
@MainActor
final class BridgeHandlers {
    typealias Handler = @MainActor (BridgeRequest) async throws -> (any Wire.Value)?
    private(set) var table: [BridgeMethod: Handler] = [:]

    func answer<R: Wire.Value>(_ method: BridgeMethod, _ work: @escaping @MainActor () async throws -> R) {
        add(method, params: nil, result: R.self) { _ in try await work() }
    }

    func answer<P: Wire.Value, R: Wire.Value>(_ method: BridgeMethod, _ work: @escaping @MainActor (P) async throws -> R) {
        add(method, params: P.self, result: R.self) { try await work($0.parameters()) }
    }

    func run(_ method: BridgeMethod, _ work: @escaping @MainActor () async throws -> Void) {
        add(method, params: nil, result: nil) { _ in try await work(); return nil }
    }

    func run<P: Wire.Value>(_ method: BridgeMethod, _ work: @escaping @MainActor (P) async throws -> Void) {
        add(method, params: P.self, result: nil) { try await work($0.parameters()); return nil }
    }

    private func add(_ method: BridgeMethod, params: (any Wire.Value.Type)?, result: (any Wire.Value.Type)?, _ handler: @escaping Handler) {
        // A handler written for other types than the contract's would answer what the screens cannot read.
        assert(params.map(ObjectIdentifier.init) == method.shape.params.map(ObjectIdentifier.init)
            && result.map(ObjectIdentifier.init) == method.shape.result.map(ObjectIdentifier.init), "\(method.rawValue) does not match the contract")
        assert(table[method] == nil, "\(method.rawValue) has two handlers")
        table[method] = handler
    }
}

/// What the handlers work on: the same objects the SwiftUI screens are given.
@MainActor
final class BridgeApp {
    let coordinator: DictationCoordinator
    let deletes: UndoDelete
    let presenter: any NativePresenting
    let emit: (BridgeEvent, (any Wire.Value)?) -> Void

    init(coordinator: DictationCoordinator, deletes: UndoDelete, presenter: any NativePresenting,
         emit: @escaping (BridgeEvent, (any Wire.Value)?) -> Void) {
        (self.coordinator, self.deletes, self.presenter, self.emit) = (coordinator, deletes, presenter, emit)
    }
}

/// One domain's state, as its `get` answers it and its `changed` event carries it. The event is
/// sent only once the screens have asked, only when the value differs from the last one sent,
/// and at most ten times a second.
@MainActor
final class ChangeFeed<Value: Wire.Value> {
    private let event: BridgeEvent
    private let emit: (BridgeEvent, (any Wire.Value)?) -> Void
    private let read: @MainActor () -> Value
    private var sent: Value?
    private var waiting: Task<Void, Never>?
    private var again = false
    private var following: [AnyCancellable] = []

    init(_ event: BridgeEvent, _ app: BridgeApp, read: @escaping @MainActor () -> Value) {
        (self.event, emit, self.read) = (event, app.emit, read)
    }

    /// The value now, for `get`. From here on its changes are sent.
    func value() -> Value {
        let value = read()
        sent = value
        return value
    }

    /// Something the value is made from may have changed.
    func changed() {
        guard sent != nil else { return }
        guard waiting == nil else { again = true; return }
        waiting = Task { [weak self] in
            // `@Published` tells before it changes, so the value is read a moment later.
            await Task.yield()
            self?.sendIfChanged()
            try? await Task.sleep(for: .milliseconds(100))
            guard let self else { return }
            self.waiting = nil
            if self.again { self.again = false; self.changed() }
        }
    }

    /// Looks again whenever `publisher` sends.
    func follow<P: Publisher>(_ publisher: P) where P.Failure == Never {
        publisher.sink { [weak self] _ in Task { @MainActor [weak self] in self?.changed() } }.store(in: &following)
    }

    /// Looks again whenever `name` is posted.
    func follow(_ name: Notification.Name) { follow(NotificationCenter.default.publisher(for: name)) }

    private func sendIfChanged() {
        let value = read()
        guard value != sent else { return }
        sent = value
        emit(event, value)
    }
}

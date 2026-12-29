import AVFoundation
import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract
import UIKit

/// `computer.*`: the Connected Computer, as Settings › Computer shows, pairs and forgets it, and
/// the computer's own Speech, Cleanup and models. A pairing code is scanned or read from the
/// clipboard here, in Swift, and the screens never see it.
@MainActor
final class ComputerHandler {
    private let feed: ChangeFeed<Wire.Computer>
    /// What the computer itself is set to, and how to change it: the Swift page's own object.
    private let shared = ComputerSettings()
    private var reachable: Bool?
    /// A pairing or a forgetting is under way.
    private var working = false
    private var following: [AnyCancellable] = []
    private var downloads: Task<Void, Never>?
    /// The screens have asked, so the computer is worth asking on coming back.
    private var asked = false

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        let box = Unowned()
        let feed = ChangeFeed(.computerChanged, app) { box.handler?.state() ?? Self.none }
        self.feed = feed
        box.handler = self
        feed.follow(shared.objectWillChange)
        // Asks again each second while a model downloads there, so its progress moves.
        shared.$status.sink { [weak self] _ in Task { @MainActor [weak self] in self?.followDownloads() } }.store(in: &following)
        // Connected or forgotten elsewhere, such as from a code opened with the Camera app.
        NotificationCenter.default.publisher(for: ComputerStore.changed)
            .sink { [weak self] _ in Task { @MainActor [weak self] in await self?.check() } }.store(in: &following)
        // The computer can disconnect this device, and come and go, while TalkMate is in the background.
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in Task { @MainActor [weak self] in if self?.asked == true { await self?.check() } } }.store(in: &following)

        handlers.answer(.computerGet) { [unowned self] in
            // Asking is the page opening: it starts without the last visit's problem, and asks the computer.
            self.asked = true
            if !self.shared.busy { self.shared.problem = nil }
            Task { await self.check() }
            return feed.value()
        }
        handlers.run(.computerSetInUse) { [unowned self] (change: Wire.Switch) in
            guard ComputerStore.computer != nil else { throw BridgeError.notFound }
            KeyboardPreferences.store?.set(change.on, forKey: ComputerUse.key)
            // Only the user turns it off or on. Back on, the computer is asked at once.
            self.reachable = nil
            feed.changed()
            if change.on { await self.check() }
        }
        handlers.run(.computerCheck) { [unowned self] in await self.check() }
        handlers.answer(.computerPair) { [unowned self] (request: Wire.ComputerPairRequest) in
            guard ComputerStore.computer == nil, !self.working else { throw BridgeError.notReady }
            let text: String
            switch request.from {
            case .scan:
                guard CodeScanner.canScan else { throw BridgeError.failed }
                guard await AVCaptureDevice.requestAccess(for: .video) else { return Wire.ComputerPairing(.cameraDenied) }
                guard let scanned = await app.presenter.scanCode(accepts: { PairingLink($0) != nil || PairingLink.isOutdated($0) }) else {
                    return Wire.ComputerPairing(.cancelled)
                }
                text = scanned
            case .paste:
                text = UIPasteboard.general.string ?? ""
            }
            guard let link = PairingLink(text) else {
                return Wire.ComputerPairing(PairingLink.isOutdated(text) ? .outdated : .notACode, name: nil)
            }
            return await self.pair(link)
        }
        handlers.run(.computerDisconnect) { [unowned self] in
            guard ComputerStore.computer != nil else { throw BridgeError.notFound }
            self.working = true
            feed.changed()
            await ComputerLink.shared.disconnect()
            self.reachable = nil
            self.shared.status = nil
            self.working = false
            feed.changed()
        }
        handlers.run(.computerChooseSpeech) { [unowned self] (request: Wire.ID) in
            let status = try self.sharedStatus()
            guard let choice = status.speechChoices.first(where: { $0.id == request.id }), choice.usable else { throw BridgeError.notFound }
            if choice.id != status.speechChosen { await self.shared.choose(speech: choice) }
        }
        handlers.run(.computerChooseCleanup) { [unowned self] (request: Wire.ID) in
            let status = try self.sharedStatus()
            guard let choice = status.cleanupChoices.first(where: { $0.id == request.id }), choice.usable else { throw BridgeError.notFound }
            if choice.id != status.cleanupChosen { await self.shared.choose(cleanup: choice) }
        }
        handlers.run(.computerDownloadModel) { [unowned self] (request: Wire.ID) in
            let model = try self.model(request.id)
            guard !model.installed, model.downloading == nil else { throw BridgeError.badParams }
            await self.shared.download(model.id)
        }
        handlers.run(.computerRemoveModel) { [unowned self] (request: Wire.ID) in
            let model = try self.model(request.id)
            guard model.installed || model.downloading != nil else { throw BridgeError.badParams }
            await self.shared.remove(model.id)
        }
    }

    @MainActor private final class Unowned { weak var handler: ComputerHandler? }
    private static let none = Wire.Computer(computer: nil, inUse: true, reachable: nil, shared: nil, busy: false, problem: nil)

    /// Asks the computer now, and shows a computer that has disconnected this device as gone. With
    /// Use computer off, it is not asked.
    private func check() async {
        let reached = await ComputerLink.shared.check()
        reachable = ComputerStore.computer == nil ? nil : reached != nil
        shared.status = reached?.status
        feed.changed()
    }

    private func pair(_ link: PairingLink) async -> Wire.ComputerPairing {
        working = true
        feed.changed()
        defer { working = false; feed.changed() }
        let device = UIDevice.current
        switch await ComputerLink.shared.pair(link, name: device.name, system: device.model) {
        case .success(let connected):
            await check()
            return Wire.ComputerPairing(.paired, name: connected.name)
        case .failure(.noAnswer): return Wire.ComputerPairing(.noAnswer, name: link.name)
        case .failure(.wrongCode): return Wire.ComputerPairing(.wrongCode, name: link.name)
        case .failure(.failed): return Wire.ComputerPairing(.failed, name: link.name)
        }
    }

    private func followDownloads() {
        guard downloads == nil, shared.downloading else { return }
        downloads = Task { [weak self, shared] in
            await shared.followDownloads()
            self?.downloads = nil
        }
    }

    /// The computer's settings, which show only while it is in use and answers.
    private func sharedStatus() throws -> ComputerStatus {
        guard ComputerStore.computer != nil else { throw BridgeError.notFound }
        guard ComputerUse.isOn(in: KeyboardPreferences.store), reachable == true, let status = shared.status, !shared.busy else {
            throw BridgeError.notReady
        }
        return status
    }

    /// One of the models the computer lists. Its id goes into a request's path, so no other id will do.
    private func model(_ id: String) throws -> ComputerChoice {
        let status = try sharedStatus()
        guard let model = (status.speechChoices + status.cleanupChoices).first(where: { $0.kind == .model && $0.id == id }) else {
            throw BridgeError.notFound
        }
        return model
    }

    private func state() -> Wire.Computer {
        guard let computer = ComputerStore.computer else {
            return Wire.Computer(computer: nil, inUse: ComputerUse.isOn(in: KeyboardPreferences.store), reachable: nil, shared: nil,
                                 busy: working, problem: nil)
        }
        let inUse = ComputerUse.isOn(in: KeyboardPreferences.store)
        let status = inUse && reachable == true ? shared.status : nil
        return Wire.Computer(computer: Wire.ComputerName(name: computer.name), inUse: inUse, reachable: inUse ? reachable : nil,
                             shared: status.map(Self.wire), busy: working || shared.busy, problem: shared.problem)
    }

    private static func wire(_ status: ComputerStatus) -> Wire.SharedComputer {
        /// What can be chosen now: what needs no download, and what is chosen.
        func picker(_ choices: [ComputerChoice], chosen: String) -> Wire.ComputerPicker {
            let ids = choices.filter(\.usable).map(\.id)
            return Wire.ComputerPicker(chosen: chosen, options: (ids.contains(chosen) ? ids : [chosen] + ids).map { id in
                // The screens name the owner's API model and no choice themselves.
                Wire.Option(id: id, title: choices.first { $0.id == id }?.name ?? id)
            })
        }
        func models(_ choices: [ComputerChoice], inUse: String?) -> [Wire.ComputerModel] {
            choices.filter { $0.kind == .model }.map { model in
                Wire.ComputerModel(id: model.id, name: model.name, installed: model.installed, inUse: model.id == inUse,
                                   downloading: model.downloading,
                                   size: model.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) })
            }
        }
        return Wire.SharedComputer(
            speech: picker(status.speechChoices, chosen: status.speechChosen ?? ""),
            // Smart cleans up the words too.
            cleanup: status.geminiMode == .smart ? nil : picker(status.cleanupChoices, chosen: status.cleanupChosen),
            speechModels: models(status.speechChoices, inUse: status.selectedLocalSpeech),
            cleanupModels: models(status.cleanupChoices, inUse: status.cleanupChosen))
    }
}

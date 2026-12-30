import AVFoundation
import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract
import VisionKit
import UIKit

/// `devices.*`: the computers this device syncs with directly, as Settings › Devices shows them.
/// QR links and keys stay in Swift. Only six digits can be pasted into the field.
@MainActor
final class DevicesHandler {
    private let feed: ChangeFeed<Wire.Devices>

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        let network = app.coordinator.network
        let feed = ChangeFeed(.devicesChanged, app) {
            let synced = network.computers.map { computer in
                let choices = computer.choices ?? .initial(SyncKind.defaults)
                let kinds = choices.sharedKinds.compactMap { Wire.SyncKind(rawValue: $0.rawValue) }
                return Wire.SyncedComputer(id: computer.id, name: computer.name, state: Self.wire(network.states[computer.id] ?? .waiting),
                                           lastSynced: computer.lastSynced, kinds: kinds,
                                           transcription: network.usesModels(of: computer) ? choices["transcription"]?.on : nil)
            }
            let legacy = network.legacyComputers.map { model in
                Wire.SyncedComputer(id: model.legacyID, name: model.name, state: .notSyncing,
                                    lastSynced: nil, kinds: [], transcription: ComputerStore.active?.device == model.device)
            }
            return Wire.Devices(computers: synced + legacy)
        }
        feed.follow(network.$computers)
        feed.follow(network.$states)
        feed.follow(ComputerStore.changed)
        self.feed = feed

        handlers.answer(.devicesGet) { feed.value() }
        handlers.run(.devicesSetKind) { (change: Wire.KindSwitch) in
            if let model = network.legacyComputers.first(where: { $0.legacyID == change.id }) {
                guard change.kind == "transcription" else { throw BridgeError.badParams }
                network.setLegacyTranscription(model, on: change.on)
                return
            }
            guard network.computers.contains(where: { $0.id == change.id }),
                  change.kind == "transcription" || SyncKind(rawValue: change.kind) != nil else { throw BridgeError.badParams }
            network.setKind(change.kind, for: change.id, on: change.on)
        }
        handlers.run(.devicesRemove) { (request: Wire.ID) in
            if let model = network.legacyComputers.first(where: { $0.legacyID == request.id }) {
                await ComputerLink.shared.disconnect(model)
                return
            }
            guard network.computers.contains(where: { $0.id == request.id }) else { throw BridgeError.notFound }
            await network.remove(request.id)
        }
        handlers.answer(.devicesPaste) {
            Wire.Text(text: NetworkSync.pastedDigits())
        }
        handlers.answer(.devicesPair) { (request: Wire.PairDevice) in
            let result: Result<SyncedComputer, NetworkSync.PairFailure>
            var name: String?
            if let digits = request.digits {
                result = await network.pair(digits: digits)
            } else {
                guard DataScannerViewController.isSupported else { throw BridgeError.failed }
                guard await AVCaptureDevice.requestAccess(for: .video) else { return Wire.DevicePairing(.cameraDenied) }
                guard let text = await app.presenter.scanCode(accepts: CodeScanner.acceptsDevice) else {
                    return Wire.DevicePairing(.cancelled)
                }
                guard let link = SyncPairingLink(text) else { return Wire.DevicePairing(.notACode) }
                name = link.name
                result = await network.pair(link)
            }
            switch result {
            case .success(let computer): return Wire.DevicePairing(.paired, name: computer.name)
            case .failure(.multiple): return Wire.DevicePairing(.multiple)
            case .failure(.unreachable): return Wire.DevicePairing(.unreachable, name: name)
            case .failure(.code): return Wire.DevicePairing(.wrongCode, name: name)
            case .failure(.modelsOnly): return Wire.DevicePairing(.modelsOnly, name: name)
            case .failure(.syncOnly): return Wire.DevicePairing(.syncOnly, name: name)
            case .failure(.failed): return Wire.DevicePairing(.failed, name: name)
            }
        }
        handlers.run(.devicesRefresh) { (request: Wire.ID) in await network.refreshChoices(for: request.id) }
        handlers.run(.devicesSyncNow) { network.syncNow() }
    }

    private static func wire(_ state: NetworkSync.State) -> Wire.SyncedState {
        switch state {
        case .waiting: .waiting
        case .syncing: .syncing
        case .upToDate: .upToDate
        case .failed: .failed
        case .offline: .offline
        case .offThere: .offThere
        case .removed: .removed
        }
    }
}

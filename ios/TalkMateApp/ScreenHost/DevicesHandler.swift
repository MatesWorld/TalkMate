import AVFoundation
import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract
import VisionKit

/// `devices.*`: the computers this device syncs with directly, as Settings › Devices shows them.
/// A computer is paired only by a scan made here, in Swift: the code is read, used and dropped
/// without the screens seeing it.
@MainActor
final class DevicesHandler {
    private let feed: ChangeFeed<Wire.Devices>

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        let network = app.coordinator.network
        let feed = ChangeFeed(.devicesChanged, app) {
            let kinds = Set(network.kinds.map(\.rawValue))
            return Wire.Devices(computers: network.computers.map { computer in
                Wire.SyncedComputer(id: computer.id, name: computer.name, state: Self.wire(network.states[computer.id] ?? .waiting),
                                    lastSynced: computer.lastSynced)
            }, kinds: Wire.SyncKind.allCases.filter { kinds.contains($0.rawValue) })
        }
        feed.follow(network.$computers)
        feed.follow(network.$states)
        feed.follow(network.$kinds)
        self.feed = feed

        handlers.answer(.devicesGet) { feed.value() }
        handlers.run(.devicesSetKind) { (change: Wire.KindSwitch) in
            guard let kind = SyncKind(rawValue: change.kind.rawValue) else { throw BridgeError.badParams }
            network.setKind(kind, on: change.on)
        }
        handlers.run(.devicesRemove) { (request: Wire.ID) in
            guard network.computers.contains(where: { $0.id == request.id }) else { throw BridgeError.notFound }
            await network.remove(request.id)
        }
        handlers.answer(.devicesPair) {
            guard DataScannerViewController.isSupported else { throw BridgeError.failed }
            guard await AVCaptureDevice.requestAccess(for: .video) else { return Wire.DevicePairing(.cameraDenied) }
            guard let text = await app.presenter.scanCode(accepts: { SyncPairingLink($0) != nil }) else {
                return Wire.DevicePairing(.cancelled)
            }
            guard let link = SyncPairingLink(text) else { return Wire.DevicePairing(.notACode) }
            switch await network.pair(link) {
            case .success(let computer): return Wire.DevicePairing(.paired, name: computer.name)
            case .failure(.unreachable): return Wire.DevicePairing(.unreachable, name: link.name)
            case .failure(.code): return Wire.DevicePairing(.wrongCode, name: link.name)
            case .failure(.failed): return Wire.DevicePairing(.failed, name: link.name)
            }
        }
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

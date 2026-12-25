import Foundation
import Security
import SwiftUI
import TalkMateCore
import TalkMateStorage

/// Settings › Devices: Shortcuts, Vocabulary, notes and dictations synced straight
/// with the user's computers, with no account and no cloud, over Wi-Fi, a cable or a VPN such as
/// Tailscale. The desktop's side is `src-tauri/src/network_sync/`; the steps are in `core/`.
///
/// The iPhone pairs with a computer once, by scanning the QR code the computer shows, and trades it
/// for a Device Key, kept in the Keychain. It only asks: the computer answers. A background loop
/// syncs with each paired computer when TalkMate opens, a moment after a change here, and on a
/// timer while TalkMate is open. A computer that does not answer is tried again later. Audio, API
/// keys and settings stay on this iPhone. Sharing the Clipboard list is opt-in.
@MainActor
final class NetworkSync: ObservableObject {
    /// How a paired computer stands since TalkMate opened.
    enum State: Equatable {
        case waiting, syncing, upToDate, failed
        /// It did not answer.
        case offline
        /// An older computer whose owner turned sync with this iPhone off there.
        case offThere
        /// It removed this iPhone.
        case removed
    }

    @Published private(set) var computers: [SyncedComputer] = []
    @Published private(set) var states: [String: State] = [:]
    /// The kinds this iPhone shares. Only the Clipboard list starts off.
    @Published private(set) var kinds: Set<SyncKind> = SyncKind.defaults
    /// Runs after a sync that changed what is saved here, so the screens reload.
    var onApplied: () async -> Void = {}

    /// How long after a change here TalkMate syncs, to send a quick run of edits as one request.
    private static let changeDelay: TimeInterval = 2
    /// How often an open TalkMate syncs with each computer in case it changed something.
    private static let period: TimeInterval = 5 * 60
    /// How soon to try a computer again that did not answer.
    private static let retryDelay: TimeInterval = 60
    /// How long a computer has to say who it is at one address, before the next is tried.
    private static let helloTimeout: TimeInterval = 3
    private static let requestTimeout: TimeInterval = 60

    private static let computersKey = "networkSync.computers"
    private static let kindsKey = "networkSync.kinds"
    private static let deviceKey = "networkSync.device"

    private var store: TransportStore?
    private var loop: Task<Void, Never>?
    private var changed = false
    private var now = false
    private var sleeper: Task<Void, Never>?
    /// The end of the work that must not overlap: a sync, a pairing and a removal all write the
    /// ledger.
    private var gate: Task<Void, Never>?
    /// The computers whose Sync switch was off when the switch went, still to be forgotten.
    private var switchedOff: [String] = []

    init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.computersKey), let saved = try? SyncedComputer.read(data) {
            (computers, switchedOff) = saved
        }
        if let saved = defaults.stringArray(forKey: Self.kindsKey) {
            kinds = Set(saved.compactMap(SyncKind.init(rawValue:)))
        }
        states = Dictionary(uniqueKeysWithValues: computers.map { ($0.id, State.waiting) })
    }

    /// This iPhone's id, as its computers know it: random, made once.
    private static var device: String {
        if let id = UserDefaults.standard.string(forKey: deviceKey) { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: deviceKey)
        return id
    }

    private static var hello: PeerHello {
        PeerHello(id: device, name: UIDevice.current.name, system: UIDevice.current.model)
    }

    /// Starts the background loop. It idles cheaply with no computer paired.
    func start(store: TransportStore) {
        guard loop == nil else { return }
        self.store = store
        loop = Task { [weak self] in
            await self?.forgetSwitchedOff()
            var next = Date()
            while !Task.isCancelled {
                guard let self else { return }
                if !self.changed, !self.now { await self.sleep(until: next) }
                if self.now { self.now = false; next = Date() }
                if self.changed { self.changed = false; next = min(next, Date().addingTimeInterval(Self.changeDelay)) }
                guard Date() >= next else { continue }
                let reachedAll = await self.exclusive { await self.syncAll() }
                next = Date().addingTimeInterval(reachedAll ? Self.period : Self.retryDelay)
            }
        }
    }

    /// Tells network sync that the user changed a synced item. Cheap, paired or not.
    func localChange() {
        changed = true
        sleeper?.cancel()
    }

    /// Syncs straight away: when TalkMate opens, and from the screen.
    func syncNow() {
        now = true
        sleeper?.cancel()
    }

    private func sleep(until date: Date) async {
        let sleeper = Task { _ = try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow))) }
        self.sleeper = sleeper
        await sleeper.value
    }

    private func exclusive<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
        let previous = gate
        let task = Task { @MainActor in
            await previous?.value
            return await work()
        }
        gate = Task { _ = await task.value }
        return await task.value
    }

    // MARK: Settings

    /// Shares one kind with the paired computers, or stops.
    func setKind(_ kind: SyncKind, on: Bool) {
        if on { kinds.insert(kind) } else { kinds.remove(kind) }
        UserDefaults.standard.set(SyncKind.allCases.filter(kinds.contains).map(\.rawValue), forKey: Self.kindsKey)
        syncNow()
    }

    private func update(_ id: String, _ change: (inout SyncedComputer) -> Void) {
        guard let index = computers.firstIndex(where: { $0.id == id }) else { return }
        change(&computers[index])
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(computers) else { return }
        UserDefaults.standard.set(data, forKey: Self.computersKey)
    }

    // MARK: Pairing

    enum PairFailure: Error {
        /// No address in the code answered.
        case unreachable
        /// The code is wrong, used, or ran out: the computer shows a new one.
        case code
        case failed
    }

    /// Pairs with the computer whose code was scanned, then syncs with it.
    func pair(_ link: SyncPairingLink) async -> Result<SyncedComputer, PairFailure> {
        await exclusive { await self.pairNow(link) }
    }

    private func pairNow(_ link: SyncPairingLink) async -> Result<SyncedComputer, PairFailure> {
        let session = ComputerLink.session(pinning: link.fingerprint)
        let body = PeerRequest.pair(secret: link.code, phone: Self.hello)
        for host in link.hosts {
            guard let url = URL(string: "https://\(host):\(link.port)/peer/v1/pair/link") else { continue }
            var request = URLRequest(url: url, timeoutInterval: Self.helloTimeout * 3)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            // An address that does not answer is not a try of the code: the next one is asked.
            guard let (data, response) = try? await session.data(for: request),
                  let status = (response as? HTTPURLResponse)?.statusCode else { continue }
            if let problem = PeerProblem(status: status, body: data) { return .failure(problem == .code ? .code : .failed) }
            guard let paired = try? JSONDecoder().decode(PeerRequest.Paired.self, from: data),
                  paired.device.id == link.computer, Self.storeKey(paired.key, for: link.computer) else { return .failure(.failed) }
            let computer = SyncedComputer(link).learning(paired.device, answeredAt: host)
            // Paired before: what the ledger knew of it is from that pairing.
            await forgetInLedger(computer.id)
            computers.removeAll { $0.id == computer.id }
            computers.append(computer)
            save()
            states[computer.id] = .waiting
            syncNow()
            return .success(computer)
        }
        return .failure(.unreachable)
    }

    /// Removes a computer here at once, which stops a sync with it, and tells it when it answers.
    func remove(_ id: String) async {
        guard let computer = computers.first(where: { $0.id == id }) else { return }
        // A computer that removed this iPhone has nothing left to be told.
        let key = states[id] == .removed ? nil : Self.key(for: id)
        computers.removeAll { $0.id == id }
        states[id] = nil
        save()
        Self.deleteKey(for: id)
        await exclusive {
            await self.forgetInLedger(id)
            if self.computers.isEmpty { try? await self.store?.clearPeerLedger() }
            if let key { await self.tellRemoved(computer, key: key) }
        }
    }

    private func tellRemoved(_ computer: SyncedComputer, key: String) async {
        guard let (host, session, reached) = await reach(computer),
              var request = Self.request(reached, host: host, path: "/peer/v1/forget", key: key) else { return }
        request.timeoutInterval = Self.helloTimeout * 2
        _ = try? await session.data(for: request)
    }

    /// Forgets the computers that were switched off when the Sync switch went, once. They stay in
    /// the saved data until this is done.
    private func forgetSwitchedOff() async {
        guard !switchedOff.isEmpty else { return }
        await exclusive {
            // Not one that was paired again meanwhile.
            for id in self.switchedOff where !self.isPaired(id) {
                Self.deleteKey(for: id)
                await self.forgetInLedger(id)
            }
            if self.computers.isEmpty { try? await self.store?.clearPeerLedger() }
            self.switchedOff = []
            self.save()
        }
    }

    private func isPaired(_ id: String) -> Bool { computers.contains { $0.id == id } }

    // MARK: Syncing

    /// Syncs with every paired computer. False when one did not answer.
    private func syncAll() async -> Bool {
        guard let store, !computers.isEmpty else { return true }
        do {
            try await PeerSyncEngine.refresh(ledger: store.peerLedger(), id: Self.device, local: store)
        } catch {
            for computer in computers { states[computer.id] = .failed }
            return false
        }
        var reachedAll = true
        for computer in computers where states[computer.id] != .removed {
            let state = await syncWith(computer, store: store)
            // The user can remove it meanwhile.
            guard isPaired(computer.id) else { continue }
            states[computer.id] = state
            if state == .offline { reachedAll = false }
        }
        return reachedAll
    }

    private func syncWith(_ computer: SyncedComputer, store: TransportStore) async -> State {
        guard let key = Self.key(for: computer.id) else { return .removed }
        guard let (host, session, reached) = await reach(computer) else { return .offline }
        guard isPaired(computer.id) else { return .removed }
        states[computer.id] = .syncing
        let kinds = SyncKind.allCases.filter(self.kinds.contains)
        guard let ledger = try? await store.peerLedger() else { return .failed }
        guard let request = Self.request(reached, host: host, path: "/peer/v1/sync", key: key) else { return .offline }
        do {
            let result = try await PeerSyncEngine.run(
                ledger: ledger, computer: computer.id, phone: Self.hello, kinds: kinds, local: store,
                send: { body in
                    guard await self.allows(computer.id, kinds: kinds) else { throw CancellationError() }
                    var request = request
                    request.httpBody = body
                    let (data, response) = try await session.data(for: request)
                    guard await self.allows(computer.id, kinds: kinds) else { throw CancellationError() }
                    if let problem = PeerProblem(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data) { throw problem }
                    return data
                })
            update(computer.id) { kept in
                kept = kept.learning(result.computer, answeredAt: host)
                if result.done { kept.lastSynced = Date() }
            }
            if result.applied { await onApplied() }
            return result.done ? .upToDate : .waiting
        } catch PeerProblem.removed {
            return .removed
        } catch is CancellationError {
            return .waiting
        } catch PeerProblem.offThere {
            return .offThere
        } catch is URLError {
            return .offline
        } catch {
            return .failed
        }
    }

    private func allows(_ id: String, kinds: [SyncKind]) -> Bool {
        isPaired(id) && self.kinds == Set(kinds)
    }

    /// Try saved addresses (including VPNs) first. Bonjour can recover a changed LAN address.
    private func reach(_ computer: SyncedComputer) async -> (String, URLSession, SyncedComputer)? {
        let session = ComputerLink.session(pinning: computer.fingerprint)
        func answers(_ candidate: SyncedComputer, host: String) async -> Bool {
            guard let url = candidate.url("/peer/v1/hello", host: host) else { return false }
            let request = URLRequest(url: url, timeoutInterval: Self.helloTimeout)
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let hello = try? JSONDecoder().decode(PeerHello.self, from: data) else { return false }
            return hello.id == computer.id
        }
        for host in computer.hosts {
            if await answers(computer, host: host) { return (host, session, computer) }
        }
        for (host, port) in await ComputerFinder.find(server: computer.id, service: "_talkmate-sync._tcp") {
            var moved = computer
            moved.port = port
            if await answers(moved, host: host) { return (host, session, moved) }
        }
        return nil
    }

    private static func request(_ computer: SyncedComputer, host: String, path: String, key: String) -> URLRequest? {
        guard let url = computer.url(path, host: host) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue(device, forHTTPHeaderField: "x-talkmate-device")
        return request
    }

    // MARK: The ledger and the keys

    private func forgetInLedger(_ id: String) async {
        guard let store, let ledger = try? await store.peerLedger(),
              let forgotten = PeerSyncEngine.forget(id, in: ledger) else { return }
        try? await store.savePeerLedger(forgotten, forgotten: [])
    }

    private static func keyItem(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.talkmate.app.network-sync",
         kSecAttrAccount as String: id]
    }

    private static func storeKey(_ key: String, for id: String) -> Bool {
        SecItemDelete(keyItem(id) as CFDictionary)
        let attributes = keyItem(id).merging([kSecValueData as String: Data(key.utf8),
                                              kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { first, _ in first }
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }

    private static func key(for id: String) -> String? {
        var result: CFTypeRef?
        let query = keyItem(id).merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { first, _ in first }
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func deleteKey(for id: String) {
        SecItemDelete(keyItem(id) as CFDictionary)
    }
}

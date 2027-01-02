import Foundation
import Security
import SwiftUI
import TalkMateCore
import TalkMateStorage

/// Settings › Devices: Shortcuts, Vocabulary, notes, dictations and clipboard history synced straight
/// with the user's computers, with no account and no cloud, over Wi-Fi, a cable or a VPN such as
/// Tailscale. The desktop's side is `src-tauri/src/network_sync/`; the steps are in `core/`.
///
/// The iPhone pairs with a computer once, by scanning the QR code the computer shows, and trades it
/// for a Device Key, kept in the Keychain. It only asks: the computer answers. A background loop
/// syncs with each paired computer when TalkMate opens, a moment after a change here, and on a
/// timer while TalkMate is open. A computer that does not answer is tried again later. Audio, API
/// keys and settings stay on this iPhone. The keyboard skips notes and dictations.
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

    /// Runs after a sync that changed what is saved here, so the screens reload.
    var onApplied: @MainActor () async -> Void = {}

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

    /// Only the app publishes pairings. The extension never writes this copy or
    /// marks a partial exchange as a successful full sync.
    private struct KeyboardAccess: Codable, Equatable {
        let device: String
        let computers: [SyncedComputer]

        static let key = "networkSync.keyboard"
        static var current: Self? {
            guard let data = KeyboardPreferences.store?.data(forKey: key) else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }
    }

    private let keyboard: KeyboardAccess?
    private var sharesStore = false
    private let device: String

    private init(keyboard: KeyboardAccess) {
        self.keyboard = keyboard
        device = keyboard.device
        computers = keyboard.computers
    }

    init() {
        keyboard = nil
        device = Self.appDevice
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.computersKey), let saved = try? SyncedComputer.read(data) {
            (computers, switchedOff) = saved
        }
        let legacy = defaults.stringArray(forKey: Self.kindsKey).map { Set($0.compactMap(SyncKind.init(rawValue:))) }
        for index in computers.indices where computers[index].choices == nil {
            computers[index].choices = .initial(legacy ?? [.shortcut, .vocabulary, .note, .dictation])
        }
        states = Dictionary(uniqueKeysWithValues: computers.map {
            ($0.id, $0.wasRemoved(in: KeyboardPreferences.store) ? State.removed : .waiting)
        })
    }

    /// This iPhone's id, as its computers know it: random, made once.
    private static var appDevice: String {
        if let id = UserDefaults.standard.string(forKey: deviceKey) { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: deviceKey)
        return id
    }

    private var hello: PeerHello {
        PeerHello(id: device, name: UIDevice.current.name, system: UIDevice.current.model)
    }

    /// Starts the background loop. It idles cheaply with no computer paired.
    func start(store: TransportStore, shared: Bool) {
        guard loop == nil else { return }
        self.store = store
        sharesStore = shared
        if shared {
            for computer in computers { Self.migrateKey(for: computer.id) }
            publishKeyboardAccess()
        } else {
            KeyboardPreferences.store?.removeObject(forKey: KeyboardAccess.key)
        }
        loop = Task { [weak self] in
            await self?.forgetSwitchedOff()
            var next = Date()
            while !Task.isCancelled {
                guard let self else { return }
                if !self.changed, !self.now { await self.sleep(until: next) }
                if self.now { self.now = false; next = Date() }
                if self.changed { self.changed = false; next = min(next, Date().addingTimeInterval(Self.changeDelay)) }
                guard Date() >= next else { continue }
                let delay = await self.exclusive { await self.syncAll() }
                next = Date().addingTimeInterval(delay)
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

    /// iOS is short of memory. The next sync reads everything again.
    func freeMemory() {
        Task { await store?.forgetVersions() }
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

    private func publishKeyboardAccess() {
        guard sharesStore else { return }
        let access = KeyboardAccess(device: device, computers: computers)
        KeyboardPreferences.store?.set(try? JSONEncoder().encode(access), forKey: KeyboardAccess.key)
    }

    static var keyboardSharesClipboard: Bool {
        guard let access = KeyboardAccess.current else { return false }
        let sync = NetworkSync(keyboard: access)
        return access.computers.contains {
            !$0.wasRemoved(in: KeyboardPreferences.store) && sync.choices($0)["clipboard"]?.on == true
        }
    }

    /// One pass on appearance or after a clipboard edit, independent of the app's timer.
    static func syncKeyboard(store: TransportStore, onApplied: @escaping @MainActor () async -> Void) async {
        guard let access = KeyboardAccess.current, !access.computers.isEmpty,
              !Task.isCancelled else { return }
        let sync = NetworkSync(keyboard: access)
        sync.onApplied = onApplied
        for computer in access.computers {
            guard !Task.isCancelled, KeyboardAccess.current == access else { return }
            let state = await sync.syncWith(computer, store: store)
            if state == .removed, sync.usesModels(of: computer), KeyboardAccess.current == access {
                ComputerStore.forget(computer.modelDevice)
            }
        }
    }

    // MARK: Settings

    private static func choiceKey(_ id: String) -> String { "networkSync.choices." + id }

    /// Keyboard updates are kept separately from the app-owned list of pairings.
    /// A stale copy can never re-add a removed computer.
    private func choices(_ computer: SyncedComputer) -> PeerChoices {
        var values = computer.choices ?? .initial(SyncKind.defaults)
        if let data = KeyboardPreferences.store?.data(forKey: Self.choiceKey(computer.id)),
           let newer = try? JSONDecoder().decode(PeerChoices.self, from: data) {
            values.merge(newer) { $0.merged(with: $1) }
        }
        return values
    }

    /// Connections from before unified pairing stay manageable, even when inactive.
    var legacyComputers: [ConnectedComputer] {
        ComputerStore.savedComputers.filter { model in
            !computers.contains { $0.modelDevice == model.device }
        }
    }

    func setLegacyTranscription(_ model: ConnectedComputer, on: Bool) {
        guard legacyComputers.contains(where: { $0.device == model.device }) else { return }
        if on && model.device != ComputerStore.computer?.device {
            deselectOthers(except: nil)
            ComputerStore.select(model)
        }
        guard ComputerStore.computer?.device == model.device else { return }
        KeyboardPreferences.store?.set(on, forKey: ComputerUse.key)
        NotificationCenter.default.post(name: ComputerStore.changed, object: nil)
    }

    func setKind(_ field: String, for id: String, on: Bool) {
        guard states[id] != .removed, let computer = computers.first(where: { $0.id == id }) else { return }
        var values = choices(computer)
        guard values[field] != nil else { return }
        if field == "transcription", !usesModels(of: computer) { return }
        values.change(field, on: on)
        keep(values, for: computer)
        syncNow()
    }

    func usesModels(of computer: SyncedComputer) -> Bool {
        ComputerStore.saved(computer.modelDevice) != nil
    }

    private func keep(_ values: PeerChoices, for computer: SyncedComputer) {
        guard isPaired(computer.id) else { return }
        if sharesStore || keyboard != nil {
            let key = Self.choiceKey(computer.id)
            let previous = KeyboardPreferences.store?.data(forKey: key).flatMap { try? JSONDecoder().decode(PeerChoices.self, from: $0) }
            if previous != values { KeyboardPreferences.store?.set(try? JSONEncoder().encode(values), forKey: key) }
        }
        if keyboard == nil, computers.first(where: { $0.id == computer.id })?.choices != values {
            update(computer.id) { $0.choices = values }
        }
        guard let model = ComputerStore.saved(computer.modelDevice), let on = values["transcription"]?.on else { return }
        if on, model.device != ComputerStore.computer?.device {
            deselectOthers(except: computer.id)
            ComputerStore.select(model)
        }
        if model.device == ComputerStore.computer?.device, on != ComputerStore.inUse {
            KeyboardPreferences.store?.set(on, forKey: ComputerUse.key)
            NotificationCenter.default.post(name: ComputerStore.changed, object: nil)
        }
    }

    private func deselectOthers(except id: String?) {
        for other in computers where other.id != id && other.modelDevice != nil {
            var previous = choices(other)
            if previous["transcription"]?.on == true {
                previous.change("transcription", on: false)
                keep(previous, for: other)
                if keyboard == nil { syncNow() }
            }
        }
    }

    private func update(_ id: String, _ change: (inout SyncedComputer) -> Void) {
        guard let index = computers.firstIndex(where: { $0.id == id }) else { return }
        change(&computers[index])
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(computers) else { return }
        UserDefaults.standard.set(data, forKey: Self.computersKey)
        publishKeyboardAccess()
    }

    // MARK: Pairing

    enum PairFailure: Error {
        /// No address in the code answered.
        case unreachable
        /// The code is wrong, used, or ran out: the computer shows a new one.
        case code
        case failed
        case modelsOnly, syncOnly, multiple
    }

    #if !TALKMATE_KEYBOARD
    static func pastedDigits() -> String {
        let digits = (KeyboardPreferences.clipboard.readString() ?? "").filter { !$0.isWhitespace && $0 != "-" }
        guard digits.count == 6, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return "" }
        return digits
    }
    #endif

    /// A manual code is proved only to a computer currently showing a code.
    /// Never spend a one-use attempt on an arbitrary computer on the LAN.
    func pair(digits: String) async -> Result<SyncedComputer, PairFailure> {
        guard let exchange = PairingDigits(digits) else { return .failure(.code) }
        struct Available: Decodable { let available: Bool }
        struct Started: Decodable, Sendable { let session: String; let spake: String }
        struct Finish: Encodable { let session: String; let confirm: String; let device: PeerHello }
        struct Ticket: Decodable, Sendable { let confirm: String; let link: String }
        var found: [(ComputerFinder.Candidate, URLSession, URL)] = []
        for candidate in await ComputerFinder.pairingCandidates() {
            guard let base = URL(string: "https://\(candidate.host):\(candidate.port)/peer/v1/pair/") else { continue }
            let session = ComputerLink.session(pinning: candidate.fingerprint)
            let request = URLRequest(url: base.appendingPathComponent("available"), timeoutInterval: Self.helloTimeout)
            if let (body, _) = try? await session.data(for: request),
               (try? JSONDecoder().decode(Available.self, from: body))?.available == true {
                found.append((candidate, session, base))
            }
        }
        guard let (candidate, session, base) = found.first else { return .failure(.unreachable) }
        guard found.count == 1 else { return .failure(.multiple) }
        @MainActor func post<T: Decodable & Sendable>(_ path: String, _ body: Data) async throws -> T {
            var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 8)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            let (data, response) = try await session.data(for: request)
            if let problem = PeerProblem(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data) { throw problem }
            return try JSONDecoder().decode(T.self, from: data)
        }
        do {
            let started: Started = try await post("start", JSONEncoder().encode(["spake": exchange.message]))
            guard let proof = exchange.confirm(reply: started.spake, fingerprint: candidate.fingerprint) else { return .failure(.code) }
            let finish = Finish(session: started.session, confirm: proof, device: hello)
            let ticket: Ticket = try await post("redeem", JSONEncoder().encode(finish))
            guard exchange.verified(ticket.confirm), let link = SyncPairingLink(ticket.link),
                  link.fingerprint == candidate.fingerprint else { return .failure(.code) }
            return await pair(link)
        } catch is URLError { return .failure(.unreachable) }
        catch { return .failure(.code) }
    }

    private func existingModel(_ link: SyncPairingLink) async throws -> ConnectedComputer? {
        guard let models = link.models,
              let saved = ComputerStore.savedComputers.first(where: {
                  $0.id == models.server && $0.fingerprint == models.fingerprint
              }) else { return nil }
        // A desktop removal may not have reached this phone yet. Check the
        // saved connection at the addresses on the new code before reusing it.
        let current = ConnectedComputer(id: saved.id, name: saved.name, port: models.port, hosts: models.hosts,
                                        device: saved.device, fingerprint: saved.fingerprint)
        if await ComputerLink.status(of: current) != nil { return current }
        // A refused key was forgotten by status. A timeout must not create a duplicate.
        if ComputerStore.saved(saved.device) != nil, ComputerStore.key(for: saved) != nil {
            throw PairFailure.unreachable
        }
        ComputerStore.forget(saved.device)
        return nil
    }

    /// Pairs with the computer whose code was scanned, then syncs with it.
    func pair(_ link: SyncPairingLink) async -> Result<SyncedComputer, PairFailure> {
        await exclusive {
            guard let models = link.models else { return await self.pairNow(link) }
            // Redeem sync last. This is what closes the desktop's code window.
            // Keep the existing computer and its Use computer preference.
            var model: ConnectedComputer?
            do { model = try await self.existingModel(link) }
            catch { return .failure(.unreachable) }
            let existing = model != nil
            if model == nil {
                let device = UIDevice.current
                if case .success(let paired) = await ComputerLink.shared.pair(models, name: device.name, system: device.model) {
                    model = paired
                }
            }
            let sync = await self.pairNow(link, model: model)
            switch sync {
            case .success where model == nil: return .failure(.syncOnly)
            case .failure where existing: return .failure(.modelsOnly)
            case .failure where model != nil:
                if let model { await ComputerLink.shared.disconnect(model) }
                return sync
            default: return sync
            }
        }
    }

    private func pairNow(_ link: SyncPairingLink, model: ConnectedComputer? = nil) async -> Result<SyncedComputer, PairFailure> {
        let session = ComputerLink.session(pinning: link.fingerprint)
        let previous = computers.first { $0.id == link.computer }
        let removed = states[link.computer] == .removed || previous?.wasRemoved(in: KeyboardPreferences.store) == true
        let fresh = previous?.fingerprint != link.fingerprint || removed
        let body = PeerRequest.pair(secret: link.code, phone: hello, modelDevice: model?.device, fresh: fresh)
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
            var computer = SyncedComputer(link).learning(paired.device, answeredAt: host)
            if fresh || paired.fresh == true {
                KeyboardPreferences.store?.removeObject(forKey: Self.choiceKey(computer.id))
                computer.choices = .initial(SyncKind.defaults)
                computer.modelDevice = model?.device
            } else {
                computer.choices = previous.map(choices) ?? .initial(SyncKind.defaults)
                computer.modelDevice = model?.device ?? previous?.modelDevice
            }
            // A verified model-only connection may predate a separate sync
            // pairing. Preserve its active choice when joining the two, never
            // when restoring a removed pair. A valid model key can be reused
            // in either case without creating another device on the desktop.
            if previous?.modelDevice == nil, !removed,
               previous == nil || !fresh && paired.fresh != true,
               let model, model.device == ComputerStore.active?.device {
                computer.choices?.change("transcription", on: true)
            }
            // Paired before: what the ledger knew of it is from that pairing.
            try? await store?.forgetPeer(computer.id, last: false)
            computers.removeAll { $0.id == computer.id }
            computers.append(computer)
            save()
            states[computer.id] = .waiting
            keep(choices(computer), for: computer)
            syncNow()
            return .success(computer)
        }
        return .failure(.unreachable)
    }

    /// Removes a computer here at once, which stops a sync with it, and tells it when it answers.
    func remove(_ id: String) async {
        guard let computer = computers.first(where: { $0.id == id }) else { return }
        // A computer that removed this iPhone has nothing left to be told.
        let key = states[id] == .removed ? nil : deviceKey(for: id)
        computers.removeAll { $0.id == id }
        states[id] = nil
        save()
        Self.deleteKey(for: id)
        KeyboardPreferences.store?.removeObject(forKey: Self.choiceKey(id))
        await exclusive {
            if let model = ComputerStore.saved(computer.modelDevice) { await ComputerLink.shared.disconnect(model) }
            try? await self.store?.forgetPeer(id, last: self.computers.isEmpty)
            if let key { await self.tellRemoved(computer, key: key) }
        }
    }

    private func tellRemoved(_ computer: SyncedComputer, key: String) async {
        guard let (host, session, reached) = await reach(computer),
              var request = self.request(reached, host: host, path: "/peer/v1/forget", key: key) else { return }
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
                try? await self.store?.forgetPeer(id, last: self.computers.isEmpty)
            }
            self.switchedOff = []
            self.save()
        }
    }

    private func isPaired(_ id: String) -> Bool { computers.contains { $0.id == id } }

    // MARK: Syncing

    /// A competing keyboard pass needs a short retry, not an offline backoff.
    private func syncAll() async -> TimeInterval {
        guard let store, !computers.isEmpty else { return Self.period }
        do {
            try await store.beginPeerSync()
            try await PeerSyncEngine.refresh(ledger: store.peerLedger(), id: device, local: store)
        } catch is CancellationError {
            return Self.changeDelay
        } catch {
            for computer in computers { states[computer.id] = .failed }
            return Self.retryDelay
        }
        var delay = Self.period
        for computer in computers where states[computer.id] != .removed {
            let state = await syncWith(computer, store: store)
            // The user can remove it meanwhile.
            guard isPaired(computer.id) else { continue }
            states[computer.id] = state
            if state == .removed && usesModels(of: computer) { ComputerStore.forget(computer.modelDevice) }
            if state == .waiting { delay = Self.changeDelay }
            if state == .offline { delay = min(delay, Self.retryDelay) }
        }
        // A list no computer takes any more is not kept in memory.
        let taking = computers.filter { states[$0.id] != .removed }
        await store.forgetVersions(except: Set(taking.flatMap { choices($0).sharedKinds }))
        return delay
    }

    /// While the detail page is open, fetch just the switches from the last
    /// working address. The ordinary sync handles discovery and retries.
    func refreshChoices(for id: String) async {
        guard states[id] == .upToDate, let computer = computers.first(where: { $0.id == id }),
              let host = computer.hosts.first, let key = deviceKey(for: id) else { return }
        let session = ComputerLink.session(pinning: computer.fingerprint)
        let before = choices(computer)
        do {
            let after = try await exchangeChoices(computer, host: host, session: session, key: key)
            if after != before { syncNow() }
        } catch PeerProblem.removed {
            computer.recordRemoval(in: KeyboardPreferences.store)
            states[id] = .removed
            if usesModels(of: computer) { ComputerStore.forget(computer.modelDevice) }
        } catch { /* The ordinary sync retries. */ }
    }

    private func exchangeChoices(_ computer: SyncedComputer, host: String, session: URLSession, key: String) async throws -> PeerChoices {
        guard var request = self.request(computer, host: host, path: "/peer/v1/settings", key: key) else { throw URLError(.badURL) }
        request.timeoutInterval = 5
        request.httpBody = try JSONEncoder().encode(choices(computer))
        let (data, response) = try await session.data(for: request)
        guard !Task.isCancelled, let current = computers.first(where: { $0.id == computer.id }),
              current.fingerprint == computer.fingerprint, deviceKey(for: computer.id) == key,
              keyboard == nil || KeyboardAccess.current == keyboard else { throw CancellationError() }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return choices(current) }
        if let problem = PeerProblem(status: status, body: data) { throw problem }
        let remote = try JSONDecoder().decode(PeerChoices.self, from: data)
        let merged = choices(current).merging(remote) { $0.merged(with: $1) }
        keep(merged, for: current)
        return merged
    }

    private func syncWith(_ computer: SyncedComputer, store: TransportStore) async -> State {
        if computer.wasRemoved(in: KeyboardPreferences.store) { return .removed }
        if keyboard == nil { keep(choices(computer), for: computer) }
        guard let key = deviceKey(for: computer.id) else { return .failed }
        guard let (host, session, reached) = await reach(computer) else { return .offline }
        guard isPaired(computer.id) else { return .removed }
        states[computer.id] = .syncing
        guard let request = self.request(reached, host: host, path: "/peer/v1/sync", key: key) else { return .offline }
        do {
            let preferences = try await exchangeChoices(reached, host: host, session: session, key: key)
            let kinds = keyboard == nil ? preferences.sharedKinds : preferences.keyboardKinds
            if keyboard != nil, kinds.isEmpty { return .waiting }
            // Check remote preferences even if both lists were off locally.
            // Only claim the ledger once this peer has answered and there is work.
            try Task.checkCancellation()
            try await store.beginPeerSync()
            var ledger = try await store.peerLedger()
            if ledger.isEmpty { ledger = PeerSyncEngine.newLedger(device: device) }
            let result = try await PeerSyncEngine.run(
                ledger: ledger, computer: computer.id, phone: hello, kinds: kinds, local: store,
                send: { body in
                    try await store.checkPeerSync()
                    guard await self.allows(computer.id, kinds: kinds) else { throw CancellationError() }
                    var request = request
                    request.httpBody = body
                    let (data, response) = try await session.data(for: request)
                    try await store.checkPeerSync()
                    guard await self.allows(computer.id, kinds: kinds) else { throw CancellationError() }
                    if let problem = PeerProblem(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data) { throw problem }
                    return data
                })
            if result.applied { await onApplied() }
            if keyboard == nil, result.done, var ack = self.request(reached, host: host, path: "/peer/v1/received", key: key) {
                ack.timeoutInterval = Self.helloTimeout
                _ = try? await session.data(for: ack)
            }
            if keyboard == nil {
                update(computer.id) { kept in
                    kept = kept.learning(result.computer, answeredAt: host)
                    if result.done { kept.lastSynced = Date() }
                }
            }
            return result.done ? .upToDate : .waiting
        } catch PeerProblem.removed {
            guard deviceKey(for: computer.id) == key else { return .waiting }
            computer.recordRemoval(in: KeyboardPreferences.store)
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
        guard !Task.isCancelled, let computer = computers.first(where: { $0.id == id }),
              !computer.wasRemoved(in: KeyboardPreferences.store) else { return false }
        let preferences = choices(computer)
        let allowed = keyboard == nil ? preferences.sharedKinds : preferences.keyboardKinds
        guard allowed == kinds else { return false }
        if let keyboard { return KeyboardAccess.current == keyboard }
        return true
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
            guard !Task.isCancelled else { return nil }
            if await answers(computer, host: host) { return (host, session, computer) }
        }
        guard !Task.isCancelled else { return nil }
        for (host, port) in await ComputerFinder.find(server: computer.id, service: "_talkmate-sync._tcp") {
            var moved = computer
            moved.port = port
            if await answers(moved, host: host) { return (host, session, moved) }
        }
        return nil
    }

    private func request(_ computer: SyncedComputer, host: String, path: String, key: String) -> URLRequest? {
        guard let url = computer.url(path, host: host) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: keyboard == nil ? Self.requestTimeout : 5)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue(device, forHTTPHeaderField: "x-talkmate-device")
        request.setValue(keyboard == nil ? "1" : "keyboard", forHTTPHeaderField: "x-talkmate-receipt")
        return request
    }

    // MARK: The ledger and the keys

    private static func keyItem(_ id: String, legacy: Bool = false) -> [String: Any] {
        var item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: "com.talkmate.app.network-sync",
                                   kSecAttrAccount as String: id]
        if !legacy, let group = SharedContainer.identifier {
            item[kSecAttrAccessGroup as String] = group
            item[kSecAttrService as String] = "com.talkmate.app.shared-network-sync"
        }
        return item
    }

    /// Keep an existing pairing on upgrade. Delete the original only once the
    /// shared copy can be read, and never overwrite a newer shared key.
    private static func migrateKey(for id: String) {
        guard SharedContainer.identifier != nil, let old = key(for: id, legacy: true) else { return }
        if key(for: id) == nil { _ = storeKey(old, for: id) }
        if key(for: id) != nil { SecItemDelete(keyItem(id, legacy: true) as CFDictionary) }
    }

    private static func storeKey(_ key: String, for id: String) -> Bool {
        let value = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(keyItem(id) as CFDictionary, value as CFDictionary)
        if status != errSecItemNotFound { return status == errSecSuccess }
        let attributes = keyItem(id).merging([kSecValueData as String: Data(key.utf8),
                                              kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { first, _ in first }
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }

    private func deviceKey(for id: String) -> String? {
        if let key = Self.key(for: id) { return key }
        return keyboard == nil ? Self.key(for: id, legacy: true) : nil
    }

    private static func key(for id: String, legacy: Bool = false) -> String? {
        var result: CFTypeRef?
        let query = keyItem(id, legacy: legacy).merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { first, _ in first }
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func deleteKey(for id: String) {
        SecItemDelete(keyItem(id) as CFDictionary)
        SecItemDelete(keyItem(id, legacy: true) as CFDictionary)
    }
}

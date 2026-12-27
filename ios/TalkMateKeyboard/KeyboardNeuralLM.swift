// Keyboard-extension Core ML runner for the whole-line typing model, adapted from Hex
// (github.com/anomalyco/hex, ios/HEXShared/FullKeyboard/NeuralLM/KeyboardNeuralLM.swift),
// MIT License, Copyright (c) 2026 Christopher Langton.
import Accelerate
import CoreML
import Darwin
import Foundation
import TalkMateCore

/// Loads and runs the compiled whole-line typing model (`HexTypingLM-38M-v1-fp16`) inside the
/// keyboard extension on a single serial queue, using ANE-only memory budgeting, 7-day crash
/// lockout, 300-second post-warning cooldown, and dictation yield/resume coordination.
final class KeyboardNeuralLM: TypingLMScoring, @unchecked Sendable {
    static let shared = KeyboardNeuralLM()

    enum Status: Equatable, Sendable {
        case unloaded
        case loading
        case ready
        case yielded
        case unavailable(Reason)
    }

    enum Reason: String, Equatable, Sendable {
        case notInstalled
        case shortOfMemory
        case memoryWarning
        case notOnNeuralEngine
        case loadFailed
        case loadInterrupted
    }

    struct Memory: Sendable {
        var footprint: Int
        var available: Int
        var neural: Int

        static func current() -> Memory {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            let available = Int(os_proc_available_memory())
            guard result == KERN_SUCCESS else { return Memory(footprint: 0, available: available, neural: 0) }
            return Memory(
                footprint: Int(info.phys_footprint),
                available: available,
                neural: Int(info.ledger_tag_neural_nofootprint + info.ledger_tag_neural_nofootprint_compressed)
            )
        }
    }

    static let window = 32
    static let stripWords = TypingLMSnapshot.defaultTopWordLimit
    static let loadedKey = "typingLM.loaded"

    private let queue = DispatchQueue(label: "talkmate.keyboard.neuralLM", qos: .userInitiated)
    private let lock = NSLock()
    private var state = Status.unloaded
    /// Counts predictions asked for, so an answer nobody waits for any more is dropped.
    private var generation: UInt64 = 0
    /// Counts loads and unloads apart from predictions: clearing those leaves a load under way alone.
    private var loadGeneration: UInt64 = 0
    private var cached: TypingLMSnapshot?
    private var boundaryObserver: (@Sendable (String) -> Void)?
    private var pendingKey: String?
    private var wantedKey: String?
    private var memoryWarnedAt: Date?
    /// Owned exclusively by `queue`.
    private var runtime: Runtime?

    private let locate: @Sendable () -> TypingLMModelStore.Installed?
    private let memory: @Sendable () -> Memory
    private let sharedDefaults: UserDefaults?
    private let localDefaults: UserDefaults
    private let requiresNeuralEngine: Bool
    private let now: @Sendable () -> Date

    init(
        locate: @escaping @Sendable () -> TypingLMModelStore.Installed? = {
            TypingLMModelStore.installed(in: SharedModels.typingLMDirectory)
        },
        memory: @escaping @Sendable () -> Memory = { Memory.current() },
        sharedDefaults: UserDefaults? = KeyboardPreferences.store,
        localDefaults: UserDefaults = .standard,
        requiresNeuralEngine: Bool = KeyboardNeuralLM.deviceHasNeuralEngine,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.locate = locate
        self.memory = memory
        self.sharedDefaults = sharedDefaults
        self.localDefaults = localDefaults
        self.requiresNeuralEngine = requiresNeuralEngine
        self.now = now
    }

    var status: Status { lock.withLock { state } }

    static var deviceHasNeuralEngine: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        true
        #endif
    }

    func setBoundaryObserver(_ observer: (@Sendable (String) -> Void)?) {
        lock.withLock { boundaryObserver = observer }
    }

    // MARK: - Lifecycle

    func warmUp(memoryWarned: Bool = false) {
        let nowDate = now()
        let loadTicket: UInt64? = lock.withLock {
            guard !memoryWarned,
                  !TypingLMBudget.isInCooldown(warnedAt: memoryWarnedAt, now: nowDate),
                  startsLoad(from: state) else { return nil }
            loadGeneration &+= 1
            state = .loading
            return loadGeneration
        }
        guard let loadTicket else { return }
        queue.async { [self] in load(memoryWarned: memoryWarned, ticket: loadTicket) }
    }

    /// Unloads immediately on a memory warning and starts the 300-second reload cooldown.
    func handleMemoryWarning() {
        lock.withLock {
            generation &+= 1
            loadGeneration &+= 1
            cached = nil
            pendingKey = nil
            wantedKey = nil
            memoryWarnedAt = now()
            state = .unavailable(.memoryWarning)
        }
        queue.async { [self] in runtime = nil }
    }

    /// Unloads before dictation starts on extensions whose memory limit is below 160 MiB.
    func yieldForDictation() {
        let measured = memory()
        guard TypingLMBudget.yieldsForDictation(footprint: measured.footprint, available: measured.available) else { return }
        let yielded: Bool = lock.withLock {
            guard state == .ready || state == .loading else { return false }
            generation &+= 1
            loadGeneration &+= 1
            cached = nil
            pendingKey = nil
            state = .yielded
            return true
        }
        guard yielded else { return }
        queue.async { [self] in runtime = nil }
    }

    /// Resumes loading after dictation ends if the model previously yielded.
    func resumeAfterDictation(memoryWarned: Bool = false) {
        let resumes: Bool = lock.withLock {
            guard state == .yielded else { return false }
            state = .unloaded
            return true
        }
        if resumes { warmUp(memoryWarned: memoryWarned) }
    }

    func unload() {
        lock.withLock {
            generation &+= 1
            loadGeneration &+= 1
            cached = nil
            pendingKey = nil
            wantedKey = nil
            state = .unloaded
        }
        queue.async { [self] in runtime = nil }
    }

    /// Lets go of a model the user removed in the app, which stays in memory otherwise. The device is
    /// asked only when there may be one.
    func unloadIfRemoved() {
        switch status {
        case .unloaded, .unavailable: return
        case .loading, .ready, .yielded: if locate() == nil { unload() }
        }
    }

    // MARK: - TypingLMScoring

    func prefetchBoundary(leftContext: String) {
        let key = TypingLMContext.key(leftContext)
        let ticket: UInt64? = lock.withLock {
            guard !key.isEmpty else {
                generation &+= 1
                cached = nil
                pendingKey = nil
                wantedKey = nil
                return nil
            }
            wantedKey = key
            guard state == .ready, cached?.contextKey != key, pendingKey != key else { return nil }
            generation &+= 1
            pendingKey = key
            return generation
        }
        guard let ticket else { return }
        queue.async { [self] in prefetch(key, ticket: ticket) }
    }

    func snapshot(leftContext: String) -> TypingLMSnapshot? {
        guard let cached = lock.withLock({ cached }) else { return nil }
        let key = TypingLMContext.key(leftContext)
        return !key.isEmpty && cached.contextKey == key ? cached : nil
    }

    func clearPrefetch() {
        lock.withLock {
            generation &+= 1
            cached = nil
            pendingKey = nil
            wantedKey = nil
        }
    }

    // MARK: - Loading (serial queue)

    private func startsLoad(from state: Status) -> Bool {
        switch state {
        case .unloaded: true
        case .unavailable(let reason): reason == .notInstalled || reason == .shortOfMemory || reason == .memoryWarning
        case .loading, .ready, .yielded: false
        }
    }

    private func load(memoryWarned: Bool, ticket: UInt64) {
        guard lock.withLock({ state == .loading && loadGeneration == ticket }) else { return }
        func giveUp(_ reason: Reason) {
            lock.withLock {
                if state == .loading && loadGeneration == ticket { state = .unavailable(reason) }
            }
        }
        let started = now()
        if memoryWarned || TypingLMBudget.isInCooldown(warnedAt: lock.withLock({ memoryWarnedAt }), now: started) {
            return giveUp(.memoryWarning)
        }
        guard let installed = locate() else { return giveUp(.notInstalled) }
        let name = installed.model.lastPathComponent
        if TypingLMBudget.isLoadInterrupted(
            marker: sharedDefaults?.string(forKey: KeyboardPreferences.wholeLineTypingLoadingKey),
            modelName: name,
            now: started
        ) {
            return giveUp(.loadInterrupted)
        }
        let before = memory()
        let firstLoad = !hasLoadedBefore(name)
        guard TypingLMBudget.allowsLoad(
            footprint: before.footprint,
            available: before.available,
            firstLoad: firstLoad,
            quantization: installed.quantization
        ) else {
            return giveUp(.shortOfMemory)
        }
        guard lock.withLock({ state == .loading && loadGeneration == ticket }) else { return }

        sharedDefaults?.set(
            TypingLMBudget.makeLoadMarker(modelName: name, at: started),
            forKey: KeyboardPreferences.wholeLineTypingLoadingKey
        )
        defer { sharedDefaults?.removeObject(forKey: KeyboardPreferences.wholeLineTypingLoadingKey) }

        do {
            guard let tokenizer = TypingLMTokenizer.load(installed.tokenizer) else { throw LoadError.tokenizer }
            let configuration = MLModelConfiguration()
            // Never `.all`: GPU weights count against the keyboard extension's memory limit.
            configuration.computeUnits = .cpuAndNeuralEngine
            let model = try MLModel(contentsOf: installed.model, configuration: configuration)
            let loaded = try Runtime(model: model, tokenizer: tokenizer)
            _ = try loaded.rows(for: [tokenizer.bos ?? tokenizer.pad])
            let after = memory()
            var onEngine = !requiresNeuralEngine || after.neural - before.neural >= TypingLMBudget.neuralEngineEvidence
            if !onEngine { onEngine = Self.plansNeuralEngine(installed.model) }
            guard onEngine else { return giveUp(.notOnNeuralEngine) }
            guard TypingLMBudget.allowsStaying(available: after.available) else { return giveUp(.shortOfMemory) }
            localDefaults.set(name, forKey: Self.loadedKey)

            // The prediction is claimed as the model becomes ready, so a newer one always replaces it.
            let claimed: (key: String?, ticket: UInt64)? = lock.withLock {
                guard state == .loading && loadGeneration == ticket else { return nil }
                state = .ready
                generation &+= 1
                pendingKey = wantedKey
                return (wantedKey, generation)
            }
            guard let claimed else { return }
            runtime = loaded
            if let key = claimed.key { prefetch(key, ticket: claimed.ticket) }
        } catch {
            giveUp(.loadFailed)
        }
    }

    private enum LoadError: Error {
        case tokenizer
        case contract
    }

    private func hasLoadedBefore(_ name: String) -> Bool {
        guard localDefaults.string(forKey: Self.loadedKey) == name else { return false }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        var folders = [caches.appendingPathComponent("com.apple.e5rt.e5bundlecache", isDirectory: true)]
        if let bundle = Bundle.main.bundleIdentifier {
            folders.append(
                caches.appendingPathComponent(bundle, isDirectory: true)
                    .appendingPathComponent("com.apple.e5rt.e5bundlecache", isDirectory: true)
            )
        }
        return folders.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func plansNeuralEngine(_ url: URL) -> Bool {
        let share = LockedValue(0.0)
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            share.set(await neuralEngineShare(url))
            done.signal()
        }
        done.wait()
        return share.get() >= TypingLMBudget.neuralEngineShare
    }

    private static func neuralEngineShare(_ url: URL) async -> Double {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        guard let plan = try? await MLComputePlan.load(contentsOf: url, configuration: configuration),
              case .program(let program) = plan.modelStructure else { return 0 }
        var neural = 0.0
        var total = 0.0
        func walk(_ block: MLModelStructure.Program.Block) {
            for operation in block.operations {
                let weight = plan.estimatedCost(of: operation)?.weight ?? 0
                total += weight
                if case .neuralEngine = plan.deviceUsage(for: operation)?.preferred { neural += weight }
                operation.blocks.forEach(walk)
            }
        }
        program.functions.values.forEach { walk($0.block) }
        return total > 0 ? neural / total : 0
    }

    // MARK: - Predictions (serial queue)

    private func prefetch(_ key: String, ticket: UInt64) {
        guard lock.withLock({ generation == ticket }), let runtime else { return }
        let started = DispatchTime.now().uptimeNanoseconds
        let snapshot = try? runtime.nextWordOdds(after: key)
        let elapsedMS = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        var ready: String?
        lock.withLock {
            guard generation == ticket else { return }
            pendingKey = nil
            guard let snapshot else { return }
            cached = TypingLMSnapshot(
                contextKey: snapshot.contextKey,
                prefetchMS: elapsedMS,
                topWords: snapshot.allTopWords,
                logProbs: snapshot.logProbs
            ) { word, rarity in
                snapshot.logProb(of: word, rarity: rarity)
            }
            ready = snapshot.contextKey
        }
        if let ready, let observer = lock.withLock({ boundaryObserver }) { observer(ready) }
    }

    private struct Runtime {
        let model: MLModel
        let tokenizer: TypingLMTokenizer

        init(model: MLModel, tokenizer: TypingLMTokenizer) throws {
            let inputs = model.modelDescription.inputDescriptionsByName
            let window = NSNumber(value: KeyboardNeuralLM.window)
            guard inputs["input_ids"]?.multiArrayConstraint?.shape == [1, window],
                  inputs["attention_mask"]?.multiArrayConstraint?.shape == [1, window],
                  model.modelDescription.outputDescriptionsByName["logits"] != nil else { throw LoadError.contract }
            self.model = model
            self.tokenizer = tokenizer
        }

        func rows(for ids: [Int32]) throws -> MLMultiArray {
            let window = KeyboardNeuralLM.window
            let shape = [1, NSNumber(value: window)]
            let input = try MLMultiArray(shape: shape, dataType: .int32)
            let mask = try MLMultiArray(shape: shape, dataType: .int32)
            for i in 0..<window {
                input[i] = NSNumber(value: i < ids.count ? ids[i] : tokenizer.pad)
                mask[i] = i < ids.count ? 1 : 0
            }
            let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "input_ids": MLFeatureValue(multiArray: input),
                "attention_mask": MLFeatureValue(multiArray: mask),
            ]))
            guard let logits = output.featureValue(for: "logits")?.multiArrayValue, logits.shape.count == 3,
                  logits.shape[1].intValue == window, logits.shape[2].intValue == tokenizer.vocabSize else {
                throw LoadError.contract
            }
            return logits
        }

        private func context(_ key: String, room: Int) -> [Int32] {
            var ids = tokenizer.encode(key)
            if ids.count > room { ids.removeFirst(ids.count - room) }
            return ids
        }

        func nextWordOdds(after key: String) throws -> TypingLMSnapshot? {
            let head = tokenizer.bos.map { [$0] } ?? []
            let ids = head + context(key, room: KeyboardNeuralLM.window - head.count)
            guard !ids.isEmpty, var row = KeyboardNeuralLM.row(try rows(for: ids), at: ids.count - 1) else { return nil }
            KeyboardNeuralLM.logSoftmax(&row)
            let odds = row.map { Float16($0) }
            return TypingLMSnapshot(
                contextKey: key,
                logProbs: odds,
                tokenizer: tokenizer,
                topWordLimit: KeyboardNeuralLM.stripWords
            )
        }
    }

    // MARK: - Logit arithmetic

    static func row(_ logits: MLMultiArray, at position: Int, batch: Int = 0) -> [Float]? {
        guard logits.shape.count == 3, batch >= 0, batch < logits.shape[0].intValue,
              position >= 0, position < logits.shape[1].intValue else { return nil }
        let count = logits.shape[2].intValue
        let offset = batch * logits.strides[0].intValue + position * logits.strides[1].intValue
        let step = logits.strides[2].intValue
        let last = offset + (count - 1) * step
        var out = [Float](repeating: 0, count: count)
        let type = logits.dataType
        let read: Bool = logits.withUnsafeBytes { raw in
            switch type {
            case .float16:
                let values = raw.bindMemory(to: Float16.self)
                guard last < values.count else { return false }
                for i in 0..<count { out[i] = Float(values[offset + i * step]) }
            case .float32:
                let values = raw.bindMemory(to: Float.self)
                guard last < values.count else { return false }
                for i in 0..<count { out[i] = values[offset + i * step] }
            default:
                return false
            }
            return true
        }
        return read ? out : nil
    }

    static func logSoftmax(_ row: inout [Float]) {
        guard !row.isEmpty else { return }
        let count = vDSP_Length(row.count)
        var exponentials = [Float](repeating: 0, count: row.count)
        row.withUnsafeMutableBufferPointer { values in
            guard let base = values.baseAddress else { return }
            var peak: Float = 0
            vDSP_maxv(base, 1, &peak, count)
            var shift = -peak
            vDSP_vsadd(base, 1, &shift, base, 1, count)
            var length = Int32(values.count)
            vvexpf(&exponentials, base, &length)
            var sum: Float = 0
            vDSP_sve(exponentials, 1, &sum, count)
            var offset = -log(max(sum, .leastNormalMagnitude))
            vDSP_vsadd(base, 1, &offset, base, 1, count)
        }
    }
}

private final class LockedValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func set(_ next: Value) { lock.withLock { value = next } }
    func get() -> Value { lock.withLock { value } }
}

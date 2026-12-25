import Foundation
import os
import TalkMateCore
import llama

enum CleanerError: Error { case modelUnavailable, tooLargeForKeyboard, context, tokenization, decode, tooLong, timedOut }

/// llama.cpp is confined to this actor. CPU-only evaluation is required in the background.
///
/// Latency, following the desktop's model preparation: `prepare` loads the model and evaluates the
/// prompt up to the transcript while the user is still speaking, so cleanup after Stop starts warm
/// and evaluates only the transcript. Generation then verifies tokens drafted from the transcript in
/// batches instead of decoding one token at a time (see `Session.complete`). The model stays loaded
/// until `unload`, which the coordinator calls once TalkMate is left with no session on, and under
/// memory pressure.
actor TextCleaner {
    private var imported: ImportedModel?
    private var loaded: (path: String, model: OpaquePointer)?
    /// Whether llama.cpp holds a model, or is loading one, readable without waiting for the actor.
    private let holding = OSAllocatedUnfairLock(initialState: false)
    /// The prompt prefix evaluated by `prepare` (see `CleanupPrompt.prefix`) and the cache state it left,
    /// which cleanup restores instead of evaluating that part of the prompt again.
    private var prefix: Prefix?
    /// When the model last ran. After a pause iOS may have dropped it from memory, so preparing runs
    /// the prompt again to read it back while the person speaks.
    private var lastUse: ContinuousClock.Instant?

    fileprivate struct Prefix {
        let style: CleanupStyle
        let tokens: [llama_token]
        let state: [UInt8]
    }

    /// Tokens per llama.cpp batch and ubatch; prompts longer than this are evaluated in several.
    /// Kept at 16 so Qwen3's 151k-token compute scratch stays ~9.4 MiB instead of ~77 MiB at 128,
    /// while still holding a full 9-token speculative draft batch (`draftBatch`) without slowing
    /// generation.
    fileprivate static let batchSize = 16
    /// KV cache allocation step in tokens, matching llama.cpp's Flash Attention cell padding so
    /// short dictations allocate 256 tokens (~15 MiB for S1-mini in Q8_0) instead of a fixed 2048.
    fileprivate static let contextStep = 256
    /// Each generation step decodes the model's latest choice together with tokens drafted from the
    /// text being cleaned, filling its batch up to a multiple of this size. On the CPU the cost of a
    /// step grows with its batch; the desktop measured 8 drafted tokens per step as best there.
    fileprivate static let draftBatch = 9

    /// Loads `model` and evaluates the prompt up to the transcript for `style`, ahead of the
    /// transcript. Cancellation aborts the load. Its deadline starts earlier than any cleanup that
    /// waits for it, so it never extends cleanup's 30 seconds.
    func prepare(modelURL: URL, model: CleanupModel, style: CleanupStyle) async throws {
        let cancellation = InferenceCancellation(deadline: Self.deadline)
        try await withTaskCancellationHandler {
            _ = try self.model(at: modelURL, warmingFor: (model, style), cancellation: cancellation)
        } onCancel: { cancellation.cancel() }
    }

    /// Releases the model, such as once TalkMate is left.
    func unload() {
        if let loaded { llama_model_free(loaded.model) }
        imported = nil
        loaded = nil
        holding.withLock { $0 = false }
        prefix = nil
        lastUse = nil
    }

    /// Whether a model takes memory now: loaded, or loading. A failed load or preparation leaves
    /// none; a cleanup that failed or ran out of time keeps its model.
    nonisolated var holdsModel: Bool { holding.withLock { $0 } }

    /// Cleans `raw`, continuing the document from the cursor when `context` is given. The deadline
    /// starts before waiting for the actor, so time spent behind an in-flight preparation counts
    /// toward cleanup's 30 seconds.
    nonisolated func clean(_ raw: String, settings: DictationSettings, context: CleanupContext?,
                           modelURL: URL) async throws -> (String, CleanupOutcome) {
        let cancellation = InferenceCancellation(deadline: Self.deadline)
        return try await withTaskCancellationHandler {
            try await run(raw, settings: settings, context: context, modelURL: modelURL, cancellation: cancellation)
        } onCancel: { cancellation.cancel() }
    }

    /// Cleans `raw` with a model `runner` runs outside llama.cpp, such as on the keyboard's GPU
    /// page. Core still builds every prompt and applies every rule, and each turn is read with the
    /// stop rules of the llama.cpp loop (`CleanupTurnReader`), so the text is what this model gives
    /// natively. The pipeline runs on a thread of its own that waits for each turn, so neither
    /// this actor nor the main thread ever waits on it. A turn whose reply might not fit the
    /// runner's context throws `CleanerError.tooLong`, and one that does not add up
    /// `CleanerError.decode`: the caller then cleans natively. Cleanup's 30 seconds hold as above.
    nonisolated func clean(_ raw: String, settings: DictationSettings, context: CleanupContext?,
                           runner: any CleanupTurnRunner) async throws -> (String, CleanupOutcome) {
        let cancellation = InferenceCancellation(deadline: Self.deadline)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.turnQueue.async {
                    continuation.resume(with: Result {
                        try CleanupPipeline.clean(raw, settings: settings, context: context) { prompt, draftSource, replySource, finished in
                            let reply = try Self.wait(for: cancellation) { try await runner.tokenCount(replySource + CleanupPrompt.endMarker) }
                            let replyLimit = CleanupPipeline.replyTokenLimit(reply)
                            let turn = try Self.wait(for: cancellation) {
                                try await runner.complete(prompt: prompt, draftSource: draftSource, replyLimit: replyLimit)
                            }
                            // The page's context is smaller than the model's trained one, which
                            // native counts from: only a turn with room for its whole reply there
                            // ends as native's would.
                            guard turn.remaining > replyLimit else { throw CleanerError.tooLong }
                            guard let done = CleanupTurnReader.replay(pieces: turn.pieces, endedByModel: turn.endedByModel,
                                                                      replyLimit: replyLimit, remaining: turn.remaining,
                                                                      finished: finished) else { throw CleanerError.decode }
                            return done
                        }
                    })
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    private static let turnQueue = DispatchQueue(label: "talkmate.cleanup.turns", qos: .userInitiated)

    /// Runs `work` and waits for it on this thread, giving up once cleanup is cancelled or out of time.
    private static func wait<T: Sendable>(for cancellation: InferenceCancellation,
                                          _ work: @escaping @Sendable () async throws -> T) throws -> T {
        try cancellation.check()
        let answer = Answer<T>()
        let task = Task {
            do { answer.set(.success(try await work())) } catch { answer.set(.failure(error)) }
        }
        while true {
            if let result = answer.wait(milliseconds: 50) { return try result.get() }
            if cancellation.shouldAbort {
                task.cancel()
                try cancellation.check()
            }
        }
    }

    private static let deadline = Duration.seconds(30)

    /// The prepared model, or a newly loaded one, warmed for a style. Warming only helps ahead of
    /// time; a model loaded for an immediate cleanup would spend that time anyway.
    private func model(at url: URL, warmingFor warming: (model: CleanupModel, style: CleanupStyle)? = nil,
                       cancellation: InferenceCancellation) throws -> OpaquePointer {
        var receipt: ImportedModel?
        if url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "imports" {
            let folder = url.deletingLastPathComponent()
            let info = try JSONDecoder().decode(ImportedModel.self, from: Data(contentsOf: folder.appendingPathComponent("model.json")))
            guard info.id == folder.lastPathComponent, info.prefix != nil, info.suffix != nil else { throw CleanerError.modelUnavailable }
            receipt = info
        }
        if let loaded, loaded.path == url.path {
            if receipt != imported { prefix = nil; imported = receipt }
            // The model stays loaded for a whole session, during which the style can change.
            let idle = lastUse.map { $0.duration(to: .now) >= .seconds(30) } ?? true
            if let warming, prefix?.style != warming.style || idle {
                try warm(loaded.model, for: warming.model, style: warming.style, cancellation: cancellation)
            }
            lastUse = .now
            return loaded.model
        }
        unload()
        try cancellation.check()
        imported = receipt
        _ = Self.backend
        var parameters = llama_model_default_params()
        parameters.n_gpu_layers = 0
        // Keep weights in clean file-backed mmap pages instead of repacking them into anonymous CPU
        // heap (`CPU_REPACK`), which otherwise counts against the keyboard extension's memory limit.
        parameters.use_extra_bufts = false
        parameters.progress_callback_user_data = Unmanaged.passUnretained(cancellation).toOpaque()
        parameters.progress_callback = { _, pointer in
            guard let pointer else { return true }
            return !Unmanaged<InferenceCancellation>.fromOpaque(pointer).takeUnretainedValue().shouldAbort
        }
        holding.withLock { $0 = true }
        guard let model = llama_model_load_from_file(url.path, parameters) else {
            holding.withLock { $0 = false }
            try cancellation.check()
            throw CleanerError.modelUnavailable
        }
        if let warming {
            do { try warm(model, for: warming.model, style: warming.style, cancellation: cancellation) }
            catch { llama_model_free(model); holding.withLock { $0 = false }; throw error }
        }
        loaded = (url.path, model)
        lastUse = .now
        return model
    }

    /// Validate the model and its chat template without allocating its weights.
    static func inspect(_ file: URL, instructions: String) throws -> (String, String) {
        _ = backend
        var params = llama_model_default_params()
        params.no_alloc = true
        params.n_gpu_layers = 0
        guard let model = llama_model_load_from_file(file.path, params) else { throw CleanerError.modelUnavailable }
        defer { llama_model_free(model) }
        guard ImportedModel.fitsCleanupArchitecture(layers: llama_model_n_layer(model),
              width: llama_model_n_embd(model), vocabulary: llama_vocab_n_tokens(llama_model_get_vocab(model))) else {
            throw CleanerError.tooLargeForKeyboard
        }
        guard let template = llama_model_chat_template(model, nil),
              instructions.utf8.count <= 8192, !instructions.contains("\0") else { throw CleanerError.modelUnavailable }
        let marker = UUID().uuidString
        var output = [CChar](repeating: 0, count: 65536)
        let count = "user".withCString { user in "system".withCString { system in
            instructions.withCString { instruction in marker.withCString { text in
                var messages = [llama_chat_message(role: user, content: text)]
                if !instructions.isEmpty { messages.insert(llama_chat_message(role: system, content: instruction), at: 0) }
                return llama_chat_apply_template(template, messages, messages.count, true, &output, 65536)
            } }
        } }
        guard count > 0, count < output.count else { throw CleanerError.modelUnavailable }
        let parts = String(decoding: output.prefix(Int(count)).map { UInt8(bitPattern: $0) }, as: UTF8.self).components(separatedBy: marker)
        guard parts.count == 2 else { throw CleanerError.modelUnavailable }
        var start = parts[0], end = parts[1]
        let vocab = llama_model_get_vocab(model)
        var arch = [CChar](repeating: 0, count: 128)
        let size = llama_model_meta_val_str(model, "general.architecture", &arch, 128)
        guard size > 0, size < arch.count else { throw CleanerError.modelUnavailable }
        let family = String(decoding: arch.prefix(Int(size)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if llama_vocab_get_add_bos(vocab) || family == "lfm2", llama_vocab_bos(vocab) >= 0,
           let token = llama_vocab_get_text(vocab, llama_vocab_bos(vocab)) {
            let bos = String(cString: token)
            if !start.hasPrefix(bos) { start = bos + start }
        }
        let format = String(cString: template)
        if !end.contains("</think>") {
            if end.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("<think>") {
                end += "\n</think>\n\n"
            } else if ["qwen3", "qwen3moe", "qwen35", "qwen35moe", "smollm3"].contains(family)
                        || (format.contains("enable_thinking") && format.contains("<think>")) {
                end += "<think>\n\n</think>\n\n"
            }
        }
        return (start, end)
    }

    /// Cleanup runs on the CPU, so no Metal device is created. Creating one compiles llama.cpp's
    /// embedded shaders on first use, the delay the desktop removed by precompiling them.
    private static let backend: Void = {
        setenv("GGML_METAL_DEVICES", "0", 0)
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
    }()

    /// Evaluates the prompt up to the transcript, which every cleanup in `style` starts with, and
    /// keeps the cache state it leaves for cleanup to restore. Then primes single-token generation
    /// and frees the temporary context. No user text is involved.
    private func warm(_ model: OpaquePointer, for checkpoint: CleanupModel, style: CleanupStyle,
                      cancellation: InferenceCancellation) throws {
        let vocab = llama_model_get_vocab(model)
        let tokens = try Self.tokenize(imported?.prefix ?? CleanupPrompt.prefix(style: style, model: checkpoint), vocab: vocab)
        let train = Int(llama_model_n_ctx_train(model))
        let config = Self.contextParameters(capacity: Self.contextCapacity(for: tokens.count + 1, limit: train),
                                            cancellation: cancellation)
        guard let context = llama_init_from_model(model, config) else { throw CleanerError.context }
        defer { llama_free(context) }
        guard let sampler = llama_sampler_init_greedy() else { throw CleanerError.context }
        defer { llama_sampler_free(sampler) }
        var batch = llama_batch_init(Int32(Self.batchSize), 0, 1)
        defer { llama_batch_free(batch) }
        for start in stride(from: 0, to: tokens.count, by: Self.batchSize) {
            let chunk = tokens[start..<min(start + Self.batchSize, tokens.count)]
            try Self.decode(chunk, at: start, logitsFrom: chunk.count - 1, batch: &batch, context: context, cancellation: cancellation)
        }
        var state = [UInt8](repeating: 0, count: llama_state_seq_get_size(context, 0))
        let saved = llama_state_seq_get_data(context, &state, state.count, 0) == state.count
        let token = llama_sampler_sample(sampler, context, -1)
        try Self.decode([token][...], at: tokens.count, logitsFrom: 0, batch: &batch, context: context, cancellation: cancellation)
        prefix = saved ? .init(style: style, tokens: tokens, state: state) : nil
    }

    fileprivate static func tokenize(_ prompt: String, vocab: OpaquePointer?) throws -> [llama_token] {
        let bytes = prompt.utf8.count
        guard bytes < Int(Int32.max) else { throw CleanerError.tooLong }
        let needed = llama_tokenize(vocab, prompt, Int32(bytes), nil, 0, false, true)
        guard needed < 0 else { throw CleanerError.tokenization }
        var tokens = [llama_token](repeating: 0, count: Int(-needed))
        let count = llama_tokenize(vocab, prompt, Int32(bytes), &tokens, Int32(tokens.count), false, true)
        guard count > 0 else { throw CleanerError.tokenization }
        return tokens
    }

    /// Rounds `needed` up to `contextStep` (at least `batchSize`), clamped to the model's trained limit.
    fileprivate static func contextCapacity(for needed: Int, limit: Int) -> Int {
        let floor = max(needed, batchSize)
        let padded = ((floor + contextStep - 1) / contextStep) * contextStep
        return min(limit, padded)
    }

    fileprivate static func contextParameters(capacity: Int, cancellation: InferenceCancellation) -> llama_context_params {
        var config = llama_context_default_params()
        config.n_ctx = UInt32(max(capacity, batchSize))
        config.n_batch = UInt32(batchSize)
        config.n_ubatch = UInt32(batchSize)
        // Logits for a drafted batch: its last pending token and every draft, never more than
        // `draftBatch` (see `Session.decodeAndVerify`). llama.cpp aborts the app on a batch past it.
        config.n_outputs_max = UInt32(draftBatch)
        // Rollback snapshots for hybrid recurrent models (Emberon-2 / LFM2): lets `llama_memory_seq_rm`
        // rewind rejected drafts in O(1) (~0.7 MiB) instead of re-decoding the whole prompt. Zero cost
        // on pure transformer models (S1-mini).
        config.n_rs_seq = UInt32(draftBatch)
        // Q8_0 KV cache with Flash Attention halves KV memory (~60 KiB/token vs ~112 KiB/token on
        // S1-mini) with negligible output difference versus F16.
        config.type_k = GGML_TYPE_Q8_0
        config.type_v = GGML_TYPE_Q8_0
        config.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        config.n_threads = Int32(max(2, min(8, ProcessInfo.processInfo.processorCount / 2)))
        config.n_threads_batch = config.n_threads
        config.offload_kqv = false
        config.op_offload = false
        config.abort_callback_data = Unmanaged.passUnretained(cancellation).toOpaque()
        config.abort_callback = { pointer in
            guard let pointer else { return true }
            return Unmanaged<InferenceCancellation>.fromOpaque(pointer).takeUnretainedValue().shouldAbort
        }
        return config
    }

    /// Decodes `ids` starting at `position`, requesting logits from offset `logitsFrom` on.
    fileprivate static func decode(_ ids: ArraySlice<llama_token>, at position: Int, logitsFrom: Int,
                                   batch: inout llama_batch, context: OpaquePointer?,
                                   cancellation: InferenceCancellation) throws {
        try cancellation.check()
        batch.n_tokens = Int32(ids.count)
        for (offset, token) in ids.enumerated() {
            batch.token[offset] = token
            batch.pos[offset] = Int32(position + offset)
            batch.n_seq_id[offset] = 1
            batch.seq_id[offset]![0] = 0
            batch.logits[offset] = offset >= logitsFrom ? 1 : 0
        }
        let status = llama_decode(context, batch)
        try cancellation.check()
        guard status == 0 else { throw CleanerError.decode }
    }

    private func run(_ raw: String, settings: DictationSettings, context: CleanupContext?, modelURL: URL,
                     cancellation: InferenceCancellation) throws -> (String, CleanupOutcome) {
        try cancellation.check()
        let model = try model(at: modelURL, cancellation: cancellation)
        try cancellation.check()
        let vocab = llama_model_get_vocab(model)
        // One context serves every pass, so each decodes only where its prompt differs from the last.
        var session: Session?
        return try CleanupPipeline.clean(raw, settings: settings, context: context, template: imported) { prompt, draftSource, replySource, finished in
            let tokens = try Self.tokenize(prompt, vocab: vocab)
            // The source ends where the model's turn will, so a finished copy also drafts the end marker.
            let source = try Self.tokenize(draftSource + CleanupPrompt.endMarker, vocab: vocab)
            let train = Int(llama_model_n_ctx_train(model))
            // Oversized input falls back whole, before allocating anything for it.
            guard tokens.count <= train else { return .contextLimit }
            if session == nil {
                // Sized for this turn in 256-token steps: short sentences allocate 256 tokens rather
                // than a fixed 2048, keeping Q8_0 KV memory within the iPhone keyboard's limit, while
                // still avoiding mid-turn reallocations for the expected output plus a quarter headroom.
                let expected = tokens.count + source.count + source.count / 4
                session = try Session(model: model, capacity: Self.contextCapacity(for: expected, limit: train),
                                      prefix: prefix, cancellation: cancellation)
            }
            let reply = try Self.tokenize(replySource + CleanupPrompt.endMarker, vocab: vocab).count
            return try session!.complete(tokens, source: source, replyLimit: CleanupPipeline.replyTokenLimit(reply),
                                         finished: finished)
        }
    }
}

/// One cleanup's llama.cpp context. `cached` mirrors the tokens its cache holds, so each decode
/// adds only what is missing and a rejected draft can be evicted again.
private final class Session {
    private let model: OpaquePointer
    private let vocab: OpaquePointer?
    private let train: Int
    private var config: llama_context_params
    private var context: OpaquePointer?
    private var batch: llama_batch
    private let sampler: UnsafeMutablePointer<llama_sampler>
    private let cancellation: InferenceCancellation
    private var cached: [llama_token] = []

    init(model: OpaquePointer, capacity: Int, prefix: TextCleaner.Prefix?, cancellation: InferenceCancellation) throws {
        self.model = model
        vocab = llama_model_get_vocab(model)
        train = Int(llama_model_n_ctx_train(model))
        self.cancellation = cancellation
        config = TextCleaner.contextParameters(capacity: capacity, cancellation: cancellation)
        guard let context = llama_init_from_model(model, config) else { throw CleanerError.context }
        guard let sampler = llama_sampler_init_greedy() else { llama_free(context); throw CleanerError.context }
        self.context = context
        self.sampler = sampler
        batch = llama_batch_init(Int32(TextCleaner.batchSize), 0, 1)
        // Restore the prepared prompt prefix instead of evaluating it again.
        if let prefix, prefix.tokens.count < capacity,
           llama_state_seq_set_data(context, prefix.state, prefix.state.count, 0) > 0 {
            cached = prefix.tokens
        } else {
            llama_memory_clear(llama_get_memory(context), true)
        }
    }

    deinit {
        llama_batch_free(batch)
        llama_sampler_free(sampler)
        if let context { llama_free(context) }
    }

    private var capacity: Int { Int(llama_n_ctx(context)) }

    /// Generates the model's turn after `prompt`. `finished` sees the text generated so far and ends
    /// the turn early once the caller has everything it needs.
    ///
    /// A cleaned transcript mostly copies `source`, the text being cleaned, so each decode drafts
    /// the tokens that follow the output there and lets the model verify them in the same batch
    /// (prompt-lookup decoding). Greedy verification keeps the longest prefix the model agrees with:
    /// the text it would generate one token at a time, in a fraction of the decodes. A reply that
    /// reaches `replyLimit` tokens has run on.
    func complete(_ prompt: [llama_token], source: [llama_token], replyLimit: Int,
                  finished: (String) -> Bool) throws -> CleanupCompletion {
        guard prompt.count <= train else { return .contextLimit }
        let remaining = train - prompt.count
        let limit = min(remaining, replyLimit)
        var drafter = CleanupDrafter(source: source, prompt: prompt)
        let reused = reuseCommonPrefix(prompt)
        try ensureCapacity(min(train, prompt.count + source.count + source.count / 4))
        // Tokens the model has chosen but the loop has not taken yet. Only the last of them is
        // missing from the cache.
        var chosen = try decodeAndVerify(Array(prompt[reused...]), drafter: &drafter)
        var reader = CleanupTurnReader()
        // A full cache can still predict a stop without another decode.
        for _ in 0...limit {
            try cancellation.check()
            if chosen.isEmpty { chosen = try decodeAndVerify([drafter.last], drafter: &drafter) }
            let token = chosen.removeFirst()
            if llama_vocab_is_eog(vocab, token) { return reader.ended }
            drafter.observe(token)
            if let done = reader.take(try piece(token), finished: finished) { return done }
        }
        return CleanupTurnReader.ranOut(replyLimit: replyLimit, remaining: remaining)
    }

    /// Decodes `pending`, the tokens missing from the cache, together with a draft of what follows
    /// them, and returns the drafted tokens the model agrees with plus its own next choice. The cache
    /// keeps `pending` and the accepted draft; the returned last token is not in it yet.
    private func decodeAndVerify(_ pending: [llama_token], drafter: inout CleanupDrafter) throws -> [llama_token] {
        let decoded = cached.count + pending.count
        let size = TextCleaner.draftBatch
        // The draft rides in the batch holding the last pending token, filling it to a multiple of
        // `draftBatch`, and never grows the cache for tokens that may be rejected.
        let lastBatch = (pending.count - 1) % TextCleaner.batchSize + 1
        let room = min((size - lastBatch % size) % size, TextCleaner.batchSize - lastBatch,
                       max(0, min(max(capacity, decoded), train) - decoded))
        let draft = drafter.propose(room)
        try ensureCapacity(decoded + draft.count)
        try decode(pending + draft, logitsFrom: pending.count - 1)
        var chosen: [llama_token] = []
        repeat {
            chosen.append(llama_sampler_sample(sampler, context, Int32(lastBatch - 1 + chosen.count)))
        } while chosen.count <= draft.count && draft[chosen.count - 1] == chosen.last
        let accepted = chosen.count - 1
        drafter.accepted(accepted)
        try truncate(to: decoded + accepted)
        return chosen
    }

    /// Decodes `tokens` after the cached ones, requesting logits from index `logitsFrom` on.
    private func decode(_ tokens: [llama_token], logitsFrom: Int) throws {
        for start in stride(from: 0, to: tokens.count, by: TextCleaner.batchSize) {
            let chunk = tokens[start..<min(start + TextCleaner.batchSize, tokens.count)]
            try TextCleaner.decode(chunk, at: cached.count, logitsFrom: logitsFrom - start, batch: &batch,
                                   context: context, cancellation: cancellation)
            cached += chunk
        }
    }

    /// Evicts everything after the longest prefix of `tokens` the cache already holds, and returns
    /// how many tokens stay cached. Sampling needs logits from the coming decode, so the final token
    /// is never reused from the cache.
    private func reuseCommonPrefix(_ tokens: [llama_token]) -> Int {
        let common = min(zip(cached, tokens).prefix { $0 == $1 }.count, tokens.count - 1)
        if common < cached.count, !evict(from: common) { return 0 }
        return common
    }

    /// Keeps only the first `length` cached tokens, decoding them again if the cache cannot evict
    /// part of itself.
    private func truncate(to length: Int) throws {
        guard length < cached.count else { return }
        let kept = Array(cached[..<length])
        if !evict(from: length) { try decode(kept, logitsFrom: kept.count - 1) }
    }

    /// Drops the cached tokens from `position` on. A cache that cannot evict part of itself is
    /// cleared instead, and false is returned.
    private func evict(from position: Int) -> Bool {
        let memory = llama_get_memory(context)
        if llama_memory_seq_rm(memory, 0, Int32(position), -1) {
            cached.removeSubrange(position...)
            return true
        }
        llama_memory_clear(memory, true)
        cached = []
        return false
    }

    /// Grows the cache when needed, up to the model's capacity. The old cache is released first so
    /// a long dictation never holds two, then the cached tokens are decoded into the new one.
    private func ensureCapacity(_ required: Int) throws {
        let current = capacity
        guard required > current else { return }
        guard required <= train else { throw CleanerError.tooLong }
        try cancellation.check()
        let kept = cached
        llama_free(context)
        context = nil
        cached = []
        config.n_ctx = UInt32(TextCleaner.contextCapacity(for: required, limit: train))
        guard let grown = llama_init_from_model(model, config) else { throw CleanerError.context }
        context = grown
        try decode(kept, logitsFrom: kept.count - 1)
    }

    private func piece(_ token: llama_token) throws -> [UInt8] {
        var piece = [CChar](repeating: 0, count: 256)
        var length = llama_token_to_piece(vocab, token, &piece, Int32(piece.count), 0, true)
        if length < 0 {
            piece = [CChar](repeating: 0, count: Int(-length))
            length = llama_token_to_piece(vocab, token, &piece, Int32(piece.count), 0, true)
        }
        guard length >= 0 else { throw CleanerError.decode }
        return piece.prefix(Int(length)).map { UInt8(bitPattern: $0) }
    }
}

/// A cleanup model run outside llama.cpp, one turn at a time, such as on the keyboard's GPU page.
protocol CleanupTurnRunner: Sendable {
    /// How many tokens the model makes of `text`.
    func tokenCount(_ text: String) async throws -> Int
    /// The model's turn after `prompt`, run as `Session.complete` runs it, drafting from `draftSource`.
    func complete(prompt: String, draftSource: String, replyLimit: Int) async throws -> CleanupTurnOutput
}

/// One turn of a cleanup model run outside llama.cpp: the bytes of each token it took that does
/// not end generation, whether an end-of-generation token came after them, and the room its
/// context had left after the prompt (see `CleanupTurnReader.replay`).
struct CleanupTurnOutput: Sendable {
    let pieces: [[UInt8]]
    let endedByModel: Bool
    let remaining: Int
}

/// The answer to work another thread waits for.
private final class Answer<T: Sendable>: @unchecked Sendable {
    private let condition = NSCondition()
    private var result: Result<T, Error>?

    func set(_ result: Result<T, Error>) {
        condition.lock()
        self.result = result
        condition.signal()
        condition.unlock()
    }

    /// The answer, or nil if it did not come within `milliseconds`.
    func wait(milliseconds: Int) -> Result<T, Error>? {
        condition.lock()
        defer { condition.unlock() }
        if result == nil { _ = condition.wait(until: Date().addingTimeInterval(Double(milliseconds) / 1000)) }
        return result
    }
}

private final class InferenceCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let deadline: ContinuousClock.Instant?
    init(deadline: Duration?) { self.deadline = deadline.map { ContinuousClock.now.advanced(by: $0) } }
    var expired: Bool { deadline.map { ContinuousClock.now >= $0 } ?? false }
    var shouldAbort: Bool { lock.withLock { cancelled } || expired }
    func cancel() { lock.withLock { cancelled = true } }
    func check() throws {
        try Task.checkCancellation()
        if lock.withLock({ cancelled }) { throw CancellationError() }
        if expired { throw CleanerError.timedOut }
    }
}

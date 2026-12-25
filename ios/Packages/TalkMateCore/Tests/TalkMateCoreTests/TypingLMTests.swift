import CoreGraphics
import Foundation
import Testing
@testable import TalkMateCore

@Suite("TypingLM")
struct TypingLMTests {
    // MARK: - Synthetic Tokenizer Fixture

    private static func gpt2ByteScalar(_ byte: UInt8) -> String {
        let b = Int(byte)
        if (0x21...0x7E).contains(b) || (0xA1...0xAC).contains(b) || (0xAE...0xFF).contains(b) {
            return String(UnicodeScalar(b)!)
        }
        var next = 256
        for i in 0..<256 {
            if !((0x21...0x7E).contains(i) || (0xA1...0xAC).contains(i) || (0xAE...0xFF).contains(i)) {
                if i == b { return String(UnicodeScalar(next)!) }
                next += 1
            }
        }
        return ""
    }

    /// Builds a valid Hugging Face BPE `tokenizer.json` with all 256 GPT-2 byte tokens, special
    /// tokens, and a small merge vocabulary including whole words ("the", "plan", "play", "ro").
    private static func makeSyntheticTokenizerJSON() throws -> Data {
        var vocab: [String: Int] = [
            "<|begin_of_text|>": 0,
            "<|end_of_text|>": 1,
            "<|pad|>": 2,
        ]
        var nextID = 3
        for byte in 0..<256 {
            vocab[gpt2ByteScalar(UInt8(byte))] = nextID
            nextID += 1
        }
        let sp = gpt2ByteScalar(0x20) // U+0120 ("Ġ")
        let merges: [[String]] = [
            [sp, "t"],
            ["\(sp)t", "h"],
            ["\(sp)th", "e"],      // " the" (early merge -> low pieceCost)
            [sp, "r"],
            ["\(sp)r", "o"],       // " ro" (early merge -> low pieceCost; subword prefix)
            [sp, "p"],
            ["\(sp)p", "l"],
            ["\(sp)pl", "a"],
            ["\(sp)pla", "n"],     // " plan"
            ["\(sp)pla", "y"],     // " play"
            [sp, "c"],
            ["\(sp)c", "a"],
            ["\(sp)ca", "t"],      // " cat"
            ["c", "a"],
            ["ca", "t"],           // "cat"
        ]
        for pair in merges {
            vocab[pair[0] + pair[1]] = nextID
            nextID += 1
        }
        let root: [String: Any] = [
            "normalizer": ["type": "NFC"],
            "pre_tokenizer": [
                "type": "Sequence",
                "pretokenizers": [
                    [
                        "type": "Split",
                        "behavior": "Isolated",
                        "invert": false,
                        "pattern": ["Regex": TypingLMTokenizer.pattern],
                    ],
                    [
                        "type": "ByteLevel",
                        "add_prefix_space": false,
                        "use_regex": false,
                    ],
                ],
            ],
            "added_tokens": [
                ["id": 0, "content": "<|begin_of_text|>"],
                ["id": 1, "content": "<|end_of_text|>"],
                ["id": 2, "content": "<|pad|>"],
            ],
            "model": [
                "type": "BPE",
                "vocab": vocab,
                "merges": merges,
            ],
        ]
        return try JSONSerialization.data(withJSONObject: root)
    }

    private static func qwertyKeys() -> TypingDecoder.Keys {
        let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        let offsets: [CGFloat] = [0, 18, 54]
        var centres: [Character: CGPoint] = [:]
        for (rowIdx, row) in rows.enumerated() {
            for (colIdx, ch) in row.enumerated() {
                centres[ch] = CGPoint(x: offsets[rowIdx] + CGFloat(colIdx) * 36 + 18, y: CGFloat(rowIdx) * 54 + 27)
            }
        }
        return TypingDecoder.Keys(centres: centres, pitch: CGSize(width: 36, height: 54), bottomRowY: 135)
    }

    // MARK: - TypingLMTokenizer

    @Test func compilesMapsAndEncodesSyntheticTokenizer() throws {
        let json = try Self.makeSyntheticTokenizerJSON()
        let table = try TypingLMTokenizer.compile(tokenizerJSON: json)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TypingLMTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent(TypingLMModelStore.tokenizerTableName)
        try table.write(to: fileURL)

        let tokenizer = try #require(TypingLMTokenizer(url: fileURL))
        #expect(tokenizer.bos == 0)
        #expect(tokenizer.eos == 1)
        #expect(tokenizer.pad == 2)

        // Single-token lookups for merged words vs multi-token fallback for unmerged words.
        let theID = try #require(tokenizer.singleTokenID(for: "the"))
        let planID = try #require(tokenizer.singleTokenID(for: "plan"))
        let playID = try #require(tokenizer.singleTokenID(for: "play"))
        #expect(tokenizer.text(of: theID) == " the")
        #expect(tokenizer.text(of: planID) == " plan")
        #expect(tokenizer.singleTokenID(for: "unmerged") == nil)
        #expect(tokenizer.encode(word: "unmerged").count > 1)

        // Full sentence encoding uses merged tokens and NFC normalization.
        let encoded = tokenizer.encode("cat the plan")
        #expect(encoded.contains(theID))
        #expect(encoded.contains(planID))
        #expect(encoded.count == 3)

        // Earlier merges have strictly lower pieceCost than later merges.
        #expect(tokenizer.pieceCost(id: theID) < tokenizer.pieceCost(id: playID))
    }

    @Test func rejectsUnsupportedTokenizerSchema() throws {
        let badJSON = try JSONSerialization.data(withJSONObject: [
            "normalizer": ["type": "NFKC"],
            "pre_tokenizer": ["type": "Sequence", "pretokenizers": []],
            "model": ["type": "BPE", "vocab": [:], "merges": []],
        ])
        #expect(throws: TypingLMTokenizer.TableError.unsupported("normalizer")) {
            _ = try TypingLMTokenizer.compile(tokenizerJSON: badJSON)
        }
    }

    // MARK: - TypingLMContext

    @Test func contextNormalizesQuotesWindowsTo160CharsAndExcludesWord0() {
        // Excludes word0 (empty field, spaces only, or fresh newline).
        #expect(TypingLMContext.key("") == "")
        #expect(TypingLMContext.key("   ") == "")
        #expect(TypingLMContext.key("First line\n") == "")
        #expect(TypingLMContext.key("First line\n   ") == "")

        // Normalizes curly apostrophes and quotes to ASCII.
        let normalized = TypingLMContext.key("She said \u{201C}it\u{2019}s \u{2018}fine\u{2019}\u{201D} ")
        #expect(normalized == "She said \"it's 'fine'\"")

        // Keeps only the current line and windows to <= 160 chars aligned on a word boundary.
        let longLine = (1...40).map { "word\($0)" }.joined(separator: " ")
        let windowed = TypingLMContext.key("Earlier paragraph\n" + longLine)
        #expect(windowed.count <= TypingLMContext.maxCharacters)
        #expect(!windowed.hasPrefix(" "))
        #expect(windowed.hasSuffix("word40"))
        #expect(!windowed.contains("Earlier"))
    }

    // MARK: - Hardware Gate & Memory Budget

    @Test func hardwareGateAndMemoryBudgetEnforceThresholds() {
        // 4 GB iPhone rejected; 6 GB iPhone (~5.5 GB reported) accepted.
        #expect(!TypingLMHardwareGate.isSupported(physicalMemory: 4_000_000_000))
        #expect(!TypingLMHardwareGate.isSupported(physicalMemory: 4_999_999_999))
        #expect(TypingLMHardwareGate.isSupported(physicalMemory: 5_000_000_000))
        #expect(TypingLMHardwareGate.isSupported(physicalMemory: 5_800_000_000))

        let mb = TypingLMBudget.megabyte
        #expect(TypingLMBudget.requiredLimit == 131 * mb)
        #expect(TypingLMBudget.loadHeadroom == 48 * mb)
        #expect(TypingLMBudget.loadedHeadroom == 24 * mb)
        #expect(TypingLMBudget.yieldsBelowLimit == 160 * mb)
        #expect(TypingLMBudget.reloadAfterWarning == 300)
        #expect(TypingLMBudget.interruptedFor == 7 * 24 * 60 * 60)

        // Limit below 131 MiB is rejected even with 50 MiB available.
        #expect(!TypingLMBudget.allowsLoad(footprint: 60 * mb, available: 60 * mb, firstLoad: false, quantization: "fp16"))
        // 131 MiB total with 48 MiB available is allowed for fp16 (both first and warm load).
        #expect(TypingLMBudget.allowsLoad(footprint: 83 * mb, available: 48 * mb, firstLoad: false, quantization: "fp16"))
        #expect(TypingLMBudget.allowsLoad(footprint: 83 * mb, available: 48 * mb, firstLoad: true, quantization: "fp16"))
        // Below 48 MiB headroom is rejected.
        #expect(!TypingLMBudget.allowsLoad(footprint: 90 * mb, available: 47 * mb, firstLoad: false, quantization: "fp16"))
        // int8_pc first load needs 132 + 8 = 140 MiB, rejected on 6 GB iPhone.
        #expect(!TypingLMBudget.allowsLoad(footprint: 40 * mb, available: 100 * mb, firstLoad: true, quantization: "int8_pc"))

        // Staying headroom >= 24 MiB.
        #expect(TypingLMBudget.allowsStaying(available: 24 * mb))
        #expect(!TypingLMBudget.allowsStaying(available: 23 * mb))
        // Unlimited simulator (available == 0) always allowed.
        #expect(TypingLMBudget.allowsLoad(footprint: 0, available: 0, firstLoad: true, quantization: nil))
        #expect(TypingLMBudget.allowsStaying(available: 0))

        // Dictation yield below 160 MiB total limit, keep loaded at >= 160 MiB.
        #expect(TypingLMBudget.yieldsForDictation(footprint: 80 * mb, available: 51 * mb))
        #expect(!TypingLMBudget.yieldsForDictation(footprint: 80 * mb, available: 80 * mb))

        // 300 s cooldown after memory warning.
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        #expect(TypingLMBudget.isInCooldown(warnedAt: t0, now: t0.addingTimeInterval(299)))
        #expect(!TypingLMBudget.isInCooldown(warnedAt: t0, now: t0.addingTimeInterval(300)))

        // 7-day crash guard lockout.
        let modelName = TypingLMModelStore.release.compiledName
        let marker = TypingLMBudget.makeLoadMarker(modelName: modelName, at: t0)
        #expect(TypingLMBudget.isLoadInterrupted(marker: marker, modelName: modelName, now: t0.addingTimeInterval(6 * 86_400)))
        #expect(!TypingLMBudget.isLoadInterrupted(marker: marker, modelName: modelName, now: t0.addingTimeInterval(7 * 86_400 + 1)))
        #expect(!TypingLMBudget.isLoadInterrupted(marker: marker, modelName: "Other.mlmodelc", now: t0.addingTimeInterval(10)))
    }

    // MARK: - TypingLMBlend & TypingDecoder+NeuralLM

    @Test func neuralSnapshotReranksSpatialAutocorrectHonorsMarginsRarityAndOwnWords() throws {
        let model = try #require(TypingModel.english)
        let keys = Self.qwertyKeys()

        // Blend formula check: 0.35 * hextm + 0.65 * min(18, max(0, -logProb)).
        #expect(abs(TypingLMBlend.cost(hextm: 10.0, logProb: -2.0) - (0.35 * 10.0 + 0.65 * 2.0)) < 1e-9)
        #expect(abs(TypingLMBlend.cost(hextm: 10.0, logProb: -40.0) - (0.35 * 10.0 + 0.65 * 18.0)) < 1e-9)

        // Tap between 'f' and 'g' in "food"/"good" — slightly closer to 'f' ("food"), both valid words.
        let f = try #require(keys.centres["f"])
        let g = try #require(keys.centres["g"])
        let o = try #require(keys.centres["o"])
        let d = try #require(keys.centres["d"])
        let betweenFG = CGPoint(x: f.x + (g.x - f.x) * 0.45, y: f.y)
        let taps = [betweenFG, o, o, d]

        // Strong neural preference for "good" (>= 3.0 nats over "food") flips replacement to "good".
        let preferGood = TypingLMSnapshot(contextKey: "that sounds really") { word, _ in
            switch word.lowercased() {
            case "good": -0.3
            case "food": -14.0
            default: nil
            }
        }
        var decoder = TypingDecoder(model: model, neural: preferGood)
        let decisionGood = try #require(
            decoder.decide(taps: taps, typed: "food", previous: "really", literalIsValid: true, keys: keys)
        )
        #expect(decisionGood.replacement == "good")

        // When neural margin is below TypingLMBlend.validMargin (3.0 nats), replacement is blocked.
        let narrowMargin = TypingLMSnapshot(contextKey: "that sounds really") { word, _ in
            switch word.lowercased() {
            case "good": -5.0
            case "food": -6.5 // only 1.5 nats difference (< 3.0)
            default: nil
            }
        }
        decoder.neural = narrowMargin
        let decisionNarrow = try #require(
            decoder.decide(taps: taps, typed: "food", previous: "really", literalIsValid: true, keys: keys)
        )
        #expect(decisionNarrow.replacement == nil)

        // ownWords protection: when typed word is in userWords, neuralFrame is nil and never overrides it.
        decoder.neural = preferGood
        decoder.userWords = TypingDecoder.UserWords(["food"], model: model)
        let decisionOwn = try #require(
            decoder.decide(taps: taps, typed: "food", previous: "really", literalIsValid: true, keys: keys)
        )
        #expect(decisionOwn.replacement == nil)
    }

    @Test func rarityGuardBlocksSubwordTokenOddsAndNextWordsFilterBlocked() throws {
        let json = try Self.makeSyntheticTokenizerJSON()
        let tokenizer = try #require(TypingLMTokenizer(table: try TypingLMTokenizer.compile(tokenizerJSON: json)))
        let roID = try #require(tokenizer.singleTokenID(for: "ro"))
        let theID = try #require(tokenizer.singleTokenID(for: "the"))

        var odds = [Float16](repeating: Float16(-20.0), count: tokenizer.vocabSize)
        odds[Int(roID)] = Float16(-0.5)
        odds[Int(theID)] = Float16(-1.0)
        let snapshot = TypingLMSnapshot(contextKey: "we should", logProbs: odds, tokenizer: tokenizer)

        // "the" is a common word (low rarity) -> single-token logProb returned.
        #expect(snapshot.logProb(of: "the", rarity: 1.0) != nil)
        // "ro" has a low pieceCost, so a rare word (rarity - pieceCost > 1.8) is guarded out.
        let roPiece = tokenizer.pieceCost(id: roID)
        #expect(snapshot.logProb(of: "ro", rarity: roPiece + TypingLMBlend.wholeWordSlack + 1.0) == nil)

        // Next-word predictions filter unknown/blocked words and deduplicate case variants.
        let model = try #require(TypingModel.english)
        let nextSnap = TypingLMSnapshot(
            contextKey: "we should",
            topWords: [
                .init(text: "The", logProb: -0.2),
                .init(text: "the", logProb: -0.3),
                .init(text: "zzqxy", logProb: -0.4),
                .init(text: "go", logProb: -0.5),
            ]
        ) { word, _ in
            ["the": -0.2, "go": -0.5][word.lowercased()]
        }
        let offered = model.neuralNextWords(from: nextSnap, allowing: { $0.lowercased() != "the" }, limit: 3)
        #expect(offered == ["go"])

        // Prefix completions up to 12 chars with neural snapshot rerank contenders.
        let base = model.completions(of: "univers", after: nil, allowing: { _ in true }, neural: TypingLMSnapshot(contextKey: "I") { _, _ in nil })
        #expect(base.count >= 2)
        let favorite = base[1]
        let prefixSnap = TypingLMSnapshot(contextKey: "I", topWords: [.init(text: favorite, logProb: -0.1)]) { word, _ in
            word.lowercased() == favorite.lowercased() ? -0.1 : -15.0
        }
        let reranked = model.completions(of: "univers", after: nil, allowing: { _ in true }, neural: prefixSnap)
        #expect(reranked.first == favorite)
        // Without neural snapshot, prefixes > 6 chars return empty.
        #expect(model.completions(of: "univers", after: nil, allowing: { _ in true }, neural: nil).isEmpty)
    }

    // MARK: - SwipeNeuralBlend

    @Test func swipeNeuralBlendReranksClampsBoostAndPenaltyAndProtectsOwnWords() throws {
        let model = try #require(TypingModel.english)
        #expect(SwipeNeuralBlend.candidateLimit == 16)
        #expect(SwipeNeuralBlend.previewCandidateLimit == 8)

        // 1. Reranking picks contextually preferred word ("food" vs "good").
        let c1 = SwipeDecoder.Candidate(text: "food", cost: 10.0, geo: 3.0, lm: 6.0, lmWeight: 1.1, isOwnWord: false)
        let c2 = SwipeDecoder.Candidate(text: "good", cost: 11.0, geo: 4.0, lm: 6.0, lmWeight: 1.1, isOwnWord: false)
        let snap = TypingLMSnapshot(contextKey: "that sounds really") { word, _ in
            switch word.lowercased() {
            case "good": -0.2
            case "food": -12.0
            default: nil
            }
        }
        let ranked = SwipeNeuralBlend.rank([c1, c2], model: model, snapshot: snap)
        #expect(ranked.first?.text == "good")

        // 2. Boost is clamped at maxBoost (5.0 nats) and penalty at maxPenalty (3.0 nats).
        let hugeBoost = TypingLMSnapshot(contextKey: "ctx") { word, _ in
            switch word.lowercased() {
            case "good": 0.0    // neuralCost = 0, rawDelta = -10.0 -> clamped to -5.0
            case "food": -18.0  // neuralCost = 18, rawDelta = +12.0 -> clamped to +3.0
            default: nil
            }
        }
        let baseA = SwipeDecoder.Candidate(text: "food", cost: 10.0, geo: 4.0, lm: 6.0, lmWeight: 1.0, isOwnWord: false)
        let baseB = SwipeDecoder.Candidate(text: "good", cost: 16.0, geo: 6.0, lm: 10.0, lmWeight: 1.0, isOwnWord: false)
        let clamped = SwipeNeuralBlend.rank([baseA, baseB], model: model, snapshot: hugeBoost)
        let foodAfter = try #require(clamped.first { $0.text == "food" })
        let goodAfter = try #require(clamped.first { $0.text == "good" })
        #expect(abs((foodAfter.cost - baseA.cost) - (1.0 * SwipeNeuralBlend.weight * SwipeNeuralBlend.maxPenalty)) < 1e-6)
        #expect(abs((goodAfter.cost - baseB.cost) - (-1.0 * SwipeNeuralBlend.weight * SwipeNeuralBlend.maxBoost)) < 1e-6)

        // 3. Own words are never penalized by the neural model.
        let ownWord = SwipeDecoder.Candidate(text: "food", cost: 10.0, geo: 4.0, lm: 6.0, lmWeight: 1.0, isOwnWord: true)
        let ownRanked = SwipeNeuralBlend.rank([ownWord], model: model, snapshot: hugeBoost)
        #expect(ownRanked[0].cost == ownWord.cost)

        // 4. Rank-1 custom out-of-model own word stays rank 1 even when a rival gets maximum boost.
        let customTop = SwipeDecoder.Candidate(text: "Anshy", cost: 9.0, geo: 2.0, lm: 11.0, lmWeight: 1.0, isOwnWord: true)
        let rival = SwipeDecoder.Candidate(text: "good", cost: 10.0, geo: 3.0, lm: 10.0, lmWeight: 1.0, isOwnWord: false)
        let protected = SwipeNeuralBlend.rank([customTop, rival], model: model, snapshot: hugeBoost)
        #expect(protected.first?.text == "Anshy")
    }
}

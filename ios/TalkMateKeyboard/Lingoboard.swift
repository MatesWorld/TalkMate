import CoreML
import Foundation
import TalkMateCore

/// Lingoboard's 12 rows score the typed word and up to eleven alternatives in a single pass.
/// The keyboard only consumes a completed prediction for the exact word and context on screen.
actor Lingoboard {
    struct Request: Equatable, Sendable {
        let context: String
        let word: String

        init?(before: String) {
            guard let token = TypingWord(before: before, after: nil, selection: nil),
                  token.trailingSpace.isEmpty, (3...24).contains(token.word.count),
                  token.word.dropFirst().allSatisfy(\.isLowercase),
                  !AutocorrectRules.endsInCode(before) else { return nil }
            word = token.word.lowercased()
            context = TypingLMContext.key(String(before.dropLast(token.word.count)))
        }
    }

    struct Prediction: Sendable {
        let request: Request
        let candidate: String?
        let keep: Bool
    }

    private let directory: URL?
    private var runtime: Runtime?
    private var failed = false

    init(directory: URL? = Bundle.main.url(forResource: "Lingoboard", withExtension: nil)) {
        self.directory = directory
    }

    func unload() { runtime = nil }

    func warmUp() {
        guard !Task.isCancelled, runtime == nil, !failed, let directory else { return }
        let memory = KeyboardNeuralLM.Memory.current()
        guard memory.available == 0 || memory.available >= TypingLMBudget.loadHeadroom else { return }
        do { runtime = try Runtime(directory) } catch { failed = true }
    }

    func predict(_ request: Request) -> Prediction? {
        warmUp()
        guard !Task.isCancelled, let runtime else { return nil }
        guard TypingLMBudget.allowsStaying(available: KeyboardNeuralLM.Memory.current().available) else {
            unload()
            return nil
        }
        do {
            return try autoreleasepool { try runtime.predict(request) }
        } catch {
            unload()
            failed = true
            return nil
        }
    }

    private enum LoadError: Error { case incompatible }

    private struct Runtime {
        let model: MLModel
        let tokenizer: Tokenizer
        let vocabulary: Vocabulary

        init(_ directory: URL) throws {
            tokenizer = try Tokenizer(directory.appendingPathComponent("tokenizer_mobile.json"))
            vocabulary = try Vocabulary(directory.appendingPathComponent("lingoboard_vocab.lbtrie"))
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuAndNeuralEngine
            model = try MLModel(contentsOf: directory.appendingPathComponent("Lingoboard.mlmodelc"), configuration: configuration)
            guard model.modelDescription.inputDescriptionsByName["input_ids"]?.multiArrayConstraint?.shape == [12, 32],
                  model.modelDescription.outputDescriptionsByName["logits"]?.multiArrayConstraint?.shape == [12, 32, 3072]
            else { throw LoadError.incompatible }
        }

        func predict(_ request: Request) throws -> Prediction? {
            let word = request.word
            let literal = vocabulary.lookup(word)
            if literal?.protected == true { return Prediction(request: request, candidate: nil, keep: true) }
            let candidates = vocabulary.neighbours(word)
            guard !candidates.isEmpty else {
                return Prediction(request: request, candidate: nil, keep: literal != nil)
            }
            let choices = [word] + candidates.map(\.word)
            let suffixes = choices.map { tokenizer.encode((request.context.isEmpty ? "" : " ") + $0) }
            let room = 31 - (suffixes.map(\.count).max() ?? 0)
            guard room >= 0, !suffixes.contains(where: \.isEmpty) else { return nil }
            // The token before each candidate piece predicts it. Right padding is outside the causal window.
            let prefix: [Int32] = [1] + Array(tokenizer.encode(request.context).suffix(room))
            let ids = try MLMultiArray(shape: [12, 32], dataType: .int32)
            for row in 0..<12 {
                let tokens = row < suffixes.count ? prefix + suffixes[row] : []
                for col in 0..<32 { ids[row * 32 + col] = NSNumber(value: col < tokens.count ? tokens[col] : 0) }
            }
            guard !Task.isCancelled else { return nil }
            let input = try MLDictionaryFeatureProvider(dictionary: ["input_ids": MLFeatureValue(multiArray: ids)])
            guard let logits = try model.prediction(from: input).featureValue(for: "logits")?.multiArrayValue else { return nil }
            var scores: [Double] = []
            for (row, tokens) in suffixes.enumerated() {
                var score = 0.0
                for (step, token) in tokens.enumerated() {
                    guard var values = KeyboardNeuralLM.row(logits, at: prefix.count - 1 + step, batch: row) else { return nil }
                    KeyboardNeuralLM.logSoftmax(&values)
                    score += Double(values[Int(token)])
                }
                guard score.isFinite else { return nil }
                scores.append(score - (row == 0 ? 0 : candidates[row - 1].penalty))
            }
            let best = scores.indices.max { scores[$0] < scores[$1] }!
            // Real words need substantially more evidence than a spelling absent from the vocabulary.
            let margin = literal == nil ? 2.0 : 5.0
            let fix = scores[best] - scores[0] >= margin ? choices[best] : nil
            return Prediction(request: request, candidate: fix, keep: fix == nil && literal != nil)
        }
    }

    /// The mobile tokenizer uses byte-level BPE and includes its own word boundary pattern.
    struct Tokenizer {
        private struct Table: Decodable {
            let pretokenizer_regex: String
            let token_to_id: [String: Int32]
            let byte_encoder: [String]
            let merges: [[String]]
        }
        private struct Merge { let rank: Int; let token: Int32 }
        private let pattern: NSRegularExpression
        private let bytes: [Int32]
        private let merges: [Int: Merge]

        init(_ url: URL) throws {
            let table = try JSONDecoder().decode(Table.self, from: Data(contentsOf: url))
            pattern = try NSRegularExpression(pattern: table.pretokenizer_regex)
            let ids = table.token_to_id
            bytes = table.byte_encoder.compactMap { ids[$0] }
            guard bytes.count == 256, ids["<bos>"] == 1, ids["<pad>"] == 0,
                  ids.values.allSatisfy({ (0..<3072).contains($0) }) else { throw LoadError.incompatible }
            var pairs: [Int: Merge] = [:]
            for (rank, pair) in table.merges.enumerated() {
                guard pair.count == 2, let left = ids[pair[0]], let right = ids[pair[1]],
                      let merged = ids[pair[0] + pair[1]] else { throw LoadError.incompatible }
                pairs[Int(left) * 3072 + Int(right)] = Merge(rank: rank, token: merged)
            }
            merges = pairs
        }

        func encode(_ text: String) -> [Int32] {
            var result: [Int32] = []
            let string = text as NSString
            for match in pattern.matches(in: text, range: NSRange(location: 0, length: string.length)) {
                var ids = string.substring(with: match.range).utf8.map { bytes[Int($0)] }
                while ids.count > 1 {
                    var best: (Int, Merge)?
                    for i in 1..<ids.count {
                        if let pair = merges[Int(ids[i - 1]) * 3072 + Int(ids[i])], pair.rank < (best?.1.rank ?? Int.max) {
                            best = (i, pair)
                        }
                    }
                    guard let (i, pair) = best else { break }
                    ids[i - 1] = pair.token
                    ids.remove(at: i)
                }
                result.append(contentsOf: ids)
            }
            return result
        }
    }

    /// LBT1 contains 16-byte nodes followed by 8-byte edges. Read it in place instead of
    /// turning 108,000 spellings into a second dictionary in the keyboard's memory.
    struct Vocabulary {
        struct Entry { let prior: Float; let protected: Bool }
        struct Candidate { let word: String; let penalty: Double; let rank: Double }
        private let data: Data
        private let edges: Int

        init(_ url: URL) throws {
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            guard data.count == 5_707_192, data.prefix(4) == Data("LBT1".utf8),
                  data.withUnsafeBytes({ $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }) == 237_799
            else { throw LoadError.incompatible }
            self.data = data
            edges = 24 + 16 * 237_799
        }

        func lookup(_ word: String) -> Entry? {
            data.withUnsafeBytes { raw -> Entry? in
                func uint(_ offset: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
                var node = 24
                for letter in word.utf8 {
                    let start = edges + uint(node) * 8
                    let end = start + Int(raw.loadUnaligned(fromByteOffset: node + 4, as: UInt16.self)) * 8
                    guard end <= raw.count else { return nil }
                    var cursor = start
                    while cursor < end && raw[cursor + 4] != letter { cursor += 8 }
                    guard cursor < end else { return nil }
                    node = 24 + uint(cursor) * 16
                    guard node < edges else { return nil }
                }
                guard raw[node + 7] & 1 != 0 else { return nil }
                return Entry(prior: raw.loadUnaligned(fromByteOffset: node + 8, as: Float.self), protected: raw[node + 12] != 0)
            }
        }

        private static let adjacent: [Character: [Character]] = {
            var keys: [Character: CGPoint] = [:]
            for (y, row) in ["qwertyuiop", "asdfghjkl", "zxcvbnm"].enumerated() {
                for (x, key) in row.enumerated() {
                    keys[key] = CGPoint(x: Double(x) + [0.0, 0.5, 1.5][y], y: Double(y))
                }
            }
            return keys.mapValues { point in
                keys.filter { hypot($0.value.x - point.x, $0.value.y - point.y) < 1.3 && $0.value != point }.keys.sorted()
            }
        }()

        func neighbours(_ word: String) -> [Candidate] {
            let letters = Array(word)
            var pool: [String: Candidate] = [:]
            func add(_ chars: [Character], _ penalty: Double) {
                let text = String(chars)
                guard text != word, let entry = lookup(text), !TypingDecoder.isBlocked(text),
                      penalty < (pool[text]?.penalty ?? .infinity) else { return }
                pool[text] = Candidate(word: text, penalty: penalty, rank: Double(entry.prior) - penalty)
            }
            for i in letters.indices {
                var edit = letters
                for key in Self.adjacent[letters[i]] ?? [] {
                    edit[i] = key
                    add(edit, 1.5)
                }
                edit = letters
                if i > 0 {
                    edit.swapAt(i - 1, i)
                    add(edit, 1.0)
                }
                if letters.count > 3 { add(Array(letters[..<i] + letters[(i + 1)...]), 2.5) }
            }
            for i in 0...letters.count {
                for letter in "abcdefghijklmnopqrstuvwxyz" {
                    var edit = letters
                    edit.insert(letter, at: i)
                    add(edit, 2.5)
                }
            }
            return Array(pool.values.sorted { $0.rank == $1.rank ? $0.word < $1.word : $0.rank > $1.rank }.prefix(11))
        }
    }
}

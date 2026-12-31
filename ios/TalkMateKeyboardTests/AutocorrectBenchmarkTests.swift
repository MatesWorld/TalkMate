// English tap fixtures and noise adapted from Hex's AutocorrectBenchmarkTests.swift.
// MIT License, Copyright (c) 2026 Christopher Langton. See ios/Resources/Notices/Hex-LICENSE.txt.
import QuartzCore
import TalkMateCore
import Testing
import UIKit

@MainActor
struct SpellingLookupTests {
    private final class CountingChecker: UITextChecker {
        var guesses = 0
        var completions = 0

        override func guesses(forWordRange range: NSRange, in text: String, language: String) -> [String]? {
            guesses += 1
            return super.guesses(forWordRange: range, in: text, language: language)
        }

        override func completions(forPartialWordRange range: NSRange, in text: String, language: String) -> [String]? {
            completions += 1
            return super.completions(forPartialWordRange: range, in: text, language: language)
        }
    }

    /// Times the main-thread lookup alone, with the taps that produced each prefix.
    @Test func spellingDuringTyping() throws {
        let checker = CountingChecker()
        let dictionary = TypingDictionary(journalURL: nil, checker: checker)
        let keyboard = try TypedKeyboard("we saw ", dictionary: dictionary)
        dictionary.warmUp()
        for text in ["something", "acommodation", String(repeating: "a", count: 16)] {
            checker.guesses = 0
            checker.completions = 0
            var taps: [KeyTap] = []
            var elapsed: [Double] = []
            for letter in text {
                let point = keyboard.centre(letter)
                taps.append(try #require(KeyTap(letter: String(letter), point: point, down: point, slid: false)))
                let word = String(text.prefix(taps.count))
                guard word.count >= 2 else { continue }
                let reading = TapReading(taps: taps, layout: keyboard.layout)
                let start = CACurrentMediaTime()
                let result = dictionary.suggestions(for: word, completing: true, before: "we saw " + word, reading: reading)
                elapsed.append((CACurrentMediaTime() - start) * 1000)
                #expect(result.candidates.count <= 2)
            }
            #expect(checker.guesses <= text.count - 1)
            #expect(checker.completions <= text.count - 1)
            print("TalkMate spelling \(text) guesses=\(checker.guesses) completions=\(checker.completions) last five ms: \(elapsed.suffix(5))")
        }
    }

    @Test func spaceSkipsBarWorkAndTheSameSpellingIsCheckedOnce() {
        let checker = CountingChecker()
        let dictionary = TypingDictionary(journalURL: nil, checker: checker)
        let correction = dictionary.suggestions(for: "teh", completing: true, includeCandidates: false)
        #expect(correction.autocorrection == "the")
        #expect(checker.guesses == 0 && checker.completions == 0)
        let word = "acommodation"
        let first = dictionary.suggestions(for: word, completing: true)
        let again = dictionary.suggestions(for: word, completing: true)
        #expect(first.candidates == again.candidates)
        #expect(checker.guesses == 1 && checker.completions <= 1)
        dictionary.recordKept(word)
        #expect(dictionary.suggestions(for: word, completing: true).autocorrection == nil)
    }
}

/// Run in the TalkMateTests scheme. Set TALKMATE_BENCH_TYPING_MODEL to a compiled
/// typing-lm-v1 directory accessible to the test host to replay with Smart context too.
@MainActor
struct AutocorrectBenchmarkTests {
    private struct RNG {
        private var state: UInt64
        init(seed: UInt64) { self.state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func unit() -> Double {
            Double(next() >> 11) * 0x1.0p-53
        }
        mutating func gaussian() -> Double {
            let u1 = max(1e-12, unit())
            let u2 = unit()
            return (-2.0 * log(u1)).squareRoot() * cos(2.0 * .pi * u2)
        }
    }

    private struct Results {
        var attempts = 0
        var correct = 0
        var clean = 0
        var changed = 0
        var retyped = 0
        var preserved = 0
        var latencies: [Double] = []
        var predictions = 0
        var probe = ""
        var peak = 0

        var p95: Double { latencies.sorted()[Int(Double(latencies.count - 1) * 0.95)] }

        func report(_ mode: String) {
            print("TalkMate \(mode) English correct=\(correct)/\(attempts) cleanChanged=\(changed)/\(clean) "
                + "retyped=\(preserved)/\(retyped) p95_ms=\(p95) peak_bytes=\(peak) predictions=\(predictions)")
        }
    }

    private enum Replay: String {
        case all, sample, corrections, cleanWords = "clean-words"
    }

    @Test func englishTapBenchmark() async throws {
        let mode = try #require(Replay(rawValue: ProcessInfo.processInfo.environment["TALKMATE_TAP_REPLAY"] ?? "all"))
        let basic = try await replay(mode, model: nil)
        basic.report("basic")
        let resources = try #require(Bundle(for: KeyboardViewController.self).url(forResource: "Lingoboard", withExtension: nil))
        let lingoboard = Lingoboard(directory: resources)
        let standard = try await replay(mode, model: nil, lingoboard: lingoboard)
        await lingoboard.unload()
        standard.report("Lingoboard")
        for result in [basic, standard] {
            if mode != .cleanWords {
                #expect(result.attempts == (mode == .sample ? 30 : 980))
                #expect(result.retyped == (mode == .sample ? 4 : 80))
                #expect(result.preserved == result.retyped)
            }
            if mode != .corrections {
                #expect(result.clean == (mode == .sample ? 40 : 1050))
                #expect(result.changed == 0)
            }
        }
        if mode != .cleanWords {
            // The full seeded replay scored 967/980 in PR #53. Allow seven variable decisions.
            #expect(basic.correct >= (mode == .sample ? 29 : 960))
        }
        if mode != .corrections {
            #expect(basic.probe != "muchas gracias ")
            #expect(standard.probe == "muchas gracias ")
        }
        #expect(standard.correct >= basic.correct)
        print("TalkMate replay complete: \(mode.rawValue)")
        guard mode == .all else { return }
        guard let path = ProcessInfo.processInfo.environment["TALKMATE_BENCH_TYPING_MODEL"] else { return }
        let installed = try #require(TypingLMModelStore.installed(in: URL(fileURLWithPath: path)))
        let model = KeyboardNeuralLM(locate: { installed }, sharedDefaults: nil)
        defer { model.unload() }
        let initial = KeyboardNeuralLM.Memory.current().footprint
        model.warmUp()
        let deadline = CACurrentMediaTime() + 60
        while model.status == .loading && CACurrentMediaTime() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try #require(model.status == .ready)
        let smart = try await replay(.all, model: model)
        smart.report("smart")
        let growth = smart.peak - initial
        print("TalkMate Smart context added up to \(growth) bytes in the test host")
        #expect(initial > 0 && smart.peak > 0)
        #expect(growth <= TypingLMBudget.firstLoadRise(quantization: installed.quantization) + TypingLMBudget.firstLoadMargin)
        #expect(smart.predictions > 0)
        // A tie is safe to keep as an option. Only a measured gain warrants changing the default.
        print("Smart context accuracy gain: \(smart.correct - basic.correct) of \(basic.attempts)")
        #expect(smart.correct >= basic.correct)
        #expect(smart.changed <= basic.changed)
        #expect(smart.preserved >= basic.preserved)
        #expect(smart.p95 < 15)
    }

    private func replay(_ mode: Replay, model: KeyboardNeuralLM?, lingoboard: Lingoboard? = nil) async throws -> Results {
        let sample = mode == .sample
        let keyboard = try TypedKeyboard()
        let field = keyboard.field
        field.autocapitalizationType = .none
        let dictionary = keyboard.controller.dictionary
        dictionary.learnEnabled = false
        dictionary.touch = nil
        dictionary.neuralLM = model
        var results = Results()
        var rng = RNG(seed: 0x4845_585F_5441_5031)
        let layout = keyboard.layout
        let space = try #require(layout.space)

        func reset(_ prefix: String) {
            field.text = prefix
            keyboard.controller.selectionDidChange(nil)
            keyboard.controller.textDidChange(nil)
        }

        // Different tap offsets can produce identical model inputs. Replay every
        // touch and Space, but score each exact context and word only once.
        var predictions: [[String]: Lingoboard.Prediction] = [:]
        func preparePrediction() async throws {
            // Give the model the context before the actual token, including accidental spaces.
            if let lingoboard, let request = Lingoboard.Request(before: field.text) {
                let key = [request.context, request.word]
                if predictions[key] == nil {
                    let prediction = await lingoboard.predict(request)
                    predictions[key] = try #require(prediction)
                    results.predictions += 1
                }
                keyboard.controller.dictionary.lingoboardPrediction = predictions[key]
            }
            if let model, let left = TypingLMContext.leftContext(before: field.text), !TypingLMContext.key(left).isEmpty {
                model.prefetchBoundary(leftContext: left)
                let deadline = CACurrentMediaTime() + 2
                while model.snapshot(leftContext: left) == nil && CACurrentMediaTime() < deadline {
                    try await Task.sleep(for: .milliseconds(1))
                }
                try #require(model.snapshot(leftContext: left) != nil)
                let current = keyboard.controller.dictionary
                current.neuralLMReadsField = true
                if !current.nextWordSuggestions(before: left, capitalize: false).isEmpty {
                    results.predictions += 1
                }
            }
        }

        func commit(_ expected: String, after prefix: String, clean: Bool = false) async throws {
            try await preparePrediction()
            if results.latencies.count.isMultiple(of: 25) { await Task.yield() }
            keyboard.controller.dictionary.touch = nil
            let start = CACurrentMediaTime()
            keyboard.tap(keyboard.centre(" "))
            results.latencies.append((CACurrentMediaTime() - start) * 1000)
            results.peak = max(results.peak, KeyboardNeuralLM.Memory.current().footprint)
            let output = SmartPunctuation.plain(String(field.text.dropFirst(prefix.count)))
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if clean {
                results.clean += 1
                if output != expected { results.changed += 1 }
            } else {
                results.attempts += 1
                if output == expected { results.correct += 1 }
            }
            if output != expected {
                print("Tap \(results.latencies.count) after '\(prefix)' expected '\(expected)', got '\(output)'")
            }
        }

        let sentences: [[String]] = [
            ["we", "should", "meet", "before", "dinner", "tonight"],
            ["please", "send", "the", "updated", "notes", "soon"],
            ["they", "already", "finished", "building", "that", "feature"],
            ["every", "morning", "starts", "with", "fresh", "coffee"],
            ["could", "you", "check", "where", "everyone", "went"],
            ["this", "new", "keyboard", "feels", "really", "smooth"],
            ["our", "train", "leaves", "around", "seven", "tomorrow"],
            ["nothing", "beats", "walking", "through", "quiet", "streets"],
            ["make", "sure", "your", "changes", "compile", "cleanly"],
            ["several", "people", "asked", "about", "the", "schedule"],
            ["let", "me", "know", "when", "you", "arrive"],
            ["the", "weather", "turned", "surprisingly", "warm", "today"],
            ["she", "wrote", "three", "chapters", "during", "lunch"],
            ["bring", "extra", "water", "for", "the", "hike"],
            ["his", "answer", "made", "complete", "sense", "yesterday"],
            ["most", "bugs", "hide", "inside", "edge", "cases"],
            ["we", "found", "another", "faster", "route", "home"],
            ["their", "flight", "landed", "twenty", "minutes", "early"],
            ["small", "details", "matter", "more", "than", "speed"],
            ["keep", "those", "tickets", "inside", "your", "pocket"],
        ]
        // Sample each kind of input on unrelated PRs. Main and local runs
        // keep the original fixtures, tap order, seed and accuracy threshold.
        func fixtures<T>(_ items: [T], _ count: Int) -> ArraySlice<T> {
            items.prefix(sample ? count : items.count)
        }
        let rounds = mode == .cleanWords ? 0 : (sample ? 1 : 5)
        for round in 0..<rounds {
            for sentence in fixtures(sentences, 2) {
                reset("")
                for word in sentence {
                    let prefix = field.text
                    for ch in word {
                        let c = keyboard.centre(ch)
                        let x = rng.gaussian() * (8.5 + Double(round) * 0.45)
                        let y = rng.gaussian() * (9.0 + Double(round) * 0.45)
                        let raw = CGPoint(x: c.x + x, y: c.y + y)
                        let inside = layout.keys.contains { $0.hitArea.contains(raw) }
                        keyboard.tap(inside ? raw : CGPoint(x: c.x + x / 2, y: c.y + y / 2))
                    }
                    try await commit(word, after: prefix)
                }
            }
        }

        let typoPairs: [(prev: String, typed: String, expected: String)] = [
            ("read", "teh", "the"), ("know", "taht", "that"), ("come", "wiht", "with"),
            ("good", "mornign", "morning"), ("very", "importnat", "important"), ("many", "peopel", "people"),
            ("look", "throuhg", "through"), ("something", "differnet", "different"), ("still", "workign", "working"),
            ("just", "becuase", "because"), ("did", "recieve", "receive"), ("nice", "keybaord", "keyboard"),
            ("my", "freind", "friend"), ("big", "problme", "problem"), ("send", "mesage", "message"),
            ("really", "actully", "actually"), ("pretty", "awsome", "awesome"), ("next", "chpater", "chapter"),
            ("quick", "udpate", "update"), ("clean", "chanegs", "changes"), ("small", "detials", "details"),
            ("i", "dont", "don't"), ("we", "cant", "can't"), ("they", "wont", "won't"),
            ("he", "didnt", "didn't"), ("she", "doesnt", "doesn't"), ("it", "isnt", "isn't"),
            ("glad", "youre", "you're"), ("hope", "theyre", "they're"), ("since", "ive", "i've"),
            ("think", "thats", "that's"), ("right", "theres", "there's"), ("know", "whats", "what's"),
            ("we", "shoudl", "should"), ("you", "coudl", "could"), ("they", "woudl", "would"),
            ("right", "abotu", "about"), ("going", "agian", "again"), ("right", "afetr", "after"),
            ("never", "ahve", "have"), ("from", "whcih", "which"), ("into", "thier", "their"),
            ("every", "snigle", "single"), ("under", "cnotrol", "control"), ("more", "eyars", "years"),
            ("first", "thign", "thing"), ("other", "palce", "place"), ("great", "owrk", "work"),
            ("long", "tiem", "time"), ("each", "otehr", "other"), ("only", "thsoe", "those"),
            ("even", "thoguh", "though"), ("while", "beign", "being"), ("without", "doign", "doing"),
            ("keep", "gonig", "going"), ("start", "makign", "making"), ("stop", "takign", "taking"),
            ("new", "iphnoe", "iphone"), ("on", "githbu", "github"), ("using", "opneai", "openai"),
        ]
        for jitter in [0.0, 2.5, -2.5] where mode != .cleanWords {
            for item in fixtures(typoPairs, 3) {
                let prefix = item.prev + " "
                reset(prefix)
                for ch in item.typed {
                    let c = keyboard.centre(ch)
                    keyboard.tap(CGPoint(x: c.x + jitter, y: c.y))
                }
                try await commit(item.expected, after: prefix)
            }
        }

        let splitPairs: [(typed: String, expected: String)] = [
            ("inthe", "in the"), ("ofthe", "of the"), ("tothe", "to the"), ("onthe", "on the"),
            ("atthe", "at the"), ("forthe", "for the"), ("andthe", "and the"), ("fromthe", "from the"),
            ("iwant", "i want"), ("ineed", "i need"), ("ithink", "i think"), ("iknow", "i know"),
            ("lookat", "look at"), ("outof", "out of"), ("backto", "back to"), ("goingto", "going to"),
            ("wantto", "want to"), ("usedto", "used to"), ("triesto", "tries to"), ("nextto", "next to"),
            ("ofbthe", "of the"), ("inbthe", "in the"), ("onvthe", "on the"), ("atnthe", "at the"),
            ("specialchsracter", "special character"), ("goodmotning", "good morning"),
            ("seeyoutomorrow", "see you tomorrow"), ("whatdoyouthink", "what do you think"),
            ("asfarasiknow", "as far as i know"), ("thankyouverymuch", "thank you very much"),
        ]
        let mergePairs: [(first: String, edgeUnder: Character, second: String, expected: String)] = [
            ("deli", "c", "ate", "delicate"), ("ha", "n", "ded", "handed"),
            ("be", "c", "ause", "because"), ("nu", "m", "ber", "number"),
            ("se", "v", "en", "seven"), ("ca", "b", "in", "cabin"),
            ("a", "b", "out", "about"), ("mo", "v", "ing", "moving"),
            ("co", "m", "ing", "coming"), ("le", "v", "el", "level"),
        ]
        for _ in 0..<(sample ? 1 : 3) where mode != .cleanWords {
            for item in fixtures(splitPairs, 3) {
                reset("we said ")
                keyboard.type(item.typed)
                try await commit(item.expected, after: "we said ")
            }
            for item in fixtures(mergePairs, 2) {
                reset("the ")
                keyboard.type(item.first)
                keyboard.tap(CGPoint(x: keyboard.centre(item.edgeUnder).x, y: space.minY + 1))
                keyboard.type(item.second)
                try await commit(item.expected, after: "the ")
            }
        }

        let retypeWords = [
            "backpressure", "fastpath", "coldstart", "callsite", "autoreload", "typecheck", "hotpaths", "headroom",
            "worktree", "runbook", "keycaps", "lockfile", "dotfiles", "webhooks", "flamegraph", "subtask",
            "sidecar", "viewports", "codebase", "toolchains",
        ]
        for _ in 0..<(sample ? 1 : 4) where mode != .cleanWords {
            for word in fixtures(retypeWords, 4) {
                keyboard.controller.dictionary = TypingDictionary(journalURL: nil)
                keyboard.controller.dictionary.neuralLM = model
                reset("open ")
                keyboard.type(word + " ")
                for _ in field.text.dropFirst(5) { keyboard.delete() }
                keyboard.type(word)
                try await commit(word, after: "open ")
                results.retyped += 1
                if field.text == "open " + word + " " { results.preserved += 1 }
            }
        }

        if mode == .corrections { return results }
        keyboard.controller.dictionary = dictionary
        let commonCleanWords = [
            "about", "above", "across", "after", "again", "against", "almost", "alone", "along", "already",
            "also", "although", "always", "among", "amount", "animal", "another", "answer", "appear", "around",
            "arrive", "article", "artist", "attack", "author", "autumn", "average", "balance", "basket", "battle",
            "beauty", "became", "because", "become", "before", "behind", "believe", "belong", "beside", "better",
            "between", "beyond", "border", "bottle", "bottom", "branch", "breath", "bridge", "bright", "broken",
            "brother", "brought", "budget", "burden", "butter", "button", "camera", "campus", "cancer", "candle",
            "canvas", "carbon", "career", "carpet", "castle", "casual", "caught", "center", "chance", "change",
            "charge", "choice", "choose", "church", "circle", "client", "closed", "closer", "coffee", "column",
            "combat", "coming", "common", "copper", "corner", "costly", "cotton", "county", "couple", "course",
            "cousin", "create", "credit", "crisis", "custom", "damage", "danger", "dealer", "debate", "decade",
            "decide", "defeat", "defend", "define", "degree", "demand", "depend", "deputy", "desert", "design",
            "desire", "detail", "device", "differ", "dinner", "direct", "doctor", "dollar", "domain", "double",
            "driven", "driver", "during", "easily", "eating", "editor", "effect", "effort", "eighth", "either",
            "eleven", "empire", "employ", "enable", "ending", "energy", "engage", "engine", "enough", "ensure",
            "entire", "entity", "equity", "escape", "estate", "ethnic", "exceed", "except", "excess", "expand",
            "expect", "expert", "export", "extend", "extent", "fabric", "facing", "factor", "failed", "fairly",
            "fallen", "family", "famous", "father", "fellow", "female", "figure", "filing", "finger", "finish",
            "fiscal", "flight", "flying", "follow", "forced", "forest", "forget", "formal", "format", "former",
            "foster", "fourth", "friend", "future", "garden", "gather", "gender", "gentle", "global", "golden",
            "ground", "growth", "guilty", "handed", "handle", "happen", "hardly", "headed", "health", "height",
        ]
        let tailAndInflectedValidWords = [
            "tallow", "saffron", "coyotes", "lanterns", "orchards", "glaciers", "walnuts", "falcons", "beacons", "harbors",
            "meadows", "canopies", "velvets", "paradox", "monolith", "runtimes", "rewrites", "compilers", "decoders", "encoders",
            "latches", "buffers", "tensors", "shaders", "kernels", "commits", "rebases", "merges", "workloads", "pipelines",
            "badgers", "sparrows", "thistles", "brambles", "pebbles", "caverns", "galleons", "tankards", "goblets", "satchels",
            "buckles", "ferries", "quarries", "pastures", "marshes", "cypress", "hemlock", "juniper", "redwood", "sycamore",
            "halibut", "mackerel", "anchovy", "herring", "haddock", "scallops", "mussels", "oysters", "lobsters", "minnows",
            "anvil", "chisel", "mallet", "trowel", "pliers", "ratchet", "gasket", "piston", "turbine", "nozzle",
            "prism", "quasar", "nebula", "pulsar", "zenith", "nadir", "vortex", "matrix", "tensor", "vector",
            "sonnet", "ballad", "stanza", "chorus", "lyrics", "tempo", "timbre", "octave", "chords", "rhythm",
            "fresco", "mosaic", "pastel", "canvas", "sketch", "carving", "pottery", "glaze", "kilns", "looms",
            "cobalt", "nickel", "quartz", "granite", "basalt", "marble", "pumice", "topaz", "garnet", "jasper",
            "fennel", "nutmeg", "cloves", "thyme", "chives", "sorrel", "turnip", "radish", "celery", "squash",
            "osprey", "magpie", "plover", "thrush", "wren", "heron", "egret", "stork", "crane", "finch",
            "otter", "beaver", "marten", "weasel", "ferret", "bobcat", "cougar", "jackal", "gazelle", "iguana",
            "tundra", "steppe", "lagoon", "atoll", "fjord", "ravine", "gorge", "butte", "mesa", "plateau",
        ]
        for pass in 0..<2 {
            for word in fixtures(commonCleanWords, 5) {
                reset("they saw ")
                for (i, ch) in word.enumerated() {
                    let c = keyboard.centre(ch)
                    let dx = pass == 0 ? 0 : (i % 2 == 0 ? 7.5 : -7.5)
                    let dy = pass == 0 ? 0 : (i % 3 == 0 ? 5.5 : -5.5)
                    keyboard.tap(CGPoint(x: c.x + dx, y: c.y + dy))
                }
                try await commit(word, after: "they saw ", clean: true)
            }
        }
        let drifts: [(CGFloat, CGFloat)] = [(0, 0), (13.2, 4.0), (-13.2, -4.0), (12.5, -6.5)]
        for (dx, dy) in drifts {
            for (index, word) in fixtures(tailAndInflectedValidWords, 5).enumerated() {
                let prefix = index.isMultiple(of: 2) ? "the " : "with "
                reset(prefix)
                for (i, ch) in word.enumerated() {
                    let key = try #require(layout.keys.first { $0.letter == ch })
                    let hit = key.hitArea.insetBy(dx: 2.5, dy: 2.5)
                    let x = key.cap.midX + (i == 0 ? dx : 0)
                    let y = key.cap.midY + (i == 0 ? dy : 0)
                    keyboard.tap(CGPoint(x: min(max(x, hit.minX), hit.maxX), y: min(max(y, hit.minY), hit.maxY)))
                }
                try await commit(word, after: prefix, clean: true)
            }
        }
        // The English fixtures can tie. Replay a word where the bundled model
        // changes the committed text through the same Space path, outside the score.
        if model == nil {
            reset("muchas ")
            keyboard.type("gracais")
            try await preparePrediction()
            keyboard.tap(keyboard.centre(" "))
            results.probe = field.text
        }

        let urlShards = [
            "user@example.com", "admin@anoma.ly", "docs@github.com", "team@swift.org", "ops@cloudflare.com",
            "https://example.com", "https://github.com/org", "https://swift.org/blog", "https://anoma.ly/hex", "https://rust-lang.org",
        ]
        for pass in 0..<(sample ? urlShards.count : 50) {
            let item = urlShards[pass % urlShards.count]
            field.keyboardType = item.contains("@") ? .emailAddress : .URL
            reset(item)
            // URL layouts can omit the space key. Exercise the same space action directly.
            keyboard.keys.onAction?(.space)
            keyboard.keys.onAction?(.space)
            results.clean += 1
            if field.text != item + "  " { results.changed += 1 }
        }
        return results
    }
}

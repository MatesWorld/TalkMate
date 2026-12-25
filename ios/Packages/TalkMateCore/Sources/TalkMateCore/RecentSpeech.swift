import Foundation

/// The user's recent speech, put in front of a one-word recording. Ported from the desktop's
/// `asr/recent_speech.rs`.
///
/// Fluid Speech Pro knows 25 languages. Given one word and no context it sometimes picks the wrong
/// one ("six" as "seks", "nine" as "nein") or drops it. Decoding the word after the last 6 s of the
/// user's own speech, keeping only the word's own span, cut wrong single words from about 18% to 7%
/// on the desktop's benchmark. Longer phrases got worse, so only recordings up to 3 s use it.
///
/// iOS keeps no recordings, so the app saves `samples` itself and restores them at launch.
public struct RecentSpeech: Sendable {
    private static let sampleRate = SpeechWindow.sampleRate
    /// How much speech is kept: 6 s beat 1.5, 3 and 10 s.
    private static let keptSamples = sampleRate * 6
    /// Quiet between remembered dictations.
    private static let joinSamples = sampleRate / 4
    /// Quiet between the recent speech and the new recording. The model emits a word's first token up
    /// to about 0.2 s before it is spoken, so words are kept from halfway through a 1 s pause.
    private static let gapSamples = sampleRate
    /// The longest recording decoded after recent speech.
    public static let shortRecordingSamples = sampleRate * 3

    public struct LeadIn: Equatable, Sendable {
        /// The recent speech, then a pause; the recording goes after it.
        public let audio: [Float]
        /// Seconds into `audio` from which words are kept.
        public let keepFrom: TimeInterval
    }

    /// The speech kept, at most the last 6 s.
    public private(set) var samples: [Float] = []
    public init() {}

    /// Restores saved `samples`, keeping the last 6 s. Any value that is not a number means a
    /// damaged save, so nothing is kept.
    public init(samples: [Float]) {
        guard samples.allSatisfy(\.isFinite) else { return }
        self.samples = Array(samples.suffix(Self.keptSamples))
    }

    /// Adds a dictation's speech, trimmed of the silence around it.
    public mutating func remember(_ recording: [Float]) {
        let speech = Self.trimmedToSpeech(recording)
        guard !speech.isEmpty else { return }
        if !samples.isEmpty { samples += [Float](repeating: 0, count: Self.joinSamples) }
        samples += speech.suffix(Self.keptSamples)
        samples.removeFirst(max(0, samples.count - Self.keptSamples))
    }

    /// The recent speech and a short pause to decode a recording after; nil when there is none.
    public func leadIn() -> LeadIn? {
        guard !samples.isEmpty else { return nil }
        return .init(audio: samples + [Float](repeating: 0, count: Self.gapSamples),
                     keepFrom: Double(samples.count + Self.gapSamples / 2) / Double(Self.sampleRate))
    }

    /// The whole words of a decoded window whose first token starts at or after `keepFrom`, rebuilt
    /// from its tokens. A token that begins with a space or "▁" starts a word; others continue it.
    /// Emission times are quantized to 80 ms frames, so a word right at `keepFrom` belongs to it.
    public static func keptText(tokens: [(text: String, start: TimeInterval)], from keepFrom: TimeInterval) -> String {
        var keeping = false
        var kept = ""
        for (index, token) in tokens.enumerated() {
            if index == 0 || token.text.hasPrefix(" ") || token.text.hasPrefix("▁") { keeping = token.start >= keepFrom - 0.001 }
            if keeping { kept += token.text }
        }
        return kept.replacingOccurrences(of: "▁", with: " ").trimmed
    }

    /// Words decoded after recent speech, cased and punctuated as the model would a recording on its
    /// own: a lowercase first word (not one like "iPhone", nor a saved spelling like "npm") is
    /// capitalized, and a trailing comma becomes a full stop.
    public static func standalone(_ text: String, vocabulary: [VocabularyTerm]) -> String {
        var text = text.trimmed
        let firstWord = String(text.prefix(while: \.isLetter))
        let saved = vocabulary.contains { $0.term.split(whereSeparator: \.isWhitespace).first.map(String.init) == firstWord }
        if !firstWord.isEmpty, !saved, firstWord.allSatisfy(\.isLowercase) { text = text.prefix(1).uppercased() + text.dropFirst() }
        if text.hasSuffix(",") { text = text.dropLast() + "." }
        return text
    }

    /// `recording` from its first to its last voiced 20 ms frame (within 35 dB of its loudest, and
    /// above -60 dBFS), with 100 ms either side.
    private static func trimmedToSpeech(_ recording: [Float]) -> ArraySlice<Float> {
        let frame = sampleRate / 50, margin = sampleRate / 10
        let levels = stride(from: 0, through: recording.count - frame, by: frame).map { start in
            let power = recording[start..<start + frame].reduce(0) { $0 + $1 * $1 } / Float(frame)
            return 10 * log10(power + 1e-12)
        }
        guard let loudest = levels.max() else { return [] }
        let threshold = max(loudest - 35, -60)
        guard let first = levels.firstIndex(where: { $0 > threshold }),
              let last = levels.lastIndex(where: { $0 > threshold }) else { return [] }
        return recording[max(0, first * frame - margin)..<min(recording.count, (last + 1) * frame + margin)]
    }
}

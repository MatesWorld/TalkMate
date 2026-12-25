import Foundation

/// Where recordings are cut into the windows speech recognition transcribes one at a time. Audio
/// within the model's window length (`Bounds.maxSamples`) is transcribed in one pass. Longer audio
/// is cut at the quietest 100 ms between `earliestCut` and `latestCut`, so a cut rarely splits a
/// word and the window still fits the model together with its 3 s lookahead and trailing silence.
public enum SpeechWindow {
    public static let sampleRate = 16_000
    /// Silence added after a lookahead, which ends mid-speech. Without it the desktop's model
    /// returned some such windows blank or cut short.
    public static let trailingSilenceSamples = sampleRate * 3 / 10
    /// The speech a lookahead hears past a cut.
    private static let lookaheadSamples = 3 * sampleRate

    /// Window length and cut search range for one speech model family.
    public struct Bounds: Equatable, Sendable {
        public let maxSamples: Int
        public let earliestCut: Int
        public let latestCut: Int

        public init(maxSeconds: Int, earliestCutSeconds: Int, latestCutSeconds: Int) {
            maxSamples = maxSeconds * SpeechWindow.sampleRate
            earliestCut = earliestCutSeconds * SpeechWindow.sampleRate
            latestCut = latestCutSeconds * SpeechWindow.sampleRate
        }

        /// Parakeet (Fluid Speech Pro): 15 s input window, cut between 7 and 11 s so the
        /// 3 s lookahead and trailing silence fit inside 15 s.
        public static let parakeet = Bounds(maxSeconds: 15, earliestCutSeconds: 7, latestCutSeconds: 11)

        /// Cohere Transcribe 2 / 2 Nano: fixed 35 s encoder window (`[1, 128, 3500]`), cut between
        /// 25 and 31 s so up to 35 s decodes in one pass and the 3 s lookahead + trailing silence
        /// fits inside 35 s.
        public static let cohere = Bounds(maxSeconds: 35, earliestCutSeconds: 25, latestCutSeconds: 31)
    }

    public static let parakeet = Bounds.parakeet
    public static let cohere = Bounds.cohere

    /// Window bounds for `model`; defaults to Parakeet's 15 s window when unknown.
    public static func bounds(for model: SpeechModel?) -> Bounds {
        model?.isCohere == true ? cohere : parakeet
    }

    /// Default (Parakeet) window length in samples.
    public static let maxSamples = parakeet.maxSamples

    /// The end of the first window in `samples`, as an index of `samples`, or nil while they still
    /// fit in one window. A cut never moves when more audio arrives.
    public static func cut(_ samples: ArraySlice<Float>, bounds: Bounds = parakeet) -> Int? {
        guard samples.count > bounds.maxSamples else { return nil }
        let start = samples.startIndex
        let frame = sampleRate / 10
        var cut = start + bounds.latestCut
        var quietest = Float.greatestFiniteMagnitude
        for frameStart in stride(from: start + bounds.earliestCut, through: start + bounds.latestCut - frame, by: frame / 2) {
            let energy = samples[frameStart..<frameStart + frame].reduce(0) { $0 + $1 * $1 }
            if energy < quietest { quietest = energy; cut = frameStart + frame / 2 }
        }
        return cut
    }

    /// The first window of `samples`, which ends at `cut`, with the 3 seconds that follow it. Its
    /// transcript lends the window punctuation and casing (see `SpeechSeams`).
    public static func lookahead(_ samples: ArraySlice<Float>, cut: Int) -> ArraySlice<Float> {
        samples[..<min(cut + lookaheadSamples, samples.endIndex)]
    }
}

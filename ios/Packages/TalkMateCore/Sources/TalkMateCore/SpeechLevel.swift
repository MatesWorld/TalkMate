import Foundation

/// How loud speech is above the room's noise, for the waveform. One per recording: the noise floor
/// is measured from the recording itself.
public struct SpeechLevel: Sendable {
    /// The room's background level in dBFS. Taken from the first audio that is not digital silence.
    private var noiseFloor: Float?
    public init() {}

    /// The level of `samples`, from 0 to 1, which last `seconds`. The microphone has no automatic
    /// gain, so speech can be quiet in absolute terms. The floor drops to quiet input at once and
    /// rises 3 dB a second; the bars fill 36 dB above it, as on the desktop.
    public mutating func measure(_ samples: UnsafeBufferPointer<Float>, seconds: Float) -> Float {
        guard !samples.isEmpty else { return 0 }
        let db = 20 * log10(max(sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)), 1e-7))
        // A microphone just switched on can deliver digital silence first, which must not set the floor.
        if db > -100 { noiseFloor = max(-75, min(db, (noiseFloor ?? db) + 3 * seconds)) }
        return min(1, max(0, (db - (noiseFloor ?? -75) - 6) / 30))
    }
}

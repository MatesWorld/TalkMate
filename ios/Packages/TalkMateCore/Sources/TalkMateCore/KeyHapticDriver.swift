import Foundation

/// Strength of key-tap haptics in Settings › Keyboard › Feedback.
public enum KeyHapticStrength: String, CaseIterable, Sendable {
    case light
    case medium
    case strong

    public struct CoreHapticsProfile: Equatable, Sendable {
        public let intensity: Float
        public let sharpness: Float

        public init(intensity: Float, sharpness: Float) {
            self.intensity = intensity
            self.sharpness = sharpness
        }
    }

    public enum UIKitFallbackStyle: Equatable, Sendable {
        case rigid
        case medium
    }

    public struct UIKitFallbackSpec: Equatable, Sendable {
        public let style: UIKitFallbackStyle
        public let intensity: Double

        public init(style: UIKitFallbackStyle, intensity: Double) {
            self.style = style
            self.intensity = intensity
        }
    }

    public var title: String {
        switch self {
        case .light: "Light"
        case .medium: "Medium"
        case .strong: "Strong"
        }
    }

    /// Crisp transient Core Haptics pulse parameters matching Hex's `CoreHapticsKeyTickDriver`.
    public var coreHapticsProfile: CoreHapticsProfile {
        switch self {
        case .light: CoreHapticsProfile(intensity: 0.45, sharpness: 0.85)
        case .medium: CoreHapticsProfile(intensity: 0.75, sharpness: 0.85)
        case .strong: CoreHapticsProfile(intensity: 1.0, sharpness: 0.65)
        }
    }

    /// UIKit fallback impact style and intensity when Core Haptics is unavailable or interrupted.
    public var uiKitFallback: UIKitFallbackSpec {
        switch self {
        case .light: UIKitFallbackSpec(style: .rigid, intensity: 0.5)
        case .medium: UIKitFallbackSpec(style: .rigid, intensity: 0.8)
        case .strong: UIKitFallbackSpec(style: .medium, intensity: 1.0)
        }
    }
}

/// Only retry a failed tick once with a fresh engine. Repeated taps during the
/// cooldown use UIKit without attempting to build another engine.
struct KeyHapticRetry {
    private var retryAt: TimeInterval = -.infinity

    func ready(at now: TimeInterval) -> Bool { now >= retryAt }

    mutating func play(now: () -> TimeInterval, attempt: () -> Bool, reset: () -> Void) -> Bool {
        guard ready(at: now()) else { return false }
        if attempt() { return true }
        reset()
        if attempt() { return true }
        reset()
        retryAt = now() + 0.5
        return false
    }
}

#if os(iOS)
import CoreHaptics
import UIKit

/// Key-tap haptic driver backed by Core Haptics (`CHHapticEngine`) with UIKit fallback.
///
/// Prebuilds one transient `CHHapticPatternPlayer` per `KeyHapticStrength`, sets
/// `playsHapticsOnly = true` and `isAutoShutdownEnabled = true`, handles engine stops and
/// resets, enforces a 0.5s retry cooldown on failure, and falls back to UIKit rigid/medium
/// impact feedback when Core Haptics is unavailable or temporarily interrupted.
@MainActor
public final class CoreHapticsKeyTickDriver {
    private let supportsHaptics: Bool
    private var engine: CHHapticEngine?
    private var players: [KeyHapticStrength: CHHapticPatternPlayer] = [:]
    private var needsStart = true
    private var needsRebuild = false
    private var retry = KeyHapticRetry()
    private var fallbackGenerator: UIImpactFeedbackGenerator?
    private var fallbackStyle: KeyHapticStrength.UIKitFallbackStyle?

    public init(supportsHaptics: Bool = CHHapticEngine.capabilitiesForHardware().supportsHaptics) {
        self.supportsHaptics = supportsHaptics
    }

    public var hasActiveEngine: Bool {
        engine != nil
    }

    /// Warms the Core Haptics engine asynchronously when the keyboard appears.
    public func prepare() {
        guard retry.ready(at: ProcessInfo.processInfo.systemUptime), ensureReady(), needsStart, let engine else { return }
        needsStart = false
        engine.start { [weak self] error in
            guard error != nil else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.needsStart = true
                }
            }
        }
    }

    /// Plays a key tick at `strength` via Core Haptics, falling back to UIKit impact feedback.
    public func tick(strength: KeyHapticStrength) {
        if supportsHaptics, retry.play(
            now: { ProcessInfo.processInfo.systemUptime },
            attempt: { playIfReady(strength: strength) },
            reset: { tearDownCoreHaptics() }
        ) { return }
        playUIKitFallback(strength: strength)
    }

    /// Stops the engine and releases prebuilt players and fallback generators.
    public func tearDown() {
        tearDownCoreHaptics()
        fallbackGenerator = nil
        fallbackStyle = nil
    }

    private func tearDownCoreHaptics() {
        players.removeAll()
        engine?.stop(completionHandler: nil)
        engine = nil
        needsStart = true
        needsRebuild = false
    }

    private func playUIKitFallback(strength: KeyHapticStrength) {
        let spec = strength.uiKitFallback
        let uiStyle: UIImpactFeedbackGenerator.FeedbackStyle = spec.style == .medium ? .medium : .rigid
        let generator: UIImpactFeedbackGenerator
        if let existing = fallbackGenerator, fallbackStyle == spec.style {
            generator = existing
        } else {
            let created = UIImpactFeedbackGenerator(style: uiStyle)
            fallbackGenerator = created
            fallbackStyle = spec.style
            generator = created
        }
        generator.impactOccurred(intensity: CGFloat(spec.intensity))
        generator.prepare()
    }

    private func playIfReady(strength: KeyHapticStrength) -> Bool {
        guard ensureReady(), let engine else { return false }
        if needsStart {
            do {
                try engine.start()
                needsStart = false
            } catch {
                needsStart = true
                return false
            }
        }
        guard let player = players[strength] else { return false }
        do {
            try player.start(atTime: CHHapticTimeImmediate)
            return true
        } catch {
            needsStart = true
            return false
        }
    }

    private func ensureReady() -> Bool {
        guard supportsHaptics else { return false }
        if engine == nil {
            do {
                let created = try CHHapticEngine()
                created.playsHapticsOnly = true
                created.isAutoShutdownEnabled = true
                created.stoppedHandler = { [weak self] _ in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.needsStart = true
                        }
                    }
                }
                created.resetHandler = { [weak self] in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.handleReset()
                        }
                    }
                }
                engine = created
                needsStart = true
                needsRebuild = true
            } catch {
                return false
            }
        }
        if needsRebuild || players.isEmpty {
            guard let engine else { return false }
            var built: [KeyHapticStrength: CHHapticPatternPlayer] = [:]
            do {
                for strength in KeyHapticStrength.allCases {
                    let profile = strength.coreHapticsProfile
                    let event = CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: profile.intensity),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: profile.sharpness),
                        ],
                        relativeTime: 0
                    )
                    let pattern = try CHHapticPattern(events: [event], parameters: [])
                    built[strength] = try engine.makePlayer(with: pattern)
                }
                players = built
                needsRebuild = false
            } catch {
                players.removeAll()
                needsRebuild = true
                return false
            }
        }
        return !players.isEmpty
    }

    private func handleReset() {
        players.removeAll()
        needsRebuild = true
        needsStart = true
    }
}
#endif

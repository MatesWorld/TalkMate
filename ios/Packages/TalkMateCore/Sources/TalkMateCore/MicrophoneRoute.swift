import Foundation

/// The kind of audio input port offered by the system audio session.
public enum MicrophonePortKind: Sendable, Equatable {
    case headsetMic
    case usbAudio
    case carAudio
    case bluetoothHFP
    case bluetoothLE
    case builtInMic
    case other
}

/// An available microphone input, modeled as a cross-platform value for routing policy and tests.
public struct MicrophoneInput: Sendable, Equatable {
    public let id: String
    public let name: String
    public let kind: MicrophonePortKind

    public init(id: String, name: String, kind: MicrophonePortKind) {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

/// The `AVAudioSession.Mode` choice for keyboard dictation.
public enum AudioSessionModeChoice: Sendable, Equatable {
    /// `.default` on iOS, required for `.bluetoothHighQualityRecording`.
    case standard
    /// `.measurement` on iOS, for raw capture without voice processing.
    case measurement
}

/// The audio session category options and mode chosen before WebKit capture starts.
public struct AudioSessionPlan: Sendable, Equatable {
    public let mode: AudioSessionModeChoice
    public let allowBluetoothHFP: Bool
    public let bluetoothHighQualityRecording: Bool
    public let allowBluetoothA2DP: Bool
    public let mixWithOthers: Bool
    public let defaultToSpeaker: Bool

    public init(
        mode: AudioSessionModeChoice,
        allowBluetoothHFP: Bool,
        bluetoothHighQualityRecording: Bool,
        allowBluetoothA2DP: Bool,
        mixWithOthers: Bool,
        defaultToSpeaker: Bool
    ) {
        self.mode = mode
        self.allowBluetoothHFP = allowBluetoothHFP
        self.bluetoothHighQualityRecording = bluetoothHighQualityRecording
        self.allowBluetoothA2DP = allowBluetoothA2DP
        self.mixWithOthers = mixWithOthers
        self.defaultToSpeaker = defaultToSpeaker
    }

    /// Fallback plan when `.bluetoothHighQualityRecording` is rejected by `AVAudioSession.setCategory`.
    public var fallbackWithoutHighQuality: AudioSessionPlan? {
        guard bluetoothHighQualityRecording else { return nil }
        return AudioSessionPlan(
            mode: .measurement,
            allowBluetoothHFP: allowBluetoothHFP,
            bluetoothHighQualityRecording: false,
            allowBluetoothA2DP: allowBluetoothA2DP,
            mixWithOthers: mixWithOthers,
            defaultToSpeaker: defaultToSpeaker
        )
    }
}

/// Pure routing and session-configuration policy for keyboard dictation microphones.
public enum MicrophoneRoute {
    /// Audio session configuration for the user's microphone choice.
    ///
    /// When `allowBluetooth` is false (built-in microphone), A2DP stereo output stays active and
    /// Bluetooth hands-free input is excluded so AirPods keep full-quality playback.
    /// When `allowBluetooth` is true (headset), iOS 26+ asks for full-bandwidth AirPods recording
    /// (`.bluetoothHighQualityRecording` with `.default` mode) and falls back to HFP + `.measurement`.
    public static func plan(allowBluetooth: Bool, highQualityAvailable: Bool = true) -> AudioSessionPlan {
        guard allowBluetooth else {
            return AudioSessionPlan(
                mode: .measurement,
                allowBluetoothHFP: false,
                bluetoothHighQualityRecording: false,
                allowBluetoothA2DP: true,
                mixWithOthers: true,
                defaultToSpeaker: true
            )
        }
        let highQuality = highQualityAvailable
        return AudioSessionPlan(
            mode: highQuality ? .standard : .measurement,
            allowBluetoothHFP: true,
            bluetoothHighQualityRecording: highQuality,
            allowBluetoothA2DP: true,
            mixWithOthers: true,
            defaultToSpeaker: true
        )
    }

    /// Picks the preferred input from the system's available inputs.
    public static func pickInput(from inputs: [MicrophoneInput], allowBluetooth: Bool) -> MicrophoneInput? {
        let order: [MicrophonePortKind] = allowBluetooth
            ? [.headsetMic, .usbAudio, .carAudio, .bluetoothHFP, .bluetoothLE, .builtInMic]
            : [.builtInMic]
        for kind in order {
            if let input = inputs.first(where: { $0.kind == kind }) {
                return input
            }
        }
        return nil
    }
}

/// Decision for restoring other apps' audio after WebKit releases its capture session.
public enum InterruptedAudioRestore: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        /// Other audio is still playing (possibly ducked): pulse `.playback` with `.mixWithOthers`
        /// so unducking does not create a fresh interruption.
        case mixAndDeactivate
        /// Other audio was paused: pulse `.playback` without `.mixWithOthers` and notify others
        /// on deactivation so players can resume.
        case activateAndDeactivate
    }

    public static func restore(wasPlayingAtStart: Bool, isOtherAudioPlayingNow: Bool) -> Action? {
        guard wasPlayingAtStart else { return nil }
        return isOtherAudioPlayingNow ? .mixAndDeactivate : .activateAndDeactivate
    }
}

#if os(iOS)
import AVFAudio

public extension MicrophonePortKind {
    init(_ port: AVAudioSession.Port) {
        switch port {
        case .headsetMic: self = .headsetMic
        case .usbAudio: self = .usbAudio
        case .carAudio: self = .carAudio
        case .bluetoothHFP: self = .bluetoothHFP
        case .bluetoothLE: self = .bluetoothLE
        case .builtInMic: self = .builtInMic
        default: self = .other
        }
    }
}

public extension MicrophoneInput {
    init(_ description: AVAudioSessionPortDescription) {
        self.init(id: description.uid, name: description.portName, kind: MicrophonePortKind(description.portType))
    }
}

public extension AudioSessionModeChoice {
    var avAudioSessionMode: AVAudioSession.Mode {
        switch self {
        case .standard: .default
        case .measurement: .measurement
        }
    }
}

public extension AudioSessionPlan {
    var categoryOptions: AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = []
        if mixWithOthers { options.insert(.mixWithOthers) }
        if allowBluetoothA2DP { options.insert(.allowBluetoothA2DP) }
        if defaultToSpeaker { options.insert(.defaultToSpeaker) }
        if allowBluetoothHFP { options.insert(.allowBluetoothHFP) }
        if bluetoothHighQualityRecording {
            options.insert(.bluetoothHighQualityRecording)
        }
        return options
    }
}

public extension InterruptedAudioRestore.Action {
    var categoryOptions: AVAudioSession.CategoryOptions {
        switch self {
        case .mixAndDeactivate: [.mixWithOthers]
        case .activateAndDeactivate: []
        }
    }
}
#endif

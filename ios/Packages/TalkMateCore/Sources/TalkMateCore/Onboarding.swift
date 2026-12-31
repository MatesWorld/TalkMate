import Foundation

/// The screens of first-run setup. The step a person is on is saved by its number, so a new
/// screen takes the next free one and `next` alone holds the order.
public enum OnboardingStep: Int, CaseIterable, Sendable {
    case welcome = 0, keyboard = 1, paste = 6, microphone = 2, ai = 5, firstDictation = 3, done = 4

    /// The step after this one, passing over whatever is already set up, and over pasting while iOS
    /// has no Paste from Other Apps setting to show for TalkMate.
    public func next(keyboardAdded: Bool, pasteSettingAvailable: Bool, microphoneAllowed: Bool) -> Self {
        switch self {
        case .welcome where !keyboardAdded: .keyboard
        case .welcome where pasteSettingAvailable, .keyboard where pasteSettingAvailable: .paste
        case .welcome, .keyboard, .paste: microphoneAllowed ? .ai : .microphone
        case .microphone: .ai
        case .ai: .firstDictation
        case .firstDictation, .done: .done
        }
    }

    /// Whether the header says how far the models have downloaded; the welcome and the ending
    /// don't. The first dictation's own screen decides through `FirstDictationPhase.showsDownload`.
    public var showsDownload: Bool {
        switch self {
        case .keyboard, .paste, .microphone, .ai: true
        case .welcome, .firstDictation, .done: false
        }
    }

    /// Anyone whose keyboard already works has no setup left to do.
    public static func needed(completed: Bool, keyboardReady: Bool) -> Bool {
        !completed && !keyboardReady
    }
}

/// What the first dictation's screen asks for. Switching keyboards comes first because it needs
/// no models, so the download keeps running while the person does it. The keyboard then dictates
/// by itself.
public enum FirstDictationPhase: Equatable, Sendable {
    case switchKeyboard, downloading(Double), downloadFailed, speak

    public init(keyboardShown: Bool, modelsReady: Bool, progress: Double?) {
        if !keyboardShown { self = .switchKeyboard }
        else if !modelsReady { self = progress.map(Self.downloading) ?? .downloadFailed }
        else { self = .speak }
    }

    /// A progress bar has the screen to itself while something loads, so the header doesn't repeat it.
    public var showsDownload: Bool {
        if case .downloading = self { false } else { true }
    }
}

/// The download as people see it during setup: the files fill the first 90%, and getting them in
/// place the rest, so the wait reads as one download that reaches 100% only once dictation is ready.
public enum SetupProgress {
    public static let filesShare = 0.9

    /// The share shown while the files download, `files` being 0...1.
    public static func downloading(_ files: Double) -> Double { min(max(files, 0), 1) * filesShare }
}

public enum DownloadEstimate {
    /// Whole minutes left at the pace since `baseline`, where this launch picked the download up,
    /// once it has gone far enough to tell.
    public static func minutesLeft(progress: Double, from baseline: Double?, elapsed: Double) -> Int? {
        let start = baseline ?? 0
        guard progress - start >= 0.02, progress < 1, elapsed >= 3 else { return nil }
        return Int((elapsed / (progress - start) * (1 - progress) / 60).rounded(.up))
    }
}

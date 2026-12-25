import Foundation

/// Where a dictation's models run: in the keyboard's own process, or in the keyboard's GPU page,
/// whose memory iOS counts against the page's process rather than the keyboard. Only a model in
/// the keyboard's process needs room under the keyboard's limit.
public struct ModelPlacement: Equatable, Sendable {
    public var speechInPage: Bool
    public var cleanupInPage: Bool

    public init(speechInPage: Bool, cleanupInPage: Bool) {
        self.speechInPage = speechInPage
        self.cleanupInPage = cleanupInPage
    }

    /// Both models in the keyboard's process, as before the GPU page.
    public static let native = ModelPlacement(speechInPage: false, cleanupInPage: false)
    /// Both models in the GPU page.
    public static let page = ModelPlacement(speechInPage: true, cleanupInPage: true)
}

/// Governs memory headroom checks and the post-memory-warning cooldown inside the keyboard
/// extension so background preloads never push the extension back into a jetsam loop. The speech
/// checks are about the keyboard's own speech model, which loads only when the GPU page does not
/// run speech (`ModelPlacement`); the page's models need no room here.
public struct KeyboardMemoryPolicy: Equatable, Sendable {
    public static let megabyte = 1_048_576
    /// Headroom required before prewarming a new `WKWebView` (32 MiB).
    public static let webViewHeadroom = 32 * megabyte
    /// Cooldown after a memory warning before background reloads may resume (5 minutes).
    public static let reloadAfterWarning: TimeInterval = 300
    /// Base transcription headroom before adding per-second audio working memory (24 MiB).
    public static let baseTranscribeHeadroom = 24 * megabyte
    /// Conservative per-second working memory cost for 16 kHz audio during transcription (0.125 MiB/s).
    public static let audioCostPerSecond = megabyte / 8

    public private(set) var lastMemoryWarningAt: Date?

    public init(lastMemoryWarningAt: Date? = nil) {
        self.lastMemoryWarningAt = lastMemoryWarningAt
    }

    /// Records an iOS memory warning at `date`, activating the `reloadAfterWarning` cooldown.
    public mutating func recordMemoryWarning(at date: Date = Date()) {
        lastMemoryWarningAt = date
    }

    /// Whether the post-warning cooldown is still active at `now`.
    /// Keyboard reappearance must not clear this; only time passing expires it.
    public func isInCooldown(now: Date = Date()) -> Bool {
        guard let last = lastMemoryWarningAt else { return false }
        return now.timeIntervalSince(last) < Self.reloadAfterWarning
    }

    /// Headroom needed to transcribe `audioSeconds` of 16 kHz audio: `24 MiB + 0.125 MiB/s`.
    public static func transcribeHeadroom(audioSeconds: Double) -> Int {
        baseTranscribeHeadroom + Int(max(0, audioSeconds) * Double(audioCostPerSecond))
    }

    /// Whether `availableMemory` satisfies `required` bytes.
    /// `0` means iOS reports no extension limit (e.g. Simulator), which is treated as allowed.
    public static func hasHeadroom(_ required: Int, availableMemory: Int) -> Bool {
        availableMemory == 0 || availableMemory >= required
    }

    /// Whether the speech model has room to load: `requiredRoom` is free, or the cleanup model holds
    /// memory it can unload first. Speech wins: memory the cleanup model holds never blocks dictation.
    /// A cleanup model on the GPU page holds none here, so it is never unloadable.
    public static func speechHasRoom(requiredRoom: Int, availableMemory: Int, cleanupUnloadable: Bool) -> Bool {
        cleanupUnloadable || hasHeadroom(requiredRoom, availableMemory: availableMemory)
    }

    /// Whether to unload the cleanup model before the speech model loads: `requiredRoom` is not
    /// free, and the cleanup model holds memory it can unload.
    public static func unloadsCleanupForSpeech(requiredRoom: Int, availableMemory: Int, cleanupUnloadable: Bool) -> Bool {
        cleanupUnloadable && !hasHeadroom(requiredRoom, availableMemory: availableMemory)
    }

    /// Whether native cleanup, about to load after transcription, waits first for a native speech
    /// load still under way: only without room for both models' peaks, `cleanupRoom` and
    /// `speechRoom`. A cleanup model already loaded never waits.
    public static func cleanupWaitsForSpeechLoad(
        speechLoading: Bool,
        cleanupLoaded: Bool,
        cleanupRoom: Int,
        speechRoom: Int,
        availableMemory: Int
    ) -> Bool {
        speechLoading && !cleanupLoaded && !hasHeadroom(cleanupRoom + speechRoom, availableMemory: availableMemory)
    }

    /// Whether the keyboard may preload or load the speech model in the background. Memory the
    /// cleanup model can unload counts as room (`speechHasRoom`).
    public func canLoadSpeech(
        requiredRoom: Int = SpeechModel.balanced.keyboardRoom,
        availableMemory: Int,
        cleanupUnloadable: Bool = false,
        now: Date = Date()
    ) -> Bool {
        guard !isInCooldown(now: now) else { return false }
        return Self.speechHasRoom(requiredRoom: requiredRoom, availableMemory: availableMemory,
                                  cleanupUnloadable: cleanupUnloadable)
    }

    /// Whether the keyboard may prewarm a `WKWebView` ahead of dictation.
    public func canCreateWebView(availableMemory: Int, now: Date = Date()) -> Bool {
        guard !isInCooldown(now: now) else { return false }
        return Self.hasHeadroom(Self.webViewHeadroom, availableMemory: availableMemory)
    }

    /// Whether the keyboard may preload a cleanup model.
    /// Never runs concurrently with an in-flight speech load, during cooldown, or below `requiredRoom`.
    /// Never either while `speechMissing`: the dictation needs the speech model, which is neither
    /// loaded nor loading. The speech model loads first, and cleanup after transcription.
    /// Cleanup in the GPU page loads for the dictation without any of this: its memory is not the
    /// keyboard's. Speech in the GPU page neither loads nor needs room here, so it never holds a
    /// cleanup model in the keyboard back.
    public func canPreloadCleanup(
        speechLoading: Bool,
        speechMissing: Bool = false,
        requiredRoom: Int = CleanupModel.lite.keyboardRoom,
        availableMemory: Int,
        now: Date = Date(),
        placement: ModelPlacement = .native
    ) -> Bool {
        if placement.cleanupInPage { return true }
        if !placement.speechInPage, speechLoading || speechMissing { return false }
        guard !isInCooldown(now: now) else { return false }
        return Self.hasHeadroom(requiredRoom, availableMemory: availableMemory)
    }

    /// Whether the keyboard has enough headroom to transcribe `audioSeconds` of audio with its own
    /// speech model. The GPU page transcribes in the page's memory, with no such check.
    public func canTranscribe(audioSeconds: Double, availableMemory: Int) -> Bool {
        Self.hasHeadroom(Self.transcribeHeadroom(audioSeconds: audioSeconds), availableMemory: availableMemory)
    }

    /// Whether the keyboard has room to open its GPU page: the page's own view, in the keyboard's
    /// process, needs what the recording page needs. Its models live in the page's memory.
    public static func pageHasRoom(availableMemory: Int) -> Bool {
        hasHeadroom(webViewHeadroom, availableMemory: availableMemory)
    }

    /// Whether the keyboard may open its GPU page and load its models ahead of a dictation, as it
    /// appears. After a memory warning the phone is short of memory, so this waits out the
    /// cooldown; a dictation started meanwhile loads them (`pageHasRoom`).
    public func canPreloadPage(availableMemory: Int, now: Date = Date()) -> Bool {
        !isInCooldown(now: now) && Self.pageHasRoom(availableMemory: availableMemory)
    }
}

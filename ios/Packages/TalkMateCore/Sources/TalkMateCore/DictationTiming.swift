import Foundation

/// One recording, one monotonic Stop. Only the field owner reports a display,
/// after insertion. A negative first_ms means the draft was visible before Stop.
@MainActor
public final class DictationTiming {
    public enum Speech { case local, live, upload, computer, localFallback }
    public enum Display { case draft, final }

    private let stop: ContinuousClock.Instant
    private var speech: Speech?
    private var cleanup: CleanupPlace?
    private var seconds = 0
    private var transcript: Int?
    private var start: Int?
    private var end: Int?
    private var first: Display?
    public private(set) var firstMS: Int?
    public private(set) var finalMS: Int?

    public init(stop: ContinuousClock.Instant = .now) { self.stop = stop }

    private func ms(_ time: ContinuousClock.Instant) -> Int {
        Int((stop.duration(to: time) / .milliseconds(1)).rounded())
    }

    public func ready(_ route: Speech, seconds: Double, at time: ContinuousClock.Instant = .now) {
        speech = route
        self.seconds = Int(seconds.rounded())
        transcript = ms(time)
    }

    public func cleaning(at time: ContinuousClock.Instant = .now) {
        if start == nil { start = ms(time) }
    }

    public func finished(_ place: CleanupPlace, at time: ContinuousClock.Instant = .now) {
        cleanup = place
        if start != nil { end = ms(time) }
    }

    /// Returns one summary at final insertion. Repeated notifications are harmless.
    public func fieldVisible(_ display: Display, at time: ContinuousClock.Instant = .now) -> String? {
        guard finalMS == nil else { return nil }
        let elapsed = ms(time)
        if first == nil { first = display; firstMS = elapsed }
        guard display == .final else { return nil }
        finalMS = elapsed
        func value<T>(_ item: T?) -> String { item.map { String(describing: $0) } ?? "-" }
        return "dictation timing speech=\(value(speech)) seconds=\(seconds) cleanup=\(value(cleanup)) "
            + "transcript_ms=\(value(transcript)) cleanup_start_ms=\(value(start)) cleanup_end_ms=\(value(end)) "
            + "first=\(value(first)) first_ms=\(value(firstMS)) final_ms=\(elapsed)"
    }
}

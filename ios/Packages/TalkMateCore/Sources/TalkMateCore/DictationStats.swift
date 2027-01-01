import Foundation

/// Home's totals, the last seven days, and the streak, computed from history as the desktop's
/// `stats_from_days` does. History is kept for 30 days on iPhone, so streaks cannot be longer.
public struct DictationStats: Equatable, Sendable {
    public struct Day: Equatable, Sendable {
        public let date: Date
        public let words: Int
        public let dictations: Int
    }
    public let today: Day
    public let week: [Day]
    public let weekWords: Int
    public let weekDictations: Int
    /// Oldest first, ending today.
    public let activity: [Day]
    public let currentStreak: Int
    public let bestStreak: Int

    /// `entries` are each dictation's time and final text.
    public init(entries: [(date: Date, text: String)], now: Date, calendar: Calendar = .current, activityDays: Int = 30) {
        var totals: [Date: (words: Int, dictations: Int)] = [:]
        // Entries come in time order, so most share the day of the one before.
        var known: (day: Date, span: DateInterval)?
        for entry in entries {
            let words = Self.wordCount(entry.text)
            guard words > 0 else { continue }
            let day: Date
            if let known, known.span.start <= entry.date, entry.date < known.span.end {
                day = known.day
            } else {
                day = calendar.startOfDay(for: entry.date)
                known = calendar.dateInterval(of: .day, for: entry.date).map { (day, $0) }
            }
            totals[day, default: (0, 0)].words += words
            totals[day, default: (0, 0)].dictations += 1
        }
        let today = calendar.startOfDay(for: now)
        func day(_ offset: Int) -> Day {
            let date = calendar.date(byAdding: .day, value: -offset, to: today) ?? today
            let total = totals[date] ?? (0, 0)
            return Day(date: date, words: total.words, dictations: total.dictations)
        }
        self.today = day(0)
        week = (0..<7).reversed().map(day)
        weekWords = week.reduce(0) { $0 + $1.words }
        weekDictations = week.reduce(0) { $0 + $1.dictations }
        activity = (0..<activityDays).reversed().map(day)

        let active = Set(totals.filter { $0.value.dictations > 0 }.keys)
        // Consecutive active days ending today, or ending yesterday before today's first dictation.
        var cursor = active.contains(today) ? today : (calendar.date(byAdding: .day, value: -1, to: today) ?? today)
        var current = 0
        while active.contains(cursor) {
            current += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = previous
        }
        currentStreak = current
        var best = 0, run = 0
        var previous: Date?
        for date in active.sorted() {
            run = previous.flatMap { calendar.date(byAdding: .day, value: 1, to: $0) } == date ? run + 1 : 1
            best = max(best, run)
            previous = date
        }
        bestStreak = best
    }

    /// The runs of text between whitespace. Splitting reads whole characters, which is slow, so text
    /// made only of characters that are one scalar each is counted by its scalars, with the same count.
    static func wordCount(_ text: String) -> Int {
        var words = 0, inWord = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x20, 0x09...0x0D:
                inWord = false
            // ASCII, the accented Latin letters, and dashes, curly quotes, bullets and the ellipsis.
            case 0..<0x80, 0xC0...0x24F, 0x2010...0x2027:
                if !inWord { words += 1 }
                inWord = true
            default:
                return text.split(whereSeparator: \.isWhitespace).count
            }
        }
        return words
    }
}

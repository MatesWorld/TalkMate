import Foundation

public struct UsageTotals: Sendable {
    public private(set) var requests = 0
    public private(set) var seconds = 0.0
    public private(set) var input = 0
    public private(set) var cached = 0
    public private(set) var output = 0
    public private(set) var cost = 0.0
    public private(set) var priced = 0
    public private(set) var estimated = false

    public init() {}

    mutating func add(_ request: CloudUsage, price: Double?) {
        requests += 1
        seconds += request.seconds ?? 0
        input += (request.tokens?.input ?? 0) + (request.audioTokens ?? 0)
        cached += request.tokens?.cached ?? 0
        output += request.tokens?.output ?? 0
        estimated = estimated || request.estimated
        if let price { cost += price; priced += 1 }
    }
}

/// Rebuild with the current calendar so moving time zones doesn't shift the chart out of alignment.
public struct UsageSummary: Sendable {
    public struct Period: Identifiable, Sendable {
        public let id: Date
        public fileprivate(set) var total = UsageTotals()
        public fileprivate(set) var providers: [String: UsageTotals] = [:]
    }

    public struct Model: Hashable, Sendable {
        public let provider: String
        public let name: String
        public let speech: Bool
        public let includesCleanup: Bool
    }

    public private(set) var total = UsageTotals()
    public private(set) var periods: [Period]
    public private(set) var providers: [String: UsageTotals] = [:]
    public private(set) var models: [Model: UsageTotals] = [:]

    /// `prices` gives each request its cost. Without them, nothing has one.
    public init(_ requests: [CloudUsage], days: Int, hidden: Set<String> = [], prices: CloudPrices? = nil,
                now: Date = Date(), calendar: Calendar = .current) {
        let hourly = days == 1
        let count = hourly ? 24 : days
        let unit: Calendar.Component = hourly ? .hour : .day
        let last = calendar.dateInterval(of: unit, for: now)?.start ?? now
        periods = (0..<count).compactMap { offset in
            calendar.date(byAdding: unit, value: offset + 1 - count, to: last).map { Period(id: $0) }
        }
        guard let start = periods.first?.id else { return }
        var indices: [Date: Int] = [:]
        for (index, period) in periods.enumerated() { indices[period.id] = index }
        for request in requests where request.date >= start && request.date <= now {
            guard let date = calendar.dateInterval(of: unit, for: request.date)?.start,
                  let index = indices[date] else { continue }
            let price = prices?.cost(of: request)
            // Keep hidden providers in the legend so the user can turn them back on.
            let provider = request.provider
            providers[provider, default: .init()].add(request, price: price)
            guard !hidden.contains(provider) else { continue }
            let model = Model(provider: provider, name: request.model, speech: request.seconds != nil,
                              includesCleanup: request.includesCleanup)
            models[model, default: .init()].add(request, price: price)
            periods[index].providers[provider, default: .init()].add(request, price: price)
            periods[index].total.add(request, price: price)
            total.add(request, price: price)
        }
    }
}

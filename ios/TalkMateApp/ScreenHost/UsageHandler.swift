import Foundation
import TalkMateCore
import TalkMateScreenContract
import TalkMateStorage

/// `usage.*`: this device's cloud requests, summed by `UsageSummary` as Settings › Usage shows them.
@MainActor
final class UsageHandler {
    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        handlers.answer(.usageGet) { (query: Wire.UsageQuery) in
            guard [1, 7, 30, 90].contains(query.days), query.hidden.count <= 32,
                  query.hidden.allSatisfy({ $0.utf8.count <= 64 }) else { throw BridgeError.badParams }
            let rows: [CloudUsage]
            do {
                rows = try await Task.detached(priority: .userInitiated) { try SharedContainer.usage().recent() }.value
            } catch { throw BridgeError.failed }
            let now = Date()
            let usage = UsageSummary(rows, days: query.days, hidden: Set(query.hidden), prices: await PriceList.shared.saved(), now: now)
            // The answer goes with the saved prices. Newer ones arrive when they are due, and the
            // screens ask again.
            Task {
                if await PriceList.shared.refreshed(for: rows) != nil { app.emit(.usagePricesChanged, nil) }
            }
            return Wire.Usage(now: now, total: Self.wire(usage.total),
                              periods: usage.periods.map { Wire.UsagePeriod(start: $0.id, total: Self.wire($0.total), providers: $0.providers.mapValues(Self.wire)) },
                              providers: usage.providers.mapValues(Self.wire),
                              models: usage.models.map { model, total in
                                  Wire.UsageModel(provider: model.provider, name: model.name, speech: model.speech,
                                                  includesCleanup: model.includesCleanup, total: Self.wire(total))
                              }.sorted { ($0.provider, $0.name, $0.speech ? 0 : 1) < ($1.provider, $1.name, $1.speech ? 0 : 1) })
        }
    }

    private static func wire(_ totals: UsageTotals) -> Wire.UsageTotals {
        Wire.UsageTotals(requests: totals.requests, seconds: totals.seconds, input: totals.input, cached: totals.cached,
                         output: totals.output, cost: totals.cost, priced: totals.priced, estimated: totals.estimated)
    }
}

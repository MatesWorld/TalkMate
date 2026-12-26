import Charts
import SwiftUI
import TalkMateCore
import TalkMateStorage

private enum UsageMetric: String, CaseIterable {
    case requests = "Requests", minutes = "Minutes", tokens = "Tokens", cost = "Cost"

    func value(_ totals: UsageTotals) -> Double {
        switch self {
        case .requests: Double(totals.requests)
        case .minutes: totals.seconds / 60
        case .tokens: Double(totals.input + totals.output)
        case .cost: totals.cost
        }
    }

    func formatted(_ totals: UsageTotals) -> String {
        switch self {
        case .requests: return totals.requests.formatted()
        case .minutes:
            if totals.seconds > 0 && totals.seconds < 0.6 { return "<0.01" }
            return value(totals).formatted(.number.precision(.fractionLength(0...2)))
        case .tokens:
            guard totals.input + totals.output > 0 else { return "—" }
            return (totals.estimated ? "≈ " : "") + (totals.input + totals.output).formatted()
        case .cost:
            guard totals.priced > 0 else { return "—" }
            if totals.cost > 0 && totals.cost < 0.0001 { return "<$0.0001" }
            // Two decimals from one cent up. A smaller amount keeps the digits that show it.
            return totals.cost.formatted(.currency(code: "USD").precision(.fractionLength(totals.cost >= 0.01 ? 2...2 : 2...4)))
        }
    }
}

struct UsageView: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("usage.days") private var days = 30
    @AppStorage("usage.metric") private var metric = UsageMetric.requests
    @AppStorage("usage.hiddenProviders") private var hiddenIDs = ""
    @State private var requests: [CloudUsage] = []
    /// What the requests cost. Nil until the price list is saved or downloaded.
    @State private var prices: CloudPrices?
    @State private var now = Date()
    @State private var loaded = false
    @State private var failed = false
    @State private var wide = false
    @State private var byTime = false

    private var hidden: Set<String> { Set(hiddenIDs.split(separator: ",").map(String.init)) }
    private var hourly: Bool { days == 1 }
    private var sideBySide: Bool { wide && !typeSize.isAccessibilitySize }

    var body: some View {
        let usage = UsageSummary(requests, days: days, hidden: hidden, prices: prices, now: now)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if sideBySide {
                    HStack(spacing: 12) { windowPicker; metricPicker }
                } else {
                    metricPicker
                    windowPicker
                }
                if failed {
                    Button("Couldn’t load usage. Try again") { Task { await reload() } }
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                if loaded {
                    overview(usage)
                    if usage.total.requests > 0 {
                        totals(usage.total)
                        breakdown(usage)
                    }
                    Text("Only completed cloud requests from TalkMate and its keyboard on this device are included. API costs use standard USD rates and exclude subscriptions and unpriced models.")
                        .font(.sans(.footnote)).foregroundStyle(Palette.muted)
                    // A connected ChatGPT plan is limited at OpenAI, so the page leads there.
                    if ChatGPT.status == .connected { ChatGPTUsageRow() }
                } else if !failed {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 156)
                }
            }
            .frame(maxWidth: 1080, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .foregroundStyle(Palette.text)
            .monospacedDigit()
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 740 } action: { wide = $0 }
        .canvasBackground()
        .navigationTitle("Usage")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await reload() }
        .task(id: phase) {
            guard phase == .active else { return }
            await reload()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                now = Date()
            }
        }
    }

    private func reload() async {
        do {
            let rows = try await Task.detached(priority: .userInitiated) {
                try SharedContainer.usage().recent()
            }.value
            let saved = await PriceList.shared.saved()
            guard !Task.isCancelled else { return }
            requests = rows
            if let saved { prices = saved }
            now = Date()
            loaded = true
            failed = false
            // The page shows with the saved prices. Newer ones arrive when they are due.
            if let newer = await PriceList.shared.refreshed(for: rows) { prices = newer }
        } catch { failed = true }
    }

    private var metricPicker: some View {
        SegmentedChoice(selection: $metric, options: UsageMetric.allCases, title: \.rawValue)
            .accessibilityElement(children: .contain).accessibilityLabel("Usage metric")
    }

    private var windowPicker: some View {
        SegmentedChoice(selection: $days, options: [1, 7, 30, 90], title: { $0 == 1 ? "24h" : "\($0)d" },
                        spoken: { $0 == 1 ? "Last 24 hours" : "Last \($0) days" })
            .accessibilityElement(children: .contain).accessibilityLabel("Usage period")
    }

    @ViewBuilder private func overview(_ usage: UsageSummary) -> some View {
        let ids = usage.providers.keys.sorted()
        if sideBySide {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 16) {
                    headline(usage.total)
                    providerRows(ids, usage)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading).card()
                VStack(alignment: .leading, spacing: 16) {
                    Text("\(hourly ? "Hourly" : "Daily") \(metric.rawValue.lowercased())").font(.sans(.subheadline, .medium))
                    graph(usage, ids: ids)
                }
                .padding(16).frame(maxWidth: .infinity).card()
            }
        } else {
            VStack(alignment: .leading, spacing: 16) {
                headline(usage.total)
                graph(usage, ids: ids)
                providerRows(ids, usage)
            }
            .padding(16).card()
        }
    }

    private func headline(_ totals: UsageTotals) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(metric.formatted(totals)).font(.sans(.largeTitle, .medium)).lineLimit(1).minimumScaleFactor(0.6)
            Text(metric == .requests ? "Cloud requests" : "\(totals.requests.formatted()) \(totals.requests == 1 ? "request" : "requests") · \(metric == .cost ? "API estimate" : metric.rawValue)")
                .font(.sans(.subheadline)).foregroundStyle(Palette.muted)
        }
        .accessibilityElement(children: .combine)
    }

    private func providerRows(_ ids: [String], _ usage: UsageSummary) -> some View {
        VStack(spacing: 0) {
            ForEach(ids, id: \.self) { id in
                let off = hidden.contains(id)
                Button {
                    var next = hidden
                    if off { next.remove(id) } else { next.insert(id) }
                    hiddenIDs = next.sorted().joined(separator: ",")
                } label: {
                    HStack(spacing: 10) {
                        Circle().fill(tone(id, ids)).frame(width: 9, height: 9)
                        Text(providerName(id)).strikethrough(off)
                        Spacer(minLength: 4)
                        Text(metric.formatted(usage.providers[id] ?? .init())).font(.sans(.subheadline, .medium))
                    }
                    .font(.sans(.subheadline))
                    .opacity(off ? 0.5 : 1).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(off ? "Hidden" : "Included")
                .accessibilityHint(off ? "Show this provider" : "Hide this provider")
            }
        }
    }

    @ViewBuilder private func graph(_ usage: UsageSummary, ids: [String]) -> some View {
        let height: CGFloat = sideBySide ? 260 : 156
        if metric.value(usage.total) > 0 {
            UsageChart(periods: usage.periods, providers: ids.filter { !hidden.contains($0) },
                       colors: ids, metric: metric, hourly: hourly, height: height)
                .id("\(metric.rawValue)-\(days)-\(hiddenIDs)")
        } else {
            Text(emptyMessage(usage))
                .multilineTextAlignment(.center).font(.sans(.subheadline)).foregroundStyle(Palette.muted)
                .frame(maxWidth: .infinity, minHeight: height)
        }
    }

    private func emptyMessage(_ usage: UsageSummary) -> String {
        if usage.providers.isEmpty { return "No cloud activity in this period." }
        if usage.total.requests == 0 { return "Tap a provider to show its usage." }
        switch metric {
        case .cost: return "No priced API requests in this period."
        case .minutes: return "No cloud transcription in this period."
        case .tokens: return "No token counts available for these requests."
        case .requests: return "No requests in this period."
        }
    }

    private func totals(_ total: UsageTotals) -> some View {
        let count = typeSize.isAccessibilitySize ? 1 : (sideBySide ? 4 : 2)
        return VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Totals")
            VStack(alignment: .leading, spacing: 16) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: count), alignment: .leading, spacing: 18) {
                    ForEach(UsageMetric.allCases, id: \.self) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item == .cost ? "API estimate" : item.rawValue).font(.sans(.footnote)).foregroundStyle(Palette.muted)
                            Text(item.formatted(total)).font(.sans(.title2, .medium)).lineLimit(1).minimumScaleFactor(0.6)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                if total.input + total.output > 0 {
                    Divider().overlay(Palette.border)
                    tokenDetails(total)
                    if total.estimated {
                        Text("≈ includes text token estimates where the provider didn’t return counts.")
                            .font(.sans(.footnote)).foregroundStyle(Palette.muted)
                    }
                }
            }
            .padding(16).card()
        }
    }

    private func breakdown(_ usage: UsageSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle("Breakdown")
                Spacer()
                SegmentedChoice(selection: $byTime, options: [false, true], title: { $0 ? (hourly ? "Hour" : "Day") : "Model" })
                    .frame(maxWidth: 160)
                    .accessibilityElement(children: .contain).accessibilityLabel("Breakdown")
            }
            LazyVStack(spacing: 0) {
                if byTime {
                    ForEach(usage.periods.reversed().filter { $0.total.requests > 0 }) { period in
                        UsageRow(title: periodLabel(period.id, hourly: hourly), detail: nil, metric: metric,
                                 totals: period.total, overall: usage.total)
                    }
                } else {
                    let keys = usage.models.keys.sorted { a, b in
                        let left = metric.value(usage.models[a] ?? .init())
                        let right = metric.value(usage.models[b] ?? .init())
                        return left == right ? (a.provider, a.name, a.activity) < (b.provider, b.name, b.activity) : left > right
                    }
                    ForEach(keys, id: \.self) { model in
                        UsageRow(title: model.name.isEmpty ? providerName(model.provider) : model.name,
                                 detail: providerName(model.provider) + " · " + model.activity,
                                 metric: metric, totals: usage.models[model] ?? .init(), overall: usage.total)
                    }
                }
            }
            .padding(.horizontal, 16).card()
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.sans(.title3, .medium)).accessibilityAddTraits(.isHeader)
    }
}

private extension UsageSummary.Model {
    var activity: String {
        if includesCleanup { return "Transcription + AI Text Cleanup" }
        return speech ? "Transcription" : "AI Text Cleanup"
    }
}

private struct UsageRow: View {
    let title: String
    let detail: String?
    let metric: UsageMetric
    let totals: UsageTotals
    let overall: UsageTotals

    var body: some View {
        let denominator = metric.value(overall)
        let share = denominator > 0 ? metric.value(totals) / denominator : 0
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(UsageMetric.allCases, id: \.self) { item in
                    LabeledContent(item.rawValue, value: item.formatted(totals))
                }
                if totals.input + totals.output > 0 { tokenDetails(totals) }
            }
            .font(.sans(.footnote)).padding(.vertical, 10)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.sans(.subheadline, .medium))
                    Spacer(minLength: 4)
                    Text(metric.formatted(totals)).font(.sans(.subheadline, .medium)).fixedSize()
                }
                if let detail { Text(detail).font(.sans(.footnote)).foregroundStyle(Palette.muted) }
                if denominator > 0 {
                    HStack {
                        ProgressView(value: min(1, share)).tint(Palette.accent)
                        Text(share.formatted(.percent.precision(.fractionLength(0...1))))
                            .font(.sans(.caption)).foregroundStyle(Palette.muted)
                    }
                }
            }
        }
        .padding(.vertical, 12)
    }
}

private func tokenDetails(_ totals: UsageTotals) -> some View {
    VStack(spacing: 8) {
        LabeledContent("Uncached input", value: (totals.input - totals.cached).formatted())
        LabeledContent("Cached input", value: totals.cached.formatted())
        LabeledContent("Output", value: totals.output.formatted())
    }
    .font(.sans(.footnote))
}

private func providerName(_ id: String) -> String {
    if let api = APIProvider(serverID: id) { return "\(api.name) API" }
    switch id {
    case "codex": return "Codex"
    case "claude_code": return "Claude Code"
    case "chatgpt": return "ChatGPT"
    case "antigravity": return "Antigravity"
    default: return id
    }
}

private func tone(_ id: String, _ ids: [String]) -> Color {
    let shades = [Palette.text, Palette.muted, Palette.accentMuted, Palette.secondary, Palette.muted.opacity(0.6)]
    return shades[(ids.firstIndex(of: id) ?? 0) % shades.count]
}

private func periodLabel(_ date: Date, hourly: Bool) -> String {
    date.formatted(date: .abbreviated, time: hourly ? .shortened : .omitted)
}

private struct UsageChart: View {
    let periods: [UsageSummary.Period]
    let providers: [String]
    let colors: [String]
    let metric: UsageMetric
    let hourly: Bool
    let height: CGFloat
    @State private var selected: Int?

    var body: some View {
        VStack(spacing: 8) {
            Chart {
                ForEach(periods.indices, id: \.self) { index in
                    let period = periods[index]
                    ForEach(providers, id: \.self) { provider in
                        let totals = period.providers[provider] ?? UsageTotals()
                        BarMark(x: .value("Time", index), y: .value(metric.rawValue, metric.value(totals)))
                            .foregroundStyle(tone(provider, colors))
                            .cornerRadius(Corner.small)
                            .opacity(selected == nil || selected == index ? 1 : 0.45)
                            .accessibilityLabel(periodLabel(period.id, hourly: hourly) + ", " + providerName(provider))
                            .accessibilityValue(metric.formatted(totals))
                    }
                }
            }
            .chartXAxis(.hidden).chartYAxis(.hidden)
            .chartXSelection(value: $selected)
            .frame(height: height)
            HStack {
                if let first = periods.first, let last = periods.last {
                    Text(axisLabel(first.id))
                    Spacer()
                    Text(axisLabel(last.id))
                }
            }
            .font(.sans(.caption)).foregroundStyle(Palette.muted)
            if let selected, periods.indices.contains(selected) {
                LabeledContent(periodLabel(periods[selected].id, hourly: hourly), value: metric.formatted(periods[selected].total))
                    .font(.sans(.footnote, .medium))
            }
        }
    }

    private func axisLabel(_ date: Date) -> String {
        hourly ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.month(.abbreviated).day())
    }
}

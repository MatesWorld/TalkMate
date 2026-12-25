import Foundation
internal import TalkMateBridge

/// What cloud models cost, from LiteLLM's public price list, as the desktop reads it (`core/`,
/// `prices.rs`). TalkMate keeps no prices of its own: a model the list does not price shows no
/// cost. The app downloads the list and saves a small copy; nothing here touches the network.
public struct CloudPrices: Sendable {
    /// The list, and the same file through GitHub's API for when the first cannot be reached.
    public static let source = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!
    public static let fallback = URL(string: "https://api.github.com/repos/BerriAI/litellm/contents/model_prices_and_context_window.json?ref=main")!

    private let table: CloudPriceTable

    /// The prices in the list as downloaded, or in a saved copy. Nil when it prices nothing.
    public init?(document: Data) {
        guard let table = readCloudPrices(document: document) else { return nil }
        self.table = table
    }

    /// The list is a few megabytes. A download many times that is not it.
    public static let largestDownload = 32 << 20

    /// The copy to keep: only the prices TalkMate can use, a few kilobytes.
    public var saved: Data { Data(table.saved().utf8) }

    public func lists(_ model: String) -> Bool { table.lists(model: model) }

    /// What `request` cost at today's standard rates in USD. Nil for a plan's request, a model
    /// without a price, and a recording that is priced by tokens its provider did not count.
    public func cost(of request: CloudUsage) -> Double? {
        guard let model = request.pricedModel else { return nil }
        let tokens = request.tokens
        return table.cost(model: model, spent: CloudSpent(
            audioSeconds: request.seconds ?? 0,
            audioInputTokens: UInt64(max(0, request.audioTokens ?? 0)),
            inputTokens: UInt64(tokens?.input ?? 0),
            cachedInputTokens: UInt64(tokens?.cached ?? 0),
            outputTokens: UInt64(tokens?.output ?? 0)))
    }
}

/// When the price list is downloaded again. A saved list is used at once and kept a day. A model
/// it lacks may be new, so the list is fetched early for it, once for each model, and never
/// within a minute of the last download or failure. The app saves `searchedFor` with the list, so
/// a model no list prices does not cause a download each time TalkMate starts.
public struct PriceRefresh: Sendable {
    public static let keptFor: TimeInterval = 86400
    public static let floor: TimeInterval = 60

    /// When the list in use was downloaded. Nil without one.
    public var fetched: Date?
    private var failed: Date?
    /// The models the list in use was downloaded for, or looked through for, and lacks.
    public private(set) var searchedFor: Set<String>

    public init(fetched: Date? = nil, searchedFor: Set<String> = []) {
        (self.fetched, self.searchedFor) = (fetched, searchedFor)
    }

    /// The models `requests` could be priced by that `prices` does not list.
    public static func unlisted(_ requests: [CloudUsage], in prices: CloudPrices?) -> Set<String> {
        Set(requests.compactMap(\.pricedModel).filter { !(prices?.lists($0) ?? false) })
    }

    /// Whether to download now, for a Usage page that shows `unlisted` without a price.
    public mutating func due(unlisted: Set<String>, now: Date = Date()) -> Bool {
        if let failed, Self.within(Self.floor, of: failed, now) { return false }
        guard let fetched else { return true }
        guard !unlisted.isSubset(of: searchedFor) else { return !Self.within(Self.keptFor, of: fetched, now) }
        // A list this new was already looked through for them.
        guard !Self.within(Self.floor, of: fetched, now) else {
            searchedFor.formUnion(unlisted)
            return false
        }
        return true
    }

    /// A download gave a list, which still lacks `unlisted`.
    public mutating func succeeded(unlisted: Set<String>, now: Date = Date()) {
        (fetched, failed) = (now, nil)
        searchedFor = unlisted
    }

    public mutating func failed(now: Date = Date()) { failed = now }

    /// A clock that was set back counts as time passed.
    private static func within(_ interval: TimeInterval, of date: Date, _ now: Date) -> Bool {
        (0..<interval).contains(now.timeIntervalSince(date))
    }
}

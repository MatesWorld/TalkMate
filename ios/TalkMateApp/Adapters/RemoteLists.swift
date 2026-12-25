import Foundation
import TalkMateCore

/// What TalkMate downloads so that it need not wait for an App Store release: which version is
/// live, the signed model list, and the public price list. The rules for each are in TalkMateCore
/// (`UpdatePrompt`, `SignedList`, `CloudPrices`); this file only fetches and saves. No request
/// carries anything about the user or the device beyond the app's version.
enum RemoteLists {
    private static let downloads = Downloads()

    /// No cookies and no cache: each request stands alone.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 120
        return URLSession(configuration: configuration, delegate: downloads, delegateQueue: nil)
    }()

    /// The body and the HTTP status. Throws when the site could not be reached, and stops the
    /// download when the body is larger than `limit` bytes.
    static func get(_ url: URL, accept: String? = nil, limit: Int) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { done in
                downloads.begin(task, limit: limit, done: done)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Asks Apple which version is live, when it is time to, and keeps the answer for
    /// `UpdatePrompt.due`. When the site does not say whether it is urgent, it is not.
    static func checkForUpdate() async {
        guard UpdatePrompt.checkDue(), let (body, status) = try? await get(UpdatePrompt.lookup, limit: UpdatePrompt.largestAnswer) else { return }
        var live = status == 200 ? AppUpdate(lookup: body) : nil
        if let version = live?.version,
           let url = UpdatePrompt.urgencyRequest(current: UpdatePrompt.currentAppVersion(), live: version),
           let (answer, answered) = try? await get(url, limit: UpdatePrompt.largestAnswer), answered == 200 {
            live?.urgent = UpdatePrompt.isUrgent(answer)
        }
        UpdatePrompt.record(live)
    }

    private static let listCheckedKey = "signedList.checkedAt"
    private static let listTriedKey = "signedList.triedAt"

    /// Puts the saved model list in use and, when it is time to, looks for a newer one. A list is
    /// kept only when its signature is the key's and its version is later than the saved one's.
    /// A look that ends any other way than with a list to trust is tried again in a few minutes:
    /// the site may have been between publishing a list and its signature.
    static func refreshModelList() async {
        SignedListStore.useSaved()
        let defaults = UserDefaults.standard
        guard SignedList.checkDue(last: defaults.object(forKey: listCheckedKey) as? Date,
                                  tried: defaults.object(forKey: listTriedKey) as? Date) else { return }
        defaults.set(Date(), forKey: listTriedKey)
        guard let (json, status) = try? await get(SignedList.source, limit: SignedList.largestList), status == 200 else { return }
        let saved = SignedListStore.saved()
        // The signature is fetched only for a list that differs from the saved one.
        if saved?.holds(json) != true {
            guard let (signature, signed) = try? await get(SignedList.signatureSource, limit: SignedList.largestSignature), signed == 200,
                  let list = SignedList(json: json, signature: String(decoding: signature, as: UTF8.self)) else { return }
            if list.replaces(saved) {
                guard (try? SignedListStore.save(list)) != nil else { return }
            }
        }
        defaults.set(Date(), forKey: listCheckedKey)
    }
}

/// Collects each download's body, and stops one that grows past its limit.
private final class Downloads: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Download {
        var body = Data()
        var tooLarge = false
        let limit: Int
        let done: CheckedContinuation<(Data, Int), Error>
    }

    private let lock = NSLock()
    private var downloads: [Int: Download] = [:]

    func begin(_ task: URLSessionTask, limit: Int, done: CheckedContinuation<(Data, Int), Error>) {
        lock.withLock { downloads[task.taskIdentifier] = Download(limit: limit, done: done) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let tooLarge = lock.withLock {
            guard var download = downloads.removeValue(forKey: dataTask.taskIdentifier) else { return false }
            if !download.tooLarge { download.body.append(data) }
            if download.body.count > download.limit { (download.body, download.tooLarge) = (Data(), true) }
            downloads[dataTask.taskIdentifier] = download
            return download.tooLarge
        }
        if tooLarge { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let download = lock.withLock({ downloads.removeValue(forKey: task.taskIdentifier) }) else { return }
        if download.tooLarge {
            download.done.resume(throwing: URLError(.dataLengthExceedsMaximum))
        } else if let error {
            download.done.resume(throwing: error)
        } else {
            download.done.resume(returning: (download.body, (task.response as? HTTPURLResponse)?.statusCode ?? 0))
        }
    }
}

/// The price list behind Usage's cost estimate: the saved copy at once, and a download when Usage
/// needs one (`PriceRefresh`). The copy is in Caches, since it can always be fetched again.
actor PriceList {
    static let shared = PriceList()

    private var prices: CloudPrices?
    private var refresh = PriceRefresh()
    private var loaded = false
    /// The models the saved list was already downloaded for and lacks (`PriceRefresh.searchedFor`).
    private static let searchedForKey = "cloudPrices.searchedFor"
    private var downloading = false

    private static var file: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("cloud-prices.json")
    }

    /// The prices saved by the last download, if any.
    func saved() -> CloudPrices? {
        if !loaded {
            loaded = true
            if let file = Self.file, let data = try? Data(contentsOf: file), let table = CloudPrices(document: data) {
                prices = table
                let fetched = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                refresh = PriceRefresh(fetched: fetched, searchedFor: Set(UserDefaults.standard.stringArray(forKey: Self.searchedForKey) ?? []))
            }
        }
        return prices
    }

    /// Downloads the list when `requests` call for it. The new prices, or nil when the ones in
    /// use stay. Requests made with a plan have no price, so they download nothing.
    func refreshed(for requests: [CloudUsage]) async -> CloudPrices? {
        _ = saved()
        guard !downloading, requests.contains(where: { $0.pricedModel != nil }) else { return nil }
        let searched = refresh.searchedFor
        defer { if refresh.searchedFor != searched { UserDefaults.standard.set(refresh.searchedFor.sorted(), forKey: Self.searchedForKey) } }
        guard refresh.due(unlisted: PriceRefresh.unlisted(requests, in: prices)) else { return nil }
        downloading = true
        defer { downloading = false }
        guard let table = await Self.download() else {
            refresh.failed()
            return nil
        }
        prices = table
        refresh.succeeded(unlisted: PriceRefresh.unlisted(requests, in: table))
        if let file = Self.file { try? table.saved.write(to: file, options: .atomic) }
        return table
    }

    private static func download() async -> CloudPrices? {
        for (url, accept) in [(CloudPrices.source, nil), (CloudPrices.fallback, "application/vnd.github.raw+json")] as [(URL, String?)] {
            if let (data, status) = try? await RemoteLists.get(url, accept: accept, limit: CloudPrices.largestDownload), status == 200,
               let table = CloudPrices(document: data) { return table }
        }
        return nil
    }
}

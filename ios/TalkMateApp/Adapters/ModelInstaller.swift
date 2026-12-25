import Foundation
import CryptoKit
import TalkMateCore
import FluidAudio

struct ModelArtifact: Decodable, Sendable {
    let repository: String
    let revision: String
    let path: String
    let destination: String
    let bytes: Int64
    let sha256: String
    let url: URL
}

enum InstallError: Error { case manifest, response, checksum, insufficientSpace }

extension CleanupModel {
    /// The Hugging Face repository its files come from in the manifest.
    var repository: String {
        switch self {
        case .miniDictate: "woahdae/s1-mini-minidictate-01-GGUF"
        case .precise: "superwhisper/s1-mini-GGUF"
        case .lite: "PromethicLabs/Emberon-2"
        case .custom(let id): id
        }
    }
}

extension SpeechModel {
    /// The Hugging Face repository its files come from in the manifest.
    var repository: String {
        switch self {
        case .cohereNano: "FluidInference/cohere-transcribe-2.0-nano-coreml"
        case .cohere: "FluidInference/cohere-transcribe-2.0-coreml"
        case .balanced: "TalkMate/fluid-speech-pro-coreml"
        case .custom(let id): id
        }
    }
}

extension LocalModel {
    var isImported: Bool {
        switch self {
        case .speech(let model): model.isCustom
        case .cleanup(let model): model.isCustom
        }
    }

    var repository: String {
        switch self {
        case .speech(let model): model.repository
        case .cleanup(let model): model.repository
        }
    }
}

/// Installs the pinned models into `Models`. Files download in a background URLSession, so they
/// carry on while the phone is locked or TalkMate is in the background, and each one is verified as
/// it lands in a fixed staging folder. A failed or interrupted download resumes with only the files
/// still missing; once every file is in, they move into `Models`. A file counts as installed once it
/// is there at its expected size. One install runs at a time.
actor ModelInstaller {
    let root: URL
    private let artifacts: [ModelArtifact]
    private let staging: URL
    private let transfers = ModelTransfers.shared

    init(root: URL) throws {
        self.root = root
        ImportedModel.discardInterrupted(in: root.appendingPathComponent("imports"))
        guard let manifest = Bundle.main.url(forResource: "model-manifest", withExtension: "json") else { throw InstallError.manifest }
        artifacts = try JSONDecoder().decode([ModelArtifact].self, from: Data(contentsOf: manifest))
        staging = root.deletingLastPathComponent().appendingPathComponent("Models.download")
        transfers.connect(artifacts: artifacts, staging: staging)
    }

    private nonisolated func files(for models: [LocalModel]) -> [ModelArtifact] {
        let repositories = Set(models.map(\.repository))
        return artifacts.filter { repositories.contains($0.repository) }
    }

    /// The whole download of `model`, installed or not.
    nonisolated func bytes(of model: LocalModel) -> Int64 {
        artifacts.filter { $0.repository == model.repository }.reduce(0) { $0 + $1.bytes }
    }

    /// What installing `models` downloads, counting files already installed.
    nonisolated func downloadBytes(for models: [LocalModel]) -> Int64 {
        files(for: models).filter { !ModelTransfers.landed($0, in: root) }.reduce(0) { $0 + $1.bytes }
    }

    /// The models whose every file is installed.
    func installed() -> Set<LocalModel> {
        let all = SpeechModel.allCases.map(LocalModel.speech) + CleanupModel.allCases.map(LocalModel.cleanup)
        return Set(all.filter { model in files(for: [model]).allSatisfy { ModelTransfers.landed($0, in: root) } })
    }

    /// Whether models were installed before, even if an update has since changed which are needed.
    /// Files only move into `Models` once a whole install is in, so a first download leaves it empty.
    func installedBefore() -> Bool {
        hadModels == true || !((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).isEmpty
    }
    /// Whether `Models` held anything before `removeLeftovers()` first ran.
    private var hadModels: Bool?

    /// Whether files of `models` are still downloading from an earlier launch, so Home can pick
    /// them back up. A model picker's download of another model does not count.
    func hasTransfers(for models: [LocalModel]) async -> Bool {
        await transfers.hasTasks(for: Set(files(for: models).map(\.destination)))
    }

    /// Downloads whatever `models` still miss.
    func install(_ models: [LocalModel], progress: @escaping @Sendable (Double) async -> Void) async throws {
        let fm = FileManager.default
        let parent = root.deletingLastPathComponent()
        // Staging folders from before downloads could resume.
        for item in (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        where item.lastPathComponent.hasPrefix("download-") { try? fm.removeItem(at: item) }
        // Files land while the phone may be locked, so the folder stays writable after first unlock.
        try fm.createDirectory(at: staging, withIntermediateDirectories: true,
                               attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
        var folder = staging; try folder.setResourceValues(excluded)
        let needed = files(for: models).filter { !ModelTransfers.landed($0, in: root) }
        // A model no longer wanted, such as one a cancelled download had started.
        for file in artifacts where !needed.contains(where: { $0.destination == file.destination }) {
            try? fm.removeItem(at: staging.appendingPathComponent(file.destination))
        }
        let missing = needed.filter { !ModelTransfers.landed($0, in: staging) }
        guard missing.allSatisfy({ $0.url.scheme == "https" && !$0.destination.split(separator: "/").contains("..") }) else { throw InstallError.manifest }
        let remaining = missing.reduce(0) { $0 + $1.bytes }
        let free = try parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
        guard free > remaining + 512 * 1024 * 1024 else { throw InstallError.insufficientSpace }
        try await transfers.fetch(missing, total: needed.reduce(0) { $0 + $1.bytes }, progress: progress)
        try Task.checkCancellation()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // Re-downloadable and large, so never in backups.
        var models = root; try models.setResourceValues(excluded)
        for file in needed {
            let destination = root.appendingPathComponent(file.destination)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: staging.appendingPathComponent(file.destination), to: destination)
        }
        discardStaging()
    }

    /// Deletes anything left in staging, such as a model whose download was cancelled.
    /// Also drops the receipt older installs kept, which nothing reads any more.
    func discardStaging() {
        try? FileManager.default.removeItem(at: staging)
        try? FileManager.default.removeItem(at: root.appendingPathComponent("installed.sha256"))
    }

    /// Deletes everything in `Models` and in staging that no offered model uses (see
    /// `ModelsFolder`), such as the files of a model TalkMate no longer offers. An install that had
    /// models before still counts as one for `installedBefore()`, so its user is sent to download
    /// the default that replaced them.
    func removeLeftovers() {
        if hadModels == nil { hadModels = installedBefore() }
        let fm = FileManager.default
        for folder in [root, staging] {
            let names = { (url: URL) in (try? fm.contentsOfDirectory(atPath: url.path)) ?? [] }
            let cleanup = folder.appendingPathComponent("cleanup")
            for relative in ModelsFolder.leftovers(top: names(folder), cleanup: names(cleanup), installs: artifacts.map(\.destination)) {
                try? fm.removeItem(at: folder.appendingPathComponent(relative))
            }
        }
    }

    /// Deletes `model`'s files; a speech model goes with its folder.
    func remove(_ model: LocalModel) {
        let fm = FileManager.default
        if model.isImported {
            guard imports().contains(where: { $0.model == model }) else { return }
            try? fm.removeItem(at: root.appendingPathComponent("imports").appendingPathComponent(model.repository))
            return
        }
        if case .speech(let speech) = model, let top = speech.folder.split(separator: "/").first {
            try? fm.removeItem(at: root.appendingPathComponent(String(top)))
        }
        for file in files(for: [model]) { try? fm.removeItem(at: root.appendingPathComponent(file.destination)) }
    }
}

/// The background URLSession behind ModelInstaller. One per process, since iOS ties a background
/// session to its identifier. iOS hands over a finished file even when it finished while TalkMate
/// was suspended or closed, so every file is checked and moved into staging as it arrives, whether
/// or not a fetch is waiting for it.
final class ModelTransfers: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = ModelTransfers()

    private let lock = NSLock()
    private var session: URLSession?
    private var artifacts: [String: ModelArtifact] = [:]
    private var staging: URL?
    // The fetch being awaited: files still to land, bytes written per transfer, and its reporting.
    private var pending: Set<String> = []
    private var continuation: CheckedContinuation<Void, Error>?
    private var written: [Int: Int64] = [:]
    private var landedBytes: Int64 = 0
    private var total: Int64 = 1
    private var reported = 0.0
    private var report: (@Sendable (Double) async -> Void)?
    private var landing: [Int: Error] = [:]
    /// Transfers the awaited fetch started or reused; late reports from any other are ignored.
    private var owned: Set<Int> = []

    /// Opens the session, which also delivers any files that finished while TalkMate was closed.
    func connect(artifacts: [ModelArtifact], staging: URL) {
        lock.withLock {
            self.artifacts = Dictionary(artifacts.map { ($0.destination, $0) }, uniquingKeysWith: { first, _ in first })
            self.staging = staging
            guard session == nil else { return }
            let configuration = URLSessionConfiguration.background(withIdentifier: (Bundle.main.bundleIdentifier ?? "talkmate") + ".models")
            configuration.isDiscretionary = false
            configuration.sessionSendsLaunchEvents = true
            session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        }
    }

    func hasTasks(for destinations: Set<String>) async -> Bool {
        guard let session = lock.withLock({ session }) else { return false }
        return await session.allTasks.contains {
            ($0.state == .running || $0.state == .suspended) && $0.taskDescription.map(destinations.contains) == true
        }
    }

    /// Downloads `missing` into staging, reusing transfers already under way, and returns once all
    /// have landed. Progress covers `total`, every file being installed, counting those already in
    /// staging. Downloads use mobile data too, since someone is waiting for them.
    func fetch(_ missing: [ModelArtifact], total: Int64,
               progress: @escaping @Sendable (Double) async -> Void) async throws {
        guard let session = lock.withLock({ session }) else { throw InstallError.manifest }
        // Transfers from an earlier fetch or launch, reused while still live when the fetch starts.
        var earlier: [String: URLSessionTask] = [:]
        for task in await session.allTasks { if let name = task.taskDescription { earlier[name] = task } }
        // Transfers for files this fetch doesn't need would land unused.
        for (name, task) in earlier where !missing.contains(where: { $0.destination == name }) { task.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let start: (Double, [URLSessionTask])?? = lock.withLock {
                    // Cancelled before this point; onCancel had no continuation to resume.
                    guard !Task.isCancelled else { return .some(nil) }
                    // A transfer may have landed since `missing` was worked out.
                    let staging = self.staging
                    pending = Set(missing.filter { file in staging.map { !Self.landed(file, in: $0) } ?? true }.map(\.destination))
                    written = [:]
                    self.total = max(total, 1)
                    landedBytes = total - missing.filter { pending.contains($0.destination) }.reduce(0) { $0 + $1.bytes }
                    reported = Double(landedBytes) / Double(self.total)
                    guard !pending.isEmpty else { return nil }
                    report = progress
                    self.continuation = continuation
                    // Created inside the lock, so a cancel or failure that follows finds and stops them.
                    let tasks = missing.filter { pending.contains($0.destination) }.map { file -> URLSessionTask in
                        // A transfer from an older TalkMate that waited for Wi-Fi is replaced.
                        if let task = earlier[file.destination], task.state == .running || task.state == .suspended,
                           task.originalRequest?.allowsExpensiveNetworkAccess != false {
                            // Counted now, so its next report isn't taken for new speed after a relaunch.
                            written[task.taskIdentifier] = task.countOfBytesReceived
                            return task
                        }
                        earlier[file.destination]?.cancel()
                        let task = session.downloadTask(with: URLRequest(url: file.url))
                        task.taskDescription = file.destination
                        task.countOfBytesClientExpectsToReceive = file.bytes
                        return task
                    }
                    owned = Set(tasks.map(\.taskIdentifier))
                    reported = Double(landedBytes + written.values.reduce(0, +)) / Double(self.total)
                    return (reported, tasks)
                }
                switch start {
                case .none: continuation.resume()
                case .some(.none): continuation.resume(throwing: CancellationError())
                case .some(.some(let (value, tasks))):
                    Task { await progress(value) }
                    tasks.forEach { $0.resume() }
                }
            }
        } onCancel: {
            let waiting = lock.withLock {
                defer { continuation = nil; report = nil; pending = []; owned = [] }
                return continuation
            }
            session.getAllTasks { $0.forEach { $0.cancel() } }
            waiting?.resume(throwing: CancellationError())
        }
    }

    /// A file counts as landed once it is in staging at its expected size, since it is only moved
    /// there after its checksum matches.
    static func landed(_ file: ModelArtifact, in staging: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: staging.appendingPathComponent(file.destination).path)
        return (attributes?[.size] as? NSNumber)?.int64Value == file.bytes
    }

    /// Checks a downloaded file and moves it into staging. iOS deletes `location` once the delegate
    /// call returns, so this runs before it does.
    private static func land(_ location: URL, as file: ModelArtifact, in staging: URL, response: URLResponse?) throws {
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw InstallError.response }
        let handle = try FileHandle(forReadingFrom: location)
        defer { try? handle.close() }
        var hash = SHA256(), size: Int64 = 0
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            hash.update(data: data); size += Int64(data.count)
        }
        guard size == file.bytes, hash.finalize().map({ String(format: "%02x", $0) }).joined() == file.sha256 else { throw InstallError.checksum }
        let fm = FileManager.default
        let destination = staging.appendingPathComponent(file.destination)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: location, to: destination)
        try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let (file, staging) = lock.withLock { (downloadTask.taskDescription.flatMap { artifacts[$0] }, self.staging) }
        guard let file, let staging else { return }
        do { try Self.land(location, as: file, in: staging, response: downloadTask.response) }
        catch { lock.withLock { landing[downloadTask.taskIdentifier] = error } }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let update: (Double, @Sendable (Double) async -> Void)? = lock.withLock {
            guard let report, owned.contains(downloadTask.taskIdentifier) else { return nil }
            written[downloadTask.taskIdentifier] = totalBytesWritten
            let value = Double(landedBytes + written.values.reduce(0, +)) / Double(total)
            // Transfers report every few kilobytes; Home only needs a visible step.
            guard value - reported >= 0.002 else { return nil }
            reported = value
            return (value, report)
        }
        if let (value, report) = update { Task { await report(value) } }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let finished: (CheckedContinuation<Void, Error>, Error?)? = lock.withLock {
            let failure = error ?? landing.removeValue(forKey: task.taskIdentifier)
            guard owned.contains(task.taskIdentifier), let name = task.taskDescription, let continuation else { return nil }
            if let failure {
                // Stop the other transfers too; files that already landed stay in staging, so a
                // retry resumes after them.
                self.continuation = nil; report = nil; pending = []; owned = []
                session.getAllTasks { $0.forEach { $0.cancel() } }
                return (continuation, failure)
            }
            pending.remove(name)
            guard pending.isEmpty else { return nil }
            self.continuation = nil; report = nil; owned = []
            return (continuation, nil)
        }
        guard let (continuation, failure) = finished else { return }
        if let failure { continuation.resume(throwing: failure) } else { continuation.resume() }
    }
}

private struct HubRepo: Decodable {
    struct File: Decodable {
        struct LFS: Decodable { let sha256: String }
        let rfilename: String
        let size: Int64?
        let lfs: LFS?
    }
    let sha: String
    let siblings: [File]
}

/// Private tokens are used only at huggingface.co. Storage hosts receive
/// the signed download URL, without the user's token.
private final class HubRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard request.url?.scheme == "https" else { return nil }
        var next = request
        if next.url?.host != "huggingface.co" { next.setValue(nil, forHTTPHeaderField: "Authorization") }
        return next
    }
}

extension ModelInstaller {
    private var importedFolder: URL { root.appendingPathComponent("imports", isDirectory: true) }

    func imports() -> [ImportedModel] {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: importedFolder, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder -> ImportedModel? in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("model.json")),
                  let info = try? JSONDecoder().decode(ImportedModel.self, from: data),
                  info.id == folder.lastPathComponent, let model = info.model else { return nil }
            switch model {
            case .speech:
                guard speechFiles.allSatisfy({ fm.fileExists(atPath: folder.appendingPathComponent($0).path) }) else { return nil }
            case .cleanup:
                let size = try? folder.appendingPathComponent("model.gguf").resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard size == Int(info.bytes) else { return nil }
            }
            return info
        }.sorted { $0.name < $1.name }
    }

    // Accept the same compiled Parakeet v3 layout as the bundled model.
    // These fixed paths are the only files a speech import may write.
    private var speechFiles: [String] {
        artifacts.filter { $0.repository == SpeechModel.balanced.repository }.map(\.path).sorted()
    }

    /// With multiple GGUF files the first call just returns their names.
    func addModel(kind: ModelKind, source: URL?, repository: String, token: String,
                  file: String?, instructions: String, progress: @escaping @Sendable (Double) async -> Void) async throws -> [String] {
        let fm = FileManager.default
        let stage = importedFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
        var folder = stage; try folder.setResourceValues(excluded)
        let scoped = source?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { source?.stopAccessingSecurityScopedResource() } }
        let session = URLSession(configuration: .ephemeral, delegate: HubRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        func request(_ url: URL) -> URLRequest {
            var request = URLRequest(url: url)
            if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
            return request
        }
        var name = source?.lastPathComponent ?? ""
        var downloads: [String: (URL, HubRepo.File)] = [:]
        let paths = kind == .speech ? speechFiles : ["model.gguf"]
        guard !paths.isEmpty else { throw InstallError.manifest }
        if source == nil {
            guard let repo = ImportedModel.repository(repository), !token.contains(where: \.isNewline),
                  let url = URL(string: "https://huggingface.co/api/models/\(repo)?blobs=true") else { throw InstallError.manifest }
            let (data, response) = try await session.data(for: request(url))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw InstallError.response }
            let info = try JSONDecoder().decode(HubRepo.self, from: data)
            guard info.sha.count == 40, info.sha.allSatisfy(\.isHexDigit),
                  let base = URL(string: "https://huggingface.co/\(repo)/resolve/\(info.sha)/") else { throw InstallError.manifest }
            name = repo
            if kind == .cleanup {
                let choices = info.siblings.filter {
                    let path = $0.rfilename.lowercased()
                    return path.hasSuffix(".gguf") && !path.contains("mmproj") && !path.contains("-of-0") &&
                        !path.split(separator: "/").contains("..") && $0.lfs != nil
                }
                if choices.count > 1, file == nil { return choices.map(\.rfilename) }
                guard let choice = choices.first(where: { file == nil || $0.rfilename == file }) else { throw InstallError.manifest }
                name = choice.rfilename
                downloads["model.gguf"] = (base.appendingPathComponent(name), choice)
            } else {
                for path in paths {
                    guard let remote = info.siblings.first(where: { $0.rfilename == path }) else { throw InstallError.manifest }
                    downloads[path] = (base.appendingPathComponent(path), remote)
                }
            }
        }
        var required: Int64 = 0
        for path in paths {
            let size: Int64
            if let source {
                let input = kind == .speech ? source.appendingPathComponent(path) : source
                size = Int64(try input.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            } else {
                guard let bytes = downloads[path]?.1.size else { throw InstallError.manifest }
                size = bytes
            }
            guard size > 0, size <= Int64.max - required else { throw InstallError.manifest }
            required += size
        }
        if kind == .cleanup, required > ImportedModel.maximumCleanupBytes { throw CleanerError.tooLargeForKeyboard }
        let free = try stage.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
        guard free > required, free - required >= 512 * 1024 * 1024 else { throw InstallError.insufficientSpace }
        let expected = Double(required)
        var total: Int64 = 0
        var digest = SHA256()
        for path in paths {
            try Task.checkCancellation()
            let dest = stage.appendingPathComponent(path)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let source {
                let input = kind == .speech ? source.appendingPathComponent(path) : source
                let parent = source.resolvingSymlinksInPath().standardizedFileURL
                let expected = kind == .speech ? parent.appendingPathComponent(path) : parent
                let values = try input.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      input.resolvingSymlinksInPath().standardizedFileURL.path == expected.standardizedFileURL.path else { throw InstallError.manifest }
                try fm.copyItem(at: input, to: dest)
            } else if let (url, remote) = downloads[path] {
                let before = total
                let reporting = Task {
                    while !Task.isCancelled {
                        if let task = await session.allTasks.first {
                            await progress((Double(before) + Double(task.countOfBytesReceived)) / expected)
                        }
                        try await Task.sleep(for: .milliseconds(300))
                    }
                }
                defer { reporting.cancel() }
                let (location, response) = try await session.download(for: request(url))
                guard (response as? HTTPURLResponse)?.statusCode == 200, remote.size != nil else { throw InstallError.response }
                try fm.moveItem(at: location, to: dest)
            }
            let handle = try FileHandle(forReadingFrom: dest)
            defer { try? handle.close() }
            var hash = SHA256(), size: Int64 = 0
            while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                hash.update(data: chunk)
                size += Int64(chunk.count)
            }
            let fileHash = hash.finalize()
            if let remote = downloads[path]?.1 {
                guard size == remote.size else { throw InstallError.checksum }
                if let lfs = remote.lfs, lfs.sha256 != fileHash.map({ String(format: "%02x", $0) }).joined() { throw InstallError.checksum }
            }
            digest.update(data: Data(fileHash))
            total += size
            await progress(Double(total) / expected)
        }
        guard total == required else { throw InstallError.checksum }
        let id = (kind == .speech ? "custom-speech-" : "custom-text-") + digest.finalize().map { String(format: "%02x", $0) }.joined()
        let template: (String, String)?
        if kind == .cleanup {
            template = try TextCleaner.inspect(stage.appendingPathComponent("model.gguf"), instructions: instructions)
        } else {
            _ = try AsrModels.loadLocal(from: stage, version: .v3)
            template = nil
        }
        let receipt = ImportedModel(id: id, name: name, bytes: total, prefix: template?.0, suffix: template?.1)
        guard receipt.model != nil else { throw InstallError.manifest }
        try Task.checkCancellation()
        let dest = importedFolder.appendingPathComponent(id)
        let data = try JSONEncoder().encode(receipt)
        if fm.fileExists(atPath: dest.path) {
            try data.write(to: dest.appendingPathComponent("model.json"), options: .atomic)
        } else {
            try data.write(to: stage.appendingPathComponent("model.json"))
            try fm.moveItem(at: stage, to: dest)
        }
        return []
    }
}

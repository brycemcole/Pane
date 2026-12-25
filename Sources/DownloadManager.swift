import Foundation
import Observation
import UIKit
import UniformTypeIdentifiers
import WebKit

@Observable
final class DownloadItem: Identifiable {
    enum State: Equatable { case running, paused, finished, failed(String) }

    let id: UUID
    var filename: String
    var progress: Double = 0
    var receivedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var state: State = .running
    var downloadQueued = false
    var compressing = false
    var compressionQueued = false
    var fileURL: URL?
    var resumeData: Data?
    @ObservationIgnored var queuedVisible = true
    @ObservationIgnored var attemptID = UUID()
    @ObservationIgnored var sourceURL: URL?
    @ObservationIgnored var directory: URL
    @ObservationIgnored var onFinish: ((URL) -> Void)?
    @ObservationIgnored weak var download: WKDownload?
    @ObservationIgnored weak var webView: WKWebView?
    @ObservationIgnored var task: URLSessionDownloadTask?
    @ObservationIgnored var userPaused = false
    @ObservationIgnored var sourcePage: URL?
    var segments = 1
    @ObservationIgnored var partWritten: [Int: Int64] = [:]
    @ObservationIgnored var partTasks: [Int: URLSessionDownloadTask] = [:]
    @ObservationIgnored var partResume: [Int: Data] = [:]
    @ObservationIgnored var partRequests: [Int: URLRequest] = [:]
    @ObservationIgnored var partsDone: Set<Int> = []
    @ObservationIgnored var forceSingle = false
    @ObservationIgnored var retries: [Int: Int] = [:]
    @ObservationIgnored var export: VideoExport = .original
    @ObservationIgnored var compressionTask: Task<Void, Never>?
    @ObservationIgnored var exportToken: UUID?
    @ObservationIgnored var exportFile: URL?
    @ObservationIgnored var exportPending = false
    @ObservationIgnored var isStream = false
    @ObservationIgnored var streamTask: Task<Void, Never>?
    @ObservationIgnored var isPrivate = false

    init(id: UUID = UUID(), filename: String, directory: URL) {
        self.id = id
        self.filename = filename
        self.directory = directory
    }

    var isActive: Bool { state == .running || state == .paused }
}

nonisolated struct DownloadMeta: Codable {
    let id: UUID
    let directory: String
    let name: String
    let visible: Bool
    var part: Int?
    var parts: Int?
    var totalBytes: Int64? = nil
    var rangeLower: Int64? = nil
    var rangeUpper: Int64? = nil
    var source: String?
    var page: String?
    var profileID: UUID?
    var export: VideoExport?
    var attemptID: UUID?
}

struct DuplicatePrompt: Identifiable {
    let id = UUID()
    let name: String
    let byLink: Bool
    let proceed: @MainActor () -> Void
    let cancel: @MainActor () -> Void

    var message: String {
        byLink ? "You already downloaded this link as “\(name)”. Download it again?" : "A file named “\(name)” is already in Downloads. Download it again?"
    }
}

struct DownloadRecord: Codable {
    var source: URL?
    var page: URL?
    var date: Date
}

nonisolated enum PartFiles {
    static func directory(_ id: UUID, profileID: UUID? = ProfileStorage.activeID) -> URL {
        Paths.support(for: profileID).appending(path: "Parts/\(id.uuidString)", directoryHint: .isDirectory)
    }
}

@Observable
final class CompressionStatus {
    var fraction: Double?

    init(fraction: Double? = nil) {
        self.fraction = fraction
    }
}

struct BatchStatus: Equatable {
    var total: Int
    var done = 0
    var current: URL?
}

struct BatchSummary: Equatable {
    var compressed = 0
    var notSmaller = 0
    var unsupported = 0
    var failed = 0
    var saved: Int64 = 0
    var cancelled = false

    var message: String {
        var parts = ["Compressed \(compressed) \(compressed == 1 ? "item" : "items")"]
        if saved > 0 { parts.append("saved \(ByteCountFormatter.string(fromByteCount: saved, countStyle: .file))") }
        if notSmaller > 0 { parts.append("\(notSmaller) already small, kept") }
        if unsupported > 0 { parts.append("\(unsupported) skipped") }
        if failed > 0 { parts.append("\(failed) failed") }
        if cancelled { parts.append("cancelled") }
        return parts.joined(separator: " · ")
    }
}

nonisolated struct DownloadScan: Sendable {
    let files: [URL]
    let privateFiles: [URL]
    let folders: [DownloadFolder]
    let folderFiles: [URL: [URL]]
    let unlocked: Set<String>

    static func make(pending: Set<URL>, unlocked requested: Set<String>, profileID: UUID?) -> DownloadScan {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.creationDateKey, .isDirectoryKey]
        func list(_ dir: URL) -> [(url: URL, isDirectory: Bool, created: Date)] {
            let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
            return urls.map { url in
                let values = try? url.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey])
                return (url, values?.isDirectory == true, values?.creationDate ?? .distantPast)
            }
        }
        func newestFirst(_ entries: [(url: URL, isDirectory: Bool, created: Date)]) -> [URL] {
            entries.sorted { $0.created > $1.created }.map(\.url)
        }
        let supportDir = Paths.support(for: profileID)
        let downloadsDir = Paths.downloads(for: profileID)
        let lockedDir = supportDir.appending(path: "LockedDownloads", directoryHint: .isDirectory)
        let privateDir = supportDir.appending(path: "PrivateDownloads", directoryHint: .isDirectory)
        let root = list(downloadsDir)
        let rootFiles = newestFirst(root.filter { !$0.isDirectory && !pending.contains($0.url) })
        let privateFiles: [URL] = if fm.fileExists(atPath: privateDir.path) {
            newestFirst(list(privateDir).filter { !$0.isDirectory && !pending.contains($0.url) })
        } else {
            []
        }
        let folders = (root.filter(\.isDirectory).map { DownloadFolder(url: $0.url, isLocked: false) }
            + list(lockedDir).filter(\.isDirectory).map { DownloadFolder(url: $0.url, isLocked: true) })
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let unlocked = requested.filter { name in folders.contains { $0.isLocked && $0.name == name } }
        var folderFiles: [URL: [URL]] = [:]
        for folder in folders where !folder.isLocked || unlocked.contains(folder.name) {
            folderFiles[folder.url] = newestFirst(list(folder.url).filter { !$0.isDirectory && !pending.contains($0.url) })
        }
        return DownloadScan(files: rootFiles, privateFiles: privateFiles, folders: folders, folderFiles: folderFiles, unlocked: unlocked)
    }
}

nonisolated struct DownloadFolder: Identifiable, Hashable {
    let url: URL
    let isLocked: Bool
    var id: URL { url }
    var name: String { url.lastPathComponent }
}

@Observable
final class DownloadManager: NSObject {
    var items: [DownloadItem] = []
    private(set) var files: [URL] = []
    private(set) var privateFiles: [URL] = []
    private(set) var folders: [DownloadFolder] = []
    @ObservationIgnored private var folderFiles: [URL: [URL]] = [:]
    @ObservationIgnored private var unlocked: Set<String> = []
    @ObservationIgnored private var refreshGeneration = 0
    private(set) var records: [String: DownloadRecord] = [:]
    private(set) var compressing: [URL: CompressionStatus] = [:]
    private(set) var batch: BatchStatus?
    private(set) var duplicatePrompts: [DuplicatePrompt] = []
    @ObservationIgnored private var compressionTasks: [URL: Task<URL, Error>] = [:]
    @ObservationIgnored private var compressionQueue: [DownloadItem] = []
    @ObservationIgnored private var pendingHiddenCompressions: [DownloadItem] = []
    @ObservationIgnored private var activeCompressionItem: DownloadItem?
    @ObservationIgnored private var batchTask: Task<BatchSummary, Never>?
    @ObservationIgnored private let recordsURL = Paths.support.appending(path: "downloads.json")
    static let segmentThreshold: Int64 = 16 << 20
    private static let maxConcurrentDownloads = 3
    private struct RetrySlot: Hashable { let id: UUID; let slot: Int }
    @ObservationIgnored private var downloadQueue: [DownloadItem] = []
    @ObservationIgnored private var activeDownloadIDs: Set<UUID> = []
    @ObservationIgnored private var activeItems: [UUID: DownloadItem] = [:]
    @ObservationIgnored private var inFlightBeginIDs: Set<UUID> = []
    @ObservationIgnored private var mergingIDs: Set<UUID> = []
    @ObservationIgnored private var retryingSlots: Set<RetrySlot> = []
    @ObservationIgnored private var cancelledIDs: Set<UUID> = []
    @ObservationIgnored private static var cachedUserAgent: String?
    @ObservationIgnored private var webKitItems: [ObjectIdentifier: DownloadItem] = [:]
    @ObservationIgnored private var sessionItems: [Int: DownloadItem] = [:]
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var backgroundHoldCount = 0
    @ObservationIgnored private let downloader = BackgroundDownloader.shared
    @ObservationIgnored private let profileID = ProfileStorage.activeID
    private(set) var restoringTasks = true

    override init() {
        super.init()
        downloader.manager = self
        reloadRecords()
        for file in Paths.readyDownloadsForRecovery(profileID: profileID) {
            _ = try? Paths.publishDownload(file, profileID: profileID)
        }
        Self.cleanupOrphanedTempFiles(in: [Paths.downloads, Paths.lockedDownloads])
        refresh()
        restoreSessionTasks()
    }

    func hasActiveWebKitDownload(for webView: WKWebView) -> Bool {
        webKitItems.values.contains { $0.webView === webView }
    }

    private static func cleanupOrphanedTempFiles(in roots: [URL]) {
        Task.detached(priority: .utility) {
            removeOrphanedTempFilesSync(in: roots)
        }
    }

    nonisolated private static func removeOrphanedTempFilesSync(in roots: [URL]) {
        let fm = FileManager.default
        let exts: Set<String> = ["mp4", "heic", "jpg", "jpeg", "png"]
        for root in roots {
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { continue }
            for case let url as URL in enumerator {
                let name = url.lastPathComponent
                guard name.hasPrefix("."), exts.contains(url.pathExtension.lowercased()) else { continue }
                let stem = String(url.deletingPathExtension().lastPathComponent.dropFirst())
                if UUID(uuidString: stem) != nil {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    private func cleanupStaleArtifacts(activeIDs: Set<UUID>) {
        let supportRoot = Paths.support(for: profileID)
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let stagingCutoff = Date.now.addingTimeInterval(-3600)
            let partsCutoff = Date.now.addingTimeInterval(-86_400)
            for dirName in ["Streams", "Staging"] {
                let dir = supportRoot.appending(path: dirName, directoryHint: .isDirectory)
                for url in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
                    let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    if modified < stagingCutoff { try? fm.removeItem(at: url) }
                }
            }
            for dirName in ["Parts", "IncomingDownloads"] {
                let dir = supportRoot.appending(path: dirName, directoryHint: .isDirectory)
                for url in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
                    if let uuid = UUID(uuidString: url.lastPathComponent), activeIDs.contains(uuid) { continue }
                    let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    if modified < partsCutoff { try? fm.removeItem(at: url) }
                }
            }
        }
    }

    func reloadRecords() {
        records = (try? Data(contentsOf: recordsURL)).flatMap {
            try? JSONDecoder().decode([String: DownloadRecord].self, from: $0)
        } ?? [:]
    }

    func record(for url: URL) -> DownloadRecord? {
        records[recordKey(for: url)] ?? records[url.lastPathComponent]
    }

    private func recordKey(for url: URL) -> String {
        let target = url.standardizedFileURL.path
        let lockedRoot = Paths.support(for: profileID).appending(path: "LockedDownloads", directoryHint: .isDirectory)
        for (prefixName, base) in [("Downloads", Paths.downloads(for: profileID).standardizedFileURL.path),
                                   ("LockedDownloads", lockedRoot.standardizedFileURL.path)] {
            let prefix = base.hasSuffix("/") ? base : base + "/"
            if target.hasPrefix(prefix) {
                return "\(prefixName)/\(target.dropFirst(prefix.count))"
            }
        }
        return url.lastPathComponent
    }

    var runningCount: Int { items.filter { $0.state == .running }.count }
    var hasOngoingWork: Bool {
        restoringTasks || !sessionItems.isEmpty || !webKitItems.isEmpty || !compressionTasks.isEmpty || batch != nil || items.contains { $0.isActive || $0.compressing }
    }

    @discardableResult
    func start(_ url: URL, in webView: WKWebView, into directory: URL = Paths.downloads, visible: Bool = true, onFinish: ((URL) -> Void)? = nil) -> Bool {
        start(url, in: webView, into: directory, visible: visible, export: .original, onFinish: onFinish)
    }

    @discardableResult
    func start(_ url: URL, in webView: WKWebView, into directory: URL = Paths.downloads, visible: Bool = true, export: VideoExport, onFinish: ((URL) -> Void)? = nil) -> Bool {
        let playlist = StreamDownloader.isPlaylist(url)
        if Paths.isLibraryDownload(directory), confirmDuplicate(url: url, filename: playlist ? nil : url.lastPathComponent, proceed: { [weak self] in
            self?.launch(url, in: webView, into: directory, visible: visible, export: export, onFinish: onFinish)
        }, cancel: {}) { return false }
        launch(url, in: webView, into: directory, visible: visible, export: export, onFinish: onFinish)
        return true
    }

    func resolveDuplicate(download: Bool) {
        guard !duplicatePrompts.isEmpty else { return }
        let prompt = duplicatePrompts.removeFirst()
        if download { prompt.proceed() } else { prompt.cancel() }
    }

    private func confirmDuplicate(url: URL?, filename: String?, proceed: @escaping @MainActor () -> Void, cancel: @escaping @MainActor () -> Void) -> Bool {
        guard let match = duplicateMatch(url: url, filename: filename) else { return false }
        duplicatePrompts.append(DuplicatePrompt(name: match.name, byLink: match.byLink, proceed: proceed, cancel: cancel))
        return true
    }

    private func duplicateMatch(url: URL?, filename: String?) -> (name: String, byLink: Bool)? {
        let savedNames = Set(searchable.map(\.lastPathComponent))
        if let url {
            let key = Self.linkKey(url)
            if let match = searchable.first(where: { file in
                record(for: file)?.source.map(Self.linkKey) == key
            }) {
                return (match.lastPathComponent, true)
            }
        }
        if let filename, savedNames.contains(filename) { return (filename, false) }
        return nil
    }

    nonisolated private static func linkKey(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.string ?? url.absoluteString
    }

    private func launch(_ url: URL, in webView: WKWebView, into directory: URL, visible: Bool, export: VideoExport, onFinish: ((URL) -> Void)?) {
        if StreamDownloader.isPlaylist(url) {
            startStream(url, in: webView, into: directory, visible: visible, export: export, onFinish: onFinish)
            return
        }
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            webView.startDownload(using: URLRequest(url: url)) { [weak self] download in
                self?.track(download, into: directory, visible: visible, onFinish: onFinish, export: export)
            }
            return
        }
        let rawName = url.lastPathComponent
        let item = DownloadItem(filename: (rawName.isEmpty || rawName == "/") ? "Download" : rawName, directory: directory)
        item.isPrivate = !webView.configuration.websiteDataStore.isPersistent || directory.lastPathComponent == "PrivateDownloads"
        item.sourceURL = url
        item.sourcePage = webView.backForwardList.currentItem?.url ?? webView.url
        item.webView = webView
        item.onFinish = onFinish
        item.export = export
        item.queuedVisible = visible
        if visible { items.insert(item, at: 0) }
        if fulfillFromCache(item, url: url) { return }
        enqueueDownload(item)
    }

    private func fulfillFromCache(_ item: DownloadItem, url: URL) -> Bool {
        guard !item.isPrivate, item.directory.lastPathComponent != "PrivateDownloads" else { return false }
        if let cached = MediaDiskCache.cachedFile(for: url, profileID: profileID) {
            item.filename = cached.filename
            let targetDir = item.directory
            let itemID = item.id
            let profile = profileID
            let name = cached.filename
            let source = cached.fileURL
            Task {
                let staged: URL? = await Task.detached(priority: .userInitiated) {
                    guard let dir = try? Paths.transferDirectory(targetDir, id: itemID, profileID: profile) else { return nil }
                    let dest = Paths.unique(in: dir, name: name)
                    do {
                        try FileManager.default.copyItem(at: source, to: dest)
                        return dest
                    } catch {
                        return nil
                    }
                }.value
                guard item.state == .running else {
                    if let staged { try? FileManager.default.removeItem(at: staged) }
                    return
                }
                if let staged {
                    let size = Int64(FileSize.of(staged))
                    item.receivedBytes = size
                    item.totalBytes = size
                    item.progress = 1
                    finish(item, file: staged)
                } else {
                    enqueueDownload(item)
                }
            }
            return true
        }
        if let response = URLCache.shared.cachedResponse(for: URLRequest(url: url)), !response.data.isEmpty {
            let name = BackgroundDownloader.filename(suggested: response.response.suggestedFilename, response: response.response)
            item.filename = name
            let targetDir = item.directory
            let itemID = item.id
            let profile = profileID
            let data = response.data
            Task {
                let staged: URL? = await Task.detached(priority: .userInitiated) {
                    guard let dir = try? Paths.transferDirectory(targetDir, id: itemID, profileID: profile) else { return nil }
                    let dest = Paths.unique(in: dir, name: name)
                    do {
                        try data.write(to: dest, options: .atomic)
                        return dest
                    } catch {
                        return nil
                    }
                }.value
                guard item.state == .running else {
                    if let staged { try? FileManager.default.removeItem(at: staged) }
                    return
                }
                if let staged {
                    let size = Int64(data.count)
                    item.receivedBytes = size
                    item.totalBytes = size
                    item.progress = 1
                    finish(item, file: staged)
                } else {
                    enqueueDownload(item)
                }
            }
            return true
        }
        return false
    }

    private func enqueueDownload(_ item: DownloadItem) {
        reconcileDownloadQueue()
        if activeDownloadIDs.count < Self.maxConcurrentDownloads {
            activeDownloadIDs.insert(item.id)
            activeItems[item.id] = item
            item.downloadQueued = false
            item.state = .running
            inFlightBeginIDs.insert(item.id)
            Task { await begin(item, visible: item.queuedVisible) }
        } else {
            activeItems[item.id] = item
            item.downloadQueued = true
            item.state = .running
            if !downloadQueue.contains(where: { $0 === item }) {
                downloadQueue.append(item)
            }
        }
    }

    private func releaseDownloadSlot(for id: UUID) {
        activeDownloadIDs.remove(id)
        inFlightBeginIDs.remove(id)
        mergingIDs.remove(id)
        retryingSlots = retryingSlots.filter { $0.id != id }
        activeItems.removeValue(forKey: id)
        reconcileDownloadQueue()
    }

    private func reconcileDownloadQueue() {
        var live = inFlightBeginIDs.union(mergingIDs).union(Set(retryingSlots.map(\.id)))
        for item in sessionItems.values { live.insert(item.id) }
        activeDownloadIDs.formIntersection(live)
        pumpDownloadQueue()
    }

    private func pumpDownloadQueue() {
        while activeDownloadIDs.count < Self.maxConcurrentDownloads, !downloadQueue.isEmpty {
            let next = downloadQueue.removeFirst()
            guard next.state == .running, next.downloadQueued else {
                next.downloadQueued = false
                continue
            }
            activeDownloadIDs.insert(next.id)
            activeItems[next.id] = next
            next.downloadQueued = false
            inFlightBeginIDs.insert(next.id)
            Task { await begin(next, visible: next.queuedVisible) }
        }
    }

    private func startStream(_ url: URL, in webView: WKWebView, into directory: URL, visible: Bool, export: VideoExport, onFinish: ((URL) -> Void)?) {
        let item = DownloadItem(filename: Self.streamName(for: webView, playlist: url), directory: directory)
        item.isStream = true
        item.sourceURL = url
        item.sourcePage = webView.backForwardList.currentItem?.url ?? webView.url
        item.webView = webView
        item.onFinish = onFinish
        item.export = export
        if visible { items.insert(item, at: 0) }
        runStream(item)
    }

    private static func streamName(for webView: WKWebView, playlist: URL) -> String {
        let title = (webView.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let base = title.isEmpty ? playlist.deletingPathExtension().lastPathComponent : title
        let cleaned = base.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>")).joined(separator: " ")
        let trimmed = String(cleaned.prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Stream" : trimmed
    }

    private func runStream(_ item: DownloadItem) {
        guard let url = item.sourceURL else { return }
        item.state = .running
        item.progress = 0
        holdBackgroundTime()
        let name = item.filename
        item.streamTask = Task {
            defer { releaseBackgroundTime() }
            do {
                let request: URLRequest
                if let webView = item.webView { request = await Self.request(for: url, from: webView) } else { request = URLRequest(url: url) }
                let directory = try Paths.transferDirectory(item.directory, id: item.id, profileID: profileID)
                let file = try await StreamDownloader.download(url, request: request, into: directory, name: name, profileID: profileID) { fraction in
                    if item.state == .running { item.progress = fraction }
                }
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                finish(item, file: file)
            } catch {
                guard !Task.isCancelled else { return }
                item.state = .failed(error.localizedDescription)
            }
        }
    }

    private func begin(_ item: DownloadItem, visible: Bool) async {
        defer {
            inFlightBeginIDs.remove(item.id)
            if item.task == nil && item.partTasks.isEmpty && !mergingIDs.contains(item.id) && !retryingSlots.contains(where: { $0.id == item.id }) {
                releaseDownloadSlot(for: item.id)
            }
        }
        guard let url = item.sourceURL else { return }
        let attempt = UUID()
        item.attemptID = attempt
        debugLog("begin \(url)")
        let request: URLRequest
        if let webView = item.webView {
            request = await Self.request(for: url, from: webView, referer: item.sourcePage)
        } else if item.isPrivate {
            request = Self.anonymousRequest(for: url, referer: item.sourcePage)
        } else {
            request = await Self.request(for: url, referer: item.sourcePage)
        }
        guard item.state == .running, item.attemptID == attempt else { return }
        item.partsDone = []
        item.partWritten = [:]
        item.partResume = [:]
        item.partRequests = [:]
        if !item.forceSingle, !Self.isThrottled(url.host(), profileID: profileID), let plan = await Self.probe(request), plan.total >= Self.segmentThreshold {
            guard item.state == .running, item.attemptID == attempt else { return }
            item.totalBytes = plan.total
            if let name = plan.filename { item.filename = name }
            let parallelCap = (activeDownloadIDs.count > 1 || !downloadQueue.isEmpty) ? 2 : 4
            let count = Int(min(Int64(parallelCap), max(2, plan.total / (8 << 20))))
            let size = plan.total / Int64(count)
            item.segments = count
            debugLog("segmented \(count) total=\(plan.total)")
            for index in 0..<count {
                let lower = Int64(index) * size
                let upper = index == count - 1 ? plan.total - 1 : lower + size - 1
                var part = request
                part.setValue("bytes=\(lower)-\(upper)", forHTTPHeaderField: "Range")
                part.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                if let validator = plan.validator { part.setValue(validator, forHTTPHeaderField: "If-Range") }
                item.partRequests[index] = part
                startTask(downloader.session.downloadTask(with: part), for: item, visible: visible, part: index, range: lower...upper)
            }
        } else {
            guard item.state == .running, item.attemptID == attempt else { return }
            item.segments = 1
            startTask(downloader.session.downloadTask(with: request), for: item, visible: visible)
        }
    }

    static func markThrottled(_ host: String, profileID: UUID? = ProfileStorage.activeID) {
        let store = PaneDefaults.store(for: profileID)
        var hosts = store.dictionary(forKey: PaneDefaults.Key.throttledHosts) as? [String: Date] ?? [:]
        hosts[host.lowercased()] = .now
        store.set(hosts, forKey: PaneDefaults.Key.throttledHosts)
    }

    static func isThrottled(_ host: String?, profileID: UUID? = ProfileStorage.activeID) -> Bool {
        let store = PaneDefaults.store(for: profileID)
        guard let host, let date = (store.dictionary(forKey: PaneDefaults.Key.throttledHosts) as? [String: Date])?[host.lowercased()] else { return false }
        return Date.now.timeIntervalSince(date) < 86_400
    }

    static func probe(_ request: URLRequest) async -> (total: Int64, filename: String?, validator: String?)? {
        var probe = request
        probe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        probe.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        probe.timeoutInterval = 6
        guard let (bytes, response) = try? await ProfileStorage.anonymousNetwork.bytes(for: probe) else { return nil }
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              let range = http.value(forHTTPHeaderField: "Content-Range"),
              let total = range.split(separator: "/").last.flatMap({ Int64($0) }) else { return nil }
        let etag = http.value(forHTTPHeaderField: "ETag").flatMap { $0.hasPrefix("W/") ? nil : $0 }
        let validator = etag ?? http.value(forHTTPHeaderField: "Last-Modified")
        let name = BackgroundDownloader.filename(suggested: http.suggestedFilename, response: http)
        return (total, name, validator)
    }

    func track(_ download: WKDownload, into directory: URL = Paths.downloads, visible: Bool = true, onFinish: ((URL) -> Void)? = nil, item existing: DownloadItem? = nil) {
        track(download, into: directory, visible: visible, onFinish: onFinish, item: existing, export: .original)
    }

    func track(_ download: WKDownload, into directory: URL = Paths.downloads, visible: Bool = true, onFinish: ((URL) -> Void)? = nil, item existing: DownloadItem? = nil, export: VideoExport) {
        let item = existing ?? DownloadItem(filename: download.originalRequest?.url?.lastPathComponent ?? "Download", directory: directory)
        item.isPrivate = item.isPrivate || (download.webView.map { !$0.configuration.websiteDataStore.isPersistent } ?? false) || directory.lastPathComponent == "PrivateDownloads"
        item.onFinish = onFinish ?? item.onFinish
        item.download = download
        item.webView = download.webView
        item.sourceURL = item.sourceURL ?? download.originalRequest?.url
        item.sourcePage = item.sourcePage ?? download.webView?.url
        if existing == nil { item.export = export }
        item.state = .running
        let wasTracked = webKitItems.updateValue(item, forKey: ObjectIdentifier(download)) != nil
        if visible, !items.contains(where: { $0 === item }) { items.insert(item, at: 0) }
        download.delegate = self
        startTimer()
        if !wasTracked { holdBackgroundTime() }
    }

    func pause(_ item: DownloadItem) {
        if item.isStream {
            item.userPaused = true
            item.streamTask?.cancel()
            item.state = .failed("Stopped")
            return
        }
        item.userPaused = true
        item.downloadQueued = false
        downloadQueue.removeAll { $0 === item }
        item.state = .paused
        let pauseAttempt = item.attemptID
        if item.segments > 1 {
            for (index, task) in item.partTasks {
                sessionItems[task.taskIdentifier] = nil
                task.cancel { data in
                    Task { @MainActor in
                        if item.attemptID == pauseAttempt, item.state == .paused, let data {
                            item.partResume[index] = data
                        }
                    }
                }
            }
            item.partTasks = [:]
        } else if let task = item.task {
            sessionItems[task.taskIdentifier] = nil
            item.task = nil
            task.cancel { data in
                Task { @MainActor in
                    guard item.attemptID == pauseAttempt, item.state == .paused else { return }
                    item.resumeData = data
                    if data == nil { item.state = .failed("Stopped") }
                }
            }
        } else if let download = item.download {
            if webKitItems.removeValue(forKey: ObjectIdentifier(download)) != nil {
                releaseBackgroundTime()
            }
            item.download = nil
            download.cancel { data in
                Task { @MainActor in
                    guard item.attemptID == pauseAttempt, item.state == .paused else { return }
                    item.resumeData = data
                    if data == nil { item.state = .failed("Stopped") }
                }
            }
        }
        releaseDownloadSlot(for: item.id)
    }

    func resume(_ item: DownloadItem) {
        if item.isStream {
            item.userPaused = false
            runStream(item)
            return
        }
        item.userPaused = false
        item.downloadQueued = false
        item.attemptID = UUID()
        item.state = .running
        if item.segments > 1, !item.forceSingle {
            let pending = (0..<item.segments).filter { !item.partsDone.contains($0) && item.partTasks[$0] == nil }
            guard !pending.isEmpty else {
                restart(item)
                return
            }
            activeDownloadIDs.insert(item.id)
            activeItems[item.id] = item
            for index in pending {
                if let data = item.partResume.removeValue(forKey: index) {
                    startTask(downloader.session.downloadTask(withResumeData: data), for: item, visible: true, part: index, range: Self.byteRange(in: item.partRequests[index]))
                } else if let request = item.partRequests[index] {
                    startTask(downloader.session.downloadTask(with: request), for: item, visible: true, part: index, range: Self.byteRange(in: request))
                } else {
                    restart(item)
                    return
                }
            }
        } else if let data = item.resumeData {
            item.resumeData = nil
            if item.task == nil && !Self.isSessionResumeData(data) {
                guard let webView = item.webView else {
                    restart(item)
                    return
                }
                activeDownloadIDs.insert(item.id)
                activeItems[item.id] = item
                webView.resumeDownload(fromResumeData: data) { [weak self] download in
                    self?.track(download, into: item.directory, item: item)
                }
            } else {
                activeDownloadIDs.insert(item.id)
                activeItems[item.id] = item
                startTask(downloader.session.downloadTask(withResumeData: data), for: item, visible: true)
            }
        } else {
            restart(item)
        }
    }

    private func retry(_ item: DownloadItem, slot: Int) {
        item.state = .running
        activeDownloadIDs.insert(item.id)
        activeItems[item.id] = item
        if slot >= 0 {
            if let data = item.partResume.removeValue(forKey: slot) {
                startTask(downloader.session.downloadTask(withResumeData: data), for: item, visible: true, part: slot, range: Self.byteRange(in: item.partRequests[slot]))
            } else if let request = item.partRequests[slot] {
                startTask(downloader.session.downloadTask(with: request), for: item, visible: true, part: slot, range: Self.byteRange(in: request))
            } else {
                restart(item, resetRetries: false)
            }
        } else if let data = item.resumeData {
            item.resumeData = nil
            if Self.isSessionResumeData(data) {
                startTask(downloader.session.downloadTask(withResumeData: data), for: item, visible: true)
            } else {
                restart(item, resetRetries: false)
            }
        } else {
            restart(item, resetRetries: false)
        }
    }

    private func restart(_ item: DownloadItem, resetRetries: Bool = true) {
        item.attemptID = UUID()
        for task in item.partTasks.values {
            sessionItems[task.taskIdentifier] = nil
            task.cancel()
        }
        item.partTasks = [:]
        if let task = item.task {
            sessionItems[task.taskIdentifier] = nil
            task.cancel()
            item.task = nil
        }
        if let download = item.download {
            if webKitItems.removeValue(forKey: ObjectIdentifier(download)) != nil {
                releaseBackgroundTime()
            }
            item.download = nil
            download.cancel { _ in }
        }
        item.progress = 0
        item.receivedBytes = 0
        if resetRetries { item.retries = [:] }
        item.state = .running
        item.queuedVisible = item.queuedVisible || items.contains(where: { $0 === item })
        try? FileManager.default.removeItem(at: PartFiles.directory(item.id, profileID: profileID))
        activeDownloadIDs.remove(item.id)
        inFlightBeginIDs.remove(item.id)
        mergingIDs.remove(item.id)
        retryingSlots = retryingSlots.filter { $0.id != item.id }
        enqueueDownload(item)
    }

    func resumeInterrupted() {
        reconcileDownloadQueue()
        for item in items where !item.userPaused && (item.resumeData != nil || !item.partResume.isEmpty) {
            if case .failed = item.state { resume(item) }
        }
    }

    func remove(_ item: DownloadItem) {
        if item.compressing {
            if item.compressionQueued {
                compressionQueue.removeAll { $0 === item }
                item.compressionQueued = false
                item.compressing = false
                if let file = item.exportFile, FileManager.default.fileExists(atPath: file.path) {
                    complete(item, file: file)
                } else {
                    items.removeAll { $0 === item }
                }
                return
            }
            item.compressionTask?.cancel()
            return
        }
        cancelledIDs.insert(item.id)
        item.exportToken = nil
        item.state = .failed("Cancelled")
        item.downloadQueued = false
        item.attemptID = UUID()
        downloadQueue.removeAll { $0 === item }
        for task in item.partTasks.values {
            sessionItems[task.taskIdentifier] = nil
            task.cancel()
        }
        item.partTasks = [:]
        try? FileManager.default.removeItem(at: PartFiles.directory(item.id, profileID: profileID))
        if let task = item.task {
            sessionItems[task.taskIdentifier] = nil
            task.cancel()
            item.task = nil
        }
        item.streamTask?.cancel()
        if let download = item.download {
            if webKitItems.removeValue(forKey: ObjectIdentifier(download)) != nil {
                releaseBackgroundTime()
            }
            item.download = nil
            download.cancel { _ in }
        }
        items.removeAll { $0 === item }
        pendingHiddenCompressions.removeAll { $0 === item }
        releaseDownloadSlot(for: item.id)
    }

    func clearFinished() {
        items.removeAll { $0.state == .finished }
    }

    private func drainDuplicatePrompts() {
        let pending = duplicatePrompts
        duplicatePrompts.removeAll()
        for prompt in pending { prompt.cancel() }
    }

    func shutdownForProfileSwitch() {
        timer?.invalidate()
        timer = nil
        drainDuplicatePrompts()
        suspendCompressions()
        cancelBatch()
        refreshGeneration += 1
        if downloader.manager === self {
            downloader.manager = nil
        }
        releaseBackgroundTime(force: true)
    }

    func reset() {
        timer?.invalidate()
        timer = nil
        refreshGeneration += 1
        drainDuplicatePrompts()
        cancelBatch()
        downloadQueue.removeAll()
        activeDownloadIDs.removeAll()
        activeItems.removeAll()
        inFlightBeginIDs.removeAll()
        mergingIDs.removeAll()
        retryingSlots.removeAll()
        cancelledIDs.removeAll()
        compressionQueue.removeAll()
        pendingHiddenCompressions.removeAll()
        activeCompressionItem = nil
        for task in compressionTasks.values { task.cancel() }
        for item in items {
            item.exportToken = nil
            remove(item)
        }
        items.removeAll()
        records = [:]
        compressing = [:]
        batch = nil
        folders = []
        files = []
        privateFiles = []
        folderFiles = [:]
        unlocked = []
        releaseBackgroundTime(force: true)
    }

    func delete(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        MediaLoader.invalidate(url)
        let rKey = recordKey(for: url)
        if records[rKey] != nil || records[url.lastPathComponent] != nil {
            records[rKey] = nil
            records[url.lastPathComponent] = nil
            saveRecords()
        }
        items.removeAll { $0.fileURL == url && $0.state == .finished }
        refresh()
    }

    @discardableResult
    func refresh() -> Task<Void, Never> {
        refreshGeneration += 1
        let generation = refreshGeneration
        let pending = Set(items.filter(\.isActive).compactMap(\.fileURL))
        let unlockedNames = unlocked
        let currentProfileID = profileID
        return Task {
            let scan = await Task.detached(priority: .userInitiated) {
                DownloadScan.make(pending: pending, unlocked: unlockedNames, profileID: currentProfileID)
            }.value
            guard generation == self.refreshGeneration else { return }
            self.files = scan.files
            self.privateFiles = scan.privateFiles
            self.folders = scan.folders
            self.folderFiles = scan.folderFiles
            self.unlocked = scan.unlocked
        }
    }

    func isUnlocked(_ folder: DownloadFolder) -> Bool { !folder.isLocked || unlocked.contains(folder.name) }

    func files(in folder: DownloadFolder) -> [URL] { isUnlocked(folder) ? folderFiles[folder.url] ?? [] : [] }

    var searchable: [URL] { files + folders.filter { !$0.isLocked }.flatMap { folderFiles[$0.url] ?? [] } }

    func unlock(_ folder: DownloadFolder) async -> Bool {
        if isUnlocked(folder) { return true }
        guard await authenticateOwner(reason: "Unlock \(folder.name)") else { return false }
        unlocked.insert(folder.name)
        await refresh().value
        return true
    }

    func lockAll() {
        guard !unlocked.isEmpty else { return }
        unlocked.removeAll()
        refresh()
    }

    @discardableResult
    func createFolder(name: String, locked: Bool) throws -> DownloadFolder {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = Paths.unique(in: locked ? Paths.lockedDownloads : Paths.downloads, name: cleaned.isEmpty ? "New Folder" : cleaned, avoiding: [Paths.downloads, Paths.lockedDownloads])
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        if locked { unlocked.insert(target.lastPathComponent) }
        refresh()
        return DownloadFolder(url: target, isLocked: locked)
    }

    private func migrateRecordPrefix(from oldFolder: URL, to newFolder: URL) {
        let oldPrefix = recordKey(for: oldFolder) + "/"
        let newPrefix = recordKey(for: newFolder) + "/"
        guard oldPrefix != newPrefix else { return }
        var updated = false
        for (key, value) in Array(records) where key.hasPrefix(oldPrefix) {
            let suffix = key.dropFirst(oldPrefix.count)
            records[key] = nil
            records[newPrefix + suffix] = value
            updated = true
        }
        if updated { saveRecords() }
    }

    func rename(_ folder: DownloadFolder, to name: String) async {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != folder.name, await unlock(folder) else { return }
        let target = Paths.unique(in: folder.url.deletingLastPathComponent(), name: cleaned, avoiding: [Paths.downloads, Paths.lockedDownloads])
        guard (try? FileManager.default.moveItem(at: folder.url, to: target)) != nil else { return }
        migrateRecordPrefix(from: folder.url, to: target)
        if folder.isLocked { unlocked.remove(folder.name); unlocked.insert(target.lastPathComponent) }
        refresh()
    }

    func setLocked(_ folder: DownloadFolder, _ locked: Bool) async {
        guard folder.isLocked != locked else { return }
        if !locked, !(await unlock(folder)) { return }
        let target = Paths.unique(in: locked ? Paths.lockedDownloads : Paths.downloads, name: folder.name, avoiding: [Paths.downloads, Paths.lockedDownloads])
        guard (try? FileManager.default.moveItem(at: folder.url, to: target)) != nil else { return }
        migrateRecordPrefix(from: folder.url, to: target)
        unlocked.remove(folder.name)
        refresh()
    }

    func delete(_ folder: DownloadFolder) async {
        guard await unlock(folder) else { return }
        for file in folderFiles[folder.url] ?? [] {
            records[recordKey(for: file)] = nil
            records[file.lastPathComponent] = nil
        }
        saveRecords()
        let folderURL = folder.url
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: folderURL)
        }.value
        unlocked.remove(folder.name)
        refresh()
    }

    func move(_ urls: [URL], to folder: DownloadFolder?) throws {
        if let folder, !isUnlocked(folder) {
            throw CocoaError(.fileReadNoPermission)
        }
        let directory = folder?.url ?? Paths.downloads
        var recordsChanged = false
        defer {
            if recordsChanged { saveRecords() }
            refresh()
        }
        for url in urls where url.deletingLastPathComponent() != directory {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let oldKey = recordKey(for: url)
            let legacyRecord = records[oldKey] ?? records[url.lastPathComponent]
            let destination = Paths.unique(in: directory, name: url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            if let legacyRecord {
                let newKey = recordKey(for: destination)
                if newKey != oldKey {
                    records[oldKey] = nil
                    if records[url.lastPathComponent] != nil, oldKey != url.lastPathComponent { records[url.lastPathComponent] = nil }
                }
                records[newKey] = legacyRecord
                recordsChanged = true
            }
            for item in items where item.fileURL == url && item.state == .finished {
                item.directory = directory
                item.filename = destination.lastPathComponent
                item.fileURL = destination
            }
        }
    }

    private static func byteRange(in request: URLRequest?) -> ClosedRange<Int64>? {
        guard let header = request?.value(forHTTPHeaderField: "Range"),
              header.lowercased().hasPrefix("bytes="),
              let bounds = header.dropFirst(6).split(separator: ",", maxSplits: 1).first?.split(separator: "-"),
              bounds.count == 2,
              let lower = Int64(bounds[0]),
              let upper = Int64(bounds[1]) else { return nil }
        return lower...upper
    }

    private func startTask(_ task: URLSessionDownloadTask, for item: DownloadItem, visible: Bool, part: Int? = nil, range: ClosedRange<Int64>? = nil) {
        let meta = DownloadMeta(id: item.id, directory: item.directory.path, name: item.filename, visible: visible,
                                part: part, parts: part == nil ? nil : item.segments,
                                totalBytes: item.totalBytes > 0 ? item.totalBytes : nil,
                                rangeLower: range?.lowerBound, rangeUpper: range?.upperBound,
                                source: item.sourceURL?.absoluteString, page: item.sourcePage?.absoluteString, profileID: profileID,
                                export: item.export, attemptID: item.attemptID)
        task.taskDescription = (try? JSONEncoder().encode(meta)).flatMap { String(data: $0, encoding: .utf8) }
        if let part { item.partTasks[part] = task } else { item.task = task }
        item.state = .running
        activeItems[item.id] = item
        sessionItems[task.taskIdentifier] = item
        task.resume()
    }

    private func restoreSessionTasks() {
        downloader.session.getAllTasks { tasks in
            let downloads = tasks.compactMap { $0 as? URLSessionDownloadTask }
            Task { @MainActor in
                var restoredPartIDs: Set<UUID> = []
                for task in downloads where self.sessionItems[task.taskIdentifier] == nil {
                    guard task.state == .running || task.state == .suspended else { continue }
                    guard let meta = BackgroundDownloader.meta(of: task), meta.profileID == self.profileID else { continue }
                    let item = self.activeItems[meta.id] ?? self.items.first { $0.id == meta.id } ?? DownloadItem(id: meta.id, filename: meta.name, directory: URL(fileURLWithPath: meta.directory))
                    if let attempt = meta.attemptID { item.attemptID = attempt }
                    if let total = meta.totalBytes, total > 0, item.totalBytes == 0 { item.totalBytes = total }
                    if let part = meta.part {
                        item.segments = meta.parts ?? 1
                        item.partTasks[part] = task
                        if let req = task.originalRequest {
                            item.partRequests[part] = req
                        } else if let lo = meta.rangeLower, let hi = meta.rangeUpper, let src = meta.source.flatMap(URL.init(string:)) {
                            var req = URLRequest(url: src)
                            req.setValue("bytes=\(lo)-\(hi)", forHTTPHeaderField: "Range")
                            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                            item.partRequests[part] = req
                        }
                        restoredPartIDs.insert(item.id)
                    } else {
                        item.task = task
                    }
                    item.sourceURL = meta.source.flatMap(URL.init(string:)) ?? task.originalRequest?.url
                    item.sourcePage = meta.page.flatMap(URL.init(string:))
                    item.export = meta.export ?? (Paths.isLibraryDownload(item.directory) ? .smaller : .original)
                    if task.state == .suspended {
                        item.state = .paused
                    } else {
                        self.sessionItems[task.taskIdentifier] = item
                        self.activeItems[item.id] = item
                        self.activeDownloadIDs.insert(item.id)
                    }
                    if meta.visible, !self.items.contains(where: { $0 === item }) { self.items.insert(item, at: 0) }
                }
                for id in restoredPartIDs {
                    guard let item = self.activeItems[id] ?? self.items.first(where: { $0.id == id }) else { continue }
                    let folder = PartFiles.directory(id, profileID: self.profileID)
                    for idx in 0..<item.segments {
                        let file = folder.appending(path: "\(idx)")
                        if let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value, size > 0 {
                            item.partsDone.insert(idx)
                            item.partWritten[idx] = size
                        }
                    }
                    let totalWritten = item.partWritten.values.reduce(0, +)
                    item.receivedBytes = totalWritten
                    if item.totalBytes > 0 { item.progress = min(1, Double(totalWritten) / Double(item.totalBytes)) }
                    if item.partsDone.count == item.segments {
                        let meta = DownloadMeta(id: item.id, directory: item.directory.path, name: item.filename, visible: true, part: 0, parts: item.segments, profileID: self.profileID, attemptID: item.attemptID)
                        self.mergeParts(for: item, meta: meta, count: item.segments)
                    }
                }
                self.restoringTasks = false
                self.reconcileDownloadQueue()
                let keepIDs = Set(self.activeItems.keys).union(self.items.map(\.id))
                self.cleanupStaleArtifacts(activeIDs: keepIDs)
            }
        }
    }

    private func item(forTask id: Int, meta: DownloadMeta?) -> DownloadItem? {
        if let item = sessionItems[id] { return item }
        guard let meta, meta.profileID == profileID, !cancelledIDs.contains(meta.id) else { return nil }
        if let item = activeItems[meta.id] ?? items.first(where: { $0.id == meta.id }) { return item }
        let item = DownloadItem(id: meta.id, filename: meta.name, directory: URL(fileURLWithPath: meta.directory))
        if let attempt = meta.attemptID { item.attemptID = attempt }
        if let total = meta.totalBytes, total > 0 { item.totalBytes = total }
        item.sourceURL = meta.source.flatMap(URL.init(string:))
        item.sourcePage = meta.page.flatMap(URL.init(string:))
        item.segments = meta.parts ?? 1
        item.export = meta.export ?? (Paths.isLibraryDownload(item.directory) ? .smaller : .original)
        activeItems[item.id] = item
        if meta.visible { items.insert(item, at: 0) }
        return item
    }

    func sessionProgress(task id: Int, meta: DownloadMeta?, written: Int64, expected: Int64) {
        guard let item = item(forTask: id, meta: meta), item.state == .running else { return }
        if let attempt = meta?.attemptID, attempt != item.attemptID { return }
        if let part = meta?.part {
            item.partWritten[part] = written
            let totalWritten = item.partWritten.values.reduce(0, +)
            let nextProgress = item.totalBytes > 0 ? min(1, Double(totalWritten) / Double(item.totalBytes)) : item.progress
            if (item.receivedBytes == 0 && totalWritten > 0) || abs(nextProgress - item.progress) >= 0.005 || totalWritten - item.receivedBytes >= 262_144 || nextProgress >= 1 {
                item.receivedBytes = totalWritten
                if item.totalBytes > 0 { item.progress = nextProgress }
            }
            return
        }
        let nextTotal = max(expected, 0)
        let nextProgress = expected > 0 ? Double(written) / Double(expected) : item.progress
        if (item.receivedBytes == 0 && written > 0) || nextTotal != item.totalBytes || abs(nextProgress - item.progress) >= 0.005 || written - item.receivedBytes >= 262_144 || nextProgress >= 1 {
            item.receivedBytes = written
            item.totalBytes = nextTotal
            if expected > 0 { item.progress = nextProgress }
        }
    }

    func sessionFinished(task id: Int, meta: DownloadMeta?, file: URL) {
        if let meta, cancelledIDs.contains(meta.id) {
            sessionItems[id] = nil
            try? FileManager.default.removeItem(at: file)
            reconcileDownloadQueue()
            return
        }
        guard meta?.profileID == profileID else {
            if let meta, Paths.isLibraryDownload(URL(fileURLWithPath: meta.directory)) {
                _ = try? Paths.publishDownload(file, profileID: meta.profileID)
            }
            return
        }
        let item = item(forTask: id, meta: meta)
        sessionItems[id] = nil
        if let item, let attempt = meta?.attemptID, attempt != item.attemptID {
            try? FileManager.default.removeItem(at: file)
            reconcileDownloadQueue()
            return
        }
        item?.task = nil
        guard FileManager.default.fileExists(atPath: file.path) else {
            item?.state = .failed("Downloaded file is missing")
            if let itemID = item?.id ?? meta?.id { releaseDownloadSlot(for: itemID) } else { reconcileDownloadQueue() }
            return
        }
        if let item {
            finish(item, file: file)
        } else {
            record(file, source: meta?.source.flatMap(URL.init(string:)), page: meta?.page.flatMap(URL.init(string:)))
            refresh()
            if let metaID = meta?.id { releaseDownloadSlot(for: metaID) } else { reconcileDownloadQueue() }
        }
    }

    func partFinished(task id: Int, meta: DownloadMeta) {
        if cancelledIDs.contains(meta.id) {
            sessionItems[id] = nil
            try? FileManager.default.removeItem(at: PartFiles.directory(meta.id, profileID: meta.profileID))
            reconcileDownloadQueue()
            return
        }
        guard let part = meta.part, let item = item(forTask: id, meta: meta) else {
            sessionItems[id] = nil
            reconcileDownloadQueue()
            return
        }
        sessionItems[id] = nil
        if let attempt = meta.attemptID, attempt != item.attemptID {
            reconcileDownloadQueue()
            return
        }
        item.partTasks[part] = nil
        let folder = PartFiles.directory(item.id, profileID: meta.profileID)
        let count = meta.parts ?? item.segments
        guard item.partsDone.count < count else { return }
        for index in 0..<count where FileManager.default.fileExists(atPath: folder.appending(path: "\(index)").path) {
            item.partsDone.insert(index)
        }
        guard item.partsDone.count == count else { return }
        mergeParts(for: item, meta: meta, count: count)
    }

    private func mergeParts(for item: DownloadItem, meta: DownloadMeta, count: Int) {
        let itemID = item.id
        let attempt = item.attemptID
        let destination = item.directory
        let name = item.filename
        guard !mergingIDs.contains(itemID) else { return }
        mergingIDs.insert(itemID)
        Task.detached {
            let directory = try? Paths.transferDirectory(destination, id: itemID, profileID: meta.profileID)
            let file = directory.flatMap { Self.merge(id: itemID, profileID: meta.profileID, parts: count, into: $0, name: name) }
            await MainActor.run {
                self.mergingIDs.remove(itemID)
                guard let current = self.activeItems[itemID] ?? self.items.first(where: { $0.id == itemID }),
                      current.attemptID == attempt,
                      !self.cancelledIDs.contains(itemID) else {
                    if let file { try? FileManager.default.removeItem(at: file) }
                    self.releaseDownloadSlot(for: itemID)
                    return
                }
                if let file {
                    self.finish(current, file: file)
                } else {
                    current.state = .failed("Couldn't combine the downloaded parts")
                    self.releaseDownloadSlot(for: itemID)
                }
            }
        }
    }

    nonisolated private static func merge(id: UUID, profileID: UUID?, parts: Int, into directory: URL, name: String) -> URL? {
        let folder = PartFiles.directory(id, profileID: profileID)
        let destination = Paths.unique(in: directory, name: name)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil),
              let output = try? FileHandle(forWritingTo: destination) else { return nil }
        do {
            for index in 0..<parts {
                let input = try FileHandle(forReadingFrom: folder.appending(path: "\(index)"))
                defer { try? input.close() }
                while let chunk = try input.read(upToCount: 8 << 20), !chunk.isEmpty {
                    try output.write(contentsOf: chunk)
                }
            }
            try output.close()
            try? FileManager.default.removeItem(at: folder)
            return destination
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: destination)
            return nil
        }
    }

    private func finish(_ item: DownloadItem, file: URL) {
        releaseDownloadSlot(for: item.id)
        do {
            let finished: URL
            if Paths.isLibraryDownload(item.directory) {
                finished = try Paths.stageFinishedDownload(file, name: file.lastPathComponent, id: item.id, profileID: profileID)
                if finished != file { _ = rmdir(file.deletingLastPathComponent().path) }
            } else {
                finished = file
            }
            let mode = item.export
            if mode != .original, MediaKind(finished) == .video || ImageCompressor.canCompress(finished) {
                if UIApplication.shared.applicationState == .background {
                    item.state = .running
                    item.exportFile = finished
                    item.exportPending = true
                    if !items.contains(where: { $0 === item }), !pendingHiddenCompressions.contains(where: { $0 === item }) {
                        pendingHiddenCompressions.append(item)
                    }
                    return
                }
                startCompression(item, file: finished, mode: mode)
                return
            }
            complete(item, file: finished)
        } catch {
            item.state = .failed(error.localizedDescription)
        }
    }

    func startCompression(_ item: DownloadItem, file: URL, mode: VideoExport) {
        item.state = .running
        item.compressing = true
        item.compressionQueued = true
        item.progress = 0
        item.exportFile = file
        item.export = mode
        item.exportPending = false
        pendingHiddenCompressions.removeAll { $0 === item }
        if activeCompressionItem !== item, !compressionQueue.contains(where: { $0 === item }) {
            compressionQueue.append(item)
        }
        pumpCompressionQueue()
    }

    private func pumpCompressionQueue() {
        guard activeCompressionItem == nil, compressionTasks.isEmpty else { return }
        while !compressionQueue.isEmpty {
            let item = compressionQueue.removeFirst()
            guard item.compressing, let file = item.exportFile, FileManager.default.fileExists(atPath: file.path) else {
                let wasCompressing = item.compressing
                item.compressing = false
                item.compressionQueued = false
                if wasCompressing { item.state = .failed("Downloaded file is missing") }
                continue
            }
            activeCompressionItem = item
            item.compressionQueued = false
            item.progress = 0
            let token = UUID()
            item.exportToken = token
            let mode = item.export
            item.compressionTask = Task {
                let compressed: URL?
                if MediaKind(file) == .video {
                    compressed = try? await VideoCompressor.transcode(file, to: mode) { fraction in
                        Task { @MainActor in if item.exportToken == token { item.progress = fraction } }
                    }
                } else {
                    compressed = try? await ImageCompressor.compress(file)
                }
                guard item.exportToken == token else {
                    // If compression finished right as suspendCompressions() ran, complete with the compressed file
                    // instead of letting resumeCompressions() re-encode an already-compressed output.
                    if let compressed, item.exportPending {
                        item.exportPending = false
                        item.exportFile = compressed
                        self.pendingHiddenCompressions.removeAll { $0 === item }
                        self.complete(item, file: compressed)
                    }
                    return
                }
                if let compressed { item.exportFile = compressed }
                item.exportToken = nil
                item.compressing = false
                item.compressionQueued = false
                item.compressionTask = nil
                if self.activeCompressionItem === item { self.activeCompressionItem = nil }
                self.complete(item, file: compressed ?? file)
                self.pumpCompressionQueue()
            }
            return
        }
    }

    func suspendCompressions() {
        var targets: [DownloadItem] = items.filter(\.compressing)
        for item in compressionQueue where !targets.contains(where: { $0 === item }) {
            targets.append(item)
        }
        if let active = activeCompressionItem, !targets.contains(where: { $0 === active }) {
            targets.append(active)
        }
        compressionQueue.removeAll()
        activeCompressionItem = nil
        for item in targets {
            item.exportToken = nil
            item.exportPending = true
            item.compressing = false
            item.compressionQueued = false
            item.compressionTask?.cancel()
            item.compressionTask = nil
            if !items.contains(where: { $0 === item }), !pendingHiddenCompressions.contains(where: { $0 === item }) {
                pendingHiddenCompressions.append(item)
            }
        }
    }

    func resumeCompressions() {
        let candidates = items + pendingHiddenCompressions
        pendingHiddenCompressions.removeAll()
        var seen: Set<ObjectIdentifier> = []
        for item in candidates where seen.insert(ObjectIdentifier(item)).inserted && item.exportPending && item.compressionTask == nil {
            guard let file = item.exportFile, FileManager.default.fileExists(atPath: file.path) else {
                item.exportPending = false
                item.state = .failed("Downloaded file is missing")
                continue
            }
            startCompression(item, file: file, mode: item.export)
        }
    }

    private func complete(_ item: DownloadItem, file stagedFile: URL) {
        guard item.state != .finished else { return }
        let file: URL
        do {
            file = try Paths.isLibraryDownload(item.directory) ? Paths.publishDownload(stagedFile, profileID: profileID) : stagedFile
        } catch {
            item.state = .failed(error.localizedDescription)
            return
        }
        item.directory = file.deletingLastPathComponent()
        item.fileURL = file
        item.filename = file.lastPathComponent
        item.progress = 1
        item.state = .finished
        if Paths.isLibraryDownload(item.directory) { record(file, source: item.sourceURL, page: item.sourcePage) }
        refresh()
        item.onFinish?(file)
    }

    static func canCompress(_ file: URL) -> Bool {
        MediaKind(file) == .video || ImageCompressor.canCompress(file)
    }

    func compress(_ file: URL, to mode: VideoExport? = nil) async throws -> URL {
        guard compressing[file] == nil else { throw VideoCompressor.Failure("Already compressing \(file.lastPathComponent)") }
        let status = CompressionStatus(fraction: mode == nil ? nil : 0)
        compressing[file] = status
        let task = Task<URL, Error> {
            if let mode {
                try await VideoCompressor.transcode(file, to: mode) { fraction in
                    Task { @MainActor in status.fraction = fraction }
                }
            } else {
                try await ImageCompressor.compress(file)
            }
        }
        compressionTasks[file] = task
        defer {
            compressing[file] = nil
            compressionTasks[file] = nil
            pumpCompressionQueue()
        }
        let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        MediaLoader.invalidate(file)
        if result != file {
            MediaLoader.invalidate(result)
            let oldKey = recordKey(for: file)
            if let existing = record(for: file) {
                records[recordKey(for: result)] = existing
                records[oldKey] = nil
                records[file.lastPathComponent] = nil
                saveRecords()
            }
        }
        refresh()
        return result
    }

    func cancelCompression(_ file: URL) {
        compressionTasks[file]?.cancel()
    }

    func compress(batch files: [URL], videoMode: VideoExport?) async -> BatchSummary {
        let task = Task { await runBatch(files, videoMode: videoMode) }
        batchTask = task
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func cancelBatch() {
        batchTask?.cancel()
    }

    private func runBatch(_ files: [URL], videoMode: VideoExport?) async -> BatchSummary {
        var summary = BatchSummary()
        let jobs = files.filter { file in
            let supported = MediaKind(file) == .video ? videoMode != nil : ImageCompressor.canCompress(file)
            if !supported { summary.unsupported += 1 }
            return supported
        }
        batch = BatchStatus(total: jobs.count)
        defer {
            batch = nil
            batchTask = nil
        }
        for file in jobs {
            if Task.isCancelled { summary.cancelled = true; break }
            batch?.current = file
            let before = FileSize.of(file)
            do {
                let result = try await compress(file, to: MediaKind(file) == .video ? videoMode : nil)
                summary.compressed += 1
                summary.saved += Int64(max(0, before - FileSize.of(result)))
            } catch is CancellationError {
                summary.cancelled = true
                break
            } catch is NotSmaller {
                summary.notSmaller += 1
            } catch {
                summary.failed += 1
            }
            batch?.done += 1
        }
        return summary
    }

    private func record(_ file: URL, source: URL?, page: URL?) {
        records[recordKey(for: file)] = DownloadRecord(source: source, page: page, date: .now)
        saveRecords()
    }

    private func saveRecords() {
        if let data = try? JSONEncoder().encode(records) {
            safeWrite(data, to: recordsURL, options: .atomic)
        }
    }

    func sessionFailed(task id: Int, meta: DownloadMeta?, message: String, resumeData: Data?, cancelled: Bool) {
        if let meta, cancelledIDs.contains(meta.id) {
            sessionItems[id] = nil
            reconcileDownloadQueue()
            return
        }
        let item = item(forTask: id, meta: meta)
        sessionItems[id] = nil
        guard let item else {
            reconcileDownloadQueue()
            return
        }
        if let attempt = meta?.attemptID, attempt != item.attemptID {
            reconcileDownloadQueue()
            return
        }
        if let part = meta?.part {
            item.partTasks[part] = nil
            if let resumeData { item.partResume[part] = resumeData }
            if message == BackgroundDownloader.rangeUnsupported {
                if !item.forceSingle {
                    item.forceSingle = true
                    restart(item)
                    return
                }
            }
        } else {
            item.task = nil
            item.resumeData = resumeData ?? item.resumeData
        }
        guard item.state != .paused, !(cancelled && item.userPaused) else {
            reconcileDownloadQueue()
            return
        }
        if cancelled && resumeData == nil && meta?.part != nil {
            if item.partTasks.isEmpty && !retryingSlots.contains(where: { $0.id == item.id }) {
                item.state = .failed(message)
                releaseDownloadSlot(for: item.id)
            } else {
                reconcileDownloadQueue()
            }
            return
        }
        let nonRetryableClientError = message.hasPrefix("Server returned 4")
            && message != "Server returned 408"
            && message != "Server returned 429"
        let slot = meta?.part ?? -1
        let retryKey = RetrySlot(id: item.id, slot: slot)
        if !cancelled, !nonRetryableClientError, item.retries[slot, default: 0] < 3 {
            item.retries[slot, default: 0] += 1
            let attempt = item.retries[slot] ?? 1
            let generation = item.attemptID
            retryingSlots.insert(retryKey)
            Task {
                try? await Task.sleep(for: .seconds(Double(attempt)))
                retryingSlots.remove(retryKey)
                guard item.attemptID == generation, item.state == .running else {
                    reconcileDownloadQueue()
                    return
                }
                retry(item, slot: slot)
            }
            return
        }
        for sibling in item.partTasks.values {
            sessionItems[sibling.taskIdentifier] = nil
            sibling.cancel()
        }
        item.partTasks = [:]
        item.state = .failed(resumeData != nil ? "Interrupted" : message)
        releaseDownloadSlot(for: item.id)
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        for item in webKitItems.values {
            guard let progress = item.download?.progress else { continue }
            item.receivedBytes = progress.completedUnitCount
            item.totalBytes = max(progress.totalUnitCount, 0)
            if progress.totalUnitCount > 0 { item.progress = progress.fractionCompleted }
        }
        if webKitItems.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    private func holdBackgroundTime() {
        backgroundHoldCount += 1
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Pane downloads") { [weak self] in
            MainActor.assumeIsolated { self?.releaseBackgroundTime(force: true) }
        }
    }

    private func releaseBackgroundTime(force: Bool = false) {
        if force {
            backgroundHoldCount = 0
        } else {
            backgroundHoldCount = max(0, backgroundHoldCount - 1)
            guard backgroundHoldCount == 0 else { return }
        }
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private static func isSessionResumeData(_ data: Data) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
        return plist["NSURLSessionResumeInfoVersion"] != nil
    }

    private static func matchingCookies(_ cookies: [HTTPCookie], for url: URL) -> [HTTPCookie] {
        let host = url.host()?.lowercased() ?? ""
        let path = url.path.isEmpty ? "/" : url.path
        let isHTTPS = url.scheme?.lowercased() == "https"
        let now = Date.now
        return cookies.filter { cookie in
            if cookie.isSecure && !isHTTPS { return false }
            if let expires = cookie.expiresDate, expires <= now { return false }
            let domain = cookie.domain.lowercased().hasPrefix(".") ? String(cookie.domain.lowercased().dropFirst()) : cookie.domain.lowercased()
            guard host == domain || host.hasSuffix("." + domain) else { return false }
            let cPath = cookie.path
            return path == cPath || cPath == "/" || path.hasPrefix(cPath.hasSuffix("/") ? cPath : cPath + "/")
        }
    }

    static func request(for url: URL, from webView: WKWebView, referer: URL? = nil) async -> URLRequest {
        var request = URLRequest(url: url)
        if let page = referer ?? webView.backForwardList.currentItem?.url ?? webView.url, page != url {
            request.setValue(page.absoluteString, forHTTPHeaderField: "Referer")
        }
        if let custom = webView.customUserAgent, !custom.isEmpty {
            request.setValue(custom, forHTTPHeaderField: "User-Agent")
        } else if let cached = cachedUserAgent {
            request.setValue(cached, forHTTPHeaderField: "User-Agent")
        } else if let agent = await fetchUserAgent(from: webView) {
            cachedUserAgent = agent
            request.setValue(agent, forHTTPHeaderField: "User-Agent")
        }
        let cookies = matchingCookies(await webView.configuration.websiteDataStore.httpCookieStore.allCookies(), for: url)
        for (field, value) in HTTPCookie.requestHeaderFields(with: cookies) {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    static func anonymousRequest(for url: URL, referer: URL?) -> URLRequest {
        var request = URLRequest(url: url)
        if let referer, referer != url {
            request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        }
        if let cached = cachedUserAgent {
            request.setValue(cached, forHTTPHeaderField: "User-Agent")
        }
        return request
    }

    static func request(for url: URL, referer: URL?) async -> URLRequest {
        var request = anonymousRequest(for: url, referer: referer)
        let cookies = matchingCookies(await ProfileStorage.websiteDataStore.httpCookieStore.allCookies(), for: url)
        for (field, value) in HTTPCookie.requestHeaderFields(with: cookies) {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    private static func fetchUserAgent(from webView: WKWebView) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { @MainActor in
                (try? await webView.callAsyncJavaScript("return navigator.userAgent", contentWorld: .defaultClient)) as? String
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(1500))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

extension DownloadManager: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping @MainActor (URL?) -> Void) {
        guard let item = webKitItems[ObjectIdentifier(download)] else { return completionHandler(nil) }
        if let existing = item.fileURL, item.resumeData == nil, FileManager.default.fileExists(atPath: existing.path) {
            return completionHandler(existing)
        }
        if item.resumeData == nil, Paths.isLibraryDownload(item.directory), confirmDuplicate(url: download.originalRequest?.url ?? item.sourceURL, filename: suggestedFilename, proceed: { [weak self] in
            guard let self else {
                completionHandler(nil)
                return
            }
            self.chooseDestination(for: item, response: response, suggestedFilename: suggestedFilename, completionHandler: completionHandler)
        }, cancel: { [weak self] in
            if self?.webKitItems.removeValue(forKey: ObjectIdentifier(download)) != nil {
                self?.releaseBackgroundTime()
            }
            self?.items.removeAll { $0 === item }
            completionHandler(nil)
        }) { return }
        chooseDestination(for: item, response: response, suggestedFilename: suggestedFilename, completionHandler: completionHandler)
    }

    private func chooseDestination(for item: DownloadItem, response: URLResponse, suggestedFilename: String, completionHandler: @escaping @MainActor (URL?) -> Void) {
        do {
            let directory = try Paths.transferDirectory(item.directory, id: item.id, profileID: profileID)
            let destination = Paths.unique(in: directory, name: BackgroundDownloader.filename(suggested: suggestedFilename, response: response))
            item.filename = destination.lastPathComponent
            item.fileURL = destination
            completionHandler(destination)
        } catch {
            item.state = .failed(error.localizedDescription)
            completionHandler(nil)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = webKitItems.removeValue(forKey: ObjectIdentifier(download)) else { return }
        releaseBackgroundTime()
        if let url = item.fileURL { finish(item, file: url) } else { item.state = .finished }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let item = webKitItems.removeValue(forKey: ObjectIdentifier(download)) else { return }
        releaseBackgroundTime()
        item.resumeData = resumeData ?? item.resumeData
        if item.state == .running, !item.userPaused {
            item.state = .failed(resumeData != nil ? "Interrupted" : error.localizedDescription)
        }
        refresh()
    }
}

nonisolated final class BackgroundDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BackgroundDownloader()
    static let rangeUnsupported = "This server doesn't support parallel downloads"
    weak var manager: DownloadManager?
    nonisolated(unsafe) var eventsCompletion: (() -> Void)?
    private let lock = NSLock()
    nonisolated(unsafe) private var lastProgress: [Int: Date] = [:]
    nonisolated(unsafe) private var metaCache: [Int: DownloadMeta] = [:]

    private final class SessionDelegateProxy: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        weak var owner: BackgroundDownloader?

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            var next = request
            if let fromHost = task.originalRequest?.url?.host()?.lowercased(),
               let toHost = request.url?.host()?.lowercased(),
               fromHost != toHost {
                next.setValue(nil, forHTTPHeaderField: "Cookie")
                next.setValue(nil, forHTTPHeaderField: "Referer")
            }
            completionHandler(next)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            owner?.urlSession(session, downloadTask: downloadTask, didWriteData: bytesWritten, totalBytesWritten: totalBytesWritten, totalBytesExpectedToWrite: totalBytesExpectedToWrite)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            owner?.urlSession(session, downloadTask: downloadTask, didFinishDownloadingTo: location)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            owner?.urlSession(session, task: task, didCompleteWithError: error)
        }

        func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
            owner?.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        }
    }

    let session: URLSession

    private override init() {
        let proxy = SessionDelegateProxy()
        let config = URLSessionConfiguration.background(withIdentifier: "com.bryce.pane.downloads")
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.httpShouldSetCookies = false
        config.httpMaximumConnectionsPerHost = 12
        self.session = URLSession(configuration: config, delegate: proxy, delegateQueue: nil)
        super.init()
        proxy.owner = self
    }

    static func meta(of task: URLSessionTask) -> DownloadMeta? {
        task.taskDescription.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(DownloadMeta.self, from: $0) }
    }

    private func cachedMeta(of task: URLSessionTask) -> DownloadMeta? {
        let id = task.taskIdentifier
        lock.lock()
        if let hit = metaCache[id] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        guard let decoded = Self.meta(of: task) else { return nil }
        lock.lock()
        metaCache[id] = decoded
        lock.unlock()
        return decoded
    }

    private func clearTaskState(_ id: Int) {
        lock.lock()
        lastProgress[id] = nil
        metaCache[id] = nil
        lock.unlock()
    }

    static func filename(suggested: String?, response: URLResponse?) -> String {
        var name = suggested.flatMap { $0.isEmpty ? nil : $0 } ?? (response?.url?.lastPathComponent ?? "download")
        if name == "Unknown" || name.isEmpty { name = response?.url?.lastPathComponent ?? "download" }
        if (name as NSString).pathExtension.isEmpty, let mime = response?.mimeType, let ext = UTType(mimeType: mime)?.preferredFilenameExtension {
            name += ".\(ext)"
        }
        return name
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let id = downloadTask.taskIdentifier
        lock.lock()
        let due = lastProgress[id].map { Date.now.timeIntervalSince($0) > 0.35 } ?? true
        if due { lastProgress[id] = .now }
        lock.unlock()
        guard due else { return }
        let meta = cachedMeta(of: downloadTask)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                BackgroundDownloader.shared.manager?.sessionProgress(task: id, meta: meta, written: totalBytesWritten, expected: totalBytesExpectedToWrite)
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let id = downloadTask.taskIdentifier
        let meta = cachedMeta(of: downloadTask)
        clearTaskState(id)
        if let meta, let part = meta.part {
            let http = downloadTask.response as? HTTPURLResponse
            debugLog("part \(part) status=\(http?.statusCode ?? -1) range=\(http?.value(forHTTPHeaderField: "Content-Range") ?? "-") sent=\(downloadTask.originalRequest?.value(forHTTPHeaderField: "Range") ?? "-")")
            guard http?.statusCode == 206 else {
                let throttled = [429, 503].contains(http?.statusCode ?? 0)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if throttled, let host = downloadTask.originalRequest?.url?.host() { DownloadManager.markThrottled(host, profileID: meta.profileID) }
                        BackgroundDownloader.shared.manager?.sessionFailed(task: id, meta: meta, message: BackgroundDownloader.rangeUnsupported, resumeData: nil, cancelled: false)
                    }
                }
                return
            }
            if let range = http?.value(forHTTPHeaderField: "Content-Range"),
               let bounds = range.split(separator: " ").last?.split(separator: "/").first?.split(separator: "-"),
               bounds.count == 2, let lower = Int64(bounds[0]), let upper = Int64(bounds[1]),
               let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value {
                let sentBounds = downloadTask.originalRequest?.value(forHTTPHeaderField: "Range").flatMap { hdr -> ClosedRange<Int64>? in
                    guard hdr.lowercased().hasPrefix("bytes=") else { return nil }
                    let parts = hdr.dropFirst(6).split(separator: "-")
                    guard parts.count == 2, let lo = Int64(parts[0]), let hi = Int64(parts[1]) else { return nil }
                    return lo...hi
                }
                // For resumed parts, URLSession requests bytes=<resumedOffset>-<upper> and stitches
                // prior + new bytes into `location`, so `lower >= expectedLower` and `size` equals the full part length.
                let expectedLower = meta.rangeLower ?? sentBounds?.lowerBound ?? lower
                let expectedUpper = meta.rangeUpper ?? sentBounds?.upperBound ?? upper
                let expectedSize = expectedUpper - expectedLower + 1
                if size != expectedSize || lower < expectedLower || lower > expectedUpper || upper != expectedUpper {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            BackgroundDownloader.shared.manager?.sessionFailed(task: id, meta: meta, message: BackgroundDownloader.rangeUnsupported, resumeData: nil, cancelled: false)
                        }
                    }
                    return
                }
            }
            let folder = PartFiles.directory(meta.id, profileID: meta.profileID)
            let destination = folder.appending(path: "\(part)")
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: location, to: destination)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        BackgroundDownloader.shared.manager?.partFinished(task: id, meta: meta)
                    }
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        BackgroundDownloader.shared.manager?.sessionFailed(task: id, meta: meta, message: message, resumeData: nil, cancelled: false)
                    }
                }
            }
            return
        }
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode >= 400 {
            let status = http.statusCode
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    BackgroundDownloader.shared.manager?.sessionFailed(task: id, meta: meta, message: "Server returned \(status)", resumeData: nil, cancelled: false)
                }
            }
            return
        }
        let destination = meta.map { URL(fileURLWithPath: $0.directory) } ?? Paths.downloads
        let transferID = meta?.id ?? UUID()
        let profileID = meta?.profileID ?? (meta == nil ? ProfileStorage.activeID : nil)
        let library = Paths.isLibraryDownload(destination)
        let name = Self.filename(suggested: downloadTask.response?.suggestedFilename ?? meta?.name, response: downloadTask.response)
        do {
            let file: URL
            if library {
                file = try Paths.stageFinishedDownload(location, name: name, id: transferID, profileID: profileID)
            } else {
                let directory = try Paths.transferDirectory(destination, id: transferID, profileID: profileID)
                file = Paths.unique(in: directory, name: name)
                try FileManager.default.moveItem(at: location, to: file)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let manager = BackgroundDownloader.shared.manager, meta != nil {
                        manager.sessionFinished(task: id, meta: meta, file: file)
                    } else if library {
                        _ = try? Paths.publishDownload(file, profileID: profileID)
                    }
                }
            }
        } catch {
            let message = error.localizedDescription
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    BackgroundDownloader.shared.manager?.sessionFailed(task: id, meta: meta, message: message, resumeData: nil, cancelled: false)
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        let meta = cachedMeta(of: task)
        clearTaskState(id)
        guard let error = error as NSError? else { return }
        let resumeData = error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let cancelled = error.code == NSURLErrorCancelled
        debugLog("task fail part=\(meta?.part ?? -1) code=\(error.code) \(error.localizedDescription) resume=\(resumeData != nil) status=\((task.response as? HTTPURLResponse)?.statusCode ?? -1)")
        let message = error.localizedDescription
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                BackgroundDownloader.shared.manager?.sessionFailed(task: id, meta: meta, message: message, resumeData: resumeData, cancelled: cancelled)
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            let completion = BackgroundDownloader.shared.eventsCompletion
            BackgroundDownloader.shared.eventsCompletion = nil
            completion?()
        }
    }
}

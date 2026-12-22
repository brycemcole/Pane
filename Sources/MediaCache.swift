import AVFoundation
import CryptoKit
import Foundation
import ObjectiveC
import UniformTypeIdentifiers

nonisolated enum MediaDiskCache {
    struct CachedEntry: Sendable {
        let fileURL: URL
        let filename: String
        let mimeType: String?
    }

    private struct Meta: Codable {
        let filename: String
        let mimeType: String?
        let contentLength: Int64
    }

    static let maxTotalBytes: Int64 = 300 << 20
    static let maxSingleFileBytes: Int64 = 200 << 20

    private static let lock = NSLock()
    nonisolated(unsafe) private static var pruning = false
    nonisolated(unsafe) private static var activeParts: Set<String> = []
    nonisolated(unsafe) private static var activeReaders: [String: Int] = [:]

    private static var baseRoot: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appending(path: "PaneMediaCache", directoryHint: .isDirectory)
    }

    private static func root(for profileID: UUID?) -> URL {
        let bucket = profileID?.uuidString ?? "default"
        return baseRoot.appending(path: bucket, directoryHint: .isDirectory)
    }

    private static func normalizedKey(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        let text = components?.string ?? url.absoluteString
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func dataURL(for key: String, profileID: UUID?) -> URL {
        root(for: profileID).appending(path: "\(key).data")
    }

    private static func metaURL(for key: String, profileID: UUID?) -> URL {
        root(for: profileID).appending(path: "\(key).meta")
    }

    static func cachedFile(for url: URL, profileID: UUID? = ProfileStorage.activeID) -> CachedEntry? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        let key = normalizedKey(url)
        let data = dataURL(for: key, profileID: profileID)
        return lock.withLock {
            let fm = FileManager.default
            guard fm.fileExists(atPath: data.path) else { return nil }
            let size = (try? fm.attributesOfItem(atPath: data.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else {
                try? fm.removeItem(at: data)
                try? fm.removeItem(at: metaURL(for: key, profileID: profileID))
                return nil
            }
            try? fm.setAttributes([.modificationDate: Date.now], ofItemAtPath: data.path)
            let meta = (try? Data(contentsOf: metaURL(for: key, profileID: profileID))).flatMap { try? JSONDecoder().decode(Meta.self, from: $0) }
            let fallback = url.lastPathComponent.isEmpty ? "Download" : url.lastPathComponent
            return CachedEntry(fileURL: data, filename: meta?.filename ?? fallback, mimeType: meta?.mimeType)
        }
    }

    static func retainReader(for fileURL: URL) {
        lock.withLock { activeReaders[fileURL.path, default: 0] += 1 }
    }

    static func releaseReader(for fileURL: URL) {
        lock.withLock {
            let count = (activeReaders[fileURL.path] ?? 0) - 1
            if count <= 0 { activeReaders.removeValue(forKey: fileURL.path) }
            else { activeReaders[fileURL.path] = count }
        }
    }

    static func store(data: Data, for url: URL, response: URLResponse?, profileID: UUID? = ProfileStorage.activeID) {
        guard !data.isEmpty, Int64(data.count) <= maxSingleFileBytes else { return }
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        let key = normalizedKey(url)
        let dir = root(for: profileID)
        let target = dataURL(for: key, profileID: profileID)
        let metaTarget = metaURL(for: key, profileID: profileID)
        let name = BackgroundDownloader.filename(suggested: response?.suggestedFilename, response: response)
        let meta = Meta(filename: name, mimeType: response?.mimeType, contentLength: Int64(data.count))
        let encodedMeta = try? JSONEncoder().encode(meta)
        // Write file payload to a unique temp path outside the lock to avoid blocking readers/UI.
        let fm = FileManager.default
        let temp = dir.appending(path: ".\(key)-\(UUID().uuidString).tmp")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: temp, options: .completeFileProtectionUnlessOpen)
        } catch {
            try? fm.removeItem(at: temp)
            return
        }
        lock.withLock {
            do {
                if fm.fileExists(atPath: target.path) {
                    _ = try fm.replaceItemAt(target, withItemAt: temp)
                } else {
                    try fm.moveItem(at: temp, to: target)
                }
                if let encodedMeta {
                    try encodedMeta.write(to: metaTarget, options: [.atomic, .completeFileProtectionUnlessOpen])
                }
            } catch {
                try? fm.removeItem(at: temp)
            }
        }
        schedulePrune(for: profileID)
    }

    static func makePartURL(for url: URL, profileID: UUID? = ProfileStorage.activeID) -> URL {
        let dir = root(for: profileID)
        let part = dir.appending(path: "\(normalizedKey(url))-\(UUID().uuidString).part")
        lock.withLock {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            activeParts.insert(part.path)
        }
        return part
    }

    static func releasePart(_ partURL: URL) {
        lock.withLock { _ = activeParts.remove(partURL.path) }
    }

    static func promotePart(_ partURL: URL, for url: URL, filename: String, mimeType: String?, contentLength: Int64, profileID: UUID? = ProfileStorage.activeID) {
        let key = normalizedKey(url)
        let dir = root(for: profileID)
        let target = dataURL(for: key, profileID: profileID)
        lock.withLock {
            _ = activeParts.remove(partURL.path)
            let fm = FileManager.default
            guard fm.fileExists(atPath: partURL.path) else { return }
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                if fm.fileExists(atPath: target.path) {
                    _ = try fm.replaceItemAt(target, withItemAt: partURL)
                } else {
                    try fm.moveItem(at: partURL, to: target)
                }
                let meta = Meta(filename: filename, mimeType: mimeType, contentLength: contentLength)
                if let encoded = try? JSONEncoder().encode(meta) {
                    try encoded.write(to: metaURL(for: key, profileID: profileID), options: [.atomic, .completeFileProtectionUnlessOpen])
                }
            } catch {
                try? fm.removeItem(at: partURL)
            }
        }
        schedulePrune(for: profileID)
    }

    static func clearAll(profileID: UUID? = ProfileStorage.activeID) {
        let dir = root(for: profileID)
        lock.withLock {
            try? FileManager.default.removeItem(at: dir)
            let prefix = dir.path
            activeParts = activeParts.filter { !$0.hasPrefix(prefix) }
        }
    }

    private static func schedulePrune(for profileID: UUID?) {
        let shouldStart = lock.withLock { () -> Bool in
            if pruning { return false }
            pruning = true
            return true
        }
        guard shouldStart else { return }
        Task.detached(priority: .utility) {
            defer { lock.withLock { pruning = false } }
            prune(profileID: profileID)
        }
    }

    private static func prune(profileID: UUID?) {
        let dir = root(for: profileID)
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return }
        let staleCutoff = Date.now.addingTimeInterval(-3600)
        var entries: [(url: URL, size: Int64, modified: Date)] = []
        var total: Int64 = 0
        for url in urls {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let modified = values?.contentModificationDate ?? .distantPast
            if url.pathExtension == "part" {
                let isActive = lock.withLock { activeParts.contains(url.path) }
                if !isActive, modified < staleCutoff { try? fm.removeItem(at: url) }
                continue
            }
            guard url.pathExtension == "data" else { continue }
            let size = Int64(values?.fileSize ?? 0)
            total += size
            entries.append((url, size, modified))
        }
        guard total > maxTotalBytes else { return }
        entries.sort { $0.modified < $1.modified }
        for entry in entries {
            guard total > maxTotalBytes else { break }
            let canRemove = lock.withLock { (activeReaders[entry.url.path] ?? 0) == 0 }
            guard canRemove else { continue }
            try? fm.removeItem(at: entry.url)
            try? fm.removeItem(at: entry.url.deletingPathExtension().appendingPathExtension("meta"))
            total -= entry.size
        }
    }
}

nonisolated final class CachingResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private static let schemePrefix = "pane-cache-"
    nonisolated(unsafe) private static var associationKey: UInt8 = 0

    private final class WeakSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        weak var owner: CachingResourceLoader?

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

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let owner else { completionHandler(.cancel); return }
            owner.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            owner?.urlSession(session, dataTask: dataTask, didReceive: data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            owner?.urlSession(session, task: task, didCompleteWithError: error)
        }
    }

    private final class ActiveRequest {
        let loadingRequest: AVAssetResourceLoadingRequest
        let task: URLSessionDataTask
        var currentOffset: Int64
        var writeToCache: Bool
        var statusCode = 0

        init(loadingRequest: AVAssetResourceLoadingRequest, task: URLSessionDataTask, currentOffset: Int64, writeToCache: Bool) {
            self.loadingRequest = loadingRequest
            self.task = task
            self.currentOffset = currentOffset
            self.writeToCache = writeToCache
        }
    }

    private let originalURL: URL
    private let referer: URL?
    private let cookieHeader: String?
    private let userAgent: String?
    private let profileID: UUID?
    private let queue = DispatchQueue(label: "com.bryce.pane.mediacache.loader")
    private let delegateProxy = WeakSessionDelegate()
    private var _session: URLSession?
    private var session: URLSession {
        if let _session { return _session }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        let opQueue = OperationQueue()
        opQueue.underlyingQueue = queue
        opQueue.maxConcurrentOperationCount = 1
        delegateProxy.owner = self
        let created = URLSession(configuration: config, delegate: delegateProxy, delegateQueue: opQueue)
        _session = created
        return created
    }

    private var active: [Int: ActiveRequest] = [:]
    private var partURL: URL?
    private var fileHandle: FileHandle?
    private var downloadedRanges: [Range<Int64>] = []
    private var contentLength: Int64 = 0
    private var contentType: String?
    private var mimeType: String?
    private var filename: String
    private var byteRangeSupported = false
    private var promoted = false
    private var cachingDisabled = false

    static func asset(for url: URL, referer: URL?, cookieHeader: String?, userAgent: String?, profileID: UUID? = ProfileStorage.activeID) -> AVURLAsset? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = schemePrefix + scheme
        guard let customURL = components.url else { return nil }
        let asset = AVURLAsset(url: customURL)
        let loader = CachingResourceLoader(originalURL: url, referer: referer, cookieHeader: cookieHeader, userAgent: userAgent, profileID: profileID)
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        objc_setAssociatedObject(asset, &associationKey, loader, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return asset
    }

    private init(originalURL: URL, referer: URL?, cookieHeader: String?, userAgent: String?, profileID: UUID?) {
        self.originalURL = originalURL
        self.referer = referer
        self.cookieHeader = cookieHeader
        self.userAgent = userAgent
        self.profileID = profileID
        self.filename = originalURL.lastPathComponent.isEmpty ? "video.mp4" : originalURL.lastPathComponent
        super.init()
    }

    deinit {
        delegateProxy.owner = nil
        _session?.invalidateAndCancel()
        try? fileHandle?.close()
        if !promoted, let partURL {
            MediaDiskCache.releasePart(partURL)
            try? FileManager.default.removeItem(at: partURL)
        }
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        if let cached = MediaDiskCache.cachedFile(for: originalURL, profileID: profileID) {
            MediaDiskCache.retainReader(for: cached.fileURL)
            defer { MediaDiskCache.releaseReader(for: cached.fileURL) }
            if serveFromFile(cached.fileURL, mimeType: cached.mimeType, for: loadingRequest) {
                return true
            }
        }
        if let dataRequest = loadingRequest.dataRequest,
           let partURL,
           contentLength > 0,
           let requested = requestedRange(for: dataRequest),
           isRangeCached(requested) {
            fillContentInfo(loadingRequest.contentInformationRequest)
            if serveSlice(from: partURL, range: requested, to: dataRequest) {
                loadingRequest.finishLoading()
                return true
            }
        }
        startNetworkTask(for: loadingRequest)
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        if let match = active.first(where: { $0.value.loadingRequest === loadingRequest }) {
            match.value.task.cancel()
            active.removeValue(forKey: match.key)
        }
    }

    private func startNetworkTask(for loadingRequest: AVAssetResourceLoadingRequest) {
        var request = URLRequest(url: originalURL)
        request.timeoutInterval = 30
        if let referer, referer != originalURL {
            request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        }
        if let userAgent, !userAgent.isEmpty {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        if let cookieHeader, !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        var startOffset: Int64 = 0
        if let dataRequest = loadingRequest.dataRequest {
            startOffset = dataRequest.currentOffset
            if dataRequest.requestsAllDataToEndOfResource {
                request.setValue("bytes=\(startOffset)-", forHTTPHeaderField: "Range")
            } else if dataRequest.requestedLength > 0 {
                let end = startOffset + Int64(dataRequest.requestedLength) - 1
                request.setValue("bytes=\(startOffset)-\(end)", forHTTPHeaderField: "Range")
            }
        } else {
            // Content info probes need headers only; avoid pulling the entire video body.
            request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        }
        let task = session.dataTask(with: request)
        active[task.taskIdentifier] = ActiveRequest(loadingRequest: loadingRequest, task: task, currentOffset: startOffset, writeToCache: !cachingDisabled && !promoted)
        task.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let entry = active[dataTask.taskIdentifier] else {
            completionHandler(.cancel)
            return
        }
        if let http = response as? HTTPURLResponse {
            entry.statusCode = http.statusCode
            if http.statusCode >= 400 {
                entry.loadingRequest.finishLoading(with: URLError(.badServerResponse))
                active.removeValue(forKey: dataTask.taskIdentifier)
                completionHandler(.cancel)
                return
            }
            if http.statusCode == 206 {
                byteRangeSupported = true
                if let rangeHeader = http.value(forHTTPHeaderField: "Content-Range") {
                    if let total = rangeHeader.split(separator: "/").last.flatMap({ Int64($0) }) {
                        contentLength = total
                    }
                    if let bounds = rangeHeader.split(separator: " ").last?.split(separator: "/").first?.split(separator: "-"),
                       let lower = bounds.first.flatMap({ Int64($0) }) {
                        entry.currentOffset = lower
                    }
                }
            } else if http.statusCode == 200 {
                entry.currentOffset = 0
                if response.expectedContentLength > 0 {
                    contentLength = response.expectedContentLength
                }
                let accept = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased()
                if accept == "bytes" { byteRangeSupported = true }
            }
        } else if response.expectedContentLength > 0 {
            contentLength = response.expectedContentLength
        }

        mimeType = response.mimeType ?? mimeType
        filename = BackgroundDownloader.filename(suggested: response.suggestedFilename, response: response)
        if let mime = response.mimeType, let uti = UTType(mimeType: mime)?.identifier {
            contentType = uti
        } else if !originalURL.pathExtension.isEmpty, let uti = UTType(filenameExtension: originalURL.pathExtension)?.identifier {
            contentType = uti
        } else if contentType == nil {
            contentType = UTType.mpeg4Movie.identifier
        }

        if contentLength > MediaDiskCache.maxSingleFileBytes {
            disableCaching()
            entry.writeToCache = false
        }

        fillContentInfo(entry.loadingRequest.contentInformationRequest)
        // For header-only probes (no dataRequest), finish immediately so a server ignoring Range
        // and replying 200 OK doesn't download the entire video body before playback starts.
        if entry.loadingRequest.dataRequest == nil {
            entry.loadingRequest.finishLoading()
            active.removeValue(forKey: dataTask.taskIdentifier)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let entry = active[dataTask.taskIdentifier], !data.isEmpty else { return }
        let chunkStart = entry.currentOffset
        let chunkEnd = chunkStart + Int64(data.count)

        if entry.writeToCache && !cachingDisabled && !promoted {
            if chunkEnd <= MediaDiskCache.maxSingleFileBytes {
                writeToPart(data, at: chunkStart)
            } else {
                disableCaching()
                entry.writeToCache = false
            }
        }

        if let dataRequest = entry.loadingRequest.dataRequest {
            let needStart = dataRequest.currentOffset
            let needEnd: Int64 = dataRequest.requestsAllDataToEndOfResource
                ? Int64.max
                : (dataRequest.requestedOffset + Int64(dataRequest.requestedLength))
            let overlapStart = max(chunkStart, needStart)
            let overlapEnd = min(chunkEnd, needEnd)
            if overlapEnd > overlapStart {
                if overlapStart == chunkStart && overlapEnd == chunkEnd {
                    dataRequest.respond(with: data)
                } else {
                    let lo = Int(overlapStart - chunkStart)
                    let hi = Int(overlapEnd - chunkStart)
                    dataRequest.respond(with: data[(data.startIndex + lo)..<(data.startIndex + hi)])
                }
            }
        }

        entry.currentOffset = chunkEnd
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let entry = active.removeValue(forKey: task.taskIdentifier) else { return }
        if let error = error as NSError? {
            // Only entries still in `active` reach here (didCancel already removed cancelled requests),
            // so even NSURLErrorCancelled from the network stack must finish the loadingRequest.
            entry.loadingRequest.finishLoading(with: error)
            return
        }
        if entry.statusCode == 200, contentLength <= 0, entry.currentOffset > 0 {
            contentLength = entry.currentOffset
        }
        entry.loadingRequest.finishLoading()
        promoteIfComplete()
    }

    private func fillContentInfo(_ info: AVAssetResourceLoadingContentInformationRequest?) {
        guard let info else { return }
        info.contentType = contentType ?? UTType.mpeg4Movie.identifier
        if contentLength > 0 { info.contentLength = contentLength }
        info.isByteRangeAccessSupported = byteRangeSupported
    }

    private func writeToPart(_ data: Data, at offset: Int64) {
        if fileHandle == nil {
            let url = MediaDiskCache.makePartURL(for: originalURL, profileID: profileID)
            guard FileManager.default.createFile(atPath: url.path, contents: nil),
                  let handle = try? FileHandle(forUpdating: url) else {
                disableCaching()
                return
            }
            partURL = url
            fileHandle = handle
        }
        guard let fileHandle else { return }
        do {
            try fileHandle.seek(toOffset: UInt64(offset))
            try fileHandle.write(contentsOf: data)
            addDownloadedRange(offset ..< (offset + Int64(data.count)))
        } catch {
            disableCaching()
        }
    }

    private func addDownloadedRange(_ range: Range<Int64>) {
        guard !range.isEmpty else { return }
        var merged: [Range<Int64>] = []
        var pending = range
        var inserted = false
        for existing in downloadedRanges {
            if existing.upperBound < pending.lowerBound {
                merged.append(existing)
            } else if pending.upperBound < existing.lowerBound {
                if !inserted {
                    merged.append(pending)
                    inserted = true
                }
                merged.append(existing)
            } else {
                pending = min(pending.lowerBound, existing.lowerBound) ..< max(pending.upperBound, existing.upperBound)
            }
        }
        if !inserted { merged.append(pending) }
        downloadedRanges = merged
    }

    private func promoteIfComplete() {
        guard !promoted, !cachingDisabled, contentLength > 0, contentLength <= MediaDiskCache.maxSingleFileBytes else { return }
        guard downloadedRanges.count == 1, downloadedRanges[0] == 0..<contentLength, let partURL else { return }
        promoted = true
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = nil
        MediaDiskCache.promotePart(partURL, for: originalURL, filename: filename, mimeType: mimeType, contentLength: contentLength, profileID: profileID)
    }

    private func disableCaching() {
        cachingDisabled = true
        try? fileHandle?.close()
        fileHandle = nil
        if let partURL {
            MediaDiskCache.releasePart(partURL)
            try? FileManager.default.removeItem(at: partURL)
            self.partURL = nil
        }
        downloadedRanges = []
    }

    private func requestedRange(for dataRequest: AVAssetResourceLoadingDataRequest) -> Range<Int64>? {
        let start = dataRequest.currentOffset
        let end: Int64
        if dataRequest.requestsAllDataToEndOfResource {
            guard contentLength > start else { return nil }
            end = contentLength
        } else {
            guard dataRequest.requestedLength > 0 else { return nil }
            end = min(contentLength > 0 ? contentLength : Int64.max, start + Int64(dataRequest.requestedLength))
        }
        guard end > start else { return nil }
        return start..<end
    }

    private func isRangeCached(_ range: Range<Int64>) -> Bool {
        downloadedRanges.contains { $0.lowerBound <= range.lowerBound && $0.upperBound >= range.upperBound }
    }

    private func serveFromFile(_ url: URL, mimeType: String?, for loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { return false }
        if let info = loadingRequest.contentInformationRequest {
            if let mimeType, let uti = UTType(mimeType: mimeType)?.identifier {
                info.contentType = uti
            } else if !originalURL.pathExtension.isEmpty, let uti = UTType(filenameExtension: originalURL.pathExtension)?.identifier {
                info.contentType = uti
            } else {
                info.contentType = UTType.mpeg4Movie.identifier
            }
            info.contentLength = size
            info.isByteRangeAccessSupported = true
        }
        if let dataRequest = loadingRequest.dataRequest {
            let start = dataRequest.currentOffset
            let end = dataRequest.requestsAllDataToEndOfResource ? size : min(size, start + Int64(dataRequest.requestedLength))
            guard end > start, serveSlice(from: url, range: start..<end, to: dataRequest) else { return false }
        }
        loadingRequest.finishLoading()
        return true
    }

    private func serveSlice(from url: URL, range: Range<Int64>, to dataRequest: AVAssetResourceLoadingDataRequest) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(range.lowerBound))
            var remaining = range.upperBound - range.lowerBound
            while remaining > 0 {
                let count = Int(min(remaining, 262_144))
                guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { break }
                dataRequest.respond(with: chunk)
                remaining -= Int64(chunk.count)
            }
            return remaining == 0
        } catch {
            return false
        }
    }
}

import ImageIO
import UIKit

nonisolated enum TabPreviewCache {
    nonisolated(unsafe) private static let memory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 24
        cache.totalCostLimit = 20 * 1024 * 1024
        return cache
    }()

    static func image(for id: UUID) -> UIImage? {
        memory.object(forKey: id.uuidString as NSString)
    }

    static func set(_ image: UIImage, for id: UUID) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height }
            ?? Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        memory.setObject(image, forKey: id.uuidString as NSString, cost: cost)
    }

    static func clearMemory() {
        memory.removeAllObjects()
    }
}

extension BrowserStore {
    nonisolated struct SavedTab: Codable, Sendable {
        var url: URL
        var title: String
        var state: Data?
        var previewID: UUID?
        var isPinned: Bool?
        var groupID: UUID?
        var lastAccessed: Date?
    }

    nonisolated struct SavedSession: Codable, Sendable {
        var tabs: [SavedTab]
        var active: Int
        var activeGroupID: UUID?
        var closed: [ClosedTab]?
    }

    nonisolated struct ClosedTab: Codable, Identifiable, Sendable {
        var id = UUID()
        var tab: SavedTab
        var index: Int
        var closedAt = Date.now
    }

    nonisolated struct SessionData: Codable, Sendable {
        static let currentVersion = 1
        let version: Int
        let session: SavedSession
    }

    private static let sessionQueue = DispatchQueue(label: "Pane.sessions", qos: .utility)

    private var previewDirectory: URL {
        sessionURL.deletingLastPathComponent().appending(path: "TabPreviews", directoryHint: .isDirectory)
    }

    func savePreview(_ image: UIImage, id: UUID) {
        TabPreviewCache.set(image, for: id)
        let directory = previewDirectory
        Self.sessionQueue.async {
            guard let data = image.jpegData(compressionQuality: 0.72) else { return }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            safeWrite(data, to: directory.appending(path: id.uuidString))
        }
    }

    func loadPreviewIfNeeded(for tab: BrowserTab) {
        guard tab.snapshot == nil, !tab.isPrivate, tab.url != nil else { return }
        let id = tab.previewID
        if let cached = TabPreviewCache.image(for: id) {
            tab.snapshot = cached
            return
        }
        let file = previewDirectory.appending(path: id.uuidString)
        Self.sessionQueue.async { [weak tab] in
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 600,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return }
            let image = UIImage(cgImage: cg)
            TabPreviewCache.set(image, for: id)
            Task { @MainActor [weak tab] in
                guard let tab, tab.previewID == id, tab.snapshot == nil else { return }
                tab.snapshot = image
            }
        }
    }

    func scheduleSessionSave() {
        sessionSaveTask?.cancel()
        sessionSaveTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            saveSession()
        }
    }

    func savedTab(for tab: BrowserTab, url: URL) -> SavedTab {
        SavedTab(
            url: url,
            title: tab.title,
            state: tab.sessionState,
            previewID: tab.previewID,
            isPinned: tab.isPinned ? true : nil,
            groupID: tab.groupID,
            lastAccessed: tab.lastAccessed
        )
    }

    func saveSession() {
        let url = sessionURL
        let directory = previewDirectory
        guard !settings.clearOnExit else {
            Self.sessionQueue.async {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: directory)
            }
            return
        }
        var saved: [SavedTab] = []
        var active: Int?
        var recent: Int?
        var groupFallback: Int?
        for tab in tabs where !tab.isPrivate {
            guard let url = tab.url, !ExtensionManager.isExtensionURL(url) else { continue }
            if tab === activeTab { active = saved.count }
            if tab.lastAccessed >= (recent.flatMap { saved[$0].lastAccessed } ?? .distantPast) {
                recent = saved.count
            }
            if tab.groupID == activeGroupID,
               tab.lastAccessed >= (groupFallback.flatMap { saved[$0].lastAccessed } ?? .distantPast) {
                groupFallback = saved.count
            }
            saved.append(savedTab(for: tab, url: url))
        }
        let closed = settings.saveHistory ? recentlyClosed.filter { !bookmarks.isProtected($0.tab.url) } : []
        let session = SavedSession(tabs: saved, active: active ?? groupFallback ?? recent ?? 0, activeGroupID: activeGroupID, closed: closed)
        let versioned = SessionData(version: SessionData.currentVersion, session: session)
        Self.sessionQueue.async {
            if let data = try? JSONEncoder().encode(versioned) {
                safeWrite(data, to: url)
                let retained = Set(session.tabs.compactMap { $0.previewID?.uuidString })
                let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                for file in files ?? [] where !retained.contains(file.lastPathComponent) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    func wipeSessionAndFiles() async {
        let id = profileID
        await withCheckedContinuation { continuation in
            Self.sessionQueue.async {
                Paths.wipeAll(for: id)
                continuation.resume()
            }
        }
    }

    func restoreSession() -> Bool {
        let url = sessionURL
        let data: Data? = Self.sessionQueue.sync {
            try? Data(contentsOf: url)
        }
        guard let data else { return false }
        let session: SavedSession?
        if let versioned = try? JSONDecoder().decode(SessionData.self, from: data) {
            session = versioned.session
        } else {
            session = try? JSONDecoder().decode(SavedSession.self, from: data)
        }
        if settings.saveHistory { setRestoredClosedTabs(session?.closed ?? []) }
        guard let session, !session.tabs.isEmpty else { return false }
        let validGroupIDs = Set(tabGroups.map(\.id))
        for saved in session.tabs {
            let tab = BrowserTab(store: self, configuration: configuration(private: false))
            tab.prepareRestore(url: saved.url, title: saved.title, state: saved.state)
            tab.isPinned = saved.isPinned ?? false
            if let gid = saved.groupID, validGroupIDs.contains(gid) { tab.groupID = gid }
            if let accessed = saved.lastAccessed { tab.lastAccessed = accessed }
            if let id = saved.previewID { tab.previewID = id }
            append(tab)
            extensions.controller.didOpenTab(tab)
        }
        var index = tabs.indices.contains(session.active) ? session.active : 0
        // Older sessions saved the first group member when the active tab had no URL.
        let group = session.tabs.indices.filter { session.tabs[$0].groupID == session.activeGroupID }
        if index == group.first || !tabs.indices.contains(session.active),
           let latest = group.max(by: {
               (session.tabs[$0].lastAccessed ?? .distantPast) < (session.tabs[$1].lastAccessed ?? .distantPast)
           }), let accessed = session.tabs[latest].lastAccessed,
           accessed > (session.tabs[index].lastAccessed ?? .distantPast) {
            index = latest
        }
        let chosen = tabs[index]
        if let savedGroup = session.activeGroupID, validGroupIDs.contains(savedGroup) {
            setRestoredGroup(savedGroup)
        } else {
            setRestoredGroup(chosen.groupID)
        }
        let deferActiveRestore = extensions.hasEnabledRecords || settings.blockTrackers || settings.blockThirdPartyCookies
        select(chosen, restoreImmediately: !deferActiveRestore)
        return true
    }
}

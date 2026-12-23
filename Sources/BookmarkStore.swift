import Foundation
import LocalAuthentication
import Observation

nonisolated enum TileSize: String, Codable, CaseIterable, Sendable {
    case compact, medium, wide

    var span: Int {
        switch self {
        case .compact: 1
        case .medium: 2
        case .wide: 4
        }
    }

    var label: String {
        switch self {
        case .compact: "Icon"
        case .medium: "Card"
        case .wide: "Banner"
        }
    }

    var systemImage: String {
        switch self {
        case .compact: "square.grid.2x2"
        case .medium: "rectangle"
        case .wide: "rectangle.split.1x2"
        }
    }
}

nonisolated struct Bookmark: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var title: String
    var url: URL
    var isFavorite = false
    var folderID: UUID?
    var feed: FeedMode?
    var tile = TileSize.compact

    init(title: String, url: URL, isFavorite: Bool, folderID: UUID? = nil, tile: TileSize = .compact) {
        self.tile = tile
        self.title = title
        self.url = url
        self.isFavorite = isFavorite
        self.folderID = folderID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        url = try c.decode(URL.self, forKey: .url)
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? true
        folderID = try c.decodeIfPresent(UUID.self, forKey: .folderID)
        feed = try c.decodeIfPresent(FeedMode.self, forKey: .feed)
        tile = try c.decodeIfPresent(TileSize.self, forKey: .tile) ?? .compact
    }
}

nonisolated struct BookmarkFolder: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var isFavorite: Bool
    var isLocked = false
}

private nonisolated struct BookmarksData: Codable, Sendable {
    static let currentVersion = 1
    let version: Int
    let items: [Bookmark]
}

private nonisolated struct BookmarkFoldersData: Codable, Sendable {
    static let currentVersion = 1
    let version: Int
    let items: [BookmarkFolder]
}

func authenticateOwner(reason: String) async -> Bool {
    let context = LAContext()
    var error: NSError?
    guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return false }
    return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true
}

@Observable
final class BookmarkStore {
    private(set) var items: [Bookmark] = []
    private(set) var folders: [BookmarkFolder] = []
    private var unlocked: Set<UUID> = []
    @ObservationIgnored private var folderByID: [UUID: BookmarkFolder] = [:]
    @ObservationIgnored private var protectedHosts: Set<String> = []
    @ObservationIgnored private var protectedURLs: Set<URL> = []
    @ObservationIgnored private var hiddenHosts: Set<String> = []
    @ObservationIgnored private var hiddenURLs: Set<URL> = []
    @ObservationIgnored private let file = Paths.support.appending(path: "bookmarks.json")
    @ObservationIgnored private let folderFile = Paths.support.appending(path: "bookmark-folders.json")
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "com.bryce.pane.bookmarks", qos: .utility)

    init() {
        reload()
    }

    private func backupCorruptFile(_ url: URL) {
        let stamp = Int(Date.now.timeIntervalSince1970)
        let base = url.deletingPathExtension().lastPathComponent
        let backup = url.deletingLastPathComponent().appending(path: "\(base).corrupt-\(stamp).json")
        try? FileManager.default.copyItem(at: url, to: backup)
    }

    private func rebuildVisibilityCache() {
        folderByID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        var nextProtectedHosts: Set<String> = []
        var nextProtectedURLs: Set<URL> = []
        var nextHiddenHosts: Set<String> = []
        var nextHiddenURLs: Set<URL> = []
        for item in items {
            guard let id = item.folderID else { continue }
            let folder = folderByID[id]
            let locked = folder?.isLocked == true
            let hidden = folder.map { !isUnlocked($0) } ?? true
            if locked {
                if let host = Self.host(of: item.url) { nextProtectedHosts.insert(host) }
                nextProtectedURLs.insert(item.url)
            }
            if hidden {
                if let host = Self.host(of: item.url) { nextHiddenHosts.insert(host) }
                nextHiddenURLs.insert(item.url)
            }
        }
        protectedHosts = nextProtectedHosts
        protectedURLs = nextProtectedURLs
        hiddenHosts = nextHiddenHosts
        hiddenURLs = nextHiddenURLs
    }

    func reload() {
        let previousFolders = folders
        var nextFolders: [BookmarkFolder] = []
        if let data = try? Data(contentsOf: folderFile) {
            if let versioned = try? JSONDecoder().decode(BookmarkFoldersData.self, from: data) {
                nextFolders = versioned.items
            } else if let legacy = try? JSONDecoder().decode([BookmarkFolder].self, from: data) {
                nextFolders = legacy
            } else if !data.isEmpty {
                backupCorruptFile(folderFile)
                nextFolders = previousFolders
            }
        }
        var positions: [UUID: Int] = [:]
        var uniqueFolders: [BookmarkFolder] = []
        for folder in nextFolders {
            if let index = positions[folder.id] {
                // A conflicting copy must never make a locked folder public.
                if folder.isLocked { uniqueFolders[index].isLocked = true }
            } else {
                positions[folder.id] = uniqueFolders.count
                uniqueFolders.append(folder)
            }
        }
        folders = uniqueFolders

        if let data = try? Data(contentsOf: file) {
            if let versioned = try? JSONDecoder().decode(BookmarksData.self, from: data) {
                items = versioned.items
            } else if let legacy = try? JSONDecoder().decode([Bookmark].self, from: data) {
                items = legacy
            } else {
                if !data.isEmpty { backupCorruptFile(file) }
                items = Self.defaultItems
            }
        } else {
            items = Self.defaultItems
        }

        if previousFolders != folders { unlocked.removeAll() }
        rebuildVisibilityCache()
        let keepFeedIDs = Set(favorites.filter { $0.feed != nil }.map { $0.id.uuidString })
        let supportDir = file.deletingLastPathComponent()
        ioQueue.async {
            FeedStorage.prune(in: supportDir, keepingFeedIDs: keepFeedIDs)
        }
    }

    static var defaultItems: [Bookmark] {
        [
            Bookmark(title: "Apple", url: URL(string: "https://www.apple.com")!, isFavorite: true, tile: .medium),
            Bookmark(title: "Wikipedia", url: URL(string: "https://en.m.wikipedia.org")!, isFavorite: true, tile: .medium),
            Bookmark(title: "Hacker News", url: URL(string: "https://news.ycombinator.com")!, isFavorite: true, tile: .wide),
        ]
    }

    func reset() {
        items = Self.defaultItems
        folders = []
        unlocked = []
        rebuildVisibilityCache()
    }

    var favorites: [Bookmark] { items.filter { $0.isFavorite && $0.folderID == nil } }
    var bookmarks: [Bookmark] { items.filter { !$0.isFavorite && $0.folderID == nil } }

    var searchable: [Bookmark] { items.filter { !isHidden($0) } }

    func folders(favorite: Bool) -> [BookmarkFolder] { folders.filter { $0.isFavorite == favorite } }

    func contents(of folder: BookmarkFolder) -> [Bookmark] { items.filter { $0.folderID == folder.id } }

    func isUnlocked(_ folder: BookmarkFolder) -> Bool { !folder.isLocked || unlocked.contains(folder.id) }

    private func isHidden(_ bookmark: Bookmark) -> Bool {
        guard let id = bookmark.folderID else { return false }
        guard let folder = folderByID[id] else { return true }
        return !isUnlocked(folder)
    }

    func authenticate(reason: String) async -> Bool { await authenticateOwner(reason: reason) }

    private static func host(of url: URL) -> String? {
        guard var host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    func isProtected(_ url: URL) -> Bool {
        if protectedURLs.contains(url) { return true }
        guard let host = Self.host(of: url) else { return false }
        return protectedHosts.contains(host)
    }

    func isHiddenInSearch(_ url: URL) -> Bool {
        if hiddenURLs.contains(url) { return true }
        guard let host = Self.host(of: url) else { return false }
        return hiddenHosts.contains(host)
    }

    func unlock(_ folder: BookmarkFolder) async -> Bool {
        if isUnlocked(folder) { return true }
        guard await authenticate(reason: "Unlock \(folder.name)") else { return false }
        unlocked.insert(folder.id)
        rebuildVisibilityCache()
        return true
    }

    func lockAll() {
        unlocked.removeAll()
        rebuildVisibilityCache()
    }

    @discardableResult
    func addFolder(name: String, favorite: Bool, locked: Bool) -> BookmarkFolder {
        let folder = BookmarkFolder(name: name, isFavorite: favorite, isLocked: locked)
        folders.append(folder)
        if locked { unlocked.insert(folder.id) }
        rebuildVisibilityCache()
        saveFolders()
        return folder
    }

    func renameFolder(_ folder: BookmarkFolder, to name: String) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
        folders[index].name = name
        rebuildVisibilityCache()
        saveFolders()
    }

    func setLocked(_ folder: BookmarkFolder, _ locked: Bool) async {
        if !locked, !(await unlock(folder)) { return }
        guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
        folders[index].isLocked = locked
        if locked { unlocked.remove(folder.id) }
        rebuildVisibilityCache()
        saveFolders()
    }

    func deleteFolder(_ folder: BookmarkFolder) async {
        if !(await unlock(folder)) { return }
        items.removeAll { $0.folderID == folder.id }
        folders.removeAll { $0.id == folder.id }
        unlocked.remove(folder.id)
        rebuildVisibilityCache()
        save()
        saveFolders()
    }

    func move(_ bookmark: Bookmark, to folder: BookmarkFolder?) {
        guard let index = items.firstIndex(where: { $0.id == bookmark.id }) else { return }
        items[index].folderID = folder?.id
        if let folder { items[index].isFavorite = folder.isFavorite }
        rebuildVisibilityCache()
        save()
    }

    func move(ids: [UUID], to folder: BookmarkFolder?, favorite: Bool? = nil) {
        for index in items.indices where ids.contains(items[index].id) {
            items[index].folderID = folder?.id
            if let folder { items[index].isFavorite = folder.isFavorite }
            else if let favorite { items[index].isFavorite = favorite }
        }
        rebuildVisibilityCache()
        save()
    }

    func remove(ids: Set<UUID>) {
        items.removeAll { ids.contains($0.id) }
        rebuildVisibilityCache()
        save()
    }

    func drop(_ payload: [String], into folder: BookmarkFolder) -> Bool {
        guard isUnlocked(folder) else { return false }
        let ids = payload.compactMap { UUID(uuidString: $0) }.filter { id in items.contains { $0.id == id && $0.folderID != folder.id } }
        guard !ids.isEmpty else { return false }
        move(ids: ids, to: folder)
        return true
    }

    private func saveFolders() {
        let versioned = BookmarkFoldersData(version: BookmarkFoldersData.currentVersion, items: folders)
        let target = folderFile
        ioQueue.async {
            if let data = try? JSONEncoder().encode(versioned) {
                safeWrite(data, to: target)
            }
        }
    }

    func contains(_ url: URL?) -> Bool {
        guard let url else { return false }
        return searchable.contains { $0.url == url }
    }

    func isFavorite(_ url: URL?) -> Bool {
        guard let url else { return false }
        return searchable.contains { $0.url == url && $0.isFavorite }
    }

    func isBookmarked(_ url: URL?) -> Bool {
        guard let url else { return false }
        return searchable.contains { $0.url == url && !$0.isFavorite }
    }

    func toggleFavorite(title: String, url: URL) {
        toggle(title: title, url: url, favorite: true)
    }

    func toggleBookmark(title: String, url: URL) {
        toggle(title: title, url: url, favorite: false)
    }

    private func toggle(title: String, url: URL, favorite: Bool) {
        if let index = items.firstIndex(where: { $0.url == url && $0.isFavorite == favorite && !isHidden($0) }) {
            items.remove(at: index)
        } else {
            items.append(Bookmark(title: title.isEmpty ? (url.host() ?? url.absoluteString) : title, url: url, isFavorite: favorite))
        }
        rebuildVisibilityCache()
        save()
    }

    func setFavorite(_ bookmark: Bookmark, _ favorite: Bool) {
        guard let index = items.firstIndex(where: { $0.id == bookmark.id }) else { return }
        items[index].isFavorite = favorite
        items[index].folderID = nil
        rebuildVisibilityCache()
        save()
    }

    func remove(_ bookmark: Bookmark) {
        items.removeAll { $0.id == bookmark.id }
        rebuildVisibilityCache()
        save()
    }

    func reorderFavorites(_ group: [Bookmark], from source: IndexSet, to destination: Int) {
        let ids = Set(group.map(\.id))
        var updated = items
        let slots = updated.indices.filter { ids.contains(updated[$0].id) }
        var ordered = slots.map { updated[$0] }
        guard ordered.map(\.id) == group.map(\.id) else { return }
        ordered.move(fromOffsets: source, toOffset: destination)
        for (slot, bookmark) in zip(slots, ordered) { updated[slot] = bookmark }
        items = updated
        save()
    }

    func reorderFavoriteFolders(from source: IndexSet, to destination: Int) {
        var updated = folders
        let slots = updated.indices.filter { updated[$0].isFavorite }
        var ordered = slots.map { updated[$0] }
        ordered.move(fromOffsets: source, toOffset: destination)
        for (slot, folder) in zip(slots, ordered) { updated[slot] = folder }
        folders = updated
        saveFolders()
    }

    func move(favorite: Bool, fromOffsets source: IndexSet, toOffset destination: Int) {
        var rootGroup = items.filter { $0.isFavorite == favorite && $0.folderID == nil }
        rootGroup.move(fromOffsets: source, toOffset: destination)
        let others = items.filter { !($0.isFavorite == favorite && $0.folderID == nil) }
        items = rootGroup + others
        save()
    }

    func setFeed(_ mode: FeedMode?, title: String, url: URL) {
        if let index = items.firstIndex(where: { $0.url == url && $0.isFavorite && $0.folderID == nil }) {
            items[index].feed = mode
        } else if let mode {
            var item = Bookmark(title: title.isEmpty ? (url.host() ?? "Website") : title, url: url, isFavorite: true)
            item.feed = mode
            items.append(item)
        }
        rebuildVisibilityCache()
        save()
    }

    func setTile(_ bookmark: Bookmark, _ tile: TileSize) {
        guard let index = items.firstIndex(where: { $0.id == bookmark.id }) else { return }
        items[index].tile = tile
        save()
    }

    func rename(_ bookmark: Bookmark, to title: String) {
        guard let index = items.firstIndex(where: { $0.id == bookmark.id }) else { return }
        items[index].title = title
        save()
    }

    @discardableResult
    func importEntries(_ entries: [(title: String, url: URL, favorite: Bool, folderName: String?)]) -> Int {
        struct FolderKey: Hashable { let name: String; let favorite: Bool }
        var existingURLs = Set(items.map(\.url))
        var folderByName: [FolderKey: BookmarkFolder] = [:]
        for folder in folders where !folder.isLocked {
            folderByName[FolderKey(name: folder.name.lowercased(), favorite: folder.isFavorite)] = folder
        }
        var added = 0
        var foldersChanged = false
        for entry in entries {
            guard ["http", "https"].contains(entry.url.scheme?.lowercased() ?? ""),
                  existingURLs.insert(entry.url).inserted else { continue }
            var folderID: UUID?
            if let rawFolder = entry.folderName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawFolder.isEmpty,
               !["bookmarks", "favorites", "favourites", "bookmarks bar"].contains(rawFolder.lowercased()) {
                let key = FolderKey(name: rawFolder.lowercased(), favorite: entry.favorite)
                if let existing = folderByName[key] {
                    folderID = existing.id
                } else {
                    let created = BookmarkFolder(name: rawFolder, isFavorite: entry.favorite, isLocked: false)
                    folders.append(created)
                    folderByName[key] = created
                    folderID = created.id
                    foldersChanged = true
                }
            }
            let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            items.append(Bookmark(
                title: title.isEmpty ? (entry.url.host() ?? entry.url.absoluteString) : title,
                url: entry.url,
                isFavorite: entry.favorite,
                folderID: folderID
            ))
            added += 1
        }
        if foldersChanged || added > 0 { rebuildVisibilityCache() }
        if foldersChanged { saveFolders() }
        if added > 0 { save() }
        return added
    }

    private func save() {
        let versioned = BookmarksData(version: BookmarksData.currentVersion, items: items)
        let target = file
        let supportDir = file.deletingLastPathComponent()
        let keepFeedIDs = Set(favorites.filter { $0.feed != nil }.map { $0.id.uuidString })
        ioQueue.async {
            if let data = try? JSONEncoder().encode(versioned) {
                safeWrite(data, to: target)
                FeedStorage.prune(in: supportDir, keepingFeedIDs: keepFeedIDs)
            }
        }
    }
}

import Foundation
import Observation

nonisolated struct ReadingListItem: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var url: URL
    var title: String
    var excerpt: String = ""
    var addedAt: Date = .now
    var isRead: Bool = false
}

private nonisolated struct ReadingListData: Codable, Sendable {
    static let currentVersion = 1
    let version: Int
    let items: [ReadingListItem]
}

@Observable
final class ReadingListStore {
    private static let maxItems = 1000
    private(set) var items: [ReadingListItem] = []
    @ObservationIgnored private let file = Paths.support.appending(path: "reading-list.json")
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "com.bryce.pane.readingList", qos: .utility)

    init() {
        reload()
    }

    var unreadCount: Int { items.filter { !$0.isRead }.count }

    func reload() {
        guard let data = try? Data(contentsOf: file) else {
            items = []
            return
        }
        if let versioned = try? JSONDecoder().decode(ReadingListData.self, from: data) {
            items = versioned.items
        } else if let legacy = try? JSONDecoder().decode([ReadingListItem].self, from: data) {
            items = legacy
        } else {
            if !data.isEmpty {
                let backup = file.deletingLastPathComponent().appending(path: "reading-list.corrupt-\(Int(Date.now.timeIntervalSince1970)).json")
                try? FileManager.default.copyItem(at: file, to: backup)
            }
            items = []
        }
    }

    func contains(_ url: URL?) -> Bool {
        guard let url else { return false }
        return items.contains { $0.url == url }
    }

    func add(url: URL, title: String, excerpt: String = "") {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = cleanTitle.isEmpty ? (url.host() ?? url.absoluteString) : cleanTitle
        let cleanExcerpt = excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = items.firstIndex(where: { $0.url == url }) {
            var existing = items.remove(at: index)
            existing.title = resolvedTitle
            if !cleanExcerpt.isEmpty { existing.excerpt = cleanExcerpt }
            existing.isRead = false
            existing.addedAt = .now
            items.insert(existing, at: 0)
        } else {
            items.insert(ReadingListItem(url: url, title: resolvedTitle, excerpt: cleanExcerpt), at: 0)
            if items.count > Self.maxItems {
                items.removeLast(items.count - Self.maxItems)
            }
        }
        save()
    }

    func toggleRead(_ item: ReadingListItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[index].isRead.toggle()
        save()
    }

    func markRead(_ item: ReadingListItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }), !items[index].isRead else { return }
        items[index].isRead = true
        save()
    }

    func remove(_ item: ReadingListItem) {
        items.removeAll { $0.id == item.id }
        save()
    }

    func remove(url: URL) {
        items.removeAll { $0.url == url }
        save()
    }

    func clearRead() {
        items.removeAll { $0.isRead }
        save()
    }

    func reset() {
        items = []
    }

    private func save() {
        let versioned = ReadingListData(version: ReadingListData.currentVersion, items: items)
        let target = file
        ioQueue.async {
            if let data = try? JSONEncoder().encode(versioned) {
                safeWrite(data, to: target)
            }
        }
    }
}

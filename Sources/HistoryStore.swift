import Foundation
import Observation

nonisolated struct HistoryEntry: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var url: URL
    var title: String
    var date: Date
}

private nonisolated struct HistoryData: Codable, Sendable {
    static let currentVersion = 1
    let version: Int
    let items: [HistoryEntry]
}

@Observable
final class HistoryStore {
    private(set) var entries: [HistoryEntry] = []
    @ObservationIgnored private let file = Paths.support.appending(path: "history.json")
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "com.bryce.pane.history", qos: .utility)
    @ObservationIgnored var isProtected: (URL) -> Bool = { _ in false }
    @ObservationIgnored var isHidden: (URL) -> Bool = { _ in false }
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    init() {
        if let data = try? Data(contentsOf: file) {
            if let versioned = try? JSONDecoder().decode(HistoryData.self, from: data) {
                entries = versioned.items
            } else if let legacy = try? JSONDecoder().decode([HistoryEntry].self, from: data) {
                entries = legacy
            } else if !data.isEmpty {
                let backup = file.deletingLastPathComponent().appending(path: "history.corrupt-\(Int(Date.now.timeIntervalSince1970)).json")
                try? FileManager.default.copyItem(at: file, to: backup)
            }
        }
    }

    var visibleEntries: [HistoryEntry] { entries.filter { !isHidden($0.url) } }

    func reset() {
        saveTask?.cancel()
        saveTask = nil
        entries = []
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        let snapshot = HistoryData(version: HistoryData.currentVersion, items: entries)
        let target = file
        ioQueue.sync {
            if let data = try? JSONEncoder().encode(snapshot) {
                safeWrite(data, to: target)
            }
        }
    }

    func record(_ url: URL, title: String) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !isProtected(url) else { return }
        if let first = entries.first, first.url == url, Date.now.timeIntervalSince(first.date) < 1800 {
            if !title.isEmpty { entries[0].title = title }
            entries[0].date = .now
        } else {
            entries.insert(HistoryEntry(url: url, title: title, date: .now), at: 0)
            if entries.count > 5000 { entries.removeLast(entries.count - 5000) }
        }
        scheduleSave()
    }

    @discardableResult
    func importEntries(_ imported: [(url: URL, title: String, date: Date)]) -> Int {
        var added = 0
        var existing = Set(entries.map { "\($0.url.absoluteString)|\(Int($0.date.timeIntervalSince1970))" })
        for item in imported {
            guard ["http", "https"].contains(item.url.scheme?.lowercased() ?? ""),
                  !isProtected(item.url) else { continue }
            let key = "\(item.url.absoluteString)|\(Int(item.date.timeIntervalSince1970))"
            guard existing.insert(key).inserted else { continue }
            entries.append(HistoryEntry(url: item.url, title: item.title, date: item.date))
            added += 1
        }
        if added > 0 {
            entries.sort { $0.date > $1.date }
            if entries.count > 5000 { entries.removeLast(entries.count - 5000) }
            scheduleSave()
        }
        return added
    }

    func updateTitle(for url: URL, title: String) {
        guard !title.isEmpty, let index = entries.prefix(5).firstIndex(where: { $0.url == url }), entries[index].title != title else { return }
        entries[index].title = title
        scheduleSave()
    }

    func remove(_ entry: HistoryEntry) {
        entries.removeAll { $0.id == entry.id }
        scheduleSave()
    }

    func removeAll(forSiteOf url: URL) {
        guard let target = Self.siteKey(url) else { return }
        entries.removeAll { Self.siteKey($0.url) == target }
        scheduleSave()
    }

    func clear(since date: Date) {
        entries.removeAll { $0.date >= date }
        flush()
    }

    func recent(limit: Int) -> [HistoryEntry] {
        var seen = Set<URL>()
        var result: [HistoryEntry] = []
        result.reserveCapacity(limit)
        for entry in entries where !isHidden(entry.url) && seen.insert(entry.url).inserted {
            result.append(entry)
            if result.count == limit { break }
        }
        return result
    }

    func frequentlyVisited(limit: Int, excludingSites: Set<String> = []) -> [HistoryEntry] {
        var counts: [String: Int] = [:]
        var representative: [String: HistoryEntry] = [:]
        for entry in entries where !isHidden(entry.url) {
            guard let rawHost = entry.url.host()?.lowercased(), let normalized = Self.siteKey(entry.url) else { continue }
            if excludingSites.contains(normalized) { continue }
            counts[normalized, default: 0] += 1
            if representative[normalized] == nil {
                var rootURL = URLComponents()
                rootURL.scheme = entry.url.scheme ?? "https"
                rootURL.host = rawHost
                rootURL.port = entry.url.port
                let cleanTitle = entry.title.isEmpty ? normalized : entry.title
                representative[normalized] = HistoryEntry(
                    id: entry.id,
                    url: rootURL.url ?? entry.url,
                    title: cleanTitle,
                    date: entry.date
                )
            }
        }
        return counts
            .filter { $0.value >= 2 }
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                let d1 = representative[lhs.key]?.date ?? .distantPast
                let d2 = representative[rhs.key]?.date ?? .distantPast
                return d1 > d2
            }
            .prefix(limit)
            .compactMap { representative[$0.key] }
    }

    func latestVisit(forHost host: String) -> Date? {
        let target = Self.normalizedHost(host)
        guard !target.isEmpty else { return nil }
        for entry in entries where !isHidden(entry.url) {
            if Self.normalizedHost(entry.url.host() ?? "") == target { return entry.date }
        }
        return nil
    }

    /// Host plus any port, since each port on a home server is its own site.
    static func siteKey(_ url: URL) -> String? {
        guard let host = url.host(), !host.isEmpty else { return nil }
        return normalizedHost(host) + (url.port.map { ":\($0)" } ?? "")
    }

    private static func normalizedHost(_ host: String) -> String {
        let lower = host.lowercased()
        return lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
    }

    func search(_ query: String, limit: Int) -> [HistoryEntry] {
        let q = query.lowercased()
        let words = query.searchWords
        var visits: [URL: Int] = [:]
        var latest: [URL: HistoryEntry] = [:]
        for entry in entries where matchesSearch(words, in: entry.title, entry.url.absoluteString) && !isHidden(entry.url) {
            visits[entry.url, default: 0] += 1
            if latest[entry.url] == nil { latest[entry.url] = entry }
        }
        return latest.values
            .sorted { lhs, rhs in
                let a = Self.hostStarts(lhs.url, with: q), b = Self.hostStarts(rhs.url, with: q)
                if a != b { return a }
                let va = visits[lhs.url] ?? 0, vb = visits[rhs.url] ?? 0
                return va != vb ? va > vb : lhs.date > rhs.date
            }
            .prefix(limit)
            .map { $0 }
    }

    func completion(for typed: String, extra: [URL]) -> String? {
        let prefix = typed.lowercased()
        guard !prefix.isEmpty, !prefix.contains(" "), !prefix.contains("/") else { return nil }
        var counts: [String: Int] = [:]
        func countHost(of url: URL) {
            guard let host = url.host()?.lowercased() else { return }
            let labels = host.split(separator: ".")
            let port = url.port.map { ":\($0)" } ?? ""
            for start in 0..<max(1, labels.count - 1) {
                let candidate = labels[start...].joined(separator: ".")
                if start > 0 && candidate.split(separator: ".").count < 2 { continue }
                counts[candidate + port, default: 0] += start == 0 ? 2 : 1
            }
        }
        for entry in entries where !isHidden(entry.url) { countHost(of: entry.url) }
        for url in extra { countHost(of: url) }
        guard let best = counts
            .filter({ $0.key.hasPrefix(prefix) && $0.key != prefix && !$0.key.hasPrefix("www.") })
            .max(by: { $0.value == $1.value ? $0.key.count > $1.key.count : $0.value < $1.value })?.key else { return nil }
        return String(best.dropFirst(prefix.count))
    }

    private static func hostStarts(_ url: URL, with q: String) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        return host.hasPrefix(q) || host.hasPrefix("www." + q)
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            let versioned = HistoryData(version: HistoryData.currentVersion, items: entries)
            let target = file
            ioQueue.async {
                guard let data = try? JSONEncoder().encode(versioned) else { return }
                safeWrite(data, to: target)
            }
        }
    }
}

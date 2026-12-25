import Foundation
import Observation
import WebKit

private extension URLComponents {
    func encodingLiteralPlus() -> URLComponents {
        var copy = self
        copy.percentEncodedQuery = percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return copy
    }
}

nonisolated struct SearchCompletion: Codable, Hashable, Sendable {
    private struct QueryParameter: Codable, Hashable, Sendable {
        let name: String
        let value: String?
    }

    let text: String
    var title: String?
    var detail = ""
    var isCalculation = false
    var parameters: [URLQueryItem] = []
    var imageURL: URL?
    var navigationURL: URL?
    var relevance = 0

    enum CodingKeys: String, CodingKey {
        case text, title, detail, isCalculation, parameters, imageURL, navigationURL, relevance
    }

    init(
        text: String,
        title: String? = nil,
        detail: String = "",
        isCalculation: Bool = false,
        parameters: [URLQueryItem] = [],
        imageURL: URL? = nil,
        navigationURL: URL? = nil,
        relevance: Int = 0
    ) {
        self.text = text
        self.title = title
        self.detail = detail
        self.isCalculation = isCalculation
        self.parameters = parameters
        self.imageURL = imageURL
        self.navigationURL = navigationURL
        self.relevance = relevance
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        isCalculation = try c.decodeIfPresent(Bool.self, forKey: .isCalculation) ?? false
        let decodedParams = try c.decodeIfPresent([QueryParameter].self, forKey: .parameters) ?? []
        parameters = decodedParams.map { URLQueryItem(name: $0.name, value: $0.value) }
        imageURL = try c.decodeIfPresent(URL.self, forKey: .imageURL)
        navigationURL = try c.decodeIfPresent(URL.self, forKey: .navigationURL)
        relevance = try c.decodeIfPresent(Int.self, forKey: .relevance) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encodeIfPresent(title, forKey: .title)
        if !detail.isEmpty { try c.encode(detail, forKey: .detail) }
        if isCalculation { try c.encode(isCalculation, forKey: .isCalculation) }
        if !parameters.isEmpty {
            try c.encode(parameters.map { QueryParameter(name: $0.name, value: $0.value) }, forKey: .parameters)
        }
        try c.encodeIfPresent(imageURL, forKey: .imageURL)
        try c.encodeIfPresent(navigationURL, forKey: .navigationURL)
        if relevance != 0 { try c.encode(relevance, forKey: .relevance) }
    }
}

enum SearchEngine: String, CaseIterable, Identifiable {
    case google, duckDuckGo, brave, bing

    var id: String { rawValue }

    var name: String {
        switch self {
        case .google: "Google"
        case .duckDuckGo: "DuckDuckGo"
        case .brave: "Brave Search"
        case .bing: "Bing"
        }
    }

    private var searchBase: String {
        switch self {
        case .google: "https://www.google.com/search"
        case .duckDuckGo: "https://duckduckgo.com/"
        case .brave: "https://search.brave.com/search"
        case .bing: "https://www.bing.com/search"
        }
    }

    private var suggestBase: (String, String, [URLQueryItem]) {
        switch self {
        case .google: ("https://www.google.com/complete/search", "q", [URLQueryItem(name: "client", value: "chrome-omni"), URLQueryItem(name: "oe", value: "utf-8")])
        case .duckDuckGo: ("https://duckduckgo.com/ac/", "q", [URLQueryItem(name: "type", value: "list")])
        case .brave: ("https://search.brave.com/api/suggest", "q", [])
        case .bing: ("https://api.bing.com/osjson.aspx", "query", [])
        }
    }

    nonisolated static func displayTarget(for url: URL) -> String {
        let host = (url.host() ?? "").lowercased()
        let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let path = url.path == "/" ? "" : url.path
        let query = url.query.map { "?\($0)" } ?? ""
        return cleanHost + path + query
    }

    nonisolated static func canonicalSiteKey(for url: URL) -> String {
        let host = (url.host() ?? "").lowercased()
        let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let trimmedPath = url.path == "/" ? "" : url.path
        let query = url.query.map { "?\($0)" } ?? ""
        return cleanHost + trimmedPath + query
    }

    nonisolated static func isSearchResultsURL(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased(),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.contains(where: { $0.name == "q" && !($0.value ?? "").isEmpty }) else { return false }
        if host == "google.com" || host.hasPrefix("www.google.") || host.hasPrefix("google.") {
            return url.path == "/search"
        }
        return (host == "duckduckgo.com" && url.path == "/")
            || (host == "search.brave.com" && url.path == "/search")
            || (host == "www.bing.com" && url.path == "/search")
            || (host == "bing.com" && url.path == "/search")
    }

    func searchURL(_ query: String, parameters: [URLQueryItem] = []) -> URL? {
        var components = URLComponents(string: searchBase)
        components?.queryItems = [URLQueryItem(name: "q", value: query)] + parameters
        components = components?.encodingLiteralPlus()
        return components?.url
    }

    func suggestions(for query: String) async -> [SearchCompletion] {
        let (base, key, extra) = suggestBase
        var components = URLComponents(string: base)
        components?.queryItems = extra + [URLQueryItem(name: key, value: query)]
        components = components?.encodingLiteralPlus()
        guard let url = components?.url,
              let (data, _) = try? await ProfileStorage.anonymousNetwork.data(from: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
              json.count > 1, let list = json[1] as? [Any] else { return [] }
        let descriptions = json.count > 2 ? (json[2] as? [String] ?? []) : []
        let rootMeta = json.count > 4 ? (json[4] as? [String: Any] ?? [:]) : [:]
        let suggestTypes = rootMeta["google:suggesttype"] as? [String] ?? []
        let relevances = rootMeta["google:suggestrelevance"] as? [Int] ?? []
        var results: [SearchCompletion] = []
        var seen = Set<String>()
        for (index, item) in list.enumerated() {
            if let text = item as? String {
                guard !text.isEmpty else { continue }
                let type = index < suggestTypes.count ? suggestTypes[index] : "QUERY"
                let description = index < descriptions.count ? descriptions[index] : ""
                let relevance = index < relevances.count ? relevances[index] : max(0, 500 - index)
                if type == "CALCULATOR" {
                    let answer = text.hasPrefix("= ") ? String(text.dropFirst(2)) : text
                    guard seen.insert("calc|\(answer.lowercased())").inserted else { continue }
                    results.append(SearchCompletion(
                        text: answer,
                        detail: description.isEmpty ? "Calculator" : description,
                        isCalculation: true,
                        relevance: relevance
                    ))
                    continue
                }
                if type == "NAVIGATION",
                   let navURL = URL(string: text),
                   ["http", "https"].contains(navURL.scheme?.lowercased() ?? ""),
                   let host = navURL.host(), !host.isEmpty {
                    let key = "nav|\(Self.canonicalSiteKey(for: navURL))"
                    guard seen.insert(key).inserted else { continue }
                    let display = Self.displayTarget(for: navURL)
                    results.append(SearchCompletion(
                        text: text,
                        title: description.isEmpty ? display : description,
                        detail: display,
                        navigationURL: navURL,
                        relevance: relevance
                    ))
                    continue
                }
                guard seen.insert("q|\(text.lowercased())").inserted else { continue }
                results.append(SearchCompletion(text: text, detail: description, relevance: relevance))
                if self != .google, results.count == 5 { break }
                continue
            }
            let fields = item as? [Any] ?? [item]
            guard let text = fields.first as? String, !text.isEmpty,
                  seen.insert("q|\(text.lowercased())").inserted else { continue }
            var result = SearchCompletion(text: text)
            if self == .google {
                let label = fields.dropFirst().first as? String ?? ""
                let metadata = fields.last as? [String: Any] ?? [:]
                result.isCalculation = label == "Calculator"
                result.title = metadata["zh"] as? String
                result.detail = metadata["zi"] as? String ?? ""
                if result.detail.isEmpty { result.detail = label }
                if let params = metadata["zp"] as? [String: String] {
                    for key in ["gs_ssp", "llpgabe"] {
                        if let value = params[key] {
                            result.parameters.append(URLQueryItem(name: key, value: value))
                        }
                    }
                }
                if let source = metadata["zs"] as? String, let url = URL(string: source),
                   url.scheme == "https", url.host()?.hasSuffix(".gstatic.com") == true {
                    result.imageURL = url
                }
            }
            results.append(result)
            if self != .google, results.count == 5 { break }
        }
        if self == .google {
            let promoted = results.filter { $0.navigationURL != nil && $0.relevance >= 550 }
            let remaining = results.filter { !($0.navigationURL != nil && $0.relevance >= 550) }
            results = promoted + remaining
        }
        return results
    }
}

@Observable
final class SearchSuggestionCache {
    nonisolated private struct CachedQuery: Codable, Sendable {
        let engine: String
        let query: String
        var items: [SearchCompletion]
        var updatedAt: Date
    }

    nonisolated private struct PooledItem: Codable, Sendable {
        let engine: String
        let completion: SearchCompletion
        var lastSeen: Date
    }

    nonisolated private struct DiskPayload: Codable, Sendable {
        static let currentVersion = 1
        let version: Int
        let queries: [CachedQuery]
        let pool: [PooledItem]
    }

    private(set) var revision = 0
    @ObservationIgnored private let file = Paths.support.appending(path: "suggestions.json")
    @ObservationIgnored private let maxQueries = 500
    @ObservationIgnored private let maxPool = 2500
    @ObservationIgnored private let freshTTL: TimeInterval = 120
    @ObservationIgnored private var queries: [String: CachedQuery] = [:]
    @ObservationIgnored private var pool: [String: PooledItem] = [:]
    @ObservationIgnored private var privateQueries: [String: CachedQuery] = [:]
    @ObservationIgnored private var privatePool: [String: PooledItem] = [:]
    @ObservationIgnored private var inFlight: [String: Task<[SearchCompletion], Never>] = [:]
    @ObservationIgnored private var inFlightOrder: [String] = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var clearedBefore = Date.distantPast
    @ObservationIgnored private let queue = DispatchQueue(label: "com.bryce.pane.suggestions", qos: .utility)

    init() {
        let url = file
        Task.detached(priority: .utility) { [weak self] in
            guard let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode(DiskPayload.self, from: data),
                  decoded.version == DiskPayload.currentVersion else { return }
            await MainActor.run { [weak self] in
                self?.mergeLoaded(decoded)
            }
        }
    }

    private func mergeLoaded(_ payload: DiskPayload) {
        for entry in payload.queries where entry.updatedAt >= clearedBefore {
            let key = queryKey(engine: entry.engine, query: entry.query)
            if queries[key] == nil {
                queries[key] = entry
            }
        }
        for item in payload.pool where item.lastSeen >= clearedBefore {
            let key = poolKey(engine: item.engine, completion: item.completion)
            if pool[key] == nil {
                pool[key] = item
            }
        }
        trim(queries: &queries, pool: &pool)
        revision &+= 1
    }

    func fetch(query raw: String, engine: SearchEngine, privateMode: Bool) async -> [SearchCompletion] {
        let clean = normalize(raw)
        guard !clean.isEmpty else { return [] }
        let key = "\(privateMode ? "p" : "n")|\(engine.rawValue)|\(clean)"
        if let existing = inFlight[key] {
            return await existing.value
        }
        while inFlightOrder.count >= 2 {
            let oldest = inFlightOrder.removeFirst()
            inFlight.removeValue(forKey: oldest)?.cancel()
        }
        let queryCopy = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let task = Task { @MainActor [weak self] () -> [SearchCompletion] in
            let results = await engine.suggestions(for: queryCopy)
            guard let self else { return results }
            self.inFlight.removeValue(forKey: key)
            self.inFlightOrder.removeAll { $0 == key }
            if !Task.isCancelled, !results.isEmpty {
                self.store(results, for: queryCopy, engine: engine, privateMode: privateMode)
            }
            return results
        }
        inFlight[key] = task
        inFlightOrder.append(key)
        return await task.value
    }

    func lookup(query raw: String, engine: SearchEngine, privateMode: Bool) -> (items: [SearchCompletion], shouldFetch: Bool) {
        let clean = normalize(raw)
        guard !clean.isEmpty else { return ([], false) }
        let activeQueries = privateMode ? privateQueries : queries
        let activePool = privateMode ? privatePool : pool
        let key = queryKey(engine: engine.rawValue, query: clean)
        if let exact = activeQueries[key], !exact.items.isEmpty {
            let fresh = Date.now.timeIntervalSince(exact.updatedAt) < freshTTL
            return (exact.items, !fresh)
        }
        let words = clean.split(whereSeparator: \.isWhitespace).map(String.init)
        var ranked: [(item: PooledItem, score: Int)] = []
        for entry in activePool.values where entry.engine == engine.rawValue {
            guard !entry.completion.isCalculation else { continue }
            guard let score = matchScore(for: entry.completion, query: clean, queryWords: words) else { continue }
            ranked.append((entry, score))
        }
        ranked.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.item.lastSeen > rhs.item.lastSeen
        }
        var results: [SearchCompletion] = []
        var seen = Set<String>()
        for match in ranked {
            let dedup = match.item.completion.navigationURL.map { "nav|\(SearchEngine.canonicalSiteKey(for: $0))" }
                ?? "q|\(match.item.completion.text.lowercased())"
            if seen.insert(dedup).inserted {
                results.append(match.item.completion)
                if results.count == 8 { break }
            }
        }
        return (results, true)
    }

    func store(_ items: [SearchCompletion], for raw: String, engine: SearchEngine, privateMode: Bool) {
        let clean = normalize(raw)
        guard !clean.isEmpty, !items.isEmpty else { return }
        let now = Date.now
        let qEntry = CachedQuery(engine: engine.rawValue, query: clean, items: items, updatedAt: now)
        let qKey = queryKey(engine: engine.rawValue, query: clean)
        if privateMode {
            privateQueries[qKey] = qEntry
            for item in items where !item.isCalculation {
                let pKey = poolKey(engine: engine.rawValue, completion: item)
                privatePool[pKey] = PooledItem(engine: engine.rawValue, completion: item, lastSeen: now)
            }
            trim(queries: &privateQueries, pool: &privatePool)
        } else {
            queries[qKey] = qEntry
            for item in items where !item.isCalculation {
                let pKey = poolKey(engine: engine.rawValue, completion: item)
                pool[pKey] = PooledItem(engine: engine.rawValue, completion: item, lastSeen: now)
            }
            trim(queries: &queries, pool: &pool)
            scheduleSave()
        }
        revision &+= 1
    }

    func clearPrivate() {
        for key in inFlightOrder where key.hasPrefix("p|") {
            inFlight.removeValue(forKey: key)?.cancel()
        }
        inFlightOrder.removeAll { $0.hasPrefix("p|") }
        privateQueries.removeAll()
        privatePool.removeAll()
    }

    func clear(since date: Date) {
        clearedBefore = max(clearedBefore, date)
        queries = queries.filter { $0.value.updatedAt < date }
        pool = pool.filter { $0.value.lastSeen < date }
        revision &+= 1
        scheduleSave()
    }

    func clearAll() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        inFlightOrder.removeAll()
        saveTask?.cancel()
        saveTask = nil
        clearedBefore = .now
        queries.removeAll()
        pool.removeAll()
        clearPrivate()
        revision &+= 1
        let url = file
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    func flush() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        inFlightOrder.removeAll()
        guard let saveTask else { return }
        saveTask.cancel()
        self.saveTask = nil
        writeToDisk()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            writeToDisk()
        }
    }

    private func writeToDisk() {
        let payload = DiskPayload(
            version: DiskPayload.currentVersion,
            queries: Array(queries.values),
            pool: Array(pool.values)
        )
        let url = file
        queue.async {
            if let data = try? JSONEncoder().encode(payload) {
                safeWrite(data, to: url)
            }
        }
    }

    private func normalize(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func queryKey(engine: String, query: String) -> String {
        "\(engine)|\(query)"
    }

    private func poolKey(engine: String, completion: SearchCompletion) -> String {
        if let url = completion.navigationURL {
            return "\(engine)|nav|\(SearchEngine.canonicalSiteKey(for: url))"
        }
        return "\(engine)|q|\(completion.text.lowercased())"
    }

    private func matchScore(for item: SearchCompletion, query: String, queryWords: [String]) -> Int? {
        let lowerText = item.text.lowercased()
        let lowerTitle = item.title?.lowercased() ?? ""
        let rawHost = item.navigationURL?.host()?.lowercased() ?? ""
        let cleanHost = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let detailLower = item.detail.lowercased()
        var score: Int?
        if lowerText.hasPrefix(query) {
            score = 1000
        } else if !cleanHost.isEmpty && (cleanHost.hasPrefix(query) || detailLower.hasPrefix(query)) {
            score = 960
        } else if !lowerTitle.isEmpty && lowerTitle.hasPrefix(query) {
            score = 920
        } else {
            let itemWords = (lowerText + " " + lowerTitle + " " + cleanHost)
                .split { $0.isWhitespace || $0 == "." || $0 == "-" || $0 == "/" }
                .map(String.init)
            if queryWords.count == 1 {
                if itemWords.contains(where: { $0.hasPrefix(query) }) {
                    score = 550
                }
            } else if queryWords.allSatisfy({ token in itemWords.contains(where: { $0.hasPrefix(token) }) }) {
                score = 620
            }
        }
        guard var base = score else { return nil }
        if item.navigationURL != nil { base += 160 }
        base += min(max(item.relevance, 0), 1500) / 12
        return base
    }

    private func trim(queries: inout [String: CachedQuery], pool: inout [String: PooledItem]) {
        if queries.count > maxQueries {
            let drop = queries.sorted { $0.value.updatedAt < $1.value.updatedAt }.prefix(queries.count - maxQueries)
            for (key, _) in drop { queries.removeValue(forKey: key) }
        }
        if pool.count > maxPool {
            let drop = pool.sorted {
                if $0.value.lastSeen != $1.value.lastSeen { return $0.value.lastSeen < $1.value.lastSeen }
                return $0.value.completion.relevance < $1.value.completion.relevance
            }.prefix(pool.count - maxPool)
            for (key, _) in drop { pool.removeValue(forKey: key) }
        }
    }
}

enum StartupPage: String, CaseIterable, Identifiable {
    case newTab, lastTab

    var id: Self { self }

    var title: String {
        switch self {
        case .newTab: "New Tab Page"
        case .lastTab: "Last Tab"
        }
    }
}

enum AutoCloseTabs: String, CaseIterable, Identifiable {
    case manually, day, week, month

    var id: Self { self }

    var title: String {
        switch self {
        case .manually: "Manually"
        case .day: "After One Day"
        case .week: "After One Week"
        case .month: "After One Month"
        }
    }

    var interval: TimeInterval? {
        switch self {
        case .manually: nil
        case .day: 86_400
        case .week: 7 * 86_400
        case .month: 30 * 86_400
        }
    }
}

enum TabBarStyle: String, CaseIterable, Identifiable {
    case compact, bottom, top

    var id: Self { self }

    var title: String {
        switch self {
        case .compact: "Compact"
        case .bottom: "Bottom Bar"
        case .top: "Top Address Bar"
        }
    }

    var systemImage: String {
        switch self {
        case .compact: "rectangle.bottomthird.inset.filled"
        case .bottom: "dock.rectangle"
        case .top: "rectangle.topthird.inset.filled"
        }
    }
}

enum ClearRange: CaseIterable, Identifiable {
    case hour, day, week, month, all

    var id: Self { self }

    var title: String {
        switch self {
        case .hour: "Last Hour"
        case .day: "Last 24 Hours"
        case .week: "Last 7 Days"
        case .month: "Last 4 Weeks"
        case .all: "All Time"
        }
    }

    var since: Date {
        switch self {
        case .hour: .now.addingTimeInterval(-3600)
        case .day: .now.addingTimeInterval(-86_400)
        case .week: .now.addingTimeInterval(-7 * 86_400)
        case .month: .now.addingTimeInterval(-28 * 86_400)
        case .all: .distantPast
        }
    }
}

enum StartPageSection: String, CaseIterable {
    case favorites, frequentlyVisited, readingList, feeds

    static func order(from saved: [String]) -> [Self] {
        var seen = Set<Self>()
        return (saved.compactMap(Self.init(rawValue:)) + allCases).filter { seen.insert($0).inserted }
    }
}

@Observable
final class BrowserSettings {
    static var supportsSecurityModes: Bool {
        if #available(iOS 26.4, *) { return true }
        return false
    }

    var searchEngine: SearchEngine { didSet { defaults.set(searchEngine.rawValue, forKey: "searchEngine") } }
    var searchSuggestions: Bool { didSet { defaults.set(searchSuggestions, forKey: "searchSuggestions") } }
    var saveHistory: Bool { didSet { defaults.set(saveHistory, forKey: "saveHistory") } }
    var blockTrackers: Bool { didSet { defaults.set(blockTrackers, forKey: "blockTrackers") } }
    var blockThirdPartyCookies: Bool { didSet { defaults.set(blockThirdPartyCookies, forKey: "blockThirdPartyCookies") } }
    var blockPopups: Bool { didSet { defaults.set(blockPopups, forKey: "blockPopups") } }
    var httpsOnly: Bool { didSet { defaults.set(httpsOnly, forKey: "httpsOnly") } }
    var javaScriptEnabled: Bool { didSet { defaults.set(javaScriptEnabled, forKey: "javaScriptEnabled") } }
    var enhancedSecurity: Bool { didSet { defaults.set(enhancedSecurity, forKey: "enhancedSecurity") } }
    var lockdown: Bool { didSet { defaults.set(lockdown, forKey: "lockdown") } }
    var appLock: Bool { didSet { defaults.set(appLock, forKey: "appLock") } }
    var clearOnExit: Bool { didSet { defaults.set(clearOnExit, forKey: "clearOnExit") } }
    var swipeNavigation: Bool { didSet { defaults.set(swipeNavigation, forKey: "swipeNavigation") } }
    var newTabLinksInSameTab: Bool { didSet { defaults.set(newTabLinksInSameTab, forKey: "newTabLinksInSameTab") } }
    var fileSharing: Bool {
        didSet {
            do {
                try Paths.setDownloadSharing(fileSharing)
                fileSharingError = nil
            } catch {
                fileSharingError = "Pane couldn’t move all downloads. Some files may still be visible in Files."
            }
        }
    }
    private(set) var fileSharingError: String?
    var startupPage: StartupPage { didSet { defaults.set(startupPage.rawValue, forKey: "startupPage") } }
    var autoCloseTabs: AutoCloseTabs { didSet { defaults.set(autoCloseTabs.rawValue, forKey: "autoCloseTabs") } }
    var tabBarStyle: TabBarStyle { didSet { defaults.set(tabBarStyle.rawValue, forKey: "tabBarStyle") } }
    var startPageOrder: [StartPageSection] {
        didSet { defaults.set(startPageOrder.map(\.rawValue), forKey: "startPageOrder") }
    }
    var showFrequentlyVisited: Bool { didSet { defaults.set(showFrequentlyVisited, forKey: "showFrequentlyVisited") } }
    var showReadingListOnStart: Bool { didSet { defaults.set(showReadingListOnStart, forKey: "showReadingListOnStart") } }
    var videoExport: VideoExport { didSet { defaults.set(videoExport.rawValue, forKey: "videoExport") } }
    var summaryModel: SummaryModel { didSet { defaults.set(summaryModel.rawValue, forKey: "summaryModel") } }
    @ObservationIgnored private let defaults = PaneDefaults.store

    init() {
        let d = PaneDefaults.store
        func flag(_ key: String, _ fallback: Bool) -> Bool { d.object(forKey: key) as? Bool ?? fallback }
        searchEngine = SearchEngine(rawValue: d.string(forKey: "searchEngine") ?? "") ?? .google
        searchSuggestions = flag("searchSuggestions", true)
        saveHistory = flag("saveHistory", true)
        blockTrackers = flag("blockTrackers", true)
        blockThirdPartyCookies = flag("blockThirdPartyCookies", true)
        blockPopups = flag("blockPopups", true)
        httpsOnly = flag("httpsOnly", false)
        javaScriptEnabled = flag("javaScriptEnabled", true)
        enhancedSecurity = flag("enhancedSecurity", false)
        lockdown = flag("lockdown", false)
        appLock = flag("appLock", false)
        clearOnExit = flag("clearOnExit", false)
        swipeNavigation = flag("swipeNavigation", true)
        startupPage = StartupPage(rawValue: d.string(forKey: "startupPage") ?? "") ?? .lastTab
        autoCloseTabs = AutoCloseTabs(rawValue: d.string(forKey: "autoCloseTabs") ?? "") ?? .manually
        tabBarStyle = TabBarStyle(rawValue: d.string(forKey: "tabBarStyle") ?? "") ?? .compact
        startPageOrder = StartPageSection.order(from: d.stringArray(forKey: "startPageOrder") ?? [])
        showFrequentlyVisited = flag("showFrequentlyVisited", true)
        showReadingListOnStart = flag("showReadingListOnStart", true)
        newTabLinksInSameTab = flag("newTabLinksInSameTab", false)
        videoExport = VideoExport(rawValue: d.string(forKey: "videoExport") ?? "") ?? .smaller
        summaryModel = SummaryModel(rawValue: d.string(forKey: "summaryModel") ?? "") ?? .onDevice
        if UserDefaults.standard.string(forKey: PaneDefaults.Key.downloadSharingOwner) == nil {
            do {
                try Paths.prepareDownloadSharing()
            } catch {
                fileSharingError = "Pane couldn’t move all downloads. Some files may still be visible in Files."
            }
        }
        fileSharing = Paths.sharesCurrentDownloads
    }

    func resetToDefaults() {
        searchEngine = .google
        searchSuggestions = true
        saveHistory = true
        blockTrackers = true
        blockThirdPartyCookies = true
        blockPopups = true
        httpsOnly = false
        javaScriptEnabled = true
        enhancedSecurity = false
        lockdown = false
        appLock = false
        clearOnExit = false
        swipeNavigation = true
        newTabLinksInSameTab = false
        if Paths.sharesCurrentDownloads { fileSharing = false }
        startupPage = .lastTab
        autoCloseTabs = .manually
        tabBarStyle = .compact
        startPageOrder = StartPageSection.allCases
        showFrequentlyVisited = true
        showReadingListOnStart = true
        videoExport = .smaller
        summaryModel = .onDevice
        let domain = ProfileStorage.activeID.map { "com.bryce.pane.profile.\($0.uuidString)" } ?? Bundle.main.bundleIdentifier
        let registry = UserDefaults.standard.data(forKey: "pane.profiles")
        let active = UserDefaults.standard.string(forKey: "pane.activeProfile")
        let downloadSharingOwner = UserDefaults.standard.string(forKey: PaneDefaults.Key.downloadSharingOwner)
        let netShieldCount = UserDefaults.standard.object(forKey: "netShieldCount")
        let netShieldUpdated = UserDefaults.standard.object(forKey: "netShieldUpdated")
        let netShieldLastAttempt = UserDefaults.standard.object(forKey: "netShieldLastAttempt")
        let netShieldByProfile = UserDefaults.standard.dictionary(forKey: "pane.netShieldIdentifiersByProfile")
        let cookieRulesByProfile = UserDefaults.standard.dictionary(forKey: "pane.3pCookiesIdentifiersByProfile")
        let chatHostID = UserDefaults.standard.string(forKey: "feeds.chatgpt.hostURN")
        let chatClientID = UserDefaults.standard.string(forKey: "feeds.chatgpt.clientID")
        if let domain { PaneDefaults.store.removePersistentDomain(forName: domain) }
        if ProfileStorage.activeID == nil {
            if let registry { UserDefaults.standard.set(registry, forKey: "pane.profiles") }
            if let active { UserDefaults.standard.set(active, forKey: "pane.activeProfile") }
            if let downloadSharingOwner { UserDefaults.standard.set(downloadSharingOwner, forKey: PaneDefaults.Key.downloadSharingOwner) }
            if let netShieldCount { UserDefaults.standard.set(netShieldCount, forKey: "netShieldCount") }
            if let netShieldUpdated { UserDefaults.standard.set(netShieldUpdated, forKey: "netShieldUpdated") }
            if let netShieldLastAttempt { UserDefaults.standard.set(netShieldLastAttempt, forKey: "netShieldLastAttempt") }
            if let netShieldByProfile { UserDefaults.standard.set(netShieldByProfile, forKey: "pane.netShieldIdentifiersByProfile") }
            if let cookieRulesByProfile { UserDefaults.standard.set(cookieRulesByProfile, forKey: "pane.3pCookiesIdentifiersByProfile") }
            if let chatHostID { UserDefaults.standard.set(chatHostID, forKey: "feeds.chatgpt.hostURN") }
            if let chatClientID { UserDefaults.standard.set(chatClientID, forKey: "feeds.chatgpt.clientID") }
        }
    }

    func apply(to preferences: WKWebpagePreferences) {
        preferences.allowsContentJavaScript = javaScriptEnabled
        preferences.preferredHTTPSNavigationPolicy = httpsOnly ? .userMediatedFallbackToHTTP : .automaticFallbackToHTTP
        if #available(iOS 26.4, *) {
            preferences.securityRestrictionMode = lockdown ? .lockdown : (enhancedSecurity ? .maximizeCompatibility : .none)
        }
        if #available(iOS 27.0, *) {
            preferences.globalPrivacyControlEnabled = blockTrackers
        }
    }
}

enum ContentRules {
    private static var cache: [String: WKContentRuleList] = [:]
    private static let activeByProfileKey = "pane.3pCookiesIdentifiersByProfile"

    static func thirdPartyCookieList(excludingHosts: Set<String> = [], profileKey: String = (ProfileStorage.activeID ?? ProfileStorage.originalID).uuidString) async -> WKContentRuleList? {
        let excluded = excludingHosts.map { $0.lowercased() }.sorted()
        var rules: [[String: Any]] = [
            [
                "trigger": ["url-filter": ".*", "load-type": ["third-party"]],
                "action": ["type": "block-cookies"],
            ],
        ]
        for domain in ["appleid.apple.com", "idmsa.apple.com", "gsa.apple.com", "account.apple.com", "apple.com"] {
            rules.append([
                "trigger": ["url-filter": "^[a-z]+://([^/]+\\.)?" + domain.replacingOccurrences(of: ".", with: "\\.") + "[:/]"],
                "action": ["type": "ignore-previous-rules"],
            ])
        }
        let patterns = excluded.compactMap(NetShield.topURLPattern(for:))
        if !patterns.isEmpty {
            rules.append([
                "trigger": ["url-filter": ".*", "if-top-url": patterns],
                "action": ["type": "ignore-previous-rules"],
            ])
        }
        let suffix = excluded.isEmpty ? "base" : excluded.joined(separator: ",")
        var hash: UInt64 = 1469598103934665603
        for b in suffix.utf8 { hash = (hash ^ UInt64(b)) &* 1099511628211 }
        let identifier = "pane-3p-cookies-v4-\(String(hash, radix: 36))"
        let list = await compile(identifier, rules)
        var activeMap = UserDefaults.standard.dictionary(forKey: activeByProfileKey) as? [String: String] ?? [:]
        activeMap[profileKey] = identifier
        UserDefaults.standard.set(activeMap, forKey: activeByProfileKey)
        let keep = Set(activeMap.values)
        Task(priority: .utility) {
            await pruneStale(keeping: keep)
        }
        return list
    }

    private static func compile(_ id: String, _ rules: [[String: Any]]) async -> WKContentRuleList? {
        if let cached = cache[id] { return cached }
        guard let jsonData: Data = await Task.detached(priority: .utility, operation: {
            try? JSONSerialization.data(withJSONObject: rules)
        }).value,
              let json = String(data: jsonData, encoding: .utf8),
              let store = WKContentRuleListStore.default() else { return nil }
        let list = try? await store.contentRuleList(forIdentifier: id)
        let compiled: WKContentRuleList?
        if let list {
            compiled = list
        } else {
            compiled = try? await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        }
        cache[id] = compiled
        return compiled
    }

    private static func pruneStale(keeping keep: Set<String>) async {
        guard let store = WKContentRuleListStore.default() else { return }
        let all: [String] = await withCheckedContinuation { cont in
            store.getAvailableContentRuleListIdentifiers { cont.resume(returning: $0 ?? []) }
        }
        for id in all where id.hasPrefix("pane-3p-cookies-") && !keep.contains(id) {
            cache[id] = nil
            try? await store.removeContentRuleList(forIdentifier: id)
        }
    }
}

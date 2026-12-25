import Foundation
import Observation
import SwiftUI

nonisolated struct SiteInfo: Codable, Sendable {
    var description: String?
    var imageURL: URL?
    var headlines: [String] = []
    var headlineURLs: [URL]?
    var linkReaderVersion: Int? = 1
    var fetched = Date.now

    init(description: String? = nil, imageURL: URL? = nil, headlines: [String] = [], fetched: Date = .now) {
        self.description = description
        self.imageURL = imageURL
        self.headlines = headlines
        self.fetched = fetched
    }
}

@MainActor
@Observable
final class SiteInfoStore {
    static let shared = SiteInfoStore()
    private static let headlineTTL: TimeInterval = 3600
    private static let emptyKnownFeedCooldown: TimeInterval = 900
    private static let fallbackTTL: TimeInterval = 6 * 3600

    private(set) var infos: [String: SiteInfo] = [:]
    @ObservationIgnored private var diskCache: [String: SiteInfo?] = [:]
    @ObservationIgnored private var inflight: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "com.bryce.pane.siteInfo", qos: .utility)

    private init() {}

    private func profileDir(for profileID: UUID?) -> URL {
        Paths.support(for: profileID).appending(path: "SiteInfo", directoryHint: .isDirectory)
    }

    private func diskKey(_ key: String, profileID: UUID?) -> String {
        "\((profileID ?? ProfileStorage.originalID).uuidString)|\(key)"
    }

    private func key(_ url: URL) -> String {
        let host = Self.normalizedHost(url)
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !path.isEmpty else { return host }
        var h: UInt64 = 1469598103934665603
        for b in path.lowercased().utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return "\(host)-\(String(h, radix: 36))"
    }

    private func file(_ key: String, profileID: UUID?) -> URL {
        profileDir(for: profileID).appending(path: "\(key).json")
    }

    private func cached(for k: String, profileID: UUID?) -> SiteInfo? {
        let cacheKey = diskKey(k, profileID: profileID)
        if let entry = diskCache[cacheKey] { return entry }
        let cacheFile = file(k, profileID: profileID)
        let decoded = (try? Data(contentsOf: cacheFile)).flatMap { try? JSONDecoder().decode(SiteInfo.self, from: $0) }
        diskCache[cacheKey] = decoded
        return decoded
    }

    func info(for url: URL) -> SiteInfo? {
        let profileID = ProfileStorage.activeID
        let k = key(url)
        guard !k.isEmpty else { return nil }
        return infos[k] ?? cached(for: k, profileID: profileID)
    }

    func clearMemory() {
        infos.removeAll()
        diskCache.removeAll()
        for task in inflight.values { task.cancel() }
        inflight.removeAll()
    }

    func clearAll(profileID: UUID?) {
        let prefix = "\((profileID ?? ProfileStorage.originalID).uuidString)|"
        if profileID == ProfileStorage.activeID { infos.removeAll() }
        for k in Array(diskCache.keys) where k.hasPrefix(prefix) { diskCache.removeValue(forKey: k) }
        for k in Array(inflight.keys) where k.hasPrefix(prefix) { inflight.removeValue(forKey: k)?.cancel() }
        let dir = profileDir(for: profileID)
        ioQueue.async {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    func refresh(_ url: URL) async {
        guard Self.isSafePublicHTTPURL(url) else { return }
        let profileID = ProfileStorage.activeID
        let k = key(url)
        guard !k.isEmpty else { return }
        let cacheKey = diskKey(k, profileID: profileID)
        guard inflight[cacheKey] == nil else { return }
        let cacheFile = file(k, profileID: profileID)
        let existing = infos[k] ?? cached(for: k, profileID: profileID)
        if let existing {
            if infos[k] == nil { infos[k] = existing }
            let isEmptyKnownFeed = existing.headlines.isEmpty && Self.hasKnownFeed(url)
            let ttl: TimeInterval
            if isEmptyKnownFeed {
                ttl = Self.emptyKnownFeedCooldown
            } else if !existing.headlines.isEmpty || Self.hasKnownFeed(url) {
                ttl = Self.headlineTTL
            } else {
                ttl = Self.fallbackTTL
            }
            if existing.linkReaderVersion == 1,
               Date.now.timeIntervalSince(existing.fetched) < ttl {
                return
            }
        }
        let dir = cacheFile.deletingLastPathComponent()
        let task = Task { [weak self] in
            defer { self?.inflight.removeValue(forKey: cacheKey) }
            var info = await Self.loadSiteInfo(url)
            guard !Task.isCancelled, let self, profileID == ProfileStorage.activeID else { return }
            if info.headlines.isEmpty, let previous = self.infos[k] ?? existing, !previous.headlines.isEmpty {
                info.headlines = previous.headlines
                info.headlineURLs = previous.headlineURLs
            }
            if info.description == nil, let previous = self.infos[k] ?? existing {
                info.description = previous.description
            }
            if info.imageURL == nil, let previous = self.infos[k] ?? existing {
                info.imageURL = previous.imageURL
            }
            self.diskCache[cacheKey] = info
            self.infos[k] = info
            let snapshot = info
            self.ioQueue.async {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if let data = try? JSONEncoder().encode(snapshot) {
                    safeWrite(data, to: cacheFile)
                }
            }
        }
        inflight[cacheKey] = task
        await task.value
    }

    private nonisolated static let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Version/18.0 Mobile/15E148 Safari/604.1"

    private nonisolated static func normalizedHost(_ url: URL) -> String {
        var host = (url.host() ?? "").lowercased()
        for prefix in ["www.", "m.", "mobile."] where host.hasPrefix(prefix) {
            host.removeFirst(prefix.count)
        }
        return host
    }

    nonisolated static func isSafePublicHTTPURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = url.host()?.lowercased(), !host.isEmpty else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local")
            || host == "::1" || host == "0:0:0:0:0:0:0:1"
            || host.hasPrefix("fe80:") || (host.contains(":") && (host.hasPrefix("fc") || host.hasPrefix("fd"))) {
            return false
        }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4 && host.allSatisfy({ $0.isNumber || $0 == "." }) {
            let (a, b) = (octets[0], octets[1])
            if a == 0 || a == 10 || a == 127 { return false }
            if a == 169 && b == 254 { return false }
            if a == 172 && (16...31).contains(b) { return false }
            if a == 192 && b == 168 { return false }
            if a == 100 && (64...127).contains(b) { return false }
        }
        return true
    }

    private nonisolated static func hasKnownFeed(_ url: URL) -> Bool {
        let host = normalizedHost(url)
        return host == "news.ycombinator.com" || knownFeedURL(for: url, host: host) != nil
    }

    private nonisolated static func knownFeedURL(for url: URL, host: String) -> URL? {
        if host == "cnbc.com" {
            let path = url.path.lowercased()
            let id: String
            if path.contains("market") { id = "20910258" }
            else if path.contains("tech") { id = "19854910" }
            else if path.contains("invest") { id = "15839069" }
            else if path.contains("politic") { id = "10000113" }
            else if path.contains("econom") { id = "20910258" }
            else { id = "100003114" }
            return URL(string: "https://search.cnbc.com/rs/search/combinedcms/view.xml?partnerId=wrss01&id=\(id)")
        }
        if host == "reddit.com" || host == "old.reddit.com" {
            let trimmed = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            var components = URLComponents()
            components.scheme = "https"
            components.host = "www.reddit.com"
            components.path = trimmed.isEmpty ? "/.rss" : "/\(trimmed)/.rss"
            return components.url
        }
        let feeds: [String: String] = [
            "bbc.com": "https://feeds.bbci.co.uk/news/rss.xml",
            "bbc.co.uk": "https://feeds.bbci.co.uk/news/rss.xml",
            "nytimes.com": "https://rss.nytimes.com/services/xml/rss/nyt/HomePage.xml",
            "wsj.com": "https://feeds.content.dowjones.io/public/rss/RSSMarketsMain",
            "bloomberg.com": "https://feeds.bloomberg.com/markets/news.rss",
            "marketwatch.com": "https://feeds.content.dowjones.io/public/rss/mw_topstories",
            "finance.yahoo.com": "https://finance.yahoo.com/news/rssindex",
            "espn.com": "https://www.espn.com/espn/rss/news",
            "npr.org": "https://feeds.npr.org/1001/rss.xml",
            "theguardian.com": "https://www.theguardian.com/world/rss",
            "washingtonpost.com": "https://feeds.washingtonpost.com/rss/national",
            "ft.com": "https://www.ft.com/rss/home",
            "cnn.com": "https://rss.cnn.com/rss/edition.rss",
            "investing.com": "https://www.investing.com/rss/news.rss",
        ]
        return feeds[host].flatMap(URL.init(string:))
    }

    private struct PageData {
        var description: String?
        var image: URL?
        var feedURL: URL?
        var fallbackHeadlines: [String] = []
    }

    private nonisolated static func loadSiteInfo(_ url: URL) async -> SiteInfo {
        let host = normalizedHost(url)
        var info = SiteInfo()

        let subreddit = await FeedReader.subredditFeed(url) != nil
        if url.scheme == "https", subreddit || !hasKnownFeed(url),
           let items = try? await FeedReader.read(url, forChatGPT: false) {
            let links = await FeedReader.localSelection(items.filter { isSafePublicHTTPURL($0.url) }).prefix(3)
            if !links.isEmpty {
                info.headlines = links.map(\.title)
                info.headlineURLs = links.map(\.url)
                return info
            }
        }
        if subreddit { return info }
        async let pageTask = fetchPage(url)
        var headlines: [String] = []
        if host == "news.ycombinator.com" {
            headlines = await hackerNewsTop()
        } else if let known = knownFeedURL(for: url, host: host) {
            headlines = await fetchFeedTitles(known)
        }

        let page = await pageTask
        if let page {
            info.description = page.description
            info.imageURL = page.image
            if headlines.isEmpty, let discovered = page.feedURL, isSafePublicHTTPURL(discovered) {
                headlines = await fetchFeedTitles(discovered)
            }
            if headlines.isEmpty {
                headlines = page.fallbackHeadlines
            }
        }
        info.headlines = Array(headlines.prefix(3))
        return info
    }

    private nonisolated static func hackerNewsTop() async -> [String] {
        guard let (data, _) = try? await ProfileStorage.anonymousNetwork.data(from: URL(string: "https://hacker-news.firebaseio.com/v0/topstories.json")!),
              let ids = try? JSONDecoder().decode([Int].self, from: data) else { return [] }
        struct Item: Decodable { let title: String? }
        return await withTaskGroup(of: (Int, String?).self) { group in
            for (i, id) in ids.prefix(3).enumerated() {
                group.addTask {
                    guard let (d, _) = try? await ProfileStorage.anonymousNetwork.data(from: URL(string: "https://hacker-news.firebaseio.com/v0/item/\(id).json")!) else { return (i, nil) }
                    return (i, (try? JSONDecoder().decode(Item.self, from: d))?.title)
                }
            }
            var out: [(Int, String)] = []
            for await (i, t) in group { if let t { out.append((i, t)) } }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private nonisolated static func fetchFeedTitles(_ feedURL: URL) async -> [String] {
        guard isSafePublicHTTPURL(feedURL) else { return [] }
        var req = URLRequest(url: feedURL, timeoutInterval: 8)
        req.setValue(mobileUA, forHTTPHeaderField: "User-Agent")
        req.setValue("application/rss+xml, application/atom+xml, application/xml, text/xml;q=0.9, */*;q=0.8", forHTTPHeaderField: "Accept")
        guard let (data, _) = try? await ProfileStorage.anonymousNetwork.data(for: req) else { return [] }
        let parser = FeedTitleParser(limit: 3)
        let xml = XMLParser(data: Data(data.prefix(250_000)))
        xml.delegate = parser
        xml.parse()
        return parser.titles
    }

    private nonisolated static func fetchPage(_ url: URL) async -> PageData? {
        guard isSafePublicHTTPURL(url) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue(mobileUA, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await ProfileStorage.anonymousNetwork.data(for: req) else { return nil }
        let html = String(decoding: data.prefix(350_000), as: UTF8.self)
        func extractQuoted(_ pattern: String, in text: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            let ns = text as NSString
            guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
            for i in 1..<match.numberOfRanges {
                let r = match.range(at: i)
                if r.location != NSNotFound { return decodeHTMLEntities(ns.substring(with: r)) }
            }
            return nil
        }
        func meta(_ names: [String]) -> String? {
            let ns = html as NSString
            let headRange = NSRange(location: 0, length: min(ns.length, 80_000))
            for name in names {
                guard let regex = try? NSRegularExpression(
                    pattern: "<meta\\b[^>]+(?:property|name)\\s*=\\s*(?:\"\(name)\"|'\(name)')[^>]*>",
                    options: [.caseInsensitive]
                ) else { continue }
                if let match = regex.firstMatch(in: html, range: headRange),
                   let val = extractQuoted("content\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')", in: ns.substring(with: match.range)) {
                    return val
                }
            }
            return nil
        }
        let image = meta(["og:image", "twitter:image"])
            .flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
            .flatMap { isSafePublicHTTPURL($0) ? $0 : nil }
        let description = meta(["og:description", "description", "twitter:description"])
        let feedURL = discoverFeedURL(in: html, baseURL: url)
        let fallback = feedURL == nil ? extractHTMLHeadlines(from: html) : []
        return PageData(description: description, image: image, feedURL: feedURL, fallbackHeadlines: fallback)
    }

    private nonisolated static func discoverFeedURL(in html: String, baseURL: URL) -> URL? {
        guard let regex = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: [.caseInsensitive]),
              let hrefRegex = try? NSRegularExpression(pattern: "href\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')", options: [.caseInsensitive]) else { return nil }
        let ns = html as NSString
        let range = NSRange(location: 0, length: min(ns.length, 80_000))
        var candidate: URL?
        for match in regex.matches(in: html, range: range) {
            let tag = ns.substring(with: match.range)
            let lower = tag.lowercased()
            guard lower.contains("application/rss+xml") || lower.contains("application/atom+xml") else { continue }
            let tagNS = tag as NSString
            guard let hrefMatch = hrefRegex.firstMatch(in: tag, range: NSRange(location: 0, length: tagNS.length)) else { continue }
            let r = hrefMatch.range(at: 1).location != NSNotFound ? hrefMatch.range(at: 1) : hrefMatch.range(at: 2)
            guard r.location != NSNotFound else { continue }
            let rawHref = decodeHTMLEntities(tagNS.substring(with: r))
            guard let resolved = URL(string: rawHref, relativeTo: baseURL)?.absoluteURL,
                  isSafePublicHTTPURL(resolved) else { continue }
            if lower.contains("comment") {
                if candidate == nil { candidate = resolved }
                continue
            }
            return resolved
        }
        return candidate
    }

    private nonisolated static func extractHTMLHeadlines(from html: String) -> [String] {
        let jsonLD = extractJSONLDHeadlines(from: html)
        if jsonLD.count >= 2 { return Array(jsonLD.prefix(3)) }

        var results: [String] = []
        var seen: Set<String> = []
        let patterns = [
            "<h[123]\\b[^>]*>\\s*<a\\b[^>]*>(.*?)</a>\\s*</h[123]>",
            "<a\\b[^>]*>\\s*<h[123]\\b[^>]*>(.*?)</h[123]>\\s*</a>",
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { continue }
            let ns = html as NSString
            let range = NSRange(location: 0, length: ns.length)
            for match in regex.matches(in: html, range: range) {
                guard match.numberOfRanges > 1 else { continue }
                let raw = ns.substring(with: match.range(at: 1))
                let text = cleanHeadline(stripTags(raw))
                guard isGoodHeadline(text), seen.insert(text.lowercased()).inserted else { continue }
                results.append(text)
                if results.count >= 3 { return results }
            }
        }
        return results.count >= 2 ? results : []
    }

    private nonisolated static func extractJSONLDHeadlines(from html: String) -> [String] {
        guard let scriptRegex = try? NSRegularExpression(pattern: "<script[^>]+type=[\"']application/ld\\+json[\"'][^>]*>(.*?)</script>", options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let ns = html as NSString
        var out: [String] = []
        var seen: Set<String> = []

        func collect(_ value: Any) {
            guard out.count < 3 else { return }
            if let dict = value as? [String: Any] {
                if let headline = dict["headline"] as? String {
                    let clean = cleanHeadline(headline)
                    if isGoodHeadline(clean), seen.insert(clean.lowercased()).inserted {
                        out.append(clean)
                    }
                }
                for key in ["itemListElement", "@graph", "mainEntity", "item"] {
                    if let nested = dict[key] { collect(nested) }
                }
            } else if let array = value as? [Any] {
                for item in array { collect(item) }
            }
        }

        for match in scriptRegex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges > 1 else { continue }
            let body = ns.substring(with: match.range(at: 1))
            guard let data = body.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) else { continue }
            collect(json)
            if out.count >= 3 { break }
        }
        return out
    }

    private nonisolated static func stripTags(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
    }

    private nonisolated static func cleanHeadline(_ text: String) -> String {
        decodeHTMLEntities(text)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func isGoodHeadline(_ text: String) -> Bool {
        guard text.count >= 24 && text.count <= 160 else { return false }
        let words = text.split(separator: " ")
        return words.count >= 5
    }

    nonisolated static func decodeHTMLEntities(_ text: String) -> String {
        var s = text
        let named: [(String, String)] = [
            ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&apos;", "'"), ("&#39;", "'"),
            ("&nbsp;", " "), ("&rsquo;", "\u{2019}"), ("&lsquo;", "\u{2018}"),
            ("&ldquo;", "\u{201C}"), ("&rdquo;", "\u{201D}"),
            ("&mdash;", "\u{2014}"), ("&ndash;", "\u{2013}"), ("&hellip;", "\u{2026}"),
        ]
        for (entity, replacement) in named where s.contains(entity) {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }
        if s.contains("&#"),
           let regex = try? NSRegularExpression(pattern: "&#(x[0-9a-fA-F]+|[0-9]+);") {
            let ns = s as NSString
            let matches = regex.matches(in: s, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let code = ns.substring(with: match.range(at: 1))
                let scalarValue: UInt32? = code.hasPrefix("x") || code.hasPrefix("X")
                    ? UInt32(code.dropFirst(), radix: 16)
                    : UInt32(code)
                if let scalarValue, let scalar = UnicodeScalar(scalarValue),
                   let swiftRange = Range(match.range, in: s) {
                    s.replaceSubrange(swiftRange, with: String(scalar))
                }
            }
        }
        if s.contains("&amp;") {
            s = s.replacingOccurrences(of: "&amp;", with: "&")
        }
        return s
    }
}

private nonisolated final class FeedTitleParser: NSObject, XMLParserDelegate {
    private let limit: Int
    private(set) var titles: [String] = []
    private var elementStack: [String] = []
    private var inTitle = false
    private var buffer = ""
    private var seen: Set<String> = []

    init(limit: Int) { self.limit = limit }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = elementName.lowercased()
        let parent = elementStack.last
        elementStack.append(name)
        if (parent == "item" || parent == "entry") && name == "title" {
            inTitle = true
            buffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inTitle { buffer += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if inTitle, let text = String(data: CDATABlock, encoding: .utf8) {
            buffer += text
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.lowercased()
        if name == "title" && inTitle {
            inTitle = false
            let stripped = buffer.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            let cleaned = SiteInfoStore.decodeHTMLEntities(stripped)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty, seen.insert(cleaned.lowercased()).inserted {
                titles.append(cleaned)
                if titles.count >= limit { parser.abortParsing() }
            }
        }
        if let last = elementStack.last, last == name {
            elementStack.removeLast()
        } else if !elementStack.isEmpty {
            elementStack.removeLast()
        }
    }
}

extension Date {
    var visitedLabel: String {
        let s = Date.now.timeIntervalSince(self)
        if s < 90 { return "Just now" }
        return "Visited " + RelativeDateTimeFormatter().localizedString(for: self, relativeTo: .now)
    }
}

import Foundation
import WebKit

nonisolated enum NetShield {
    static let remoteURL = URL(string: "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts")!
    static let refreshInterval: TimeInterval = 24 * 60 * 60
    static let maxRemoteDomains = 50_000
    private static let rulesPerList = 5_000
    private static let revision = 2
    private static let legacyIdentifier = "pane-trackers-v1"
    private static let lastAttemptKey = "netShieldLastAttempt"
    private static let lastUpdatedKey = "netShieldUpdated"
    private static let countKey = "netShieldCount"
    private static let identifiersByProfileKey = "pane.netShieldIdentifiersByProfile"
    private static let identifiersLock = NSLock()
    @MainActor private static var cachedListsByPrefix: [String: [WKContentRuleList]] = [:]

    static let bundled = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com", "google-analytics.com", "googletagmanager.com",
        "googletagservices.com", "adservice.google.com", "connect.facebook.net", "ads-twitter.com", "analytics.twitter.com",
        "scorecardresearch.com", "quantserve.com", "quantcount.com", "criteo.com", "criteo.net", "taboola.com", "outbrain.com",
        "adnxs.com", "amazon-adsystem.com", "hotjar.com", "mixpanel.com", "segment.io", "chartbeat.com", "chartbeat.net",
        "adsrvr.org", "rubiconproject.com", "pubmatic.com", "openx.net", "moatads.com", "bat.bing.com", "clarity.ms",
        "casalemedia.com", "3lift.com", "teads.tv", "smartadserver.com", "media.net", "sharethrough.com", "yieldmo.com",
        "adform.net", "bidswitch.net", "demdex.net", "everesttech.net", "krxd.net", "bluekai.com", "exelator.com", "rlcdn.com",
        "mathtag.com", "tapad.com", "crwdcntrl.net", "zedo.com", "advertising.com", "fullstory.com", "mouseflow.com",
        "inspectlet.com", "nr-data.net", "adroll.com", "agkn.com", "lijit.com", "sonobi.com", "indexww.com", "omnitagjs.com",
    ]

    private static var cacheURL: URL {
        Paths.baseSupport.appending(path: "NetShield", directoryHint: .isDirectory).appending(path: "domains.txt")
    }

    static var lastUpdated: Date? {
        (UserDefaults.standard.object(forKey: lastUpdatedKey) as? Date)
            ?? (PaneDefaults.store.object(forKey: lastUpdatedKey) as? Date)
    }

    static var isStale: Bool {
        let last = [lastUpdated, UserDefaults.standard.object(forKey: lastAttemptKey) as? Date].compactMap { $0 }.max()
        guard let last else { return true }
        return Date().timeIntervalSince(last) > refreshInterval
    }

    static var summary: String {
        let count = UserDefaults.standard.object(forKey: countKey) as? Int ?? bundled.count
        let formatted = count.formatted()
        guard let lastUpdated else { return "Blocking \(formatted) domains · bundled list" }
        return "Blocking \(formatted) domains · updated \(lastUpdated.formatted(date: .abbreviated, time: .shortened))"
    }

    static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let content = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let fields = content.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let field = fields.count >= 2 ? fields[1] : fields.first else { continue }
            let host = field.lowercased()
            guard isValidHost(host), seen.insert(host).inserted else { continue }
            result.append(host)
        }
        return result
    }

    static func isValidHost(_ host: String) -> Bool {
        guard host.contains("."), host.contains(where: \.isLetter), host.count <= 253 else { return false }
        guard !host.hasPrefix("."), !host.hasSuffix("."), !host.contains("..") else { return false }
        return host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }
    }

    static func rules(for domains: ArraySlice<String>, excludingHosts: [String] = []) -> [[String: Any]] {
        var result: [[String: Any]] = domains.map { domain in
            [
                "trigger": [
                    "url-filter": "^[a-z]+://([^/]+\\.)?" + domain.replacingOccurrences(of: ".", with: "\\.") + "[:/?]",
                    "load-type": ["third-party"],
                ],
                "action": ["type": "block"],
            ]
        }
        let patterns = excludingHosts.compactMap(topURLPattern(for:))
        if !patterns.isEmpty {
            result.append([
                "trigger": [
                    "url-filter": ".*",
                    "if-top-url": patterns,
                ],
                "action": ["type": "ignore-previous-rules"],
            ])
        }
        return result
    }

    static func topURLPattern(for host: String) -> String? {
        let clean = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidHost(clean) else { return nil }
        return "^https?://([^/]+\\.)?" + clean.replacingOccurrences(of: ".", with: "\\.") + "([:/]|$)"
    }

    private static func exceptionHash(_ hosts: [String]) -> String {
        guard !hosts.isEmpty else { return "0" }
        var hash: UInt64 = 1469598103934665603
        for byte in hosts.joined(separator: ",").utf8 {
            hash = (hash ^ UInt64(byte)) &* 1099511628211
        }
        return String(hash, radix: 36)
    }

    static func cachedRemoteDomains() -> [String] {
        guard let text = try? String(contentsOf: cacheURL, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).map(String.init)
    }

    static func domains() -> [String] {
        Array(Set(bundled + cachedRemoteDomains())).sorted()
    }

    @concurrent static func lists(excludingHosts: Set<String> = [], profileKey: String = (ProfileStorage.activeID ?? ProfileStorage.originalID).uuidString) async -> [WKContentRuleList] {
        let domains = domains()
        let excluded = excludingHosts.map { $0.lowercased() }.sorted()
        let stamp = Int(lastUpdated?.timeIntervalSince1970 ?? 0)
        let prefix = "pane-netshield-r\(revision)-\(stamp)-\(domains.count)-\(exceptionHash(excluded))"
        let cached: [WKContentRuleList]? = await MainActor.run { cachedListsByPrefix[prefix] }
        let identifiers = stride(from: 0, to: domains.count, by: rulesPerList).enumerated().map { index, _ in "\(prefix)-\(index)" }
        if let cached, cached.count == identifiers.count {
            identifiersLock.withLock {
                var activeMap = UserDefaults.standard.dictionary(forKey: identifiersByProfileKey) as? [String: [String]] ?? [:]
                activeMap[profileKey] = identifiers
                UserDefaults.standard.set(activeMap, forKey: identifiersByProfileKey)
            }
            return cached
        }
        let maybeStore = await MainActor.run { WKContentRuleListStore.default() }
        guard let store = maybeStore else { return [] }
        var result: [WKContentRuleList] = []
        for (index, start) in stride(from: 0, to: domains.count, by: rulesPerList).enumerated() {
            let identifier = identifiers[index]
            if let existing = try? await store.contentRuleList(forIdentifier: identifier) {
                result.append(existing)
                continue
            }
            let end = min(start + rulesPerList, domains.count)
            guard let data = try? JSONSerialization.data(withJSONObject: rules(for: domains[start..<end], excludingHosts: excluded)),
                  let json = String(data: data, encoding: .utf8),
                  let compiled = try? await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json)
            else { continue }
            result.append(compiled)
        }
        if result.count == identifiers.count {
            let ready = result
            await MainActor.run { cachedListsByPrefix[prefix] = ready }
        }
        identifiersLock.withLock {
            var activeMap = UserDefaults.standard.dictionary(forKey: identifiersByProfileKey) as? [String: [String]] ?? [:]
            activeMap[profileKey] = identifiers
            UserDefaults.standard.set(activeMap, forKey: identifiersByProfileKey)
        }
        return result
    }

    static func pruneStale() async {
        let maybeStore = await MainActor.run { WKContentRuleListStore.default() }
        guard let store = maybeStore else { return }
        identifiersLock.lock()
        let activeMap = UserDefaults.standard.dictionary(forKey: identifiersByProfileKey) as? [String: [String]] ?? [:]
        identifiersLock.unlock()
        let keep = Set(activeMap.values.flatMap { $0 })
        let previous = await storedIdentifiers(in: store)
        for identifier in previous where !keep.contains(identifier) {
            try? await store.removeContentRuleList(forIdentifier: identifier)
        }
        try? await store.removeContentRuleList(forIdentifier: legacyIdentifier)
    }

    @MainActor
    private static func storedIdentifiers(in store: WKContentRuleListStore) async -> [String] {
        let prefix = "pane-netshield-"
        let all: [String] = await withCheckedContinuation { continuation in
            store.getAvailableContentRuleListIdentifiers { continuation.resume(returning: $0 ?? []) }
        }
        return all.filter { $0.hasPrefix(prefix) }
    }

    private static func sampleDomains(_ parsed: [String], limit: Int) -> [String] {
        guard parsed.count > limit, limit > 0 else { return parsed }
        var sampled: [String] = []
        sampled.reserveCapacity(limit)
        let total = parsed.count
        for i in 0..<limit {
            let index = (i * total) / limit
            sampled.append(parsed[index])
        }
        return sampled
    }

    @concurrent static func download() async -> Bool {
        UserDefaults.standard.set(Date(), forKey: lastAttemptKey)
        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 30
        guard let (data, response) = try? await ProfileStorage.anonymousNetwork.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              data.count < 25_000_000,
              let text = String(data: data, encoding: .utf8)
        else { return false }
        let parsed = parse(text)
        let remote = sampleDomains(parsed, limit: maxRemoteDomains)
        guard remote.count > 1_000 else { return false }
        do {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(remote.joined(separator: "\n").utf8).write(to: cacheURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        } catch {
            return false
        }
        UserDefaults.standard.set(Set(bundled + remote).count, forKey: countKey)
        UserDefaults.standard.set(Date(), forKey: lastUpdatedKey)
        return true
    }
}

actor NetShieldUpdater {
    static let shared = NetShieldUpdater()
    private var inFlight: Task<Bool, Never>?

    func update(force: Bool) async -> Bool {
        if let inFlight { return await inFlight.value }
        guard force || NetShield.isStale else { return false }
        let task = Task { await NetShield.download() }
        inFlight = task
        let result = await task.value
        inFlight = nil
        return result
    }
}

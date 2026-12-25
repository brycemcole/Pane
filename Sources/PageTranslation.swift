import NaturalLanguage
import OSLog
import SwiftUI
import Translation
import WebKit

nonisolated private struct StoredTranslationCache: Codable {
    var version = 1
    var phrases: [String: [String: String]] = [:]
    var feed: [String: String] = [:]
    var siteLanguages: [String: String] = [:]
    var sitePhrases: [String: [String]] = [:]
    var hostOrder: [String] = []
}

final class PageTranslationCache {
    private static let maxTotalPhrases = 12_000
    private static let targetPhraseCount = 10_000
    private static let maxFeedEntries = 1024
    private static let maxHosts = 120
    private static let maxKeysPerHost = 800
    private static let ioQueue = DispatchQueue(label: "com.bryce.pane.translation-cache", qos: .utility)

    private let fileURL: URL?
    private var phrases: [String: [String: String]] = [:]
    private var feed: [String: String] = [:]
    private var siteLanguages: [String: String] = [:]
    private var sitePhrases: [String: [String]] = [:]
    private var hostOrder: [String] = []
    private var totalPhraseCount = 0
    private var isDirty = false
    private var isLoaded = false
    private var isLoadingFromDisk = false
    private var generation = 0
    private var saveTask: Task<Void, Never>?
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []

    init(persistedTo fileURL: URL? = nil) {
        self.fileURL = fileURL
        if fileURL == nil {
            isLoaded = true
        }
    }

    private func startLoadIfNeeded() {
        guard !isLoaded, !isLoadingFromDisk, let fileURL else { return }
        isLoadingFromDisk = true
        let expectedGeneration = generation
        Self.ioQueue.async { [weak self] in
            let loaded = Self.readFromDisk(url: fileURL)
            Task { @MainActor [weak self] in
                self?.finishLoad(loaded, expectedGeneration: expectedGeneration)
            }
        }
    }

    func trimMemory() {
        flush()
        guard fileURL != nil else { return }
        generation &+= 1
        isLoaded = false
        isLoadingFromDisk = false
        phrases.removeAll()
        feed.removeAll()
        siteLanguages.removeAll()
        sitePhrases.removeAll()
        hostOrder.removeAll()
        totalPhraseCount = 0
    }

    subscript(key: String) -> String? {
        get {
            startLoadIfNeeded()
            return feed[key]
        }
        set {
            startLoadIfNeeded()
            guard let value = newValue, !value.isEmpty else { return }
            if feed[key] == value { return }
            feed[key] = value
            if feed.count > Self.maxFeedEntries {
                let overflow = feed.count - Self.maxFeedEntries
                for oldKey in feed.keys.prefix(overflow) { feed.removeValue(forKey: oldKey) }
            }
            markDirty()
        }
    }

    func waitUntilLoaded() async {
        if isLoaded { return }
        startLoadIfNeeded()
        await withCheckedContinuation { continuation in
            if isLoaded {
                continuation.resume()
            } else {
                loadWaiters.append(continuation)
            }
        }
    }

    func language(forHost host: String?) -> String? {
        guard let host = Self.normalizedHost(host) else { return nil }
        return siteLanguages[host]
    }

    func setLanguage(_ identifier: String, forHost host: String?) {
        guard let host = Self.normalizedHost(host), !identifier.isEmpty else { return }
        if siteLanguages[host] != identifier {
            siteLanguages[host] = identifier
            markDirty()
        }
        touchHost(host)
    }

    func siteDictionary(forHost host: String?, pair: String) -> [String: String] {
        guard let host = Self.normalizedHost(host),
              let keys = sitePhrases[host],
              let table = phrases[pair] else { return [:] }
        var dict: [String: String] = [:]
        dict.reserveCapacity(keys.count)
        for key in keys {
            if let value = table[key] {
                dict[key] = value
            }
        }
        return dict
    }

    func translation(for normalizedText: String, pair: String, host: String?) -> String? {
        guard let value = phrases[pair]?[normalizedText] else { return nil }
        if let host = Self.normalizedHost(host) {
            recordSitePhrase(normalizedText, forNormalizedHost: host)
        }
        return value
    }

    func setTranslation(_ targetText: String, for normalizedText: String, pair: String, host: String?) {
        let trimmed = targetText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedText.isEmpty, !trimmed.isEmpty else { return }
        var table = phrases[pair] ?? [:]
        let existed = table[normalizedText] != nil
        if table[normalizedText] != trimmed {
            table[normalizedText] = trimmed
            phrases[pair] = table
            if !existed { totalPhraseCount += 1 }
            markDirty()
        }
        if let host = Self.normalizedHost(host) {
            recordSitePhrase(normalizedText, forNormalizedHost: host)
        }
        if totalPhraseCount > Self.maxTotalPhrases {
            pruneIfNeeded()
        }
    }

    func recordSitePhrases(_ keys: [String], forHost host: String?) {
        guard !keys.isEmpty, let host = Self.normalizedHost(host) else { return }
        var changed = false
        for key in keys where !key.isEmpty {
            if addSitePhrase(key, forNormalizedHost: host) {
                changed = true
            }
        }
        if changed { markDirty() }
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        guard isDirty, let fileURL else { return }
        isDirty = false
        let snapshot = makeSnapshot()
        Self.ioQueue.async {
            Self.writeToDisk(snapshot, url: fileURL)
        }
    }

    func removeAll() {
        generation &+= 1
        saveTask?.cancel()
        saveTask = nil
        isDirty = false
        phrases.removeAll()
        feed.removeAll()
        siteLanguages.removeAll()
        sitePhrases.removeAll()
        hostOrder.removeAll()
        totalPhraseCount = 0
        if !isLoaded {
            isLoaded = true
            let waiters = loadWaiters
            loadWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        if let fileURL {
            Self.ioQueue.async {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    static func normalizedHost(_ raw: String?) -> String? {
        guard var host = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") {
            host.removeFirst(4)
        } else if host.hasPrefix("m.") {
            host.removeFirst(2)
        }
        return host.isEmpty ? nil : host
    }

    static func pairKey(source: Locale.Language, target: Locale.Language) -> String {
        "\(source.minimalIdentifier)\n\(target.minimalIdentifier)"
    }

    static func sourceScriptPattern(for source: Locale.Language, target: Locale.Language) -> String? {
        let latinTargets: Set<String> = [
            "en", "fr", "es", "de", "it", "pt", "nl", "pl", "sv", "da", "no", "nb", "nn",
            "fi", "cs", "sk", "ro", "hu", "tr", "id", "ms", "vi", "ca", "hr", "sl"
        ]
        guard let targetCode = target.languageCode?.identifier, latinTargets.contains(targetCode),
              let sourceCode = source.languageCode?.identifier else { return nil }
        switch sourceCode {
        case "ru", "uk", "bg", "be", "sr", "mk", "kk":
            return #"\p{Script=Cyrillic}"#
        case "ja":
            return #"[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}]"#
        case "zh":
            return #"\p{Script=Han}"#
        case "ko":
            return #"[\p{Script=Hangul}\p{Script=Han}]"#
        case "ar", "fa", "ur":
            return #"\p{Script=Arabic}"#
        case "he":
            return #"\p{Script=Hebrew}"#
        case "el":
            return #"\p{Script=Greek}"#
        case "th":
            return #"\p{Script=Thai}"#
        case "hi", "mr", "ne":
            return #"\p{Script=Devanagari}"#
        default:
            return nil
        }
    }

    private func finishLoad(_ loaded: StoredTranslationCache?, expectedGeneration: Int) {
        guard generation == expectedGeneration else { return }
        isLoadingFromDisk = false
        let hadInMemoryWrites = !phrases.isEmpty || !feed.isEmpty || !siteLanguages.isEmpty || !sitePhrases.isEmpty
        if let loaded {
            var mergedPhrases = loaded.phrases
            for (pair, table) in phrases {
                var target = mergedPhrases[pair] ?? [:]
                for (k, v) in table { target[k] = v }
                mergedPhrases[pair] = target
            }
            phrases = mergedPhrases
            totalPhraseCount = phrases.values.reduce(0) { $0 + $1.count }

            var mergedFeed = loaded.feed
            for (k, v) in feed { mergedFeed[k] = v }
            feed = mergedFeed

            var mergedLanguages = loaded.siteLanguages
            for (host, lang) in siteLanguages { mergedLanguages[host] = lang }
            siteLanguages = mergedLanguages

            var mergedSitePhrases = loaded.sitePhrases
            for (host, keys) in sitePhrases {
                var combined = keys
                let seen = Set(keys)
                for key in mergedSitePhrases[host] ?? [] where !seen.contains(key) {
                    combined.append(key)
                    if combined.count >= Self.maxKeysPerHost { break }
                }
                mergedSitePhrases[host] = combined
            }
            sitePhrases = mergedSitePhrases

            var mergedOrder = hostOrder
            let seenHosts = Set(hostOrder)
            for host in loaded.hostOrder where !seenHosts.contains(host) {
                mergedOrder.append(host)
            }
            hostOrder = Array(mergedOrder.prefix(Self.maxHosts))
        }
        isLoaded = true
        if hadInMemoryWrites { markDirty() }
        let waiters = loadWaiters
        loadWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func recordSitePhrase(_ key: String, forNormalizedHost host: String) {
        if addSitePhrase(key, forNormalizedHost: host) {
            markDirty()
        }
    }

    @discardableResult
    private func addSitePhrase(_ key: String, forNormalizedHost host: String) -> Bool {
        touchHost(host)
        var list = sitePhrases[host] ?? []
        if list.first == key { return false }
        if let index = list.firstIndex(of: key) {
            if index < 32 { return false }
            list.remove(at: index)
        }
        list.insert(key, at: 0)
        if list.count > Self.maxKeysPerHost {
            list.removeLast(list.count - Self.maxKeysPerHost)
        }
        sitePhrases[host] = list
        return true
    }

    private func touchHost(_ host: String) {
        if hostOrder.first == host { return }
        hostOrder.removeAll { $0 == host }
        hostOrder.insert(host, at: 0)
        if hostOrder.count > Self.maxHosts {
            let evicted = hostOrder.suffix(from: Self.maxHosts)
            for oldHost in evicted {
                sitePhrases.removeValue(forKey: oldHost)
                siteLanguages.removeValue(forKey: oldHost)
            }
            hostOrder.removeLast(evicted.count)
        }
    }

    private func pruneIfNeeded() {
        var keep = Set<String>()
        for keys in sitePhrases.values {
            for key in keys { keep.insert(key) }
        }
        // First drop entries no longer referenced by any active site dictionary.
        for pair in Array(phrases.keys) {
            guard totalPhraseCount > Self.targetPhraseCount else { break }
            guard var table = phrases[pair] else { continue }
            for key in Array(table.keys) where !keep.contains(key) {
                table.removeValue(forKey: key)
                totalPhraseCount -= 1
                if totalPhraseCount <= Self.targetPhraseCount { break }
            }
            phrases[pair] = table.isEmpty ? nil : table
        }
        // If still over budget, evict oldest hosts and drop orphaned entries.
        while totalPhraseCount > Self.targetPhraseCount, let oldestHost = hostOrder.popLast() {
            sitePhrases.removeValue(forKey: oldestHost)
            siteLanguages.removeValue(forKey: oldestHost)
            var active = Set<String>()
            for keys in sitePhrases.values {
                for key in keys { active.insert(key) }
            }
            for pair in Array(phrases.keys) {
                guard totalPhraseCount > Self.targetPhraseCount else { break }
                guard var table = phrases[pair] else { continue }
                for key in Array(table.keys) where !active.contains(key) {
                    table.removeValue(forKey: key)
                    totalPhraseCount -= 1
                    if totalPhraseCount <= Self.targetPhraseCount { break }
                }
                phrases[pair] = table.isEmpty ? nil : table
            }
        }
    }

    private func markDirty() {
        guard fileURL != nil else { return }
        isDirty = true
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    private func makeSnapshot() -> StoredTranslationCache {
        StoredTranslationCache(
            version: 1,
            phrases: phrases,
            feed: feed,
            siteLanguages: siteLanguages,
            sitePhrases: sitePhrases,
            hostOrder: hostOrder
        )
    }

    nonisolated private static func readFromDisk(url: URL) -> StoredTranslationCache? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(StoredTranslationCache.self, from: data),
              decoded.version == 1 else { return nil }
        return decoded
    }

    nonisolated private static func writeToDisk(_ snapshot: StoredTranslationCache, url: URL) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        safeWrite(data, to: url)
    }
}

private enum TranslationStrategyChoice {
    case lowLatency
    case systemDefault
}

struct PageTranslation: View {
    let tab: BrowserTab
    let enabled: Bool
    @Environment(\.scenePhase) private var phase
    @State private var configuration: TranslationSession.Configuration?
    @State private var privateCache = PageTranslationCache()
    @State private var cachePair = ""
    @State private var pageHost: String?
    @State private var scriptPattern = ""
    @State private var firstRequests: [TranslationSession.Request] = []
    @State private var firstRequestTexts: [String: String] = [:]
    @State private var pendingStrategy: TranslationStrategyChoice = .systemDefault

    private static let logger = Logger(subsystem: "com.bryce.pane", category: "Translation")
    private static let world = WKContentWorld.world(name: "PaneTranslation")
    private static var installedStrategies: [String: TranslationStrategyChoice] = [:]
    private static let firstBatchLimit = 64
    private static let firstBatchBytes = 12_000
    private static let nextBatchLimit = 64
    private static let nextBatchBytes = 16_000
    private static let flushCount = 20
    private static let flushInterval: TimeInterval = 0.05
    private static let maxItemAttempts = 2

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .task(id: enabled && phase == .active) {
                configuration = nil
                guard enabled else {
                    _ = try? await script("globalThis.translator?.restore()")
                    if !Task.isCancelled { tab.hasTranslation = false }
                    return
                }
                guard phase == .active else { return }
                await startTranslation()
            }
            .translationTask(configuration) { session in
                await translate(with: session)
            }
    }

    private var cache: PageTranslationCache {
        tab.isPrivate ? privateCache : tab.store?.translationCache ?? privateCache
    }

    private func script(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        try Task.checkCancellation()
        return try await tab.webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: Self.world)
    }

    private func startTranslation() async {
        let target = Locale.Language(identifier: "en")
        let entries = cache
        await entries.waitUntilLoaded()
        do {
            let initialHost = PageTranslationCache.normalizedHost(tab.loadedWebView?.url?.host() ?? tab.url?.host())
            var expectedSource = entries.language(forHost: initialHost)
            var preloadDict: [String: String] = [:]
            var preloadPattern = ""
            if let candidate = expectedSource {
                let source = Locale.Language(identifier: candidate)
                if source.languageCode != target.languageCode {
                    let pair = PageTranslationCache.pairKey(source: source, target: target)
                    preloadDict = entries.siteDictionary(forHost: initialHost, pair: pair)
                    preloadPattern = PageTranslationCache.sourceScriptPattern(for: source, target: target) ?? ""
                } else {
                    expectedSource = nil
                }
            }

            // Fast lightweight probe before installing a MutationObserver so English pages
            // never pay for observer setup or teardown.
            if preloadDict.isEmpty {
                var probeAttempts = 0
                while !Task.isCancelled {
                    guard let probe = try await script(Self.lightweightProbe) as? [String: Any] else { return }
                    let sample = probe["sample"] as? String ?? ""
                    let isLoading = probe["loading"] as? Bool ?? false
                    let letterCount = sample.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
                    if letterCount == 0 || (isLoading && letterCount < 24) {
                        if probeAttempts >= 3 { return }
                        probeAttempts += 1
                        _ = try await script(Self.waitDOMReady)
                        continue
                    }
                    if let detected = NLLanguageRecognizer.dominantLanguage(for: sample) {
                        let isJapanese = detected.rawValue.hasPrefix("zh") &&
                            sample.range(of: #"[\p{Script=Hiragana}\p{Script=Katakana}]"#, options: .regularExpression) != nil
                        let code = isJapanese ? "ja" : detected.rawValue
                        if Locale.Language(identifier: code).languageCode == target.languageCode {
                            if isLoading && probeAttempts < 2 {
                                probeAttempts += 1
                                _ = try await script(Self.waitDOMReady)
                                continue
                            }
                            if !Task.isCancelled { tab.hasTranslation = false }
                            return
                        }
                    }
                    break
                }
            }

            let installArgs: [String: Any] = [
                "dict": preloadDict,
                "scriptPattern": preloadPattern
            ]

            while !Task.isCancelled {
                guard let info = try await script(Self.install, installArgs) as? [String: Any] else { return }
                let sample = info["sample"] as? String ?? ""
                let isLoading = info["loading"] as? Bool ?? false
                let host = PageTranslationCache.normalizedHost(info["host"] as? String) ?? initialHost
                let origin = info["origin"] as? String ?? "null"
                if info["changed"] as? Bool == true { tab.hasTranslation = true }

                let letterCount = sample.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
                if letterCount == 0 || (isLoading && letterCount < 24) {
                    _ = try await script("await globalThis.translator?.waitForText(loading)", ["loading": isLoading])
                    continue
                }

                guard let detected = NLLanguageRecognizer.dominantLanguage(for: sample) else {
                    if isLoading {
                        _ = try await script("await globalThis.translator?.waitForText(true)")
                        continue
                    }
                    _ = try await script("await globalThis.translator?.waitForText(false)")
                    continue
                }

                // Prefer Japanese over Chinese when Kana is present in the sample.
                let resolvedCode: String
                if detected.rawValue.hasPrefix("zh"),
                   sample.range(of: #"[\p{Script=Hiragana}\p{Script=Katakana}]"#, options: .regularExpression) != nil {
                    resolvedCode = "ja"
                } else {
                    resolvedCode = detected.rawValue
                }

                let source = Locale.Language(identifier: resolvedCode)
                if source.languageCode == target.languageCode {
                    if isLoading {
                        _ = try await script("await globalThis.translator?.waitForText(true)")
                        continue
                    }
                    // Always tear down the MutationObserver on English pages to avoid leaking added DOM nodes.
                    _ = try? await script("globalThis.translator?.restore()")
                    if !Task.isCancelled { tab.hasTranslation = false }
                    return
                }

                if let expectedSource, expectedSource != resolvedCode, !preloadDict.isEmpty {
                    _ = try await script("globalThis.translator?.restore()")
                    if !Task.isCancelled { tab.hasTranslation = false }
                    let newPair = PageTranslationCache.pairKey(source: source, target: target)
                    let correctedDict = entries.siteDictionary(forHost: host, pair: newPair)
                    let correctedPattern = PageTranslationCache.sourceScriptPattern(for: source, target: target) ?? ""
                    let reinstallInfo = try await script(Self.install, [
                        "dict": correctedDict,
                        "scriptPattern": correctedPattern
                    ]) as? [String: Any]
                    if reinstallInfo?["changed"] as? Bool == true { tab.hasTranslation = true }
                    preloadDict = correctedDict
                }

                let resolvedHost = origin == "null" ? nil : host
                pageHost = resolvedHost
                entries.setLanguage(resolvedCode, forHost: resolvedHost)
                cachePair = PageTranslationCache.pairKey(source: source, target: target)
                scriptPattern = PageTranslationCache.sourceScriptPattern(for: source, target: target) ?? ""
                Self.logger.info("Detected \(resolvedCode, privacy: .public) on \(resolvedHost ?? "null", privacy: .private), preloaded=\(preloadDict.count)")

                let initial = try await collectUncached(preloaded: preloadDict)
                Self.logger.info("Initial collect: uncached=\(initial.requests.count)")
                guard !initial.requests.isEmpty else {
                    await idleLoop()
                    return
                }

                let strategy = await resolveStrategy(from: source, to: target)
                try Task.checkCancellation()

                if let installed = strategy.installed {
                    let session = makeInstalledSession(source: source, target: target, strategy: installed)
                    do {
                        try await runTranslation(
                            session: session,
                            source: source,
                            target: target,
                            strategy: installed,
                            initialRequests: initial.requests,
                            initialTexts: initial.texts
                        )
                        return
                    } catch {
                        Self.logger.error("Installed translation failed: \(String(describing: error), privacy: .public)")
                        if TranslationError.notInstalled ~= error {
                            Self.installedStrategies.removeValue(forKey: cachePair)
                            let fallback = await resolveStrategy(from: source, to: target)
                            try Task.checkCancellation()
                            if let supported = fallback.supported {
                                firstRequests = initial.requests
                                firstRequestTexts = initial.texts
                                pendingStrategy = supported
                                configuration = makeConfiguration(source: source, target: target, strategy: supported)
                                return
                            }
                        }
                        throw error
                    }
                } else if let supported = strategy.supported {
                    firstRequests = initial.requests
                    firstRequestTexts = initial.texts
                    pendingStrategy = supported
                    configuration = makeConfiguration(source: source, target: target, strategy: supported)
                    return
                } else {
                    _ = try? await script("globalThis.translator?.restore()")
                    if !Task.isCancelled { tab.hasTranslation = false }
                    return
                }
            }
        } catch {
            _ = try? await script("globalThis.translator?.restore()")
            if !Task.isCancelled { tab.store?.showToast("Couldn’t read page text") }
        }
    }

    private func resolveStrategy(
        from source: Locale.Language,
        to target: Locale.Language
    ) async -> (installed: TranslationStrategyChoice?, supported: TranslationStrategyChoice?) {
        let key = PageTranslationCache.pairKey(source: source, target: target)
        if let cached = Self.installedStrategies[key] {
            return (cached, nil)
        }
        if #available(iOS 26.4, *) {
            let fastStatus = await LanguageAvailability(preferredStrategy: .lowLatency).status(from: source, to: target)
            if fastStatus == .installed {
                Self.installedStrategies[key] = .lowLatency
                return (.lowLatency, nil)
            }
            let defaultStatus = await LanguageAvailability().status(from: source, to: target)
            if defaultStatus == .installed {
                Self.installedStrategies[key] = .systemDefault
                return (.systemDefault, nil)
            }
            if fastStatus == .supported { return (nil, .lowLatency) }
            if defaultStatus == .supported { return (nil, .systemDefault) }
            return (nil, nil)
        } else {
            let status = await LanguageAvailability().status(from: source, to: target)
            if status == .installed {
                Self.installedStrategies[key] = .systemDefault
                return (.systemDefault, nil)
            }
            if status == .supported { return (nil, .systemDefault) }
            return (nil, nil)
        }
    }

    private func makeInstalledSession(
        source: Locale.Language,
        target: Locale.Language,
        strategy: TranslationStrategyChoice
    ) -> TranslationSession {
        if #available(iOS 26.4, *), strategy == .lowLatency {
            return TranslationSession(installedSource: source, target: target, preferredStrategy: .lowLatency)
        }
        return TranslationSession(installedSource: source, target: target)
    }

    private func makeConfiguration(
        source: Locale.Language,
        target: Locale.Language,
        strategy: TranslationStrategyChoice
    ) -> TranslationSession.Configuration {
        if #available(iOS 26.4, *), strategy == .lowLatency {
            return .init(source: source, target: target, preferredStrategy: .lowLatency)
        }
        return .init(source: source, target: target)
    }

    private func apply(_ results: [String: String]) async throws {
        guard !results.isEmpty else { return }
        let changed = try await script("return globalThis.translator?.apply(results)", ["results": results])
        try Task.checkCancellation()
        if changed as? Bool == true { tab.hasTranslation = true }
    }

    private func collectUncached(
        preloaded: [String: String] = [:]
    ) async throws -> (requests: [TranslationSession.Request], texts: [String: String]) {
        let entries = cache
        var extraDict: [String: String] = [:]
        var isFirst = true

        while !Task.isCancelled {
            let payload: Any?
                if isFirst {
                isFirst = false
                let fullDict = entries.siteDictionary(forHost: pageHost, pair: cachePair)
                if preloaded.isEmpty {
                    extraDict = fullDict
                } else {
                    for (key, value) in fullDict where preloaded[key] == nil {
                        extraDict[key] = value
                    }
                }
                _ = try? await script("globalThis.translator?.resetPending()")
                payload = try await script(
                    "return globalThis.translator?.configureAndNext(pattern, dict)",
                    ["pattern": scriptPattern, "dict": extraDict]
                )
            } else {
                payload = try await script("return globalThis.translator?.next()")
            }

            guard let info = payload as? [String: Any] else { return ([], [:]) }
            if info["changed"] as? Bool == true { tab.hasTranslation = true }
            let rows = info["rows"] as? [[String]] ?? []
            guard !rows.isEmpty else {
                _ = try await script("await globalThis.translator?.wait()")
                continue
            }

            var hits: [String: String] = [:]
            var promotedKeys: [String] = []
            var requests: [TranslationSession.Request] = []
            var texts: [String: String] = [:]
            for row in rows where row.count == 2 {
                let id = row[0]
                let text = row[1]
                if let cached = entries.translation(for: text, pair: cachePair, host: pageHost) {
                    hits[id] = cached
                    promotedKeys.append(text)
                } else {
                    requests.append(.init(sourceText: text, clientIdentifier: id))
                    texts[id] = text
                }
            }
            if !promotedKeys.isEmpty {
                entries.recordSitePhrases(promotedKeys, forHost: pageHost)
            }
            if !hits.isEmpty {
                try await apply(hits)
            }
            if !requests.isEmpty {
                return (requests, texts)
            }
            _ = try await script("await globalThis.translator?.wait()")
        }
        return ([], [:])
    }

    private func idleLoop() async {
        let entries = cache
        entries.flush()
        while !Task.isCancelled {
            do {
                _ = try await script("await globalThis.translator?.wait()")
                let next = try await collectUncached()
                if !next.requests.isEmpty {
                    let parts = cachePair.split(separator: "\n", maxSplits: 1).map(String.init)
                    if parts.count == 2 {
                        let source = Locale.Language(identifier: parts[0])
                        let target = Locale.Language(identifier: parts[1])
                        let strategy = await resolveStrategy(from: source, to: target)
                        try Task.checkCancellation()
                        if let installed = strategy.installed {
                            let session = makeInstalledSession(source: source, target: target, strategy: installed)
                            try await runTranslation(
                                session: session,
                                source: source,
                                target: target,
                                strategy: installed,
                                initialRequests: next.requests,
                                initialTexts: next.texts
                            )
                            return
                        } else if let supported = strategy.supported {
                            firstRequests = next.requests
                            firstRequestTexts = next.texts
                            pendingStrategy = supported
                            configuration = makeConfiguration(source: source, target: target, strategy: supported)
                            return
                        }
                    }
                    return
                }
            } catch {
                return
            }
        }
    }

    private func translate(with session: TranslationSession) async {
        let initial = firstRequests
        let texts = firstRequestTexts
        let strategy = pendingStrategy
        firstRequests = []
        firstRequestTexts = [:]
        let parts = cachePair.split(separator: "\n", maxSplits: 1).map(String.init)
        let source = parts.count == 2 ? Locale.Language(identifier: parts[0]) : nil
        let target = parts.count == 2 ? Locale.Language(identifier: parts[1]) : nil
        do {
            try await runTranslation(
                session: session,
                source: source,
                target: target,
                strategy: strategy,
                initialRequests: initial,
                initialTexts: texts
            )
        } catch {
            if !Task.isCancelled { tab.store?.showToast("Couldn’t translate this page") }
        }
    }

    private func runTranslation(
        session initialSession: TranslationSession,
        source: Locale.Language?,
        target: Locale.Language?,
        strategy initialStrategy: TranslationStrategyChoice,
        initialRequests: [TranslationSession.Request],
        initialTexts: [String: String]
    ) async throws {
        var session = initialSession
        var activeStrategy = initialStrategy
        var triedFallbackSession = false
        defer {
            if Task.isCancelled {
                if #available(iOS 26.0, *) { session.cancel() }
            }
            cache.flush()
        }

        let entries = cache
        var requests = initialRequests[...]
        var requestTexts = initialTexts
        var attempts: [String: Int] = [:]
        var exhaustedTexts: Set<String> = []
        var limit = Self.firstBatchLimit
        var byteLimit = Self.firstBatchBytes

        while !Task.isCancelled {
            if requests.isEmpty {
                entries.flush()
                let next = try await collectUncached()
                let filtered = next.requests.filter { !exhaustedTexts.contains($0.sourceText) }
                let skippedIds = next.requests.compactMap { exhaustedTexts.contains($0.sourceText) ? $0.clientIdentifier : nil }
                if !skippedIds.isEmpty {
                    _ = try? await script("globalThis.translator?.release(ids)", ["ids": skippedIds])
                }
                guard !filtered.isEmpty else {
                    if !next.requests.isEmpty {
                        _ = try await script("await globalThis.translator?.wait()")
                        continue
                    }
                    return
                }
                requests = filtered[...]
                requestTexts = next.texts
            }

            var batch: [TranslationSession.Request] = []
            batch.reserveCapacity(min(limit, requests.count))
            var length = 0
            for request in requests.prefix(limit) {
                batch.append(request)
                length += request.sourceText.utf8.count
                if length >= byteLimit { break }
            }
            requests = requests.dropFirst(batch.count)
            limit = Self.nextBatchLimit
            byteLimit = Self.nextBatchBytes

            // Process the batch; if a batch throws, split it so one bad string cannot stop the rest of the page.
            var queue: [[TranslationSession.Request]] = [batch]
            while !queue.isEmpty {
                try Task.checkCancellation()
                let current = queue.removeFirst()
                var pendingApply: [String: String] = [:]
                var unreturnedIds = Set(current.compactMap(\.clientIdentifier))
                var lastFlush = Date.now

                do {
                    for try await response in session.translate(batch: current) {
                        try Task.checkCancellation()
                        guard let id = response.clientIdentifier else { continue }
                        unreturnedIds.remove(id)
                        let sourceKey = requestTexts.removeValue(forKey: id) ?? response.sourceText
                        let translated = response.targetText
                        entries.setTranslation(translated, for: sourceKey, pair: cachePair, host: pageHost)
                        pendingApply[id] = translated

                        let now = Date.now
                        if pendingApply.count >= Self.flushCount || now.timeIntervalSince(lastFlush) >= Self.flushInterval {
                            try await apply(pendingApply)
                            pendingApply.removeAll(keepingCapacity: true)
                            lastFlush = now
                        }
                    }
                    if !pendingApply.isEmpty {
                        try await apply(pendingApply)
                    }
                    if !unreturnedIds.isEmpty {
                        Self.logger.warning("Batch returned \(current.count - unreturnedIds.count)/\(current.count) items")
                        for id in unreturnedIds {
                            if let text = requestTexts.removeValue(forKey: id) {
                                let count = (attempts[text] ?? 0) + 1
                                attempts[text] = count
                                if count >= Self.maxItemAttempts {
                                    exhaustedTexts.insert(text)
                                }
                            }
                        }
                        _ = try? await script("globalThis.translator?.release(ids)", ["ids": Array(unreturnedIds)])
                    }
                } catch {
                    if Task.isCancelled { throw error }
                    if !pendingApply.isEmpty {
                        try? await apply(pendingApply)
                    }
                    if TranslationError.notInstalled ~= error { throw error }
                    Self.logger.error("Batch of \(current.count) failed (\(activeStrategy == .lowLatency ? "lowLatency" : "default", privacy: .public)): \(String(describing: error), privacy: .public)")

                    let remaining = current.filter { guard let id = $0.clientIdentifier else { return false }; return unreturnedIds.contains(id) }
                    if remaining.count > 1 {
                        let mid = remaining.count / 2
                        queue.insert(Array(remaining[mid...]), at: 0)
                        queue.insert(Array(remaining[..<mid]), at: 0)
                    } else if activeStrategy == .lowLatency, !triedFallbackSession, let source, let target {
                        let defaultStatus = await LanguageAvailability().status(from: source, to: target)
                        if defaultStatus == .installed {
                            triedFallbackSession = true
                            activeStrategy = .systemDefault
                            Self.installedStrategies[cachePair] = .systemDefault
                            session = TranslationSession(installedSource: source, target: target)
                            queue.insert(remaining, at: 0)
                        } else {
                            for item in remaining {
                                if let id = item.clientIdentifier, let text = requestTexts.removeValue(forKey: id) {
                                    exhaustedTexts.insert(text)
                                }
                            }
                            let ids = remaining.compactMap(\.clientIdentifier)
                            if !ids.isEmpty { _ = try? await script("globalThis.translator?.release(ids)", ["ids": ids]) }
                        }
                    } else {
                        for item in remaining {
                            if let id = item.clientIdentifier, let text = requestTexts.removeValue(forKey: id) {
                                exhaustedTexts.insert(text)
                            }
                        }
                        let ids = remaining.compactMap(\.clientIdentifier)
                        if !ids.isEmpty { _ = try? await script("globalThis.translator?.release(ids)", ["ids": ids]) }
                    }
                }
            }
        }
    }

    private static let waitDOMReady = #"""
    if (document.readyState === 'loading') {
        await new Promise(resolve => {
            const timer = setTimeout(done, 1500);
            function done() {
                clearTimeout(timer);
                document.removeEventListener('DOMContentLoaded', done);
                resolve();
            }
            document.addEventListener('DOMContentLoaded', done, { once: true });
        });
    } else {
        await new Promise(resolve => setTimeout(resolve, 350));
    }
    """#

    private static let lightweightProbe = #"""
    if (!document.body) return { sample: '', loading: document.readyState === 'loading' };
    const excluded = 'script,style,noscript,textarea,pre,code,kbd,samp,svg,math,[translate="no"],.notranslate';
    const hasLetters = s => /\p{L}/u.test(s);
    const parts = [];
    let total = 0;
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    while (walker.nextNode() && parts.length < 180 && total < 4000) {
        const node = walker.currentNode;
        const parent = node.parentElement;
        if (!parent || parent.isContentEditable || parent.closest(excluded)) continue;
        const raw = node.data;
        if (!hasLetters(raw)) continue;
        parts.push(raw);
        total += raw.length + 1;
    }
    return { sample: parts.join(' ').slice(0, 4000), loading: document.readyState === 'loading' };
    """#

    // Keep references in an isolated world. Never replace elements or overwrite a site's newer edits.
    private static let install = #"""
    if (!document.body) {
        await new Promise(resolve => {
            const done = () => {
                obs.disconnect();
                document.removeEventListener('DOMContentLoaded', done);
                resolve();
            };
            const obs = new MutationObserver(() => { if (document.body) done(); });
            obs.observe(document, { childList: true, subtree: true });
            document.addEventListener('DOMContentLoaded', done, { once: true });
        });
    }
    if (!document.body) return null;

    if (!globalThis.translator) {
        const saved = new Map();
        const pending = new Map();
        const inflight = new Set();
        const phraseDict = new Map();
        let scriptRe = null;
        let dirty = true;
        let wake = null;
        let wakeTimer = null;
        let microQueued = false;
        let addedRoots = new Set();
        let dictChanged = false;
        const excluded = 'script,style,noscript,textarea,pre,code,kbd,samp,svg,math,[translate="no"],.notranslate';
        const norm = s => s.replace(/\s+/g, ' ').trim();
        const hasLetters = s => /\p{L}/u.test(s);
        const needsTranslate = s => scriptRe ? scriptRe.test(s) : hasLetters(s);

        function scheduleWake() {
            if (!wake || wakeTimer !== null) return;
            wakeTimer = setTimeout(() => {
                wakeTimer = null;
                wake?.();
            }, 300);
        }

        function pruneSaved() {
            for (const [node, entry] of saved) {
                if (!node.isConnected || node.data !== entry.output) saved.delete(node);
            }
        }

        function applyNode(node, input, text) {
            if (!node.isConnected || node.data !== input || node.parentElement?.isContentEditable) return false;
            const trimmed = text.trim();
            if (!trimmed) return false;
            const output = input.replace(/\S[\s\S]*\S|\S/u, () => trimmed);
            saved.set(node, { input, output });
            if (output !== input) {
                node.data = output;
                return true;
            }
            return false;
        }

        function applyDictToRoot(root) {
            if (!phraseDict.size || !root || !root.isConnected) return false;
            const writes = [];
            const visit = node => {
                if (saved.has(node)) return;
                const parent = node.parentElement;
                if (!parent || parent.isContentEditable || !needsTranslate(node.data) || parent.closest(excluded)) return;
                const key = norm(node.data);
                const mapped = phraseDict.get(key);
                if (mapped !== undefined) writes.push([node, node.data, mapped]);
            };
            if (root.nodeType === 3) {
                visit(root);
            } else if (root.nodeType === 1) {
                const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
                while (walker.nextNode()) visit(walker.currentNode);
            }
            let changed = false;
            for (const [node, input, mapped] of writes) {
                if (applyNode(node, input, mapped)) changed = true;
            }
            return changed;
        }

        function mergeDict(entries) {
            if (!entries) return 0;
            let added = 0;
            for (const [k, v] of Object.entries(entries)) {
                if (typeof v === 'string' && v.trim() && phraseDict.get(k) !== v) {
                    phraseDict.set(k, v);
                    added++;
                }
            }
            return added;
        }

        function flushQueuedDict() {
            microQueued = false;
            if (!globalThis.translator || !phraseDict.size) {
                addedRoots.clear();
                return;
            }
            const roots = Array.from(addedRoots);
            addedRoots.clear();
            for (const root of roots) {
                if (applyDictToRoot(root)) dictChanged = true;
            }
        }

        function scheduleDictFlush() {
            if (microQueued || !phraseDict.size) return;
            microQueued = true;
            queueMicrotask(flushQueuedDict);
        }

        const observer = new MutationObserver(records => {
            let sawChange = false;
            const trackRoots = phraseDict.size > 0;
            for (const r of records) {
                if (r.type === 'childList') {
                    if (r.addedNodes.length) {
                        sawChange = true;
                        if (trackRoots && addedRoots.size < 500) {
                            for (const node of r.addedNodes) {
                                if (node.nodeType === 1 || node.nodeType === 3) {
                                    addedRoots.add(node);
                                    if (addedRoots.size >= 500) break;
                                }
                            }
                        }
                    }
                } else if (saved.get(r.target)?.output !== r.target.data) {
                    sawChange = true;
                    if (trackRoots && r.target.nodeType === 3 && addedRoots.size < 500) addedRoots.add(r.target);
                }
            }
            if (sawChange) {
                dirty = true;
                scheduleDictFlush();
                scheduleWake();
            }
        });
        observer.observe(document, { subtree: true, childList: true, characterData: true });

        globalThis.translator = {
            setScript(pattern) {
                scriptRe = pattern ? new RegExp(pattern, 'u') : null;
            },
            applyDict(entries) {
                if (mergeDict(entries) > 0) {
                    return applyDictToRoot(document.body);
                }
                return false;
            },
            sample() {
                if (!document.body) return '';
                pruneSaved();
                const parts = [];
                let total = 0;
                const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
                while (walker.nextNode() && parts.length < 250 && total < 6000) {
                    const node = walker.currentNode;
                    const parent = node.parentElement;
                    if (!parent || parent.isContentEditable || parent.closest(excluded)) continue;
                    const raw = saved.get(node)?.input ?? node.data;
                    if (!hasLetters(raw)) continue;
                    parts.push(raw);
                    total += raw.length + 1;
                }
                const sample = parts.join(' ').slice(0, 6000);
                dirty = true;
                return sample;
            },
            waitForText(loading) {
                dirty = false
                return this.wait(loading ? 150 : 5000);
            },
            wait(ms = 0) {
                if (dirty) return;
                return new Promise(resolve => {
                    const timer = ms > 0 ? setTimeout(done, ms) : null;
                    function done() {
                        if (timer !== null) clearTimeout(timer);
                        document.removeEventListener('DOMContentLoaded', done);
                        if (wake === done) wake = null;
                        resolve();
                    }
                    wake = done;
                    if (document.readyState === 'loading') {
                        document.addEventListener('DOMContentLoaded', done, { once: true });
                    }
                });
            },
            resetPending() {
                pending.clear();
                inflight.clear();
            },
            configureAndNext(pattern, entries) {
                this.setScript(pattern);
                let changed = false;
                if (entries && mergeDict(entries) > 0) {
                    changed = applyDictToRoot(document.body) || changed;
                }
                const result = this.next();
                return { rows: result.rows, changed: changed || result.changed };
            },
            next() {
                if (!document.body) return { rows: [], changed: false };
                if (pending.size === 0) inflight.clear();
                dirty = false;
                pruneSaved();

                const vh = window.innerHeight || 900;
                const vw = window.innerWidth || 430;
                const rectCache = new Map();
                const writes = [];
                const groups = new Map();
                let order = 0;

                const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
                while (walker.nextNode()) {
                    const node = walker.currentNode;
                    if (saved.has(node) || inflight.has(node)) continue;
                    const parent = node.parentElement;
                    if (!parent || parent.isContentEditable || !needsTranslate(node.data) || parent.closest(excluded)) continue;
                    const key = norm(node.data);
                    if (!key) continue;
                    const mapped = phraseDict.get(key);
                    if (mapped !== undefined) {
                        writes.push([node, node.data, mapped]);
                        continue;
                    }
                    let priority = 2;
                    let dist = 0;
                    let rect = rectCache.get(parent);
                    if (!rect && rectCache.size < 150) {
                        rect = parent.getBoundingClientRect();
                        rectCache.set(parent, rect);
                    }
                    if (rect && (rect.width > 0 || rect.height > 0)) {
                        if (rect.bottom >= -80 && rect.top <= vh + 240 && rect.right >= 0 && rect.left <= vw + 80) {
                            priority = 0;
                            dist = rect.top < 0 ? 0 : rect.top;
                        } else {
                            priority = 1;
                            dist = Math.abs(rect.top);
                        }
                    }
                    let group = groups.get(key);
                    if (!group) {
                        group = { key, nodes: [], priority, dist, order: order++ };
                        groups.set(key, group);
                    } else if (priority < group.priority || (priority === group.priority && dist < group.dist)) {
                        group.priority = priority;
                        group.dist = dist;
                    }
                    group.nodes.push({ node, input: node.data });
                }

                let changed = dictChanged;
                dictChanged = false;
                for (const [node, input, mapped] of writes) {
                    if (applyNode(node, input, mapped)) changed = true;
                }

                const sorted = Array.from(groups.values()).sort((a, b) =>
                    (a.priority - b.priority) || (a.dist - b.dist) || (a.order - b.order)
                );
                const rows = [];
                for (const group of sorted) {
                    const id = String(globalThis.sequence = (globalThis.sequence || 0) + 1);
                    pending.set(id, { key: group.key, nodes: group.nodes });
                    for (const item of group.nodes) inflight.add(item.node);
                    rows.push([id, group.key]);
                }
                return { rows, changed };
            },
            apply(results) {
                let changed = false;
                for (const [id, text] of Object.entries(results)) {
                    const entry = pending.get(id);
                    pending.delete(id);
                    if (!entry) continue;
                    for (const { node } of entry.nodes) inflight.delete(node);
                    const trimmed = typeof text === 'string' ? text.trim() : '';
                    if (!trimmed) continue;
                    phraseDict.set(entry.key, trimmed);
                    for (const { node, input } of entry.nodes) {
                        if (applyNode(node, input, trimmed)) changed = true;
                    }
                }
                return changed;
            },
            release(ids) {
                if (!Array.isArray(ids)) return;
                for (const id of ids) {
                    const entry = pending.get(id);
                    pending.delete(id);
                    if (!entry) continue;
                    for (const { node } of entry.nodes) inflight.delete(node);
                }
            },
            restore() {
                observer.disconnect();
                if (wakeTimer !== null) {
                    clearTimeout(wakeTimer);
                    wakeTimer = null;
                }
                wake?.();
                for (const [node, { input, output }] of saved) {
                    if (node.isConnected && node.data === output) node.data = input;
                }
                saved.clear();
                pending.clear();
                inflight.clear();
                phraseDict.clear();
                addedRoots.clear();
                delete globalThis.translator;
            }
        };
    }

    if (scriptPattern !== undefined) globalThis.translator.setScript(scriptPattern);
    const changed = dict ? globalThis.translator.applyDict(dict) : false;
    return {
        origin: location.origin,
        host: location.hostname,
        sample: globalThis.translator.sample(),
        loading: document.readyState === 'loading',
        changed
    };
    """#
}

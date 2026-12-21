import Observation
import SwiftUI
import WebKit

enum SaveDestination { case photos, downloads }

nonisolated struct TabGroup: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var symbol: String = "square.stack"
}

@Observable
final class BrowserStore: NSObject {
    let translationCache = PageTranslationCache(persistedTo: Paths.support.appending(path: "TranslationCache.json"))
    let suggestionCache = SearchSuggestionCache()
    private(set) var tabs: [BrowserTab] = []
    private(set) var activeTab: BrowserTab?
    private(set) var privateMode = false
    private(set) var tabGroups: [TabGroup] = []
    private(set) var activeGroupID: UUID?
    private(set) var desktopHosts: Set<String>
    private(set) var readerModeHosts: Set<String>
    private(set) var netShieldDisabledHosts: Set<String>
    private(set) var popupsAllowedHosts: Set<String>
    private(set) var javaScriptDisabledHosts: Set<String>
    private(set) var pageZoomByHost: [String: Double]
    private(set) var trustedCertHosts: Set<String> = []
    var toast: String?
    private(set) var recentlyClosed: [URL] = []
    var isLocked = false
    @ObservationIgnored var isUnlocking = false
    @ObservationIgnored var unlockAttemptedInSession = false
    @ObservationIgnored private var contentRulesGeneration = 0
    var requestedSheet: BrowserSheet?
    var dismissSwitcherTrigger = 0
    let settings = BrowserSettings()
    let reader = ReaderPreferences()
    let elementRules = ElementRules()
    let bookmarks = BookmarkStore()
    let readingList = ReadingListStore()
    let history = HistoryStore()
    let downloads = DownloadManager()
    let extensions = ExtensionManager()
    @ObservationIgnored private var isActivated = false
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored var sessionSaveTask: Task<Void, Never>?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var clearOnExitBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private let tabGroupsQueue = DispatchQueue(label: "com.bryce.pane.tabGroups", qos: .utility)
    @ObservationIgnored let sessionURL = Paths.support.appending(path: "session.json")
    @ObservationIgnored private let tabGroupsURL = Paths.support.appending(path: "tab-groups.json")
    @ObservationIgnored let profileID = ProfileStorage.activeID
    @ObservationIgnored var ruleLists: [WKContentRuleList] = []
    @ObservationIgnored var standardConfiguration: WKWebViewConfiguration?
    @ObservationIgnored var privateConfiguration: WKWebViewConfiguration?
    @ObservationIgnored var activeTracers: [PageTracer] = []

    static let desktopChromeMajorVersion = "140"

    static var desktopChromeUserAgent: String {
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(desktopChromeMajorVersion).0.0.0 Safari/537.36"
    }

    override convenience init() {
        self.init(deferActivation: false)
    }

    init(deferActivation: Bool) {
        let d = PaneDefaults.store
        desktopHosts = Set((d.stringArray(forKey: PaneDefaults.Key.desktopHosts) ?? []).map { $0.lowercased() })
        readerModeHosts = Set((d.stringArray(forKey: PaneDefaults.Key.readerModeHosts) ?? []).map { $0.lowercased() })
        netShieldDisabledHosts = Set((d.stringArray(forKey: PaneDefaults.Key.netShieldDisabledHosts) ?? []).map { $0.lowercased() })
        popupsAllowedHosts = Set((d.stringArray(forKey: PaneDefaults.Key.popupsAllowedHosts) ?? []).map { $0.lowercased() })
        javaScriptDisabledHosts = Set((d.stringArray(forKey: PaneDefaults.Key.javaScriptDisabledHosts) ?? []).map { $0.lowercased() })
        let savedZoom = d.dictionary(forKey: PaneDefaults.Key.pageZoom) as? [String: Double] ?? [:]
        pageZoomByHost = savedZoom.reduce(into: [:]) { zoom, entry in
            let host = entry.key.lowercased()
            zoom[host] = savedZoom[host] ?? entry.value
        }
        super.init()
        loadTabGroups()
        isLocked = settings.appLock
        history.isProtected = { [bookmarks] in bookmarks.isProtected($0) }
        history.isHidden = { [bookmarks] in bookmarks.isHiddenInSearch($0) }
        extensions.store = self
        extensions.controller.didOpenWindow(self)
        if !deferActivation {
            activateIfNeeded()
        }
    }

    func activateIfNeeded() {
        guard !isActivated else { return }
        isActivated = true
        if settings.clearOnExit || !restoreSession() {
            newTab()
        } else {
            pruneExpiredTabs()
            if settings.startupPage == .newTab {
                newTab()
            }
        }
        extensions.controller.didFocusWindow(self)
        startupTask = Task { [weak self] in
            guard let self else { return }
            if settings.clearOnExit { await clearHistory(since: .distantPast, includeWebsiteData: true, announce: false) }
            guard !Task.isCancelled else { return }
            async let loadExtensions: Void = extensions.loadInstalled()
            async let loadRules: Void = applyContentRules()
            _ = await (loadExtensions, loadRules)
            guard !Task.isCancelled else { return }
            activeTab?.restoreIfNeeded()
            await refreshNetShieldIfNeeded()
        }
    }

    private func stopAllTracers() {
        let tracers = activeTracers
        activeTracers.removeAll()
        for tracer in tracers { tracer.stop() }
    }

    private func endClearOnExitBackgroundTask() {
        guard clearOnExitBackgroundTask != .invalid else { return }
        let id = clearOnExitBackgroundTask
        clearOnExitBackgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    @ObservationIgnored private lazy var touchRelay = TouchRelay(store: self)

    func configuration(private isPrivate: Bool) -> WKWebViewConfiguration {
        if let existing = isPrivate ? privateConfiguration : standardConfiguration { return existing }
        let config = WKWebViewConfiguration()
        config.webExtensionController = extensions.controller
        config.websiteDataStore = isPrivate ? .nonPersistent() : ProfileStorage.websiteDataStore
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        let systemVersion = UIDevice.current.systemVersion.split(separator: ".").first.map(String.init) ?? "26"
        config.applicationNameForUserAgent = "Version/\(systemVersion).0 Mobile/15E148 Safari/604.1"
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.preferences.isFraudulentWebsiteWarningEnabled = true
        config.userContentController.addUserScript(WKUserScript(source: Scripts.instagramScrollRestoration, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        config.userContentController.addUserScript(WKUserScript(source: Scripts.touchTracker, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
        config.userContentController.add(touchRelay, contentWorld: .defaultClient, name: "paneTouch")
        for list in ruleLists { config.userContentController.add(list) }
        if isPrivate { privateConfiguration = config } else { standardConfiguration = config }
        return config
    }

    @discardableResult
    func newTab(url: URL? = nil, activate: Bool = true, configuration: WKWebViewConfiguration? = nil, opener: BrowserTab? = nil, groupID: UUID? = nil) -> BrowserTab {
        var config = configuration
        if config == nil, let url, let context = extensions.controller.extensionContext(for: url) {
            config = context.webViewConfiguration
        }
        let tab = BrowserTab(store: self, configuration: config ?? self.configuration(private: privateMode))
        tab.opener = opener
        if !tab.isPrivate {
            tab.groupID = groupID ?? opener?.groupID ?? activeGroupID
        }
        tabs.append(tab)
        extensions.controller.didOpenTab(tab)
        if let url { tab.load(url) }
        if activate || activeTab == nil { select(tab) }
        return tab
    }

    func append(_ tab: BrowserTab) {
        tabs.append(tab)
    }

    func setRestoredGroup(_ id: UUID?) {
        activeGroupID = id
    }

    func select(_ tab: BrowserTab, restoreImmediately: Bool = true) {
        let previous = activeTab
        if tab.isPrivate != privateMode {
            privateMode = tab.isPrivate
        }
        if !tab.isPrivate && tab.groupID != activeGroupID {
            activeGroupID = tab.groupID
        }
        if restoreImmediately { tab.restoreIfNeeded() }
        guard previous !== tab else { return }
        tab.lastAccessed = .now
        previous?.stopInspecting()
        previous?.webView.findInteraction?.dismissFindNavigator()
        previous?.captureSnapshot()
        activeTab = tab
        scheduleSessionSave()
        extensions.controller.didActivateTab(tab, previousActiveTab: previous)
    }

    var activeGroup: TabGroup? {
        guard let activeGroupID else { return nil }
        return tabGroups.first { $0.id == activeGroupID }
    }

    var visibleTabs: [BrowserTab] {
        if privateMode { return tabs.filter(\.isPrivate) }
        return tabs.filter { !$0.isPrivate && $0.groupID == activeGroupID }
    }

    var pinnedVisibleTabs: [BrowserTab] { visibleTabs.filter(\.isPinned) }
    var unpinnedVisibleTabs: [BrowserTab] { visibleTabs.filter { !$0.isPinned } }

    func tabs(inGroup groupID: UUID?) -> [BrowserTab] {
        tabs.filter { !$0.isPrivate && $0.groupID == groupID }
    }

    func adjacentTab(_ offset: Int) -> BrowserTab? {
        let list = visibleTabs
        guard let tab = activeTab, let index = list.firstIndex(of: tab), list.indices.contains(index + offset) else { return nil }
        return list[index + offset]
    }

    func close(_ tab: BrowserTab) {
        guard let index = tabs.firstIndex(of: tab) else { return }
        let siblingIndex = visibleTabs.firstIndex(of: tab) ?? 0
        let wasPrivate = tab.isPrivate
        tabs.remove(at: index)
        scheduleSessionSave()
        if let url = tab.url, !tab.isPrivate, url.scheme?.hasPrefix("http") == true {
            recentlyClosed.append(url)
            if recentlyClosed.count > 20 { recentlyClosed.removeFirst() }
        }
        extensions.controller.didCloseTab(tab, windowIsClosing: false)
        tab.stopInspecting()
        tab.webView.stopLoading()
        if activeTab === tab {
            activeTab = nil
            let remaining = visibleTabs
            if remaining.isEmpty { newTab() } else { select(remaining[min(siblingIndex, remaining.count - 1)]) }
        }
        if wasPrivate && !privateMode && !tabs.contains(where: { $0.isPrivate }) {
            cleanupPrivateDownloads()
        }
    }

    func nextContentRulesGeneration() -> Int {
        contentRulesGeneration &+= 1
        return contentRulesGeneration
    }

    var currentContentRulesGeneration: Int { contentRulesGeneration }

    func reopenClosedTab() {
        reopenClosedTab(at: recentlyClosed.count - 1)
    }

    func reopenClosedTab(at index: Int) {
        guard recentlyClosed.indices.contains(index) else { return }
        let url = recentlyClosed.remove(at: index)
        if privateMode { setPrivateMode(false) }
        newTab(url: url)
    }

    func goBack(in tab: BrowserTab) {
        if tab.webView.canGoBack {
            tab.webView.goBack()
        } else if tab.canReturnToOpener, let opener = tab.opener {
            select(opener)
            close(tab)
        }
    }

    func applySwipeSetting() {
        for tab in tabs { tab.webView.allowsBackForwardNavigationGestures = settings.swipeNavigation }
    }

    func closeAll() {
        let targets = unpinnedVisibleTabs
        let toClose = targets.isEmpty ? visibleTabs : targets
        for tab in toClose { close(tab) }
    }

    func closeOtherTabs(keeping tab: BrowserTab) {
        for other in visibleTabs where other !== tab && !other.isPinned {
            close(other)
        }
        select(tab)
    }

    func duplicate(_ tab: BrowserTab) {
        let copy = newTab(url: tab.url, activate: true, groupID: tab.groupID)
        if let idx = tabs.firstIndex(of: tab), let copyIdx = tabs.firstIndex(of: copy), copyIdx != idx + 1 {
            tabs.remove(at: copyIdx)
            tabs.insert(copy, at: min(idx + 1, tabs.count))
        }
        scheduleSessionSave()
    }

    func togglePin(_ tab: BrowserTab) {
        guard !tab.isPrivate else { return }
        tab.isPinned.toggle()
        scheduleSessionSave()
        showToast(tab.isPinned ? "Tab pinned" : "Tab unpinned")
    }

    @discardableResult
    func createTabGroup(name: String, symbol: String = "square.stack", moving tab: BrowserTab? = nil) -> TabGroup {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = TabGroup(name: clean.isEmpty ? "New Tab Group" : clean, symbol: symbol)
        tabGroups.append(group)
        saveTabGroups()
        if let tab, !tab.isPrivate {
            move(tab, toGroup: group.id)
        } else {
            selectTabGroup(group.id)
        }
        return group
    }

    func renameTabGroup(_ group: TabGroup, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let index = tabGroups.firstIndex(where: { $0.id == group.id }) else { return }
        tabGroups[index].name = clean
        saveTabGroups()
    }

    func deleteTabGroup(_ group: TabGroup) {
        let groupTabs = tabs(inGroup: group.id)
        tabGroups.removeAll { $0.id == group.id }
        saveTabGroups()
        if activeGroupID == group.id { activeGroupID = nil }
        for tab in groupTabs { close(tab) }
        if activeTab == nil || !visibleTabs.contains(where: { $0 === activeTab }) {
            if let existing = visibleTabs.last { select(existing) } else { newTab() }
        }
        scheduleSessionSave()
    }

    func selectTabGroup(_ id: UUID?) {
        if privateMode { setPrivateMode(false) }
        guard activeGroupID != id else { return }
        activeGroupID = id
        if let existing = visibleTabs.last { select(existing) } else { newTab(groupID: id) }
        scheduleSessionSave()
    }

    func move(_ tab: BrowserTab, toGroup groupID: UUID?) {
        guard !tab.isPrivate, tab.groupID != groupID else { return }
        let wasActive = activeTab === tab
        tab.groupID = groupID
        if wasActive, !privateMode, activeGroupID != groupID {
            let remaining = visibleTabs
            if let next = remaining.last { select(next) } else { newTab(groupID: activeGroupID) }
        }
        scheduleSessionSave()
        let label = tabGroups.first(where: { $0.id == groupID })?.name ?? "Tabs"
        showToast("Moved to \(label)")
    }

    func pruneExpiredTabs() {
        guard let interval = settings.autoCloseTabs.interval else { return }
        let cutoff = Date.now.addingTimeInterval(-interval)
        let expired = tabs.filter { !$0.isPrivate && !$0.isPinned && $0 !== activeTab && $0.lastAccessed < cutoff }
        for tab in expired { close(tab) }
    }

    private func loadTabGroups() {
        guard let data = try? Data(contentsOf: tabGroupsURL),
              let saved = try? JSONDecoder().decode([TabGroup].self, from: data) else { return }
        tabGroups = saved
    }

    private func saveTabGroups() {
        let snapshot = tabGroups
        let url = tabGroupsURL
        tabGroupsQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                safeWrite(data, to: url)
            }
        }
    }

    func setPrivateMode(_ enabled: Bool) {
        guard enabled != privateMode else { return }
        privateMode = enabled
        if enabled {
            if let existing = visibleTabs.last { select(existing) } else { newTab() }
        } else {
            if activeTab?.isPrivate == true { activeTab = nil }
            for tab in tabs where tab.isPrivate { close(tab) }
            privateConfiguration = nil
            trustedCertHosts.removeAll()
            elementRules.clearPrivate()
            suggestionCache.clearPrivate()
            cleanupPrivateDownloads()
            scheduleSessionSave()
            if let normal = visibleTabs.last { select(normal) } else { newTab() }
        }
    }

    func openInPrivateTab(_ url: URL) {
        privateMode = true
        newTab(url: url)
        showToast("Opened in Private Browsing")
    }

    func open(_ input: String) {
        guard let url = url(from: input) else { return }
        if let tab = activeTab { load(url, in: tab) } else { newTab(url: url) }
    }

    func load(_ url: URL, in tab: BrowserTab) {
        if ExtensionManager.isExtensionURL(url) {
            newTab(url: url)
            if tab.url == nil { close(tab) }
        } else if ExtensionManager.isExtensionURL(tab.url) {
            newTab(url: url)
        } else {
            tab.load(url)
        }
    }

    func handleIncoming(_ url: URL) {
        dismissSwitcherTrigger &+= 1
        if url.isFileURL, ["crx", "zip"].contains(url.pathExtension.lowercased()) {
            Task { await extensions.installPackage(at: url) }
        } else {
            newTab(url: url)
        }
    }

    func url(from input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let url = URL(string: text), let scheme = url.scheme?.lowercased(),
           ["http", "https", "file", "about", "webkit-extension", "safari-web-extension"].contains(scheme) {
            if scheme == "http" || scheme == "https" {
                guard let host = url.host(), !host.isEmpty else { return nil }
            }
            return url
        }
        if !text.contains(" ") {
            let hostCandidate = text.split(separator: "/", maxSplits: 1).first.map(String.init) ?? text
            let lower = hostCandidate.lowercased()
            if lower == "localhost" || lower.hasPrefix("localhost:"),
               let url = URL(string: "http://\(text)"), url.host()?.lowercased() == "localhost" {
                return url
            }
            if !text.hasPrefix("."), !text.hasSuffix("."), text.contains("."),
               let url = URL(string: "https://\(text)"), let host = url.host(), !host.isEmpty {
                let parts = host.split(separator: ".")
                let isIPv4 = parts.count == 4 && parts.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
                let hasValidTLD = (parts.last?.count ?? 0) >= 2 && (parts.last?.allSatisfy(\.isLetter) ?? false)
                if isIPv4 || hasValidTLD { return url }
            }
        }
        return settings.searchEngine.searchURL(text)
    }

    static func isChromeWebStore(_ url: URL?) -> Bool {
        guard let host = url?.host()?.lowercased() else { return false }
        return host == "chromewebstore.google.com" || host == "chrome.google.com"
    }

    func wantsDesktop(_ url: URL?) -> Bool {
        guard let host = url?.host()?.lowercased() else { return false }
        return Self.isChromeWebStore(url) || desktopHosts.contains(host)
    }

    func setDesktop(_ enabled: Bool, forHost host: String, reload tab: BrowserTab? = nil) {
        let key = host.lowercased()
        if enabled { desktopHosts.insert(key) } else { desktopHosts.remove(key) }
        PaneDefaults.store.set(Array(desktopHosts), forKey: PaneDefaults.Key.desktopHosts)
        tab?.webView.reload()
    }

    func wantsAutoReader(_ url: URL?) -> Bool {
        guard let host = url?.host()?.lowercased() else { return false }
        return readerModeHosts.contains(host)
    }

    func setAutoReader(_ enabled: Bool, forHost host: String) {
        let key = host.lowercased()
        if enabled { readerModeHosts.insert(key) } else { readerModeHosts.remove(key) }
        PaneDefaults.store.set(Array(readerModeHosts), forKey: PaneDefaults.Key.readerModeHosts)
    }

    func isNetShieldDisabled(for host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        return netShieldDisabledHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    func setNetShieldDisabled(_ disabled: Bool, forHost host: String, reload tab: BrowserTab? = nil) {
        let key = host.lowercased()
        if disabled {
            netShieldDisabledHosts.insert(key)
        } else {
            netShieldDisabledHosts = netShieldDisabledHosts.filter { !($0 == key || key.hasSuffix("." + $0)) }
        }
        PaneDefaults.store.set(Array(netShieldDisabledHosts), forKey: PaneDefaults.Key.netShieldDisabledHosts)
        Task {
            await applyContentRules()
            tab?.webView.reload()
        }
    }

    func isPopupsAllowed(for url: URL?) -> Bool {
        guard let host = url?.host()?.lowercased() else { return false }
        return popupsAllowedHosts.contains(host)
    }

    func setPopupsAllowed(_ allowed: Bool, forHost host: String) {
        let key = host.lowercased()
        if allowed { popupsAllowedHosts.insert(key) } else { popupsAllowedHosts.remove(key) }
        PaneDefaults.store.set(Array(popupsAllowedHosts), forKey: PaneDefaults.Key.popupsAllowedHosts)
    }

    func isJavaScriptDisabled(for url: URL?) -> Bool {
        guard let host = url?.host()?.lowercased() else { return false }
        return javaScriptDisabledHosts.contains(host)
    }

    func setJavaScriptDisabled(_ disabled: Bool, forHost host: String, reload tab: BrowserTab? = nil) {
        let key = host.lowercased()
        if disabled { javaScriptDisabledHosts.insert(key) } else { javaScriptDisabledHosts.remove(key) }
        PaneDefaults.store.set(Array(javaScriptDisabledHosts), forKey: PaneDefaults.Key.javaScriptDisabledHosts)
        tab?.webView.reload()
    }

    func trustCertificateHost(_ host: String) {
        trustedCertHosts.insert(host.lowercased())
    }

    func clearWebsiteData(forHost host: String, in customStore: WKWebsiteDataStore? = nil) async {
        let target = host.lowercased()
        let base = target.hasPrefix("www.") ? String(target.dropFirst(4)) : target
        let dataStore = customStore ?? ProfileStorage.websiteDataStore
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await dataStore.dataRecords(ofTypes: types)
        let matching = records.filter { record in
            let name = record.displayName.lowercased()
            return name == target || name == base || target.hasSuffix("." + name) || name.hasSuffix("." + base)
        }
        if !matching.isEmpty {
            await dataStore.removeData(ofTypes: types, for: matching)
        }
        showToast("Cleared data for \(base)")
    }

    func resetSiteSettings(forHost host: String, tab: BrowserTab? = nil) {
        let key = host.lowercased()
        desktopHosts.remove(key)
        readerModeHosts.remove(key)
        netShieldDisabledHosts = netShieldDisabledHosts.filter { !($0 == key || key.hasSuffix("." + $0)) }
        popupsAllowedHosts.remove(key)
        javaScriptDisabledHosts.remove(key)
        PaneDefaults.store.set(Array(desktopHosts), forKey: PaneDefaults.Key.desktopHosts)
        PaneDefaults.store.set(Array(readerModeHosts), forKey: PaneDefaults.Key.readerModeHosts)
        PaneDefaults.store.set(Array(netShieldDisabledHosts), forKey: PaneDefaults.Key.netShieldDisabledHosts)
        PaneDefaults.store.set(Array(popupsAllowedHosts), forKey: PaneDefaults.Key.popupsAllowedHosts)
        PaneDefaults.store.set(Array(javaScriptDisabledHosts), forKey: PaneDefaults.Key.javaScriptDisabledHosts)
        var table = pageZoomByHost
        table[key] = nil
        pageZoomByHost = table
        PaneDefaults.store.set(table, forKey: PaneDefaults.Key.pageZoom)
        tab?.webView.pageZoom = 1
        Task {
            await applyContentRules()
            tab?.webView.reload()
        }
    }

    func updateReaderAppearance() {
        for tab in tabs where tab.isReaderMode {
            tab.applyReaderAppearance()
        }
    }

    private static let zoomSteps: [CGFloat] = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.5, 2, 3]

    func pageZoom(for url: URL?) -> CGFloat {
        guard let host = url?.host()?.lowercased(),
              let value = pageZoomByHost[host] else { return 1 }
        return CGFloat(value)
    }

    func setZoom(_ value: CGFloat, for tab: BrowserTab) {
        guard let host = tab.url?.host()?.lowercased() else { return }
        let clamped = min(max(value, 0.5), 3.0)
        var table = pageZoomByHost
        if abs(clamped - 1) < 0.01 { table[host] = nil } else { table[host] = Double(clamped) }
        pageZoomByHost = table
        PaneDefaults.store.set(table, forKey: PaneDefaults.Key.pageZoom)
        tab.webView.pageZoom = clamped
    }

    func stepZoom(for tab: BrowserTab, direction: Int) {
        guard let host = tab.url?.host()?.lowercased() else { return }
        let current = pageZoom(for: tab.url)
        var next: CGFloat = 1
        if direction > 0 { next = Self.zoomSteps.first { $0 > current + 0.01 } ?? current }
        if direction < 0 { next = Self.zoomSteps.last { $0 < current - 0.01 } ?? current }
        var table = pageZoomByHost
        if abs(next - 1) < 0.01 { table[host] = nil } else { table[host] = Double(next) }
        pageZoomByHost = table
        PaneDefaults.store.set(table, forKey: PaneDefaults.Key.pageZoom)
        tab.webView.pageZoom = next
        showToast("\(Int((next * 100).rounded()))%")
    }

    func toggleDesktop(for tab: BrowserTab) {
        guard let host = tab.url?.host()?.lowercased() else { return }
        setDesktop(!desktopHosts.contains(host), forHost: host, reload: tab)
    }

    func addToReadingList(_ tab: BrowserTab) {
        guard let url = tab.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        let fallbackTitle = tab.displayTitle
        Task {
            let excerptScript = """
            const m = document.querySelector('meta[property="og:description"], meta[name="description"]');
            if (m && m.content) return m.content.trim().slice(0, 220);
            const p = document.querySelector('article p, main p, p');
            return p ? (p.innerText || '').trim().slice(0, 220) : '';
            """
            let excerpt = (try? await tab.webView.callAsyncJavaScript(excerptScript, contentWorld: .defaultClient) as? String) ?? ""
            readingList.add(url: url, title: fallbackTitle, excerpt: excerpt)
            showToast("Added to Reading List")
        }
    }

    func clearHistory(since date: Date, includeWebsiteData: Bool, announce: Bool = true) async {
        guard profileID == ProfileStorage.activeID else { return }
        history.clear(since: date)
        if date == .distantPast {
            recentlyClosed.removeAll()
            translationCache.removeAll()
            suggestionCache.clearAll()
        } else {
            suggestionCache.clear(since: date)
        }
        if includeWebsiteData {
            trustedCertHosts.removeAll()
            cleanupPrivateDownloads()
            if date == .distantPast {
                MediaDiskCache.clearAll(profileID: profileID)
                SiteInfoStore.shared.clearAll(profileID: profileID)
            }
            await ProfileStorage.websiteDataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: date)
        }
        if announce { showToast(includeWebsiteData ? "History and website data cleared" : "History cleared") }
    }

    private(set) var isResettingLibrary = false

    func shutdownForProfileSwitch() {
        startupTask?.cancel()
        startupTask = nil
        toastTask?.cancel()
        toastTask = nil
        sessionSaveTask?.cancel()
        sessionSaveTask = nil
        stopAllTracers()
        endClearOnExitBackgroundTask()
        history.flush()
        saveSession()
        bookmarks.lockAll()
        downloads.lockAll()
        downloads.shutdownForProfileSwitch()
        translationCache.flush()
        suggestionCache.flush()
        SiteInfoStore.shared.clearMemory()
        let currentTabs = tabs
        for tab in currentTabs {
            tab.stopInspecting()
            tab.webView.stopLoading()
            tab.webView.navigationDelegate = nil
            tab.webView.uiDelegate = nil
            let controller = tab.webView.configuration.userContentController
            controller.removeAllScriptMessageHandlers()
            controller.removeAllScriptMessageHandlers(from: .defaultClient)
            controller.removeAllScriptMessageHandlers(from: PageInspectorScript.world)
            controller.removeAllUserScripts()
            extensions.controller.didCloseTab(tab, windowIsClosing: true)
            tab.webView.removeFromSuperview()
        }
        tabs.removeAll()
        activeTab = nil
        standardConfiguration = nil
        privateConfiguration = nil
        extensions.controller.didCloseWindow(self)
        extensions.shutdown()
    }

    func resetEverything() async {
        isResettingLibrary = true
        defer { isResettingLibrary = false }
        startupTask?.cancel()
        startupTask = nil
        toastTask?.cancel()
        toastTask = nil
        sessionSaveTask?.cancel()
        sessionSaveTask = nil
        stopAllTracers()
        endClearOnExitBackgroundTask()
        for tab in tabs {
            tab.stopInspecting()
            tab.webView.stopLoading()
            tab.webView.navigationDelegate = nil
            tab.webView.uiDelegate = nil
            let controller = tab.webView.configuration.userContentController
            controller.removeAllScriptMessageHandlers()
            controller.removeAllScriptMessageHandlers(from: .defaultClient)
            controller.removeAllScriptMessageHandlers(from: PageInspectorScript.world)
            extensions.controller.didCloseTab(tab, windowIsClosing: true)
            tab.webView.removeFromSuperview()
        }
        tabs = []
        activeTab = nil
        recentlyClosed = []
        tabGroups = []
        activeGroupID = nil
        privateMode = false
        standardConfiguration = nil
        privateConfiguration = nil
        desktopHosts = []
        readerModeHosts = []
        netShieldDisabledHosts = []
        popupsAllowedHosts = []
        javaScriptDisabledHosts = []
        pageZoomByHost = [:]
        trustedCertHosts = []
        downloads.reset()
        history.reset()
        bookmarks.reset()
        readingList.reset()
        extensions.removeAll()
        settings.resetToDefaults()
        reader.reset()
        elementRules.reset()
        translationCache.removeAll()
        suggestionCache.clearAll()
        isLocked = false
        unlockAttemptedInSession = false
        await ProfileStorage.websiteDataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        URLCache.shared.removeAllCachedResponses()
        MediaDiskCache.clearAll(profileID: profileID)
        SiteInfoStore.shared.clearAll(profileID: profileID)
        await wipeSessionAndFiles()
        downloads.refresh()
        await applyContentRules()
        newTab()
        showToast("Pane was reset")
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .inactive:
            activeTab?.captureSnapshot()
        case .background:
            bookmarks.lockAll()
            downloads.lockAll()
            downloads.suspendCompressions()
            history.flush()
            translationCache.flush()
            suggestionCache.flush()
            saveSession()
            if settings.appLock {
                isLocked = true
                unlockAttemptedInSession = false
            }
            if settings.clearOnExit {
                stopAllTracers()
                if privateMode { setPrivateMode(false) }
                for tab in tabs where tab.isPrivate { close(tab) }
                let clearIDs = tabs
                for tab in clearIDs {
                    tab.stopInspecting()
                    tab.webView.stopLoading()
                    tab.webView.navigationDelegate = nil
                    tab.webView.uiDelegate = nil
                    extensions.controller.didCloseTab(tab, windowIsClosing: false)
                }
                tabs.removeAll()
                activeTab = nil
                recentlyClosed.removeAll()
                newTab()
                endClearOnExitBackgroundTask()
                clearOnExitBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Pane clear on exit") { [weak self] in
                    Task { @MainActor in
                        self?.endClearOnExitBackgroundTask()
                    }
                }
                Task { [weak self] in
                    guard let self else { return }
                    await clearHistory(since: .distantPast, includeWebsiteData: true, announce: false)
                    endClearOnExitBackgroundTask()
                }
            }
        case .active:
            pruneExpiredTabs()
            Task { await refreshNetShieldIfNeeded() }
            downloads.resumeInterrupted()
            downloads.resumeCompressions()
            if isLocked && !unlockAttemptedInSession { Task { await unlock() } }
        default:
            break
        }
    }

    private func cleanupPrivateDownloads() {
        try? FileManager.default.removeItem(at: Paths.privateEphemeralDownloads)
        downloads.refresh()
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        toast = message
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            toast = nil
        }
    }

    func saveMedia(_ url: URL, to destination: SaveDestination, from tab: BrowserTab) {
        saveMedia(url, to: destination, in: tab.webView, export: settings.videoExport)
    }

    func saveMedia(_ url: URL, to destination: SaveDestination, from tab: BrowserTab, export: VideoExport) {
        saveMedia(url, to: destination, in: tab.webView, export: export)
    }

    func saveMedia(_ url: URL, to destination: SaveDestination, in webView: WKWebView, export: VideoExport? = nil) {
        let export = export ?? settings.videoExport
        let isPrivate = !webView.configuration.websiteDataStore.isPersistent
        switch destination {
        case .downloads:
            let targetDir = isPrivate ? Paths.privateEphemeralDownloads : Paths.downloads
            let started = downloads.start(url, in: webView, into: targetDir, export: export) { [weak self] file in
                self?.showToast("Saved \(file.lastPathComponent)")
            }
            if started { showToast("Downloading…") }
        case .photos:
            let started = downloads.start(url, in: webView, into: Paths.staging, visible: false, export: export) { [weak self] file in
                Task {
                    do {
                        try await PhotoSaver.save(file)
                        self?.showToast("Saved to Photos")
                    } catch {
                        self?.showToast(error.localizedDescription)
                    }
                    try? FileManager.default.removeItem(at: file)
                }
            }
            if started { showToast("Saving to Photos…") }
        }
    }

    func shareMedia(_ url: URL, from tab: BrowserTab) {
        downloads.start(url, in: tab.webView, into: Paths.staging, visible: false) { file in
            Share.present([file])
        }
    }
}

extension BrowserStore: WKWebExtensionWindow {
    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] { visibleTabs }
    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? { activeTab }
    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType { .normal }
    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState { .fullscreen }
    func isPrivate(for context: WKWebExtensionContext) -> Bool { privateMode }
    func screenFrame(for context: WKWebExtensionContext) -> CGRect { activeTab?.webView.window?.screen.bounds ?? .zero }
    func frame(for context: WKWebExtensionContext) -> CGRect { activeTab?.webView.window?.bounds ?? .zero }
    func focus(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) { completionHandler(nil) }
}

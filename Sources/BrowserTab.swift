import Combine
import Observation
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

final class TouchLocationRecognizer: UIGestureRecognizer {
    var onBegan: ((CGPoint) -> Void)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if touches.count == 1, let touch = touches.first, let view { onBegan?(touch.location(in: view)) }
        state = .failed
    }
}

struct PageLoadError: Equatable {
    let title: String
    let message: String
    let failingURL: URL?
    let isCertificateError: Bool
    let isOffline: Bool
    let date = Date.now

    var host: String? { failingURL?.host() }
}

@Observable
final class BrowserTab: NSObject, Identifiable {
    let id = UUID()
    var pageChat = PageChat()
    var canAsk: Bool { url?.scheme == "https" || url?.scheme == "http" }
    var translationPage: UUID?
    var showOriginal = false
    var hasTranslation = false
    var isReaderMode = false
    var isPinned = false
    var groupID: UUID?
    var lastAccessed = Date.now
    var isMuted = false
    var loadError: PageLoadError?
    @ObservationIgnored private let configuration: WKWebViewConfiguration
    @ObservationIgnored private(set) var loadedWebView: WKWebView?
    var webView: WKWebView {
        if let loadedWebView { return loadedWebView }
        let screen = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.bounds ?? CGRect(x: 0, y: 0, width: 402, height: 874)
        store?.configurePageInspector(configuration.userContentController)
        let view = WKWebView(frame: screen, configuration: configuration)
        // Initial KVO callbacks read webView synchronously.
        loadedWebView = view
        configure(view)
        return view
    }
    @ObservationIgnored weak var store: BrowserStore?
    @ObservationIgnored weak var opener: BrowserTab?
    @ObservationIgnored private var mainFrameMethod = "GET"
    var title = ""
    var url: URL? {
        didSet {
            guard oldValue != url else { return }
            if !hasCommittedPage || oldValue?.host() != url?.host() {
                pageChat = PageChat()
            }
            previewID = UUID()
            snapshotTask?.cancel()
            startPageSnapshot = nil
            if url == nil { snapshot = nil }
            if oldValue != nil, !isPrivate { store?.scheduleSessionSave() }
        }
    }
    @ObservationIgnored private var securityScopedURL: URL?
    @ObservationIgnored private var touchSnapshotToken = 0
    @ObservationIgnored private var touchSnapshotTask: Task<Void, Never>?
    @ObservationIgnored var previewID = UUID()
    @ObservationIgnored private var captureNumber = 0
    @ObservationIgnored private var acceptedCapture = 0
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored var hasAppliedElementRules = false
    @ObservationIgnored private var cachedInteractionState: Data?
    @ObservationIgnored private var interactionStateDirty = false
    @ObservationIgnored private var isHibernating = false
    private(set) var hasCommittedPage = false
    var progress: Double = 0
    var isLoading = false
    var canGoBack = false
    var canGoForward = false
    var snapshot: UIImage?
    var startPageSnapshot: UIImage?
    var inspector: PageInspector?
    @ObservationIgnored private var observations: [AnyCancellable] = []
    @ObservationIgnored var lastTouch: [String: Any]?
    @ObservationIgnored var lastTouchIsMainFrame = true
    @ObservationIgnored var mainViewportWidth: Double?
    @ObservationIgnored private var menuLocation = CGPoint.zero
    @ObservationIgnored private var menuPreviewRect: CGRect?
    @ObservationIgnored private var touchSnapshot: UIImage?
    @ObservationIgnored private var touchSnapshotRect: CGRect?
    @ObservationIgnored private var touchPoint = CGPoint.zero
    @ObservationIgnored private var touchRect: CGRect?
    @ObservationIgnored private var menuSnapshot: UIImage?
    @ObservationIgnored private var previewView: UIImageView?
    @ObservationIgnored private var previewAnchor: UIView?

    init(store: BrowserStore, configuration: WKWebViewConfiguration) {
        self.store = store
        self.configuration = configuration
        super.init()
    }

    private func configure(_ webView: WKWebView) {
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = store?.settings.swipeNavigation ?? true
        #if DEBUG
        webView.isInspectable = true
        #endif
        webView.isFindInteractionEnabled = true
        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(pullToRefresh(_:)), for: .valueChanged)
        webView.scrollView.refreshControl = refresh
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.keyboardDismissMode = .interactive
        webView.addInteraction(UIContextMenuInteraction(delegate: self))
        let locator = TouchLocationRecognizer()
        locator.cancelsTouchesInView = false
        locator.delaysTouchesBegan = false
        locator.delaysTouchesEnded = false
        locator.onBegan = { [weak self] point in
            self?.touchPoint = point
            self?.touchRect = nil
            self?.lastTouch = nil
            self?.touchSnapshot = nil
            self?.touchSnapshotRect = nil
            self?.cancelPendingTouchSnapshot()
        }
        webView.addGestureRecognizer(locator)
        let changes: [(AnyPublisher<Void, Never>, WKWebExtension.TabChangedProperties)] = [
            (webView.publisher(for: \.title).map { _ in }.eraseToAnyPublisher(), .title),
            (webView.publisher(for: \.url).map { _ in }.eraseToAnyPublisher(), .URL),
            (webView.publisher(for: \.isLoading).map { _ in }.eraseToAnyPublisher(), .loading),
            (webView.publisher(for: \.estimatedProgress).map { _ in }.eraseToAnyPublisher(), []),
            (webView.publisher(for: \.canGoBack).map { _ in }.eraseToAnyPublisher(), []),
            (webView.publisher(for: \.canGoForward).map { _ in }.eraseToAnyPublisher(), []),
        ]
        observations = changes.map { publisher, property in
            publisher.sink { [weak self] in self?.sync(property) }
        }
    }

    var canReturnToOpener: Bool {
        guard !canGoBack, let opener, let store else { return false }
        return store.tabs.contains(opener)
    }

    var isPrivate: Bool { !configuration.websiteDataStore.isPersistent }

    @ObservationIgnored var pendingState: Data?
    private(set) var needsRestore = false
    @ObservationIgnored private var restoreWatchdogTask: Task<Void, Never>?

    func prepareRestore(url: URL, title: String, state: Data?) {
        restoreWatchdogTask?.cancel()
        restoreWatchdogTask = nil
        self.url = url
        self.title = title
        pendingState = state
        cachedInteractionState = state
        interactionStateDirty = false
        needsRestore = true
    }

    func restoreIfNeeded() {
        guard needsRestore else { return }
        let state = pendingState
        pendingState = nil
        interactionStateDirty = false
        let view = webView
        if let state {
            view.interactionState = state
            if view.url == nil, let url {
                needsRestore = false
                load(url)
                return
            }
            needsRestore = false
            scheduleRestoreWatchdog(for: view)
        } else if let url {
            needsRestore = false
            load(url)
        } else {
            needsRestore = false
        }
    }

    private func scheduleRestoreWatchdog(for view: WKWebView) {
        restoreWatchdogTask?.cancel()
        restoreWatchdogTask = Task { [weak self, weak view] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, let view,
                  self.loadedWebView === view,
                  !self.needsRestore,
                  !self.hasCommittedPage,
                  self.loadError == nil,
                  !view.isLoading else { return }
            if view.url != nil {
                view.reload()
            } else if let url = self.url {
                self.load(url)
            }
        }
    }

    func ensureLoadedAfterForeground() {
        guard !needsRestore, let url, loadError == nil,
              let view = loadedWebView, !hasCommittedPage, !view.isLoading else { return }
        if view.url != nil {
            view.reload()
        } else {
            load(url)
        }
    }

    func markInteractionStateDirty() {
        if loadedWebView != nil {
            interactionStateDirty = true
        }
    }

    var sessionState: Data? {
        if needsRestore { return pendingState }
        guard let view = loadedWebView else { return cachedInteractionState }
        guard hasCommittedPage || view.url != nil else { return cachedInteractionState }
        if !interactionStateDirty, let cachedInteractionState { return cachedInteractionState }
        let state = view.interactionState as? Data
        cachedInteractionState = state
        interactionStateDirty = false
        return state
    }

    func hibernateIfEligible() async {
        guard !isHibernating,
              let view = loadedWebView,
              let url,
              !ExtensionManager.isExtensionURL(url),
              inspector == nil,
              view.cameraCaptureState == .none,
              view.microphoneCaptureState == .none,
              store?.activeTab !== self,
              store?.downloads.hasActiveWebKitDownload(for: view) != true else { return }
        isHibernating = true
        defer { isHibernating = false }
        let playbackState: WKMediaPlaybackState = await withCheckedContinuation { continuation in
            view.requestMediaPlaybackState { state in
                continuation.resume(returning: state)
            }
        }
        guard playbackState != .playing,
              loadedWebView === view,
              store?.activeTab !== self,
              inspector == nil,
              view.cameraCaptureState == .none,
              view.microphoneCaptureState == .none,
              store?.downloads.hasActiveWebKitDownload(for: view) != true else { return }
        let state = (view.interactionState as? Data) ?? cachedInteractionState
        pendingState = state
        cachedInteractionState = state
        interactionStateDirty = false
        needsRestore = true
        hasCommittedPage = false
        hasAppliedElementRules = false
        isLoading = false
        progress = 0
        snapshotTask?.cancel()
        snapshotTask = nil
        restoreWatchdogTask?.cancel()
        restoreWatchdogTask = nil
        cancelPendingTouchSnapshot()
        lastTouch = nil
        touchRect = nil
        menuSnapshot = nil
        if !isPrivate { snapshot = nil }
        startPageSnapshot = nil
        observations.removeAll()
        view.stopLoading()
        view.pauseAllMediaPlayback(completionHandler: nil)
        view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.removeFromSuperview()
        loadedWebView = nil
    }

    func releaseVolatileMemory(dropSnapshot: Bool) {
        cancelPendingTouchSnapshot()
        lastTouch = nil
        touchRect = nil
        menuSnapshot = nil
        startPageSnapshot = nil
        if dropSnapshot { snapshot = nil }
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        return url?.host() ?? "New Tab"
    }

    deinit {
        if let scoped = securityScopedURL {
            scoped.stopAccessingSecurityScopedResource()
        }
    }

    func load(_ url: URL) {
        load(URLRequest(url: url))
    }

    func load(_ request: URLRequest) {
        guard let url = request.url else { return }
        restoreWatchdogTask?.cancel()
        restoreWatchdogTask = nil
        needsRestore = false
        pendingState = nil
        if let prev = securityScopedURL, prev != url {
            prev.stopAccessingSecurityScopedResource()
            securityScopedURL = nil
        }
        loadError = nil
        isReaderMode = false
        self.url = url
        if url.isFileURL {
            if securityScopedURL != url, url.startAccessingSecurityScopedResource() {
                securityScopedURL = url
            }
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            webView.load(request)
        }
    }

    func retryLoad() {
        let target = loadError?.failingURL ?? url
        loadError = nil
        if let target {
            load(target)
        } else {
            webView.reload()
        }
    }

    func continuePastCertificateError() {
        guard let target = loadError?.failingURL, let host = target.host() else { return }
        store?.trustCertificateHost(host)
        load(target)
    }

    func toggleMute() {
        isMuted.toggle()
        let muted = isMuted
        store?.showToast(muted ? "Tab muted" : "Tab unmuted")
        if setPageMuted(muted) { return }
        let js = """
        document.querySelectorAll('video, audio').forEach(el => {
            if (muted) {
                if (!el.muted) { el.dataset.paneMuted = '1'; el.muted = true; }
            } else if (el.dataset.paneMuted === '1') {
                delete el.dataset.paneMuted;
                el.muted = false;
            }
        });
        """
        webView.callAsyncJavaScript(js, arguments: ["muted": muted], in: nil, in: .defaultClient) { _ in }
    }

    /// Mutes the whole page, including frames and media added later. WebKit has no public call for
    /// this, so callers fall back to muting the elements on the page when it's missing.
    private func setPageMuted(_ muted: Bool) -> Bool {
        let selector = NSSelectorFromString("_setPageMuted:")
        guard webView.responds(to: selector), let method = webView.method(for: selector) else { return false }
        typealias SetMuted = @convention(c) (NSObject, Selector, UInt) -> Void
        unsafeBitCast(method, to: SetMuted.self)(webView, selector, muted ? 1 : 0)
        return true
    }

    func printPage() {
        let controller = UIPrintInteractionController.shared
        let info = UIPrintInfo(dictionary: nil)
        info.jobName = displayTitle
        info.outputType = .general
        controller.printInfo = info
        controller.printFormatter = webView.viewPrintFormatter()
        controller.present(animated: true)
    }

    func exportPDF(saveToDownloads: Bool) {
        let name = displayTitle
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let filename = (name.isEmpty ? "Page" : String(name.prefix(64))) + ".pdf"
        store?.showToast("Creating PDF…")
        let dir = saveToDownloads ? (isPrivate ? Paths.privateEphemeralDownloads : Paths.downloads) : Paths.staging
        Task {
            do {
                let data = try await webView.pdf()
                let target: URL = try await Task.detached(priority: .userInitiated) {
                    let destination = Paths.unique(in: dir, name: filename)
                    try data.write(to: destination, options: [.atomic, .completeFileProtectionUnlessOpen])
                    return destination
                }.value
                if saveToDownloads {
                    store?.downloads.refresh()
                    store?.showToast("Saved \(target.lastPathComponent)")
                } else {
                    Share.present([target])
                }
            } catch {
                store?.showToast("Couldn’t create PDF")
            }
        }
    }

    func findOnPage(initialText: String? = nil) {
        guard url != nil, loadError == nil, let interaction = webView.findInteraction else { return }
        if let initialText, !initialText.isEmpty {
            interaction.searchText = initialText
        }
        interaction.presentFindNavigator(showingReplace: false)
    }

    func scheduleSnapshot() {
        snapshotTask?.cancel()
        let id = previewID
        snapshotTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, self.previewID == id, self.hasCommittedPage else { return }
            self.captureSnapshot()
        }
    }

    func captureSnapshot() {
        snapshotTask?.cancel()
        guard hasCommittedPage, let url, let webView = loadedWebView, webView.url == url, webView.window != nil,
              !webView.bounds.isEmpty else { return }
        captureNumber += 1
        let number = captureNumber
        let id = previewID
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: min(webView.bounds.width, 400 / webView.traitCollection.displayScale))
        config.afterScreenUpdates = false
        webView.takeSnapshot(with: config) { [weak self] image, _ in
            guard let self, let image, self.previewID == id, self.acceptedCapture < number,
                  let store = self.store, store.tabs.contains(self) else { return }
            self.acceptedCapture = number
            self.snapshot = image
            TabPreviewCache.set(image, for: id)
            if !self.isPrivate, !ExtensionManager.isExtensionURL(url), !store.settings.clearOnExit {
                store.savePreview(image, id: id)
            }
        }
    }

    func toggleReaderMode() {
        if isReaderMode {
            exitReaderMode()
        } else {
            enterReaderMode()
        }
    }

    func enterReaderMode() {
        guard url != nil, loadError == nil else {
            store?.showToast("Reader isn’t available on this page")
            return
        }
        let payload = store?.reader.stylePayload ?? [
            "theme": ReaderTheme.auto.rawValue,
            "font": ReaderFont.serif.cssFamily,
            "scale": 1.0,
        ]
        webView.callAsyncJavaScript(
            "return \(ReaderScripts.enter)",
            arguments: ["opts": payload],
            in: nil,
            in: .defaultClient
        ) { [weak self] result in
            guard let self else { return }
            if case .success(let value) = result, value as? Bool == true {
                self.isReaderMode = true
            } else {
                self.store?.showToast("Reader isn’t available on this page")
            }
        }
    }

    func exitReaderMode() {
        webView.callAsyncJavaScript(
            ReaderScripts.exit,
            arguments: [:],
            in: nil,
            in: .defaultClient
        ) { [weak self] _ in
            self?.isReaderMode = false
        }
    }

    func applyReaderAppearance() {
        guard isReaderMode, let payload = store?.reader.stylePayload else { return }
        webView.callAsyncJavaScript(
            ReaderScripts.update,
            arguments: ["opts": payload],
            in: nil,
            in: .defaultClient
        ) { _ in }
    }

    private func sync(_ changed: WKWebExtension.TabChangedProperties) {
        guard let webView = loadedWebView else { return }
        let nextTitle = webView.title ?? ""
        if !needsRestore, (!nextTitle.isEmpty || hasCommittedPage), title != nextTitle { title = nextTitle }
        if let current = webView.url, url != current { url = current }
        if isLoading != webView.isLoading { isLoading = webView.isLoading }
        if !webView.isLoading { webView.scrollView.refreshControl?.endRefreshing() }
        let nextProgress = webView.estimatedProgress
        if nextProgress == 0 || nextProgress >= 1 || abs(progress - nextProgress) >= 0.01 {
            if progress != nextProgress { progress = nextProgress }
        }
        if canGoBack != webView.canGoBack { canGoBack = webView.canGoBack }
        if canGoForward != webView.canGoForward { canGoForward = webView.canGoForward }
        if changed.contains(.title), !isPrivate, let url = webView.url { store?.history.updateTitle(for: url, title: title) }
        if !changed.isEmpty { store?.extensions.controller.didChangeTabProperties(changed, for: self) }
    }
}

final class TouchRelay: NSObject, WKScriptMessageHandler {
    weak var store: BrowserStore?

    init(store: BrowserStore) {
        self.store = store
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let tab = store?.tabs.first(where: { $0.loadedWebView === message.webView }) else { return }
        if let dict = message.body as? [String: Any], dict["cancelSnapshot"] as? Bool == true {
            tab.cancelPendingTouchSnapshot()
            return
        }
        let body = message.body as? [String: Any]
        tab.lastTouchIsMainFrame = message.frameInfo.isMainFrame
        if message.frameInfo.isMainFrame, let vw = body?["vw"] as? Double, vw > 0 {
            tab.mainViewportWidth = vw
        }
        tab.lastTouch = body
        tab.scheduleTouchSnapshot()
    }
}

extension BrowserTab: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        let scroll = webView.scrollView
        guard inspector == nil, !scroll.isDragging, !scroll.isDecelerating, let store, let target = lastTouch,
              let menu = store.menu(for: target, link: nil, in: self) else { return nil }
        menuLocation = location
        let rect = touchRect ?? Self.previewRect(from: target, touchPoint: touchPoint, in: webView, isMainFrame: lastTouchIsMainFrame, mainViewportWidth: mainViewportWidth)
        menuPreviewRect = rect
        menuSnapshot = rect != nil && rect == touchSnapshotRect ? touchSnapshot : nil
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        guard let animator else {
            previewView?.removeFromSuperview()
            previewView = nil
            previewAnchor?.removeFromSuperview()
            previewAnchor = nil
            menuSnapshot = nil
            touchSnapshot = nil
            touchSnapshotRect = nil
            return
        }
        animator.addCompletion { [weak self] in
            self?.previewView?.removeFromSuperview()
            self?.previewView = nil
            self?.previewAnchor?.removeFromSuperview()
            self?.previewAnchor = nil
            self?.menuSnapshot = nil
            self?.touchSnapshot = nil
            self?.touchSnapshotRect = nil
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        targetedPreview()
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        targetedPreview()
    }

    private func targetedPreview() -> UITargetedPreview {
        if let image = menuSnapshot, let rect = menuPreviewRect {
            let view = previewView ?? UIImageView()
            view.image = image
            view.contentMode = .scaleToFill
            view.frame = rect
            view.clipsToBounds = true
            view.layer.cornerRadius = 12
            view.layer.cornerCurve = .continuous
            if view.superview == nil { webView.addSubview(view) }
            previewView = view
            return UITargetedPreview(view: view)
        }
        let rect = menuPreviewRect ?? CGRect(x: menuLocation.x - 22, y: menuLocation.y - 22, width: 44, height: 44)
        let anchor = previewAnchor ?? UIView()
        anchor.backgroundColor = .clear
        anchor.isUserInteractionEnabled = false
        anchor.frame = rect
        if anchor.superview == nil { webView.addSubview(anchor) }
        previewAnchor = anchor
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.visiblePath = UIBezierPath(roundedRect: CGRect(origin: .zero, size: rect.size), cornerRadius: 12)
        return UITargetedPreview(view: anchor, parameters: parameters)
    }

    func cancelPendingTouchSnapshot() {
        touchSnapshotToken &+= 1
        touchSnapshotTask?.cancel()
        touchSnapshotTask = nil
        touchSnapshot = nil
        touchSnapshotRect = nil
    }

    func scheduleTouchSnapshot() {
        touchSnapshotToken &+= 1
        let token = touchSnapshotToken
        touchSnapshotTask?.cancel()
        touchSnapshotTask = nil
        touchSnapshot = nil
        touchSnapshotRect = nil
        guard let webView = loadedWebView,
              let target = lastTouch,
              let rect = Self.previewRect(from: target, touchPoint: touchPoint, in: webView, isMainFrame: lastTouchIsMainFrame, mainViewportWidth: mainViewportWidth),
              rect.width > 1, rect.height > 1 else { return }
        touchRect = rect
        // JS already defers touch reporting by 120ms; wait briefly before snapshotting for long-press previews.
        touchSnapshotTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, let self, self.touchSnapshotToken == token, let webView = self.loadedWebView else { return }
            let scroll = webView.scrollView
            guard !scroll.isDragging, !scroll.isDecelerating else { return }
            let config = WKSnapshotConfiguration()
            config.rect = rect
            config.snapshotWidth = NSNumber(value: Double(rect.width))
            webView.takeSnapshot(with: config) { [weak self] image, _ in
                guard let self, self.touchSnapshotToken == token else { return }
                self.touchSnapshot = image
                self.touchSnapshotRect = rect
            }
        }
    }

    private static func previewRect(from target: [String: Any], touchPoint: CGPoint, in webView: WKWebView, isMainFrame: Bool, mainViewportWidth: Double?) -> CGRect? {
        guard let rect = target["rect"] as? [Double], rect.count == 4,
              let tx = target["tx"] as? Double, let ty = target["ty"] as? Double else { return nil }
        let scale: Double
        if isMainFrame, let width = target["vw"] as? Double, width > 0 {
            scale = Double(webView.bounds.width) / width
        } else if let mainVW = mainViewportWidth, mainVW > 0 {
            scale = Double(webView.bounds.width) / mainVW
        } else {
            scale = Double(webView.scrollView.zoomScale)
        }
        let dx = touchPoint.x - tx * scale
        let dy = touchPoint.y - ty * scale
        let full = CGRect(x: rect[0] * scale + dx, y: rect[1] * scale + dy, width: rect[2] * scale, height: rect[3] * scale)
        let visible = full.intersection(webView.bounds)
        return visible.isNull || visible.isEmpty ? nil : visible
    }

    @objc func pullToRefresh(_ control: UIRefreshControl) {
        if webView.url == nil { control.endRefreshing(); return }
        webView.reload()
    }

}

private nonisolated final class OneShotCallback<Value>: @unchecked Sendable {
    private final class RunBox: @unchecked Sendable {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
    }

    private let lock = NSLock()
    private var handler: ((Value) -> Void)?
    private let fallback: Value

    init(fallback: Value, _ handler: @escaping (Value) -> Void) {
        self.fallback = fallback
        self.handler = handler
    }

    func invoke(_ value: Value) {
        let fn: ((Value) -> Void)? = lock.withLock {
            let current = handler
            handler = nil
            return current
        }
        guard let fn else { return }
        if Thread.isMainThread {
            fn(value)
        } else {
            let box = RunBox { fn(value) }
            DispatchQueue.main.async { box.run() }
        }
    }

    deinit {
        let fn: ((Value) -> Void)? = lock.withLock {
            let current = handler
            handler = nil
            return current
        }
        guard let fn else { return }
        let fallbackValue = fallback
        if Thread.isMainThread {
            fn(fallbackValue)
        } else {
            let box = RunBox { fn(fallbackValue) }
            DispatchQueue.main.async { box.run() }
        }
    }
}

extension BrowserTab: WKNavigationDelegate {
    private static let webSchemes: Set<String> = ["http", "https", "about", "blob", "data", "file", "javascript", "webkit-extension", "safari-web-extension"]
    private static let directSystemSchemes: Set<String> = ["mailto", "tel", "sms", "facetime", "facetime-audio", "maps", "calshow"]

    private func presentableTopController() -> UIViewController? {
        guard store?.isLocked != true,
              let top = UIApplication.shared.topViewController,
              top.presentedViewController == nil,
              !top.isBeingPresented,
              !top.isBeingDismissed else { return nil }
        return top
    }

    private func handleExternalURL(_ url: URL, userInitiated: Bool) {
        guard userInitiated,
              let scheme = url.scheme?.lowercased(),
              !Self.webSchemes.contains(scheme) else { return }
        if Self.directSystemSchemes.contains(scheme) {
            UIApplication.shared.open(url)
            return
        }
        guard let top = presentableTopController() else { return }
        let appLabel = scheme == "itms-apps" || scheme == "itms-appss" ? "the App Store" : "another app"
        let alert = UIAlertController(
            title: "Open in \(appLabel)?",
            message: url.absoluteString.prefix(120).description,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Open", style: .default) { _ in
            UIApplication.shared.open(url) { opened in
                if !opened {
                    Task { @MainActor in self.store?.showToast("No app available to open this link") }
                }
            }
        })
        top.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences, decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        guard let url = navigationAction.request.url else { return decisionHandler(.allow, preferences) }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let method = navigationAction.request.httpMethod ?? "GET"
        if isMainFrame { mainFrameMethod = method }
        if navigationAction.shouldPerformDownload {
            if method == "GET", ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let store {
                let downloadDir = isPrivate ? Paths.privateEphemeralDownloads : Paths.downloads
                if store.downloads.start(url, in: webView, into: downloadDir, export: store.settings.videoExport) {
                    store.showToast("Downloading…")
                }
                return decisionHandler(.cancel, preferences)
            }
            return decisionHandler(.download, preferences)
        }
        if let scheme = url.scheme?.lowercased(), !Self.webSchemes.contains(scheme) {
            let userInitiated = navigationAction.navigationType == .linkActivated || navigationAction.navigationType == .formSubmitted
            handleExternalURL(url, userInitiated: userInitiated)
            return decisionHandler(.cancel, preferences)
        }
        let isHistoryStep = navigationAction.navigationType == .backForward
        if let scheme = url.scheme?.lowercased(), ["file", "data"].contains(scheme) {
            let allowedLocalFile = scheme == "file"
                && (url.standardizedFileURL == self.url?.standardizedFileURL
                    || (url.fragment != nil && url.standardizedFileURL.path == webView.url?.standardizedFileURL.path))
            let allowedSubframeData = scheme == "data" && !isMainFrame
            if !allowedLocalFile && !allowedSubframeData {
                return decisionHandler(.cancel, preferences)
            }
        }
        if let store, isMainFrame {
            store.settings.apply(to: preferences)
            if store.isJavaScriptDisabled(for: url) {
                preferences.allowsContentJavaScript = false
            }
            preferences.preferredContentMode = store.wantsDesktop(url) ? .desktop : .recommended
            let agent = BrowserStore.isChromeWebStore(url) ? BrowserStore.desktopChromeUserAgent : nil
            let currentAgent = webView.customUserAgent.flatMap { $0.isEmpty ? nil : $0 }
            if currentAgent != agent {
                webView.customUserAgent = agent
                if !isHistoryStep && method == "GET" {
                    decisionHandler(.cancel, preferences)
                    webView.load(navigationAction.request)
                    return
                }
            }
        } else if let store {
            store.settings.apply(to: preferences)
            if store.isJavaScriptDisabled(for: webView.url ?? url) || store.isJavaScriptDisabled(for: url) {
                preferences.allowsContentJavaScript = false
            }
        }
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let disposition = (navigationResponse.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        guard disposition.hasPrefix("attachment") || !navigationResponse.canShowMIMEType else { return decisionHandler(.allow) }
        // Let WKWebView convert the already-open response into a WKDownload so single-use/signed URLs are not re-fetched.
        decisionHandler(.download)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        let dir = isPrivate ? Paths.privateEphemeralDownloads : Paths.downloads
        store?.downloads.track(download, into: dir, export: store?.settings.videoExport ?? .smaller)
        store?.showToast("Downloading…")
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        let dir = isPrivate ? Paths.privateEphemeralDownloads : Paths.downloads
        store?.downloads.track(download, into: dir, export: store?.settings.videoExport ?? .smaller)
        store?.showToast("Downloading…")
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        snapshotTask?.cancel()
        cancelPendingTouchSnapshot()
        loadError = nil
        lastTouch = nil
        touchRect = nil
        touchSnapshot = nil
        touchSnapshotRect = nil
        stopInspecting()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        restoreWatchdogTask?.cancel()
        restoreWatchdogTask = nil
        hasCommittedPage = true
        hasAppliedElementRules = false
        interactionStateDirty = true
        loadError = nil
        snapshot = nil
        startPageSnapshot = nil
        cancelPendingTouchSnapshot()
        lastTouch = nil
        touchRect = nil
        isReaderMode = false
        pageChat = PageChat()
        let scheme = webView.url?.scheme?.lowercased()
        translationPage = (scheme == "http" || scheme == "https") ? UUID() : nil
        showOriginal = false
        hasTranslation = false
        stopInspecting()
        applyElementRules()
        guard let store else { return }
        let zoom = store.pageZoom(for: webView.url)
        if abs(webView.pageZoom - zoom) > 0.01 { webView.pageZoom = zoom }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadError = nil
        interactionStateDirty = true
        applyElementRules()
        if isMuted, !setPageMuted(true) {
            webView.callAsyncJavaScript("document.querySelectorAll('video, audio').forEach(el => { el.muted = true; });", arguments: [:], in: nil, in: .defaultClient) { _ in }
        }
        if let store, store.wantsAutoReader(webView.url), !isReaderMode {
            enterReaderMode()
        }
        scheduleSnapshot()
        store?.scheduleSessionSave()
        guard let store, store.settings.saveHistory, !isPrivate, let url = webView.url else { return }
        store.history.record(url, title: webView.title ?? "")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        sync(.loading)
        recordLoadError(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        sync(.loading)
        if !hasCommittedPage {
            recordLoadError(error)
        }
    }

    private func recordLoadError(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && (nsError.code == 102 || nsError.code == 204) { return }
        let failingURL = (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? url
        let certCodes: Set<Int> = [
            NSURLErrorServerCertificateHasBadDate,
            NSURLErrorServerCertificateUntrusted,
            NSURLErrorServerCertificateHasUnknownRoot,
            NSURLErrorServerCertificateNotYetValid,
            NSURLErrorSecureConnectionFailed,
        ]
        let isCert = nsError.domain == NSURLErrorDomain && certCodes.contains(nsError.code)
        let isOffline = nsError.domain == NSURLErrorDomain && [NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed].contains(nsError.code)
        let title: String
        let message: String
        if isOffline {
            title = "You’re Offline"
            message = "Your \(UIDevice.current.model) isn’t connected to the internet. This page will load when you’re back online."
        } else if isCert {
            title = "This Connection Is Not Private"
            message = "The security certificate for \(failingURL?.host() ?? "this website") isn’t trusted."
        } else if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCannotFindHost {
            title = "Server Not Found"
            message = "Pane can’t find the server for \(failingURL?.host() ?? "this address")."
        } else if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut {
            title = "Page Timed Out"
            message = "\(failingURL?.host() ?? "The server") took too long to respond."
        } else {
            title = "Pane Can’t Open the Page"
            message = nsError.localizedDescription
        }
        loadError = PageLoadError(
            title: title,
            message: message,
            failingURL: failingURL,
            isCertificateError: isCert,
            isOffline: isOffline
        )
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = space.serverTrust,
           store?.trustedCertHosts.contains(space.host.lowercased()) == true {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        if space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic ||
            space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest {
            if challenge.previousFailureCount >= 3 {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            guard let top = presentableTopController() else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let guardHandler = OneShotCallback<(URLSession.AuthChallengeDisposition, URLCredential?)>(
                fallback: (.cancelAuthenticationChallenge, nil)
            ) { completionHandler($0.0, $0.1) }
            let realm = space.realm.map { " (\($0))" } ?? ""
            let alert = UIAlertController(
                title: "Sign in to \(space.host)",
                message: "Enter your username and password\(realm).",
                preferredStyle: .alert
            )
            alert.addTextField { $0.placeholder = "Username"; $0.autocapitalizationType = .none; $0.autocorrectionType = .no }
            alert.addTextField { $0.placeholder = "Password"; $0.isSecureTextEntry = true }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                guardHandler.invoke((.cancelAuthenticationChallenge, nil))
            })
            alert.addAction(UIAlertAction(title: "Sign In", style: .default) { [weak alert] _ in
                let user = alert?.textFields?.first?.text ?? ""
                let pass = alert?.textFields?.last?.text ?? ""
                guardHandler.invoke((.useCredential, URLCredential(user: user, password: pass, persistence: .forSession)))
            })
            top.present(alert, animated: true)
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        hasCommittedPage = false
        if store?.activeTab === self {
            if webView.url != nil { webView.reload() } else { retryLoad() }
        } else {
            pendingState = nil
            needsRestore = true
        }
    }
}

extension BrowserTab: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let store else { return nil }
        let url = navigationAction.request.url
        let userTapped = navigationAction.navigationType == .linkActivated || navigationAction.navigationType == .formSubmitted
        if let url, let scheme = url.scheme?.lowercased(), !Self.webSchemes.contains(scheme) {
            if !store.settings.blockPopups || userTapped || store.isPopupsAllowed(for: webView.url) {
                handleExternalURL(url, userInitiated: userTapped)
            }
            return nil
        }
        let auth = AuthPopup.matches(url)
        if store.settings.newTabLinksInSameTab, !auth, navigationAction.navigationType == .linkActivated, url?.scheme?.hasPrefix("http") == true {
            webView.load(navigationAction.request)
            return nil
        }
        if store.settings.blockPopups, !store.isPopupsAllowed(for: webView.url), !auth, !userTapped {
            return nil
        }
        let child = store.newTab(activate: store.activeTab === self, configuration: configuration, opener: self)
        return child.webView
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard store?.activeTab === self, let top = presentableTopController() else {
            decisionHandler(.deny)
            return
        }
        let guardHandler = OneShotCallback<WKPermissionDecision>(fallback: .deny, decisionHandler)
        let target: String
        switch type {
        case .camera: target = "your camera"
        case .microphone: target = "your microphone"
        case .cameraAndMicrophone: target = "your camera and microphone"
        @unknown default: target = "your camera or microphone"
        }
        let host = origin.host.isEmpty ? "This website" : origin.host
        let alert = UIAlertController(
            title: "Allow \(host) to access \(target)?",
            message: nil,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Don’t Allow", style: .cancel) { _ in guardHandler.invoke(.deny) })
        alert.addAction(UIAlertAction(title: "Allow", style: .default) { _ in guardHandler.invoke(.grant) })
        top.present(alert, animated: true)
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let opener, store?.tabs.contains(opener) == true {
            store?.select(opener)
        }
        store?.close(self)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard store?.activeTab === self, let top = presentableTopController() else { return completionHandler() }
        let guardHandler = OneShotCallback<Void>(fallback: (), completionHandler)
        let alert = UIAlertController(title: frame.request.url?.host(), message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in guardHandler.invoke(()) })
        top.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard store?.activeTab === self, let top = presentableTopController() else { return completionHandler(false) }
        let guardHandler = OneShotCallback<Bool>(fallback: false, completionHandler)
        let alert = UIAlertController(title: frame.request.url?.host(), message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in guardHandler.invoke(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in guardHandler.invoke(true) })
        top.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        guard store?.activeTab === self, let top = presentableTopController() else { return completionHandler(nil) }
        let guardHandler = OneShotCallback<String?>(fallback: nil, completionHandler)
        let alert = UIAlertController(title: frame.request.url?.host(), message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in guardHandler.invoke(nil) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak alert] _ in guardHandler.invoke(alert?.textFields?.first?.text) })
        top.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo, completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        completionHandler(nil)
    }

    func webView(_ webView: WKWebView, contextMenuForElement elementInfo: WKContextMenuElementInfo, willCommitWithAnimator animator: UIContextMenuInteractionCommitAnimating) {
        animator.preferredCommitStyle = .dismiss
    }
}

extension BrowserTab: WKWebExtensionTab {
    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? { store }
    func indexInWindow(for context: WKWebExtensionContext) -> Int { store?.visibleTabs.firstIndex(of: self) ?? NSNotFound }
    func webView(for context: WKWebExtensionContext) -> WKWebView? { loadedWebView }
    func title(for context: WKWebExtensionContext) -> String? { loadedWebView?.title ?? title }
    func url(for context: WKWebExtensionContext) -> URL? { loadedWebView?.url ?? url }
    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { !isLoading }
    func isSelected(for context: WKWebExtensionContext) -> Bool { store?.activeTab === self }
    func size(for context: WKWebExtensionContext) -> CGSize { loadedWebView?.bounds.size ?? .zero }

    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        load(url)
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        if needsRestore { restoreIfNeeded() }
        else if fromOrigin { webView.reloadFromOrigin() } else { webView.reload() }
        completionHandler(nil)
    }

    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        webView.goBack()
        completionHandler(nil)
    }

    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        webView.goForward()
        completionHandler(nil)
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        store?.select(self)
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        store?.close(self)
        completionHandler(nil)
    }
}

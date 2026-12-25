import UniformTypeIdentifiers
import ImageIO
import PhotosUI
import AVFoundation
import SwiftUI
import WebKit
import LinkPresentation
import Network

enum BrowserSheet: String, Identifiable {
    case tabs, library, bookmarks, favorites, readingList, history, downloads, media, extensions, settings, summary, perSiteSettings, blockedElements, pageMenu, askPage
    var id: String { rawValue }
}

private struct Suggestion: Identifiable {
    enum Kind { case copied, copiedText, openTab, page, link, search, calculation, findOnPage }
    let id: String
    let kind: Kind
    let title: String
    var subtitle = ""
    var url: URL?
    var imageURL: URL?
    var fillText: String?
    var tabID: UUID?
}

private struct SearchThumbnail: View {
    let url: URL?
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .clipShape(.rect(cornerRadius: 4))
            } else {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            }
        }
        .frame(width: 28, height: url == nil ? 28 : 36)
        .accessibilityHidden(true)
        .task(id: url) {
            image = nil
            guard let url, let (data, _) = try? await ProfileStorage.anonymousNetwork.data(from: url),
                  !Task.isCancelled else { return }
            let decoded: UIImage? = await Task.detached(priority: .utility) {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: 96,
                ]
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                    return UIImage(data: data)
                }
                return UIImage(cgImage: cg)
            }.value
            if !Task.isCancelled { image = decoded }
        }
    }
}

private enum WebsiteText {
    static func host(in text: String) -> String? {
        let token = text.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        guard !token.contains("://"), token.contains("."), !token.hasPrefix("."), !token.hasSuffix("."),
              let host = URL(string: "https://\(token)")?.host(), let tld = host.split(separator: ".").last,
              tld.count >= 2, tld.allSatisfy(\.isLetter) else { return nil }
        return token
    }

    static func display(_ text: String) -> String? {
        guard let host = host(in: text) else { return nil }
        let path = text.trimmingCharacters(in: .whitespaces).dropFirst(host.count)
            .split(separator: " ").joined(separator: "/")
        return path.isEmpty ? host : "\(host)/\(path)"
    }

    static func url(in text: String) -> URL? {
        BrowserStore.typedAddress(text.trimmingCharacters(in: .whitespaces))
            ?? display(text).flatMap { URL(string: "https://\($0)") }
    }
}

@Observable
private final class SwitcherMotion {
    var lift: CGFloat = 0
    var isPresented = false
    var isOpen = false
    var previews: [UUID: CGRect] = [:]
    var returningTabID: UUID?
    @ObservationIgnored private var transitionToken = 0
    @ObservationIgnored private var updateLink: UIUpdateLink?
    @ObservationIgnored private weak var windowScene: UIWindowScene?

    func requestHighRefresh(in scene: UIWindowScene?) {
        if let scene { windowScene = scene }
        guard let scene = windowScene, updateLink == nil else { return }
        let rate = Float(scene.screen.maximumFramesPerSecond)
        guard rate > 60 else { return }
        // A passive link requests ProMotion without running a second animation loop.
        let link = UIUpdateLink(windowScene: scene)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        link.isEnabled = true
        updateLink = link
    }

    func endHighRefresh() {
        updateLink?.isEnabled = false
        updateLink = nil
    }

    func cancelInterruptedLift() {
        endHighRefresh()
        guard isPresented, !isOpen else { return }
        transitionToken += 1
        lift = 0
        isPresented = false
        returningTabID = nil
    }

    func beginInteractive() {
        transitionToken += 1
        returningTabID = nil
        isPresented = true
        isOpen = false
    }

    func settle(open: Bool, reduceMotion: Bool) {
        transitionToken += 1
        let token = transitionToken
        let animation: Animation = reduceMotion
            ? .easeOut(duration: 0.2)
            : .spring(duration: open ? 0.36 : 0.3, bounce: 0.06)
        withAnimation(animation, completionCriteria: .removed) {
            isOpen = open
            lift = 0
        } completion: { [weak self] in
            guard let self, self.transitionToken == token else { return }
            self.endHighRefresh()
            if !self.isOpen { self.isPresented = false }
        }
    }
}

@Observable
private final class PillMotion {
    var dragX: CGFloat = 0
    var pinnedTab: BrowserTab?
    var pinnedNeighbor: BrowserTab?
    @ObservationIgnored var commitToken = 0
    @ObservationIgnored private var suppressTapUntil: ContinuousClock.Instant?

    var isTapSuppressed: Bool {
        if let until = suppressTapUntil {
            return ContinuousClock.now < until
        }
        return false
    }

    func suppressTap(for duration: Duration = .milliseconds(300)) {
        let deadline = ContinuousClock.now + duration
        if let current = suppressTapUntil, current >= deadline { return }
        suppressTapUntil = deadline
    }

    func resetCommit() {
        commitToken += 1
        pinnedTab = nil
        pinnedNeighbor = nil
        dragX = 0
    }
}

private enum BarDragAxis { case none, horizontal, vertical }
private enum BarGestureOwner { case none, pill, bar }

struct BrowserView: View {
    @AppStorage("autoTranslate") private var autoTranslate = true
    @Environment(BrowserStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var barGlassNS
    @Namespace private var topGlassNS
    @State private var menuOpen = false
    @State private var sheet: BrowserSheet?
    @State private var askTab: BrowserTab?
    @State private var queuedSheet: BrowserSheet?
    @State private var queuedAskTab: BrowserTab?
    @State private var queuedAction: (@MainActor () -> Void)?
    @State private var editing = false
    @State private var query = ""
    @State private var initialQuery = ""
    @State private var suppressCompletion = false
    @State private var remoteSuggestions: [SearchCompletion] = []
    @State private var copiedLink: URL?
    @State private var copiedLinkTitle: String?
    @State private var copiedText: String?
    @State private var clipboardChange = -1
    @State private var switcherMotion = SwitcherMotion()
    @State private var pillMotion = PillMotion()
    @State private var pillWidth: CGFloat = 200
    @State private var barHeight: CGFloat = 48
    @State private var topBarHeight: CGFloat = 48
    @State private var availableHeight: CGFloat = 800
    @State private var stableBottomSafeArea: CGFloat = 0
    @State private var slidePageTransition = false
    @State private var swipeEdge: Edge = .trailing
    @State private var compactBar = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var pageKeyboardVisible = false
    @State private var dragAxis: BarDragAxis = .none
    @State private var gestureOwner: BarGestureOwner = .none
    @State private var dragStart: CGPoint = .zero
    @GestureState private var pillGestureActive = false
    @GestureState private var barGestureActive = false
    @State private var searchImage: SearchImage?

    var body: some View {
        @Bindable var extensions = store.extensions
        GeometryReader { windowProxy in
            let windowInsets = windowProxy.safeAreaInsets
            let bottomSafe = (editing || pageKeyboardVisible) ? stableBottomSafeArea : windowInsets.bottom
            let topInset = store.settings.tabBarStyle == .top ? windowInsets.top + topBarHeight : windowInsets.top
            let bottomInset = bottomSafe + barHeight
            let pageInsets = EdgeInsets(
                top: topInset,
                leading: windowInsets.leading,
                bottom: bottomInset,
                trailing: windowInsets.trailing
            )
            layeredPage(pageInsets: pageInsets, bottomSafe: bottomSafe)
                .onAppear {
                    availableHeight = windowProxy.size.height
                    if !editing && !pageKeyboardVisible { stableBottomSafeArea = windowInsets.bottom }
                }
                .onChange(of: windowProxy.size.height) { _, newHeight in
                    availableHeight = newHeight
                }
                .onChange(of: windowInsets.bottom) { _, newBottom in
                    if !editing && !pageKeyboardVisible { stableBottomSafeArea = newBottom }
                }
        }
        .allowsHitTesting(sheet == nil)
        .userActivity(NSUserActivityTypeBrowsingWeb, isActive: handoffURL != nil) { activity in
            guard let url = handoffURL else { return }
            activity.webpageURL = url
            activity.title = tab?.displayTitle
            activity.isEligibleForHandoff = true
        }
        .background {
            BrowserKeyboardShortcuts(
                onFocusAddress: beginEditing,
                onOpenHistory: {
                    dismissSwitcherIfNeeded()
                    queueSheet(.history)
                },
                onDismissSwitcher: dismissSwitcherIfNeeded
            )
        }
        .onChange(of: store.requestedSheet) { _, requested in
            guard let requested else { return }
            if requested == .tabs {
                endEditing()
                openSwitcher()
            } else {
                dismissSwitcherIfNeeded()
                queueSheet(requested)
            }
            store.requestedSheet = nil
        }
        .onChange(of: store.wantsAddressFocus, initial: true) { _, wanted in
            guard wanted else { return }
            store.wantsAddressFocus = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard !store.isLocked else { return }
                queueAfterSheetDismiss(beginEditing)
            }
        }
        .onChange(of: store.dismissSwitcherTrigger) { _, _ in
            dismissSwitcherIfNeeded()
            endEditing()
        }
        .onChange(of: query) { old, new in
            suppressCompletion = new.count < old.count && old.hasPrefix(new)
            _ = applyCachedSuggestions()
        }
        .onChange(of: store.suggestionCache.revision) {
            if editing { _ = applyCachedSuggestions() }
        }
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await loadRemoteSuggestions()
        }
        #if DEBUG
        .task {
            if let name = PaneDefaults.store.string(forKey: PaneDefaults.Key.sheet) {
                try? await Task.sleep(for: .seconds(6))
                if name == "newTab" { store.newTab() }
                else if name == "tabs" { openSwitcher() }
                else { sheet = BrowserSheet(rawValue: name) }
            }
            if let typed = PaneDefaults.store.string(forKey: PaneDefaults.Key.type) {
                try? await Task.sleep(for: .seconds(6))
                beginEditing()
                query = typed
            }
        }
        #endif
        .alert("Already Downloaded", isPresented: Binding(
            get: { sheet != .media && !store.downloads.duplicatePrompts.isEmpty },
            set: { if !$0 && !store.downloads.duplicatePrompts.isEmpty { store.downloads.resolveDuplicate(download: false) } }
        ), presenting: store.downloads.duplicatePrompts.first) { _ in
            Button("Download Again") { store.downloads.resolveDuplicate(download: true) }
            Button("Cancel", role: .cancel) { store.downloads.resolveDuplicate(download: false) }
        } message: { Text($0.message) }
        .sheet(item: $sheet, onDismiss: drainQueuedPresentation) { presented in
            sheetContent(presented)
                .environment(store)
                .presentationBackgroundInteraction(.disabled)
        }
        .alert(extensions.permissionRequest?.title ?? "", isPresented: Binding(
            get: { extensions.permissionRequest != nil && sheet != .extensions },
            set: { if !$0 { extensions.resolvePermission(false) } }
        ), presenting: extensions.permissionRequest) { _ in
            Button("Don't Allow", role: .cancel) { extensions.resolvePermission(false) }
            Button("Allow") { extensions.resolvePermission(true) }
        } message: { Text($0.message) }
        .alert("Extensions", isPresented: Binding(
            get: { extensions.message != nil && sheet != .extensions },
            set: { if !$0 { extensions.message = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(extensions.message ?? "") }
    }

    private var tab: BrowserTab? { store.activeTab }

    private var handoffURL: URL? {
        guard !store.privateMode, !store.isLocked, let url = tab?.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    private func queueSheet(_ target: BrowserSheet) {
        switch target {
        case .summary:
            guard let tab, tab.loadError == nil else { return }
        case .perSiteSettings:
            guard tab?.url?.host() != nil else { return }
        case .blockedElements:
            guard tab?.inspectionHost != nil else { return }
        case .pageMenu, .askPage:
            guard tab != nil else { return }
        default:
            break
        }
        queuedAskTab = nil
        queuedAction = nil
        if sheet != nil {
            queuedSheet = target
            sheet = nil
        } else {
            sheet = target
        }
    }

    private func queueAskPage(_ page: BrowserTab) {
        if page.pageChat.sessionID != ChatGPTAccount.shared.sessionID {
            page.pageChat = PageChat()
        }
        queuedSheet = nil
        queuedAction = nil
        if sheet != nil {
            queuedAskTab = page
            sheet = nil
        } else {
            askTab = page
            sheet = .askPage
        }
    }

    private func queueAfterSheetDismiss(_ action: @escaping @MainActor () -> Void) {
        queuedSheet = nil
        queuedAskTab = nil
        if sheet != nil {
            queuedAction = action
            sheet = nil
        } else {
            action()
        }
    }

    private func drainQueuedPresentation() {
        if let nextSheet = queuedSheet {
            queuedSheet = nil
            sheet = nextSheet
        } else if let queuedAsk = queuedAskTab {
            queuedAskTab = nil
            askTab = queuedAsk
            sheet = .askPage
        } else if let action = queuedAction {
            queuedAction = nil
            action()
        } else if sheet != .askPage {
            askTab = nil
        }
    }

    @ViewBuilder private func sheetContent(_ sheet: BrowserSheet) -> some View {
        switch sheet {
        case .tabs: TabsView(dismiss: { self.sheet = nil })
        case .library: LibraryView()
        case .bookmarks: LibraryView(initial: .bookmarks)
        case .favorites: LibraryView(initial: .favorites)
        case .readingList: LibraryView(initial: .readingList)
        case .history: LibraryView(initial: .history)
        case .downloads: LibraryView(initial: .downloads)
        case .media: MediaView()
        case .extensions: ExtensionsView()
        case .settings: SettingsView(open: queueSheet)
        case .summary: if let tab { SummaryView(tab: tab) }
        case .askPage:
            if let page = askTab ?? tab {
                PageChatPanel(tab: page)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        case .pageMenu:
            if let tab {
                PageMenuSheet(
                    tab: tab,
                    onAskPage: { queueAskPage(tab) },
                    onOpenSheet: queueSheet,
                    onFindOnPage: { queueAfterSheetDismiss { tab.findOnPage() } },
                    onPrint: { queueAfterSheetDismiss { tab.printPage() } }
                )
            }
        case .blockedElements:
            if let tab, let host = tab.inspectionHost {
                BlockedElementsView(host: host, isPrivate: tab.isPrivate)
            }
        case .perSiteSettings:
            if let tab, let host = tab.url?.host() {
                PerSiteSettingsView(tab: tab, host: host)
            }
        }
    }

    private func layeredPage(pageInsets: EdgeInsets, bottomSafe: CGFloat) -> some View {
        ZStack {
            Color(.secondarySystemBackground).ignoresSafeArea()

            SwitcherRevealLayer(
                motion: switcherMotion,
                reduceMotion: reduceMotion,
                dismiss: closeSwitcher
            )

            barredPage(pageInsets: pageInsets, bottomSafe: bottomSafe)
                .modifier(BrowserAccessibility(motion: switcherMotion))
        }
        .overlay(alignment: .top) {
            toast
                .animation(.smooth(duration: 0.25), value: store.toast)
        }
        .overlay { lockOverlay }
        .onDisappear { switcherMotion.endHighRefresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && editing { Task { await checkClipboard() } }
            compactBar = false
            pageKeyboardVisible = false
            dragAxis = .none
            gestureOwner = .none
            resetPillSwipe()
            switcherMotion.cancelInterruptedLift()
        }
        .onChange(of: tab?.id) {
            compactBar = false
            pageKeyboardVisible = false
        }
        .onChange(of: tab?.url) {
            compactBar = false
            pageKeyboardVisible = false
        }
        .onChange(of: store.settings.tabBarStyle) { compactBar = false }
        .onChange(of: store.isLocked) { _, locked in
            if locked {
                endEditing()
                queuedSheet = nil
                queuedAskTab = nil
                queuedAction = nil
                sheet = nil
                askTab = nil
                if let root = tab?.loadedWebView?.window?.rootViewController, root.presentedViewController != nil {
                    root.dismiss(animated: false)
                }
                pageKeyboardVisible = false
                switcherMotion.cancelInterruptedLift()
            }
        }
        .onChange(of: sheet != nil) { _, modalOpen in
            if modalOpen {
                endEditing()
                compactBar = false
                pageKeyboardVisible = false
            }
        }
        .onChange(of: switcherMotion.isPresented) { _, presented in
            if presented {
                pageKeyboardVisible = false
            } else {
                compactBar = false
                pageKeyboardVisible = false
                store.releaseInactiveTabSnapshots()
            }
        }
        .onChange(of: canCompactBar) { if !canCompactBar { compactBar = false } }
        .background {
            if let tab, let page = tab.translationPage {
                PageTranslation(tab: tab, enabled: autoTranslate && !tab.showOriginal)
                    .id(page)
            }
        }
        .sensoryFeedback(.selection, trigger: store.activeTab?.id)
        .scrollEdgeEffectStyle(.soft, for: .all)
    }

    private func barredPage(pageInsets: EdgeInsets, bottomSafe: CGFloat) -> some View {
        ZStack {
            pageStack(pageInsets: pageInsets)
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .allowsHitTesting(!editing && !menuOpen)
                .modifier(PageLiftModifier(motion: switcherMotion, tab: tab, reduceMotion: reduceMotion))
                .ignoresSafeArea()

            if editing {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .contentShape(.rect)
                    .onTapGesture { endEditing() }
            }

            VStack(spacing: 0) {
                if store.settings.tabBarStyle == .top {
                    topAddressChrome
                        .modifier(BottomBarLiftModifier(motion: switcherMotion))
                }
                Spacer(minLength: 0)
                bottomChrome(bottomSafe: bottomSafe)
                    .modifier(BottomBarLiftModifier(motion: switcherMotion))
            }
            .ignoresSafeArea(editing ? [] : .keyboard, edges: .bottom)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { updatePageKeyboard(from: $0) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { updatePageKeyboard(from: $0) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in pageKeyboardVisible = false }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in pageKeyboardVisible = false }
        .onChange(of: pillGestureActive || barGestureActive) { _, active in
            guard !active else { return }
            Task { @MainActor in
                guard !pillGestureActive, !barGestureActive, dragAxis != .none else { return }
                let axis = dragAxis
                dragAxis = .none
                gestureOwner = .none
                pillMotion.suppressTap()
                if axis == .vertical {
                    switcherMotion.settle(open: false, reduceMotion: reduceMotion)
                } else if axis == .horizontal {
                    withAnimation(.spring(duration: 0.3, bounce: 0.12)) { pillMotion.dragX = 0 }
                }
            }
        }
    }

    private func updatePageKeyboard(from note: Notification) {
        guard scenePhase == .active,
              !editing,
              sheet == nil,
              !switcherMotion.isPresented,
              !store.isLocked,
              let window = tab?.loadedWebView?.window,
              window.rootViewController?.presentedViewController == nil,
              let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              !frame.isNull, !frame.isEmpty else {
            pageKeyboardVisible = false
            return
        }
        let local = window.convert(frame, from: window.screen.coordinateSpace)
        let intersection = local.intersection(window.bounds)
        pageKeyboardVisible = !intersection.isNull && intersection.height > 20
    }

    private var canCompactBar: Bool {
        scenePhase == .active && !editing && !pageKeyboardVisible && !voiceOver &&
            tab?.url?.host() != nil && tab?.loadError == nil && tab?.inspector == nil && storeExtensionID == nil
    }

    private var chromeMaxWidth: CGFloat {
        horizontalSizeClass == .regular ? 720 : .infinity
    }

    private var topAddressChrome: some View {
        VStack(spacing: 8) {
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    if editing {
                        addressField
                            .glassEffectID("address", in: topGlassNS)
                        CircleButton(systemName: "xmark", accessibilityLabel: "Cancel") { endEditing() }
                            .glassEffectID("trailing", in: topGlassNS)
                    } else {
                        addressPill
                            .glassEffectID("address", in: topGlassNS)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                if !editing { topBarHeight = height + 12 }
            }
            if editing {
                suggestionsPanel
            }
        }
        .id(switcherMotion.isOpen)
        .frame(maxWidth: chromeMaxWidth)
        .background { ChromeTouchShield() }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .scaleEffect(compactBar && !reduceMotion ? 0.86 : 1, anchor: .top)
        .opacity(compactBar ? 0 : 1)
        .allowsHitTesting(!compactBar)
        .accessibilityHidden(compactBar)
        .overlay(alignment: .top) {
            if compactBar {
                Button { compactBar = false } label: {
                    Text(label(for: tab))
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .glassEffect(pillGlass, in: .capsule)
                        .frame(minWidth: 120, minHeight: 44, alignment: .top)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
                .accessibilityLabel("Show address bar")
                .transition(reduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.28, bounce: 0.05), value: compactBar)
    }

    private func bottomChrome(bottomSafe: CGFloat) -> some View {
        let bottomPad = bottomSafe > 0 ? 0 : 10
        return VStack(spacing: 10) {
            if let tab, let inspector = tab.inspector {
                PageInspectorBar(tab: tab, inspector: inspector)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if !editing { barHeight = height + CGFloat(bottomPad) }
                    }
            } else {
                if editing && store.settings.tabBarStyle != .top {
                    suggestionsPanel
                } else if !editing, let id = storeExtensionID {
                    addToPaneButton(id)
                }
                if !(editing && store.settings.tabBarStyle == .top) {
                    bottomBar
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if !editing { barHeight = height + CGFloat(bottomPad) }
                        }
                        .scaleEffect(compactBar && !reduceMotion ? 0.86 : 1, anchor: .bottom)
                        .offset(y: compactBar && !reduceMotion ? 12 : 0)
                        .opacity(compactBar ? 0 : 1)
                        .allowsHitTesting(!compactBar)
                        .accessibilityHidden(compactBar)
                        .overlay(alignment: .bottom) {
                            if compactBar && store.settings.tabBarStyle != .top {
                                Button { compactBar = false } label: {
                                    Text(label(for: tab))
                                        .font(.footnote.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 7)
                                        .glassEffect(pillGlass, in: .capsule)
                                        .frame(minWidth: 120, minHeight: 44, alignment: .bottom)
                                        .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Show browser controls")
                                .offset(y: bottomSafe > 24 ? 12 : 0)
                                .transition(reduceMotion ? .opacity : .scale(scale: 0.85, anchor: .bottom).combined(with: .opacity))
                            }
                        }
                        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.28, bounce: 0.05), value: compactBar)
                }
            }
        }
        .frame(maxWidth: chromeMaxWidth)
        .background {
            if !compactBar || editing || tab?.inspector != nil { ChromeTouchShield() }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, !editing && store.settings.tabBarStyle == .compact && tab?.inspector == nil ? 33 : 14)
        .padding(.bottom, editing ? 8 : CGFloat(bottomPad))
        .offset(y: hidesBarForPageKeyboard ? 140 : 0)
        .opacity(hidesBarForPageKeyboard ? 0 : 1)
        .allowsHitTesting(!hidesBarForPageKeyboard)
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.32, bounce: 0.12), value: editing)
        .animation(.smooth(duration: 0.25), value: hidesBarForPageKeyboard)
    }

    private func pageStack(pageInsets: EdgeInsets) -> some View {
        ActivePageView(
            tab: store.activeTab,
            insets: pageInsets,
            swipeEnabled: store.settings.swipeNavigation && tab?.inspector == nil,
            swipeEdge: swipeEdge,
            useSlideTransition: slidePageTransition,
            reduceMotion: reduceMotion,
            onScroll: { compact in
                guard canCompactBar, !switcherMotion.isPresented, dragAxis == .none, compactBar != compact else { return }
                compactBar = compact
            },
            onReturnToOpener: { tab in
                slidePageTransition = false
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { store.goBack(in: tab) }
            },
            onOpenURL: { store.open($0.absoluteString) }
        )
    }

    @ViewBuilder private var lockOverlay: some View {
        if store.isLocked || (store.settings.appLock && scenePhase != .active) { lockScreen }
    }

    private func openSwitcher() {
        beginLift()
        switcherMotion.settle(open: true, reduceMotion: reduceMotion)
    }

    private func closeSwitcher() {
        switcherMotion.requestHighRefresh(in: tab?.loadedWebView?.window?.windowScene)
        compactBar = false
        pageKeyboardVisible = false
        dragAxis = .none
        gestureOwner = .none
        pillMotion.resetCommit()
        slidePageTransition = false
        if let tab, tab.url != nil, !tab.hasCommittedPage, tab.snapshot != nil {
            switcherMotion.returningTabID = tab.id
        }
        switcherMotion.settle(open: false, reduceMotion: reduceMotion)
    }

    private func dismissSwitcherIfNeeded() {
        if switcherMotion.isOpen {
            closeSwitcher()
        } else {
            switcherMotion.cancelInterruptedLift()
        }
    }

    private var barLiftGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($barGestureActive) { _, state, _ in state = true }
            .onChanged { value in
                guard !pillGestureActive, gestureOwner == .none || gestureOwner == .bar, dragAxis != .horizontal else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                if dragAxis == .none {
                    guard !editing, dy < 0, abs(dy) > abs(dx) else { return }
                    gestureOwner = .bar
                    dragAxis = .vertical
                    dragStart = CGPoint(x: dx, y: dy)
                    pillMotion.suppressTap()
                    beginLift()
                }
                if dragAxis == .vertical {
                    pillMotion.suppressTap()
                    updateLift(translationY: dy - dragStart.y)
                }
            }
            .onEnded { value in
                guard gestureOwner == .bar, dragAxis == .vertical else { return }
                let startY = dragStart.y
                dragAxis = .none
                gestureOwner = .none
                pillMotion.suppressTap()
                endLift(predictedY: value.predictedEndTranslation.height - startY)
            }
    }

    private func beginLift() {
        resetPillSwipe()
        switcherMotion.requestHighRefresh(in: tab?.loadedWebView?.window?.windowScene)
        slidePageTransition = false
        if compactBar { compactBar = false }
        if let tab, tab.url == nil {
            captureStartPage(tab)
        } else {
            tab?.captureSnapshot()
        }
        switcherMotion.beginInteractive()
    }

    private func captureStartPage(_ tab: BrowserTab) {
        // Favorites sits above WebKit. Keep only the visible preview in memory.
        guard !store.isLocked, store.toast == nil, scenePhase == .active, !switcherMotion.isPresented,
              let window = tab.loadedWebView?.window, window.rootViewController?.presentedViewController == nil,
              !window.bounds.isEmpty else { return }
        let size = window.bounds.size
        let topCrop = store.settings.tabBarStyle == .top ? window.safeAreaInsets.top + topBarHeight : window.safeAreaInsets.top
        let available = max(0, size.height - topCrop - barHeight - stableBottomSafeArea)
        let height = min(available, size.width / TabCard.previewAspect)
        guard height > 1 else { return }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(window.screen.scale, 2)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size.width, height: height), format: format)
        tab.startPageSnapshot = renderer.image { _ in
            window.drawHierarchy(in: CGRect(x: 0, y: -topCrop, width: size.width, height: size.height), afterScreenUpdates: false)
        }
    }

    private func updateLift(translationY: CGFloat) {
        switcherMotion.lift = max(0, -translationY)
    }

    private func endLift(predictedY: CGFloat) {
        let open = predictedY < -130 || (switcherMotion.lift > 74 && predictedY < -24)
        switcherMotion.settle(open: open, reduceMotion: reduceMotion)
    }

    private var hidesBarForPageKeyboard: Bool { pageKeyboardVisible && !editing }

    private var bottomBar: some View {
        Group {
            switch store.settings.tabBarStyle {
            case .compact:
                GlassEffectContainer(spacing: 7) {
                    HStack(spacing: 7) {
                        if editing {
                            addressField
                                .glassEffectID("address", in: barGlassNS)
                            CircleButton(systemName: "xmark", accessibilityLabel: "Cancel") { endEditing() }
                                .glassEffectID("trailing", in: barGlassNS)
                        } else {
                            navButtons
                                .glassEffectID("nav", in: barGlassNS)
                            addressPill
                                .glassEffectID("address", in: barGlassNS)
                            moreMenu
                                .glassEffectID("trailing", in: barGlassNS)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .animation(.spring(duration: 0.3, bounce: 0.1), value: tab?.canGoForward == true)
                }
                .overlayPreferenceValue(DownloadDotAnchorKey.self) { anchor in
                    GeometryReader { proxy in
                        if let anchor {
                            let rect = proxy[anchor]
                            DownloadDot()
                                .position(x: rect.maxX - 9, y: rect.minY + 9)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .animation(.spring(duration: 0.3), value: anchor != nil)
                }
            case .bottom:
                VStack(spacing: 8) {
                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            if editing {
                                addressField
                                    .glassEffectID("address", in: barGlassNS)
                                CircleButton(systemName: "xmark", accessibilityLabel: "Cancel") { endEditing() }
                                    .glassEffectID("trailing", in: barGlassNS)
                            } else {
                                addressPill
                                    .glassEffectID("address", in: barGlassNS)
                            }
                        }
                    }
                    if !editing {
                        GlassEffectContainer(spacing: 8) {
                            classicToolbar
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            case .top:
                GlassEffectContainer(spacing: 8) {
                    classicToolbar
                }
            }
        }
        .id(switcherMotion.isOpen)
        .simultaneousGesture(barLiftGesture, including: menuOpen ? .subviews : .all)
    }

    private var classicToolbar: some View {
        ClassicToolbarView(
            menuOpen: $menuOpen,
            onBack: {
                guard let tab else { return }
                if tab.canGoBack { tab.webView.goBack() } else {
                    swipeEdge = .leading
                    slidePageTransition = true
                    withAnimation(.smooth(duration: 0.35)) {
                        store.goBack(in: tab)
                    } completion: {
                        slidePageTransition = false
                    }
                }
            },
            onOpenBookmarks: { sheet = .library },
            onOpenTabs: openSwitcher,
            onNewTab: {
                store.newTab()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    guard !store.isLocked, !switcherMotion.isPresented, sheet == nil else { return }
                    beginEditing()
                }
            },
            onOpenSheet: { target in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    guard !store.isLocked, !switcherMotion.isPresented, sheet == nil else { return }
                    queueSheet(target)
                }
            }
        )
    }

    private var navButtons: some View {
        let canGoBack = tab.map { $0.canGoBack || $0.canReturnToOpener } ?? false
        let canGoForward = tab?.canGoForward == true
        return HStack(spacing: 0) {
            NavIconButton(systemName: "chevron.backward", disabled: !canGoBack, width: canGoForward ? 42 : 48) {
                guard let tab else { return }
                if tab.canGoBack { tab.webView.goBack() } else {
                    swipeEdge = .leading
                    slidePageTransition = true
                    withAnimation(reduceMotion ? .default : .smooth(duration: 0.35)) {
                        store.goBack(in: tab)
                    } completion: {
                        slidePageTransition = false
                    }
                }
            }
            .accessibilityLabel("Back")
            .contextMenu { historyMenu(tab?.webView, forward: false) }
            if canGoForward {
                NavIconButton(systemName: "chevron.forward", width: 42) { tab?.webView.goForward() }
                    .accessibilityLabel("Forward")
                    .contextMenu { historyMenu(tab?.webView, forward: true) }
                    .transition(.opacity.combined(with: .scale(scale: 0.6, anchor: .leading)))
            }
        }
        .glassEffect(.regular.interactive(), in: .capsule)
        .fixedSize(horizontal: true, vertical: false)
        .allowsHitTesting(!menuOpen)
    }

    @ViewBuilder
    private func historyMenu(_ webView: WKWebView?, forward: Bool) -> some View {
        let list = webView?.backForwardList
        let items = forward ? (list?.forwardList ?? []) : Array((list?.backList ?? []).reversed())
        ForEach(Array(items.prefix(20)), id: \.self) { item in
            Button(item.title?.isEmpty == false ? item.title! : (item.url.host() ?? item.url.absoluteString)) {
                webView?.go(to: item)
            }
        }
    }

    private var pillGlass: Glass {
        store.privateMode ? .regular.tint(.indigo.opacity(0.35)).interactive() : .regular.interactive()
    }

    private var canTriggerPillTap: Bool {
        dragAxis == .none &&
        !pillGestureActive &&
        !barGestureActive &&
        pillMotion.pinnedTab == nil &&
        pillMotion.dragX == 0 &&
        !pillMotion.isTapSuppressed
    }

    private var addressPill: some View {
        AddressPillContent(
            store: store,
            motion: pillMotion,
            pillWidth: pillWidth,
            labelFor: label(for:),
            onEdit: {
                guard canTriggerPillTap else { return }
                beginEditing()
            },
            onPageMenu: {
                guard canTriggerPillTap else { return }
                sheet = .pageMenu
            },
            onReload: {
                guard canTriggerPillTap else { return }
                if tab?.isLoading == true { tab?.webView.stopLoading() } else { tab?.retryLoad() }
            }
        )
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .clipShape(.capsule)
        .contentShape(.capsule)
        .glassEffect(pillGlass, in: .capsule)
        .overlay(alignment: .bottom) { ProgressLineView(tab: tab) }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pillWidth = $0 }
        .highPriorityGesture(tabSwipe)
        .contextMenu {
            if let tab, let url = tab.url {
                Button { UIPasteboard.general.url = url; store.showToast("Copied Link") } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                if url.strippedOfTrackingParameters != url {
                    Button {
                        UIPasteboard.general.url = url.strippedOfTrackingParameters
                        store.showToast("Copied Clean Link")
                    } label: {
                        Label("Copy Clean Link", systemImage: "link")
                    }
                }
            }
            Button {
                pasteAndGo()
            } label: {
                Label("Paste and Go", systemImage: "doc.on.clipboard")
            }
            if let tab, let url = tab.url {
                Divider()
                Button { store.addToReadingList(tab) } label: {
                    Label("Add to Reading List", systemImage: "eyeglasses")
                }
                Button {
                    store.bookmarks.toggleBookmark(title: tab.title, url: url)
                    store.showToast(store.bookmarks.isBookmarked(url) ? "Bookmarked" : "Removed Bookmark")
                } label: {
                    Label(store.bookmarks.isBookmarked(url) ? "Remove Bookmark" : "Add Bookmark", systemImage: "bookmark")
                }
                if !tab.isPrivate {
                    Button { store.togglePin(tab) } label: {
                        Label(tab.isPinned ? "Unpin Tab" : "Pin Tab", systemImage: tab.isPinned ? "pin.slash" : "pin")
                    }
                }
            }
        }
        .allowsHitTesting(!menuOpen)
        .frame(minWidth: 0)
        .layoutPriority(1)
    }

    private func pasteAndGo() {
        let pasteboard = UIPasteboard.general
        let raw = pasteboard.url?.absoluteString ?? pasteboard.string ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            store.showToast("Nothing to paste")
            return
        }
        store.open(trimmed)
    }

    private func displayHost(for url: URL) -> String {
        if url.isFileURL { return url.lastPathComponent }
        guard let host = url.host(), !host.isEmpty else { return url.absoluteString }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private func label(for tab: BrowserTab?) -> String {
        guard let tab, let url = tab.url else { return store.privateMode ? "Private Search" : "Search or enter website" }
        if ExtensionManager.isExtensionURL(url) { return tab.displayTitle }
        return displayHost(for: url)
    }

    private var tabSwipe: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($pillGestureActive) { _, state, _ in state = true }
            .onChanged { value in
                guard gestureOwner == .none || gestureOwner == .pill else { return }
                pillMotion.suppressTap()
                let dx = value.translation.width
                let dy = value.translation.height
                if dragAxis == .none {
                    if dy < 0, abs(dy) > abs(dx) {
                        gestureOwner = .pill
                        dragAxis = .vertical
                        dragStart = CGPoint(x: dx, y: dy)
                        beginLift()
                    } else if abs(dx) >= abs(dy) {
                        gestureOwner = .pill
                        dragAxis = .horizontal
                        dragStart = CGPoint(x: dx, y: dy)
                        if pillMotion.pinnedTab != nil { resetPillSwipe() }
                    }
                }
                switch dragAxis {
                case .vertical:
                    updateLift(translationY: dy - dragStart.y)
                case .horizontal:
                    let effectiveX = dx - dragStart.x
                    let hasTarget = effectiveX < 0 ? (store.adjacentTab(1) != nil || tab?.url != nil) : store.adjacentTab(-1) != nil
                    pillMotion.dragX = hasTarget ? effectiveX : effectiveX * 0.22
                case .none:
                    break
                }
            }
            .onEnded { value in
                pillMotion.suppressTap()
                guard gestureOwner == .pill else { return }
                let axis = dragAxis
                let start = dragStart
                dragAxis = .none
                gestureOwner = .none
                switch axis {
                case .vertical:
                    endLift(predictedY: value.predictedEndTranslation.height - start.y)
                case .horizontal:
                    finishHorizontalPillSwipe(
                        draggedX: value.translation.width - start.x,
                        predictedX: value.predictedEndTranslation.width - start.x
                    )
                case .none:
                    break
                }
            }
    }

    private func resetPillSwipe() {
        pillMotion.resetCommit()
        slidePageTransition = false
    }

    private func finishHorizontalPillSwipe(draggedX: CGFloat, predictedX: CGFloat) {
        let stride = max(pillWidth, 160) + 16
        let threshold = max(pillWidth * 0.35, 70)
        let forward = predictedX < -threshold || draggedX < -pillWidth * 0.45
        let backward = !forward && (predictedX > threshold || draggedX > pillWidth * 0.45)

        if forward, let target = store.adjacentTab(1) {
            commitTabSwipe(to: target, edge: .trailing, targetX: -stride) { store.select(target) }
        } else if forward, let current = tab, current.url != nil {
            commitTabSwipe(to: nil, edge: .trailing, targetX: -stride) { store.newTab() }
        } else if backward, let target = store.adjacentTab(-1) {
            commitTabSwipe(to: target, edge: .leading, targetX: stride) { store.select(target) }
        } else {
            withAnimation(.spring(duration: 0.3, bounce: 0.12)) { pillMotion.dragX = 0 }
        }
    }

    private func commitTabSwipe(to target: BrowserTab?, edge: Edge, targetX: CGFloat, action: () -> BrowserTab?) {
        swipeEdge = edge
        slidePageTransition = true
        pillMotion.commitToken += 1
        let token = pillMotion.commitToken
        pillMotion.pinnedTab = tab
        pillMotion.pinnedNeighbor = target
        let anim: Animation = reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.32, bounce: 0.08)
        withAnimation(anim) {
            let result = action()
            if pillMotion.pinnedNeighbor == nil { pillMotion.pinnedNeighbor = result }
            pillMotion.dragX = targetX
        } completion: {
            guard pillMotion.commitToken == token else { return }
            resetPillSwipe()
        }
    }

    private func commitTabSwipe(to target: BrowserTab?, edge: Edge, targetX: CGFloat, action: () -> Void) {
        commitTabSwipe(to: target, edge: edge, targetX: targetX) {
            action()
            return target
        }
    }

    private var completion: String? {
        guard searchImage == nil, editing, !store.privateMode, !suppressCompletion, query != initialQuery else { return nil }
        return store.history.completion(for: query, extra: store.bookmarks.searchable.map(\.url))
    }

    private var addressField: some View {
        ImageSearchControls { image in
            if query == initialQuery { query = "" }
            searchImage = image
        } content: { paste in
            searchField(paste: paste)
        }
    }

    private func submitImageSearch(_ image: SearchImage, text: String? = nil) {
        let request = image.request(for: text ?? query)
        endEditing()
        store.newTab().load(request)
    }

    private func searchField(paste: @escaping (NSItemProvider) -> Void) -> some View {
        HStack(spacing: 8) {
            if let searchImage {
                Button { self.searchImage = nil } label: {
                    Image(uiImage: searchImage.thumbnail)
                        .resizable().scaledToFill()
                        .frame(width: 32, height: 32)
                        .clipShape(.rect(cornerRadius: 8))
                        .overlay(alignment: .topTrailing) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption.bold())
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black)
                                .offset(x: 4, y: -4)
                        }
                        .frame(width: 44, height: 44).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.leading, -12)
                .accessibilityLabel("Remove Image")
            }
            AddressTextField(
                text: $query,
                placeholder: searchImage != nil ? "Add text" : (store.privateMode ? "Private Search" : "Search or enter website"),
                selectAll: query == initialQuery, pasteImage: paste
            ) {
                if let searchImage {
                    submitImageSearch(searchImage)
                } else {
                    store.open(query + (completion ?? ""))
                    endEditing()
                }
            }
                .overlay(alignment: .leading) {
                    if let completion {
                        HStack(spacing: 0) {
                            Text(query).hidden()
                            Text(completion)
                                .foregroundStyle(.primary)
                                .background(Color.accentColor.opacity(0.25), in: .rect(cornerRadius: 3))
                        }
                        .font(.body)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .allowsHitTesting(false)
                    }
                }
                .clipped()
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.trailing, -8)
                .accessibilityLabel("Clear Address")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .glassEffect(store.privateMode ? .regular.tint(.indigo.opacity(0.35)) : .regular, in: .capsule)
    }

    private var suggestions: [Suggestion] {
        var rows: [Suggestion] = []
        if let copiedLink {
            let host = displayHost(for: copiedLink)
            rows.append(Suggestion(
                id: "copied",
                kind: .copied,
                title: copiedLinkTitle ?? host,
                subtitle: copiedLinkTitle == nil ? "Copied Link" : "Copied Link · \(host)",
                url: copiedLink
            ))
        } else if let copiedText {
            rows.append(Suggestion(
                id: "copied-text",
                kind: .copiedText,
                title: copiedText,
                subtitle: "Paste and Search",
                url: store.settings.searchEngine.searchURL(copiedText)
            ))
        }
        let q = query == initialQuery ? "" : query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            let words = q.searchWords
            let otherGroups = store.privateMode ? [] : store.tabs.filter { !$0.isPrivate && $0.groupID != store.activeGroupID }
            let matchingTabs = (store.visibleTabs + otherGroups).filter { candidate in
                guard candidate !== tab, let url = candidate.url else { return false }
                return matchesSearch(words, in: candidate.displayTitle, url.absoluteString)
            }
            for openTab in matchingTabs.prefix(2) {
                let inOtherGroup = !openTab.isPrivate && openTab.groupID != store.activeGroupID
                let groupName = store.tabGroups.first { $0.id == openTab.groupID }?.name ?? "Tabs"
                rows.append(Suggestion(
                    id: "tab-\(openTab.id.uuidString)",
                    kind: .openTab,
                    title: openTab.displayTitle,
                    subtitle: (inOtherGroup ? "Switch to Tab in \(groupName)" : "Switch to Tab") + " · \(openTab.url.map(displayHost(for:)) ?? "")",
                    url: openTab.url,
                    tabID: openTab.id
                ))
            }
        }
        var seen = Set<URL>()
        var pages: [Suggestion] = []
        func addPage(_ title: String, _ url: URL) {
            guard seen.insert(url).inserted else { return }
            pages.append(Suggestion(id: "page-\(url.absoluteString)", kind: .page, title: title.isEmpty ? (url.host() ?? url.absoluteString) : title, subtitle: url.host() ?? url.absoluteString, url: url))
        }
        if !store.privateMode {
            if q.isEmpty {
                for bookmark in store.bookmarks.favorites.prefix(4) { addPage(bookmark.title, bookmark.url) }
                for entry in store.history.recent(limit: 4) { addPage(entry.title, entry.url) }
            } else {
                let words = q.searchWords
                for bookmark in store.bookmarks.searchable where matchesSearch(words, in: bookmark.title, bookmark.url.absoluteString) {
                    addPage(bookmark.title, bookmark.url)
                }
                for entry in store.history.search(q, limit: 6) where !SearchEngine.isSearchResultsURL(entry.url) { addPage(entry.title, entry.url) }
            }
        }
        rows += pages.prefix(q.isEmpty ? 6 : 4)
        if !q.isEmpty {
            let typedSite = WebsiteText.url(in: q)
            let typedKey = typedSite.map(SearchEngine.canonicalSiteKey(for:))
            let exact = typedKey.flatMap { key in
                remoteSuggestions.first { $0.navigationURL.map(SearchEngine.canonicalSiteKey(for:)) == key }
            } ?? remoteSuggestions.first { $0.navigationURL == nil && $0.text.lowercased() == q.lowercased() }
            let typedRow = suggestion(id: "search-typed", text: q, completion: exact)
            rows.append(typedRow)
            for result in remoteSuggestions {
                if result.navigationURL == nil && result.text.lowercased() == q.lowercased() { continue }
                if let navURL = result.navigationURL,
                   let typedURL = typedRow.url,
                   SearchEngine.canonicalSiteKey(for: navURL) == SearchEngine.canonicalSiteKey(for: typedURL) {
                    continue
                }
                rows.append(suggestion(id: "search-\(result.navigationURL?.absoluteString ?? result.text)", text: result.text, completion: result))
            }
            if tab?.url != nil, !q.contains("://") {
                rows.append(Suggestion(
                    id: "find-on-page",
                    kind: .findOnPage,
                    title: "Find “\(q)”",
                    subtitle: "On This Page",
                    fillText: q
                ))
            }
        }
        return rows
    }

    private func suggestion(id: String, text: String, completion: SearchCompletion?) -> Suggestion {
        if completion?.isCalculation == true {
            let expression = query.trimmingCharacters(in: .whitespaces)
            return Suggestion(id: id, kind: .calculation, title: text, subtitle: expression,
                              url: store.settings.searchEngine.searchURL(expression))
        }
        if let navURL = completion?.navigationURL {
            let display = SearchEngine.displayTarget(for: navURL)
            let title = completion?.title.flatMap { $0.isEmpty ? nil : $0 } ?? display
            let subtitle = completion?.detail.isEmpty == false ? completion!.detail : display
            return Suggestion(id: id, kind: .link, title: title, subtitle: subtitle, url: navURL, fillText: display)
        }
        if completion?.title == nil, let url = WebsiteText.url(in: text) {
            return Suggestion(id: id, kind: .link, title: text, url: url, fillText: text)
        }
        let title = completion?.title.flatMap { $0.isEmpty ? nil : $0 } ?? text
        let url = store.settings.searchEngine.searchURL(text, parameters: completion?.parameters ?? [])
        return Suggestion(id: id, kind: .search, title: title, subtitle: completion?.detail ?? "",
                          url: url, imageURL: completion?.imageURL, fillText: text)
    }

    @ViewBuilder
    private var suggestionsPanel: some View {
        let rows = suggestions
        let showAsk = tab?.canAsk == true && (query == initialQuery || query.isEmpty)
        let panelMaxHeight = min(400, max(96, availableHeight - (availableHeight < 520 ? 275 : 440)))
        let edge: Edge = store.settings.tabBarStyle == .top ? .top : .bottom
        if showAsk || !rows.isEmpty {
            ScrollView {
                VStack(spacing: 0) {
                    if showAsk {
                        Button {
                            endEditing()
                            if let tab { queueAskPage(tab) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "bubble.left").frame(width: 28)
                                Text("Ask Page")
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    ForEach(rows) { row in
                        suggestionRow(row)
                    }
                }
            }
            .contentMargins(.vertical, 6, for: .scrollContent)
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: panelMaxHeight)
            .fixedSize(horizontal: false, vertical: true)
            .glassEffect(.regular, in: .rect(cornerRadius: 26))
            .clipShape(.rect(cornerRadius: 26))
            .transition(.move(edge: edge).combined(with: .opacity))
        }
    }

    private func suggestionRow(_ row: Suggestion) -> some View {
        let hasFillButton = row.kind == .search || row.kind == .link || row.kind == .calculation
        return HStack(spacing: 0) {
            Button {
                if let searchImage, row.kind == .search || row.kind == .copiedText || row.kind == .calculation {
                    let text = row.kind == .calculation ? query : (row.fillText ?? row.title)
                    submitImageSearch(searchImage, text: text)
                    return
                }
                switch row.kind {
                case .openTab:
                    if let tabID = row.tabID, let target = store.tabs.first(where: { $0.id == tabID }) {
                        store.select(target)
                    }
                    endEditing()
                case .findOnPage:
                    let searchText = row.fillText ?? query
                    endEditing()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        guard !store.isLocked, !switcherMotion.isPresented, sheet == nil else { return }
                        tab?.stopInspecting()
                        tab?.findOnPage(initialText: searchText)
                    }
                default:
                    if let url = row.url {
                        store.open(url.absoluteString)
                        endEditing()
                    } else {
                        store.open(row.title)
                        endEditing()
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    switch row.kind {
                    case .copied, .page, .link, .openTab:
                        Favicon(url: row.url!, size: 28, cachedOnly: store.privateMode)
                    case .copiedText:
                        Image(systemName: "doc.on.clipboard").foregroundStyle(.secondary).frame(width: 28)
                    case .findOnPage:
                        Image(systemName: "text.magnifyingglass").foregroundStyle(.tint).frame(width: 28)
                    case .calculation:
                        Image(systemName: "equal.circle").foregroundStyle(.secondary).frame(width: 28)
                    case .search:
                        SearchThumbnail(url: row.imageURL)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.kind == .link && row.subtitle.isEmpty ? (WebsiteText.display(row.title) ?? row.title) : row.title)
                            .font(.subheadline.weight(row.kind == .search ? .regular : .medium))
                            .lineLimit(row.kind == .copied ? 2 : 1)
                            .multilineTextAlignment(.leading)
                        let caption = row.subtitle
                        if !caption.isEmpty {
                            Text(caption)
                                .font(.caption)
                                .foregroundStyle(row.kind == .openTab ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    Spacer(minLength: 0)
                    if row.kind == .openTab {
                        Image(systemName: "arrow.right.circle")
                            .font(.footnote)
                            .foregroundStyle(.tint)
                            .frame(width: 30, height: 30)
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, hasFillButton ? 4 : 16)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if hasFillButton {
                Button { query = row.fillText ?? row.title } label: {
                    Image(systemName: "arrow.up.left")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 4)
                .accessibilityLabel("Fill in \(row.fillText ?? row.title)")
            }
        }
    }

    @discardableResult
    private func applyCachedSuggestions() -> (items: [SearchCompletion], shouldFetch: Bool) {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard editing, store.settings.searchSuggestions, !q.isEmpty, query != initialQuery, !q.contains("://") else {
            remoteSuggestions = []
            return ([], false)
        }
        let engine = store.settings.searchEngine
        let cached = store.suggestionCache.lookup(query: q, engine: engine, privateMode: store.privateMode)
        remoteSuggestions = cached.items
        return cached
    }

    private func loadRemoteSuggestions() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        let cached = applyCachedSuggestions()
        guard cached.shouldFetch else { return }
        let engine = store.settings.searchEngine
        let privateMode = store.privateMode
        let results = await store.suggestionCache.fetch(query: q, engine: engine, privateMode: privateMode)
        guard !Task.isCancelled, editing, query.trimmingCharacters(in: .whitespaces) == q else { return }
        if !results.isEmpty || cached.items.isEmpty {
            remoteSuggestions = results
        }
    }

    private func checkClipboard() async {
        let pasteboard = UIPasteboard.general
        let change = pasteboard.changeCount
        guard change != clipboardChange else { return }
        clipboardChange = change
        copiedLink = nil
        copiedLinkTitle = nil
        copiedText = nil
        guard pasteboard.hasURLs || pasteboard.hasStrings else { return }
        if let patterns = try? await pasteboard.detectedPatterns(for: [\.probableWebURL]),
           patterns.contains(\.probableWebURL), pasteboard.changeCount == change,
           let value = pasteboard.string ?? pasteboard.url?.absoluteString,
           pasteboard.changeCount == change {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: text.contains("://") ? text : "https://\(text)"),
               let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
               let host = url.host(), !host.isEmpty {
                copiedLink = url
                await loadCopiedLinkTitle(url, change: change)
                return
            }
        }
        if let raw = pasteboard.string, pasteboard.changeCount == change {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, text.count <= 140, !text.contains("\n") {
                copiedText = text
            }
        }
    }

    private func loadCopiedLinkTitle(_ url: URL, change: Int) async {
        if let known = store.history.entries.first(where: { $0.url == url })?.title, !known.isEmpty {
            copiedLinkTitle = known
            return
        }
        guard !store.privateMode else { return }
        let provider = LPMetadataProvider()
        provider.shouldFetchSubresources = false
        provider.timeout = 5
        guard let title = try? await provider.startFetchingMetadata(for: url).title?
            .trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
              copiedLink == url, clipboardChange == change else { return }
        copiedLinkTitle = title
    }

    private var storeExtensionID: String? {
        guard let url = tab?.url, BrowserStore.isChromeWebStore(url), url.path().contains("/detail/") else { return nil }
        return CRX.chromeID(from: url.path())
    }

    private func addToPaneButton(_ id: String) -> some View {
        let installed = store.extensions.installed.contains { $0.id == id }
        let installing = store.extensions.installing.contains(id)
        return Button {
            Task { await store.extensions.install(chromeStoreInput: id) }
        } label: {
            HStack(spacing: 8) {
                if installing { ProgressView().tint(.white) } else { Image(systemName: installed ? "checkmark" : "puzzlepiece.extension.fill") }
                Text(installed ? "Added to Pane" : installing ? "Adding…" : "Add to Pane")
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 8)
            .frame(height: 34)
        }
        .buttonStyle(.glassProminent)
        .disabled(installed || installing)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var moreMenu: some View {
        BrowserMoreMenu(
            menuOpen: $menuOpen,
            isCircleGlass: true,
            onNewTab: {
                store.newTab()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    guard !store.isLocked, !switcherMotion.isPresented, sheet == nil else { return }
                    beginEditing()
                }
            },
            onOpenSwitcher: openSwitcher,
            onOpenSheet: { target in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    guard !store.isLocked, !switcherMotion.isPresented, sheet == nil else { return }
                    queueSheet(target)
                }
            }
        )
    }

    @ViewBuilder
    private var toast: some View {
        if let message = store.toast {
            HStack(spacing: 0) {
                Text(message)
                    .padding(.leading, 18)
                    .padding(.trailing, store.toastUndo == nil ? 18 : 6)
                    .padding(.vertical, 11)
                if store.toastUndo != nil {
                    Button { store.performToastUndo() } label: {
                        Text("Undo")
                            .fontWeight(.semibold)
                            .foregroundStyle(.tint)
                            .padding(.leading, 8)
                            .padding(.trailing, 18)
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
                .id(message)
                .font(.subheadline.weight(.medium))
                .glassEffect(.regular, in: .capsule)
                .padding(.top, switcherMotion.isOpen ? 62 : (store.settings.tabBarStyle == .top && !compactBar ? topBarHeight + 4 : 8))
                .allowsHitTesting(store.toastUndo != nil)
                .onAppear { AccessibilityNotification.Announcement(message).post() }
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
        }
    }

    private var lockScreen: some View {
        ZStack {
            Rectangle().fill(.ultraThickMaterial).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.fill").font(.system(size: 40, weight: .semibold)).foregroundStyle(.secondary)
                Text("Pane is Locked").font(.title3.weight(.semibold))
                Button("Unlock") { Task { await store.unlock() } }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
            }
        }
    }

    private func beginEditing() {
        tab?.stopInspecting()
        dismissSwitcherIfNeeded()
        resetPillSwipe()
        dragAxis = .none
        gestureOwner = .none
        compactBar = false
        pageKeyboardVisible = false
        query = ExtensionManager.isExtensionURL(tab?.url) ? "" : (tab?.url?.absoluteString ?? "")
        initialQuery = query
        suppressCompletion = true
        editing = true
        Task { await checkClipboard() }
    }

    private func endEditing() {
        searchImage = nil
        editing = false
        pageKeyboardVisible = false
        remoteSuggestions = []
    }
}

private struct ProgressLineView: View {
    let tab: BrowserTab?

    var body: some View {
        let progress = tab?.progress ?? 0
        let visible = (tab?.isLoading ?? false) && progress < 1
        GeometryReader { proxy in
            Capsule()
                .fill(.tint)
                .frame(width: max(8, proxy.size.width * progress), height: 2.5)
                .opacity(visible ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: progress)
                .animation(.easeOut(duration: 0.3), value: visible)
        }
        .frame(height: 2.5)
        .padding(.horizontal, 22)
        .allowsHitTesting(false)
    }
}

struct CircleButton: View {
    let systemName: String
    var disabled = false
    var accessibilityLabel: String? = nil
    let action: () -> Void

    var body: some View {
        let button = NavIconButton(systemName: systemName, disabled: disabled, action: action)
            .glassEffect(.regular.interactive(), in: .circle)
        if let accessibilityLabel {
            button.accessibilityLabel(accessibilityLabel)
        } else {
            button
        }
    }
}

struct NavIconButton: View {
    let systemName: String
    var disabled = false
    var width: CGFloat = 48
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
                .frame(width: width, height: 48)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? .tertiary : .primary)
        .disabled(disabled)
    }
}

nonisolated enum FaviconCache {
    nonisolated(unsafe) private static let memory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 250
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    static func clearMemory() {
        memory.removeAllObjects()
    }

    static func cached(for host: String) -> UIImage? {
        guard !host.isEmpty else { return nil }
        return memory.object(forKey: host as NSString)
    }

    private static func downsample(_ data: Data, maxPixel: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return UIImage(cgImage: cg)
        }
        return UIImage(data: data)
    }

    @concurrent static func load(host: String) async -> UIImage? {
        guard !host.isEmpty else { return nil }
        if let hit = memory.object(forKey: host as NSString) { return hit }
        guard let encoded = host.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let iconURL = URL(string: "https://www.google.com/s2/favicons?domain=\(encoded)&sz=128") else {
            return nil
        }
        var request = URLRequest(url: iconURL)
        request.timeoutInterval = 8
        guard let (data, response) = try? await ProfileStorage.anonymousNetwork.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= 512 * 1024,
              let image = downsample(data, maxPixel: 128) else {
            return nil
        }
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height }
            ?? Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        memory.setObject(image, forKey: host as NSString, cost: cost)
        return image
    }
}

struct Favicon: View {
    let url: URL
    var size: CGFloat = 32
    var cachedOnly = false
    @State private var loaded: UIImage?
    @State private var loadedHost = ""

    var body: some View {
        let scheme = url.scheme?.lowercased() ?? ""
        let rawHost = (scheme == "http" || scheme == "https") ? (url.host()?.lowercased() ?? "") : ""
        let cleanHost = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let cached = FaviconCache.cached(for: rawHost)
        let image = (loadedHost == rawHost ? loaded : nil) ?? cached

        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit().padding(size * 0.14)
            } else {
                let fallback = cleanHost.isEmpty ? (url.isFileURL ? url.lastPathComponent : (url.scheme ?? "?")) : cleanHost
                Text(String(fallback.prefix(1)).uppercased())
                    .font(.system(size: size * 0.45, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .background(.fill.tertiary, in: .rect(cornerRadius: size * 0.26))
        .accessibilityHidden(true)
        .task(id: "\(rawHost)#\(cachedOnly)") {
            loadedHost = rawHost
            if let hit = FaviconCache.cached(for: rawHost) {
                loaded = hit
                return
            }
            loaded = nil
            guard !cachedOnly, !rawHost.isEmpty else { return }
            let fetched = await FaviconCache.load(host: rawHost)
            if !Task.isCancelled, loadedHost == rawHost {
                loaded = fetched
            }
        }
    }
}

struct WebViewContainer: UIViewRepresentable {
    let tab: BrowserTab
    let insets: EdgeInsets
    var swipeEnabled = true
    let onScroll: (Bool) -> Void
    var returnToOpener: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class HostView: UIView {
        weak var webView: WKWebView?
        var pendingInsets = EdgeInsets()

        override func layoutSubviews() {
            super.layoutSubviews()
            layoutWebView()
        }

        // Outgoing and incoming hosts can overlap during a transition.
        // Only a SwiftUI update may transfer ownership between them.
        func display(_ view: WKWebView, insets: EdgeInsets) {
            pendingInsets = insets
            if webView !== view {
                if webView?.superview === self { webView?.removeFromSuperview() }
                webView = view
                view.isHidden = false
                view.alpha = 1
                view.transform = .identity
                if !bounds.isEmpty { view.frame = bounds }
                addSubview(view)
                setNeedsLayout()
                if !bounds.isEmpty {
                    layoutWebView()
                    view.layoutIfNeeded()
                }
                return
            }
            layoutWebView()
        }

        private func layoutWebView() {
            guard let webView, webView.superview === self, !bounds.isEmpty else { return }
            if webView.transform == .identity, webView.frame != bounds { webView.frame = bounds }
            applyInsets()
        }

        func applyInsets() {
            guard let webView else { return }
            let obscured = UIEdgeInsets(top: pendingInsets.top, left: pendingInsets.leading, bottom: pendingInsets.bottom, right: pendingInsets.trailing)
            let size = webView.bounds.size
            let valid = [obscured.top, obscured.left, obscured.bottom, obscured.right].allSatisfy { $0.isFinite && $0 >= 0 }
                && size.height > obscured.top + obscured.bottom + 1 && size.width > obscured.left + obscured.right + 1
            if valid, webView.obscuredContentInsets != obscured {
                webView.obscuredContentInsets = obscured
                webView.scrollView.contentInset = UIEdgeInsets(top: pendingInsets.top, left: 0, bottom: pendingInsets.bottom, right: 0)
                webView.scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: pendingInsets.top, left: 0, bottom: pendingInsets.bottom, right: 0)
            }
        }
    }

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.backgroundColor = .systemBackground
        let pan = UIScreenEdgePanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.edges = .left
        pan.delegate = context.coordinator
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {
        context.coordinator.track(tab.webView.scrollView)
        context.coordinator.container = self
        view.display(tab.webView, insets: insets)
    }

    static func dismantleUIView(_ view: HostView, coordinator: Coordinator) {
        coordinator.track(nil)
        coordinator.container = nil
        if view.webView?.superview === view { view.webView?.removeFromSuperview() }
        view.webView = nil
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var trackedScroll: UIScrollView?
        private var offsetObservation: NSKeyValueObservation?
        private var lastY: CGFloat = 0
        private var travel: CGFloat = 0
        private var lastReportedCompact: Bool?

        func track(_ scroll: UIScrollView?) {
            guard trackedScroll !== scroll else { return }
            offsetObservation?.invalidate()
            offsetObservation = nil
            lastReportedCompact = nil
            trackedScroll?.panGestureRecognizer.removeTarget(self, action: #selector(pagePan(_:)))
            trackedScroll = scroll
            scroll?.panGestureRecognizer.addTarget(self, action: #selector(pagePan(_:)))
            offsetObservation = scroll?.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
                MainActor.assumeIsolated {
                    self?.checkScrollBounds(scrollView)
                }
            }
        }

        private func checkScrollBounds(_ scroll: UIScrollView) {
            let top = -scroll.adjustedContentInset.top
            let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
            let offset = scroll.contentOffset.y
            if bottom - top <= 56 || offset <= top + 2 {
                travel = 0
                if lastReportedCompact != false {
                    lastReportedCompact = false
                    container?.onScroll(false)
                }
            }
        }

        @objc private func pagePan(_ pan: UIPanGestureRecognizer) {
            guard let scroll = trackedScroll else { return }
            let y = pan.translation(in: scroll).y
            if pan.state == .began {
                travel = 0
                lastY = y
                return
            }
            defer { lastY = y }
            guard pan.state == .changed, !scroll.isZooming, pan.numberOfTouches == 1 else { return }
            let top = -scroll.adjustedContentInset.top
            let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
            let offset = scroll.contentOffset.y
            guard bottom - top > 56, offset > top + 2 else {
                travel = 0
                if lastReportedCompact != false {
                    lastReportedCompact = false
                    container?.onScroll(false)
                }
                return
            }
            let delta = lastY - y
            if offset > bottom + 1 {
                travel = 0
                return
            }
            if travel * delta < 0 { travel = 0 }
            travel += delta
            if travel >= 26 || travel <= -10 {
                let compact = travel > 0
                lastReportedCompact = compact
                container?.onScroll(compact)
                travel = 0
            }
        }

        var container: WebViewContainer?
        private let backdrop = UIImageView()
        private var panGeneration = 0

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let container else { return false }
            return container.swipeEnabled && container.tab.canReturnToOpener
        }

        @objc func handlePan(_ pan: UIScreenEdgePanGestureRecognizer) {
            guard let container, let host = pan.view else { return }
            let webView = container.tab.webView
            let width = host.bounds.width
            let x = min(max(0, pan.translation(in: host).x), width)
            switch pan.state {
            case .began:
                panGeneration &+= 1
                backdrop.image = container.tab.opener?.snapshot
                    ?? container.tab.opener.flatMap { TabPreviewCache.image(for: $0.previewID) }
                    ?? container.tab.opener?.startPageSnapshot
                backdrop.contentMode = .scaleAspectFill
                backdrop.clipsToBounds = true
                backdrop.backgroundColor = .systemBackground
                backdrop.frame = host.bounds
                backdrop.transform = CGAffineTransform(translationX: -width * 0.3, y: 0)
                host.insertSubview(backdrop, belowSubview: webView)
                webView.layer.shadowColor = UIColor.black.cgColor
                webView.layer.shadowOpacity = 0.18
                webView.layer.shadowRadius = 12
            case .changed:
                webView.transform = CGAffineTransform(translationX: x, y: 0)
                backdrop.transform = CGAffineTransform(translationX: (x - width) * 0.3, y: 0)
            case .ended, .cancelled, .failed:
                let token = panGeneration
                let commit = pan.state == .ended && (x > width * 0.35 || pan.velocity(in: host).x > 600)
                UIView.animate(springDuration: 0.35, bounce: 0) {
                    webView.transform = commit ? CGAffineTransform(translationX: width, y: 0) : .identity
                    self.backdrop.transform = .identity
                } completion: { _ in
                    webView.layer.shadowOpacity = 0
                    if commit { container.returnToOpener() }
                    DispatchQueue.main.async {
                        guard self.panGeneration == token else { return }
                        webView.transform = .identity
                        self.backdrop.removeFromSuperview()
                    }
                }
            default:
                break
            }
        }
    }
}

private struct ActivePageView: View {
    @Environment(BrowserStore.self) private var store
    let tab: BrowserTab?
    let insets: EdgeInsets
    let swipeEnabled: Bool
    let swipeEdge: Edge
    let useSlideTransition: Bool
    let reduceMotion: Bool
    let onScroll: (Bool) -> Void
    let onReturnToOpener: (BrowserTab) -> Void
    let onOpenURL: (URL) -> Void

    var body: some View {
        ZStack {
            if let tab {
                ZStack {
                    if !tab.needsRestore {
                        WebViewContainer(tab: tab, insets: insets, swipeEnabled: swipeEnabled, onScroll: onScroll) {
                            onReturnToOpener(tab)
                        }
                        .allowsHitTesting(tab.url != nil && tab.loadError == nil)
                    } else {
                        Color(.systemBackground)
                    }
                    if tab.url != nil, tab.loadError == nil, !tab.hasCommittedPage,
                       let preview = tab.snapshot ?? TabPreviewCache.image(for: tab.previewID) {
                        TabSnapshot(image: preview)
                            .allowsHitTesting(false)
                            .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeOut(duration: 0.15))))
                    }
                    if tab.url == nil {
                        StartPage(open: onOpenURL)
                            .safeAreaPadding(insets)
                            .contentShape(.interaction, StartPageTouchArea(insets: insets))
                    } else if let error = tab.loadError {
                        PageErrorView(
                            error: error,
                            retry: { tab.retryLoad() },
                            continueInsecure: error.isCertificateError ? { tab.continuePastCertificateError() } : nil
                        )
                        .safeAreaPadding(insets)
                    }
                }
                .id(tab.id)
                .task(id: tab.id) {
                    if tab.url != nil && !tab.hasCommittedPage {
                        store.loadPreviewIfNeeded(for: tab)
                    }
                }
                .transition(
                    useSlideTransition
                        ? (reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .move(edge: swipeEdge),
                                removal: .move(edge: swipeEdge == .trailing ? .leading : .trailing)
                            ))
                        : .identity
                )
            }
        }
    }
}

// Let tiles scroll behind the glass without taking taps or long presses there.
private struct StartPageTouchArea: Shape {
    let insets: EdgeInsets

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY + insets.top, width: rect.width,
                    height: max(0, rect.height - insets.top - insets.bottom)))
    }
}

private struct PageErrorView: View {
    let error: PageLoadError
    let retry: () -> Void
    var continueInsecure: (() -> Void)?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: error.isOffline ? "wifi.slash" : (error.isCertificateError ? "lock.trianglebadge.exclamationmark" : "exclamationmark.circle"))
                    .font(.system(size: 40, weight: .medium))
                    .foregroundStyle(error.isCertificateError ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                Text(error.title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text(error.message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                HStack(spacing: 12) {
                    Button("Try Again", action: retry)
                        .buttonStyle(.glassProminent)
                    if let continueInsecure {
                        Button("Visit Anyway", action: continueInsecure)
                            .buttonStyle(.glass)
                    }
                }
                .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .containerRelativeFrame(.vertical, alignment: .center)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color(.systemBackground))
        .task(id: error) {
            guard error.isOffline else { return }
            // A fresh error with a working connection means retrying now would only fail again.
            var canRetry = Date.now.timeIntervalSince(error.date) > 5
            for await path in NWPathMonitor() {
                if path.status != .satisfied {
                    canRetry = true
                } else if canRetry {
                    // Wi-Fi reports ready slightly before requests succeed.
                    try? await Task.sleep(for: .milliseconds(500))
                    if !Task.isCancelled { retry() }
                    return
                }
            }
        }
    }
}

private struct AddressPillContent: View {
    let store: BrowserStore
    let motion: PillMotion
    let pillWidth: CGFloat
    let labelFor: (BrowserTab?) -> String
    var onEdit: () -> Void = {}
    var onPageMenu: () -> Void = {}
    var onReload: () -> Void = {}

    var body: some View {
        let dragX = motion.dragX
        let active = motion.pinnedTab ?? store.activeTab
        let neighbor: BrowserTab? = motion.pinnedNeighbor ?? (dragX < 0 ? store.adjacentTab(1) : store.adjacentTab(-1))
        let showsNewTab = dragX < 0 && neighbor == nil && active?.url != nil
        let stride = pillWidth + 16
        ZStack {
            pillLabel(for: active, interactive: dragX == 0 && motion.pinnedTab == nil)
                .offset(x: dragX)
            if dragX != 0, neighbor != nil || showsNewTab {
                pillLabel(for: neighbor, interactive: false)
                    .offset(x: dragX + (dragX < 0 ? stride : -stride))
            }
        }
    }

    private func pageMenuSymbol(for tab: BrowserTab) -> String {
        if tab.isReaderMode { return "doc.plaintext.fill" }
        if tab.isMuted { return "speaker.slash.fill" }
        if tab.url?.scheme == "http" { return "exclamationmark.triangle" }
        return "line.3.horizontal.decrease"
    }

    private func pillLabel(for tab: BrowserTab?, interactive: Bool) -> some View {
        let hasURL = tab?.url != nil
        return HStack(spacing: 2) {
            if interactive, let tab, hasURL {
                Button(action: onPageMenu) {
                    Image(systemName: pageMenuSymbol(for: tab))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(tab.isReaderMode ? AnyShapeStyle(.tint) : (tab.url?.scheme == "http" ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)))
                        .frame(width: 40, height: 48)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Page Menu")
            } else if store.privateMode && !hasURL {
                Image(systemName: "hand.raised.fill").font(.caption2).foregroundStyle(.secondary)
            }
            Button(action: onEdit) {
                HStack(spacing: 5) {
                    if store.privateMode && hasURL {
                        Image(systemName: "hand.raised.fill").font(.caption2).foregroundStyle(.secondary)
                    } else if tab?.url?.scheme == "https" && !interactive {
                        Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary)
                    }
                    Text(labelFor(tab))
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .foregroundStyle(hasURL ? .primary : .secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .allowsHitTesting(interactive)
            .accessibilityIdentifier("addressBar")
            .accessibilityLabel(labelFor(tab))
            .accessibilityHint("Double tap to enter an address or search")
            .accessibilityHidden(!interactive)
            if interactive, hasURL {
                Button(action: onReload) {
                    Image(systemName: tab?.isLoading == true ? "xmark" : "arrow.clockwise")
                        .font(.footnote.weight(.semibold))
                        .frame(width: 40, height: 48)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab?.isLoading == true ? "Stop Loading" : "Reload")
            }
        }
        .padding(.leading, interactive && hasURL ? 4 : 16)
        .padding(.trailing, interactive && hasURL ? 4 : 16)
        .frame(minWidth: 0, maxWidth: .infinity)
        .frame(height: 48)
    }
}

private struct BrowserAccessibility: ViewModifier {
    let motion: SwitcherMotion

    func body(content: Content) -> some View {
        content.accessibilityHidden(motion.isOpen)
    }
}

private struct SwitcherRevealLayer: View {
    let motion: SwitcherMotion
    let reduceMotion: Bool
    let dismiss: () -> Void

    var body: some View {
        if motion.isOpen || motion.isPresented || motion.lift > 0 {
            TabsView(overview: motion.isOpen || reduceMotion ? 1 : 0, isOpen: motion.isOpen, presenting: motion.isPresented, dismiss: dismiss)
                .onPreferenceChange(TabPreviewFrames.self) { motion.previews = $0 }
                .opacity(motion.isOpen ? 1 : 0)
                .allowsHitTesting(motion.isOpen)
                .accessibilityHidden(!motion.isOpen)
        }
    }
}

private struct PageLiftModifier: ViewModifier {
    let motion: SwitcherMotion
    let tab: BrowserTab?
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            let bounds = proxy.frame(in: .global)
            let preview = tab.flatMap { motion.previews[$0.id] }
            content
                .frame(width: proxy.size.width, height: proxy.size.height)
                .overlay {
                    if needsPreview, let image = tab?.snapshot {
                        TabSnapshot(image: image)
                            .allowsHitTesting(false)
                            .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeOut(duration: 0.15))))
                    }
                }
                .modifier(PageLift(
                    lift: motion.lift, overview: motion.isOpen ? 1 : 0,
                    bounds: bounds, preview: preview, reduceMotion: reduceMotion
                ))
                .allowsHitTesting(!motion.isOpen && !needsPreview)
        }
        .onChange(of: needsPreview) { _, needed in
            if !needed { motion.returningTabID = nil }
        }
    }

    // A restored tab can still be blank when the spring finishes.
    private var needsPreview: Bool {
        guard let tab, motion.returningTabID == tab.id else { return false }
        return motion.isPresented || (tab.isLoading && !tab.hasCommittedPage && tab.snapshot != nil)
    }
}

private struct PageLift: ViewModifier {
    let lift: CGFloat
    let overview: CGFloat
    let bounds: CGRect
    let preview: CGRect?
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        // Keep the bottom edge under the finger, then dock in the measured preview on release.
        let height = max(1, bounds.height)
        let limit = height * 0.28
        let excess = max(0, lift - limit)
        let distance = reduceMotion ? 0 : min(lift, limit) + excess / (1 + excess / (height * 0.06))
        let target = preview.flatMap { bounds.intersects($0) && !$0.isEmpty ? $0 : nil }
        let card = target ?? bounds
        let progress = reduceMotion ? 0 : overview
        let cardScale = card.width / max(1, bounds.width)
        let scale = max(0.1, 1 - 1.4 * distance / height + (cardScale - 1) * progress)
        let crop = max(0, height * cardScale - card.height) * progress / scale
        let radius = min(48, distance * 2 + 18 * progress / scale)
        content
            .clipShape(PageClip(crop: crop, radius: radius))
            .background {
                if distance > 0 {
                    LiftNeighbors()
                        .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeOut(duration: 0.1))))
                }
            }
            .scaleEffect(scale, anchor: .top)
            .offset(x: (card.midX - bounds.midX) * progress,
                    y: distance * 0.4 + (card.minY - bounds.minY) * progress)
            .modifier(PageHandoff(overview: overview, crossfade: reduceMotion || target == nil))
    }
}

// Only the handoff threshold needs per-frame SwiftUI updates. Let the system animate the transforms.
private struct PageHandoff: ViewModifier, Animatable {
    var overview: CGFloat
    let crossfade: Bool

    var animatableData: CGFloat {
        get { overview }
        set { overview = newValue }
    }

    func body(content: Content) -> some View {
        content.opacity(crossfade ? 1 - overview : (overview < 0.995 ? 1 : 0))
    }
}

private struct LiftNeighbors: View {
    @Environment(BrowserStore.self) private var store

    var body: some View {
        GeometryReader { proxy in
            ForEach([-1, 1], id: \.self) { direction in
                if let neighbor = store.adjacentTab(direction),
                   let image = neighbor.snapshot ?? TabPreviewCache.image(for: neighbor.previewID) {
                    TabSnapshot(image: image)
                        .clipShape(.rect(cornerRadius: 48, style: .continuous))
                        .offset(x: CGFloat(direction) * (proxy.size.width + 36))
                }
            }
        }
        .onAppear {
            for direction in [-1, 1] {
                if let neighbor = store.adjacentTab(direction) {
                    store.loadPreviewIfNeeded(for: neighbor)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct PageClip: Shape {
    var crop: CGFloat
    var radius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(crop, radius) }
        set { crop = newValue.first; radius = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        var visible = rect
        visible.size.height = max(0, rect.height - crop)
        return RoundedRectangle(cornerRadius: max(0, radius), style: .continuous).path(in: visible)
    }
}

// Capture touches in the spaces between glass controls without competing with their gestures.
private struct ChromeTouchShield: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ view: UIView, context: Context) {}
}

private struct BottomBarLiftModifier: ViewModifier {
    let motion: SwitcherMotion

    func body(content: Content) -> some View {
        let fraction = motion.isOpen ? 1 : min(1, motion.lift / 44)
        content
            .opacity(1 - fraction)
            .allowsHitTesting(!motion.isOpen)
    }
}

private struct BrowserKeyboardShortcuts: View {
    @Environment(BrowserStore.self) private var store
    let onFocusAddress: () -> Void
    let onOpenHistory: () -> Void
    let onDismissSwitcher: () -> Void

    private var tab: BrowserTab? { store.activeTab }

    var body: some View {
        Group {
            Button("") { guard !store.isLocked else { return }; onDismissSwitcher(); store.newTab(); onFocusAddress() }.keyboardShortcut("t", modifiers: .command)
            Button("") { guard !store.isLocked else { return }; if let tab { store.close(tab) } }.keyboardShortcut("w", modifiers: .command)
            Button("") { guard !store.isLocked else { return }; onFocusAddress() }.keyboardShortcut("l", modifiers: .command)
            Button("") { guard !store.isLocked else { return }; tab?.retryLoad() }.keyboardShortcut("r", modifiers: .command)
            Button("") { guard !store.isLocked else { return }; onDismissSwitcher(); tab?.stopInspecting(); tab?.findOnPage() }.keyboardShortcut("f", modifiers: .command)
            Button("") { guard !store.isLocked else { return }; if let tab { store.goBack(in: tab) } }.keyboardShortcut("[", modifiers: .command)
            Button("") { guard !store.isLocked else { return }; tab?.webView.goForward() }.keyboardShortcut("]", modifiers: .command)
            Button("") { guard !store.isLocked else { return }; onDismissSwitcher(); store.reopenClosedTab() }.keyboardShortcut("t", modifiers: [.command, .shift])
            Button("") { guard !store.isLocked else { return }; onDismissSwitcher(); store.setPrivateMode(true); store.newTab(); onFocusAddress() }.keyboardShortcut("n", modifiers: [.command, .shift])
            Button("") { guard !store.isLocked else { return }; tab?.toggleReaderMode() }.keyboardShortcut("r", modifiers: [.command, .shift])
            Button("") {
                guard !store.isLocked else { return }
                if let tab, let url = tab.url {
                    store.bookmarks.toggleBookmark(title: tab.title, url: url)
                    store.showToast(store.bookmarks.isBookmarked(url) ? "Bookmarked" : "Removed Bookmark")
                }
            }.keyboardShortcut("d", modifiers: .command)
            Button("") { guard !store.isLocked else { return }; onOpenHistory() }.keyboardShortcut("y", modifiers: .command)
            Button("") { guard !store.isLocked else { return }; if let tab { store.stepZoom(for: tab, direction: 1) } }.keyboardShortcut("+", modifiers: .command)
            Button("") { guard !store.isLocked else { return }; if let tab { store.stepZoom(for: tab, direction: -1) } }.keyboardShortcut("-", modifiers: .command)
            Button("") { guard !store.isLocked else { return }; if let tab { store.stepZoom(for: tab, direction: 0) } }.keyboardShortcut("0", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ClassicToolbarView: View {
    @Binding var menuOpen: Bool
    @Environment(BrowserStore.self) private var store
    let onBack: () -> Void
    let onOpenBookmarks: () -> Void
    let onOpenTabs: () -> Void
    let onNewTab: () -> Void
    let onOpenSheet: (BrowserSheet) -> Void

    private var tab: BrowserTab? { store.activeTab }

    var body: some View {
        let canGoBack = tab.map { $0.canGoBack || $0.canReturnToOpener } ?? false
        let canGoForward = tab?.canGoForward == true
        HStack(spacing: 0) {
            Group {
                NavIconButton(systemName: "chevron.backward", disabled: !canGoBack, width: 48, action: onBack)
                    .accessibilityLabel("Back")
                    .contextMenu { historyItems(forward: false) }

                Spacer(minLength: 0)

                NavIconButton(systemName: "chevron.forward", disabled: !canGoForward, width: 48) {
                    tab?.webView.goForward()
                }
                .accessibilityLabel("Forward")
                .contextMenu { historyItems(forward: true) }

                Spacer(minLength: 0)

                if let url = tab?.url {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 48, height: 48)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Share")
                } else {
                    NavIconButton(systemName: "square.and.arrow.up", disabled: true, width: 48) {}
                        .accessibilityLabel("Share")
                }

                Spacer(minLength: 0)

                NavIconButton(systemName: "books.vertical", width: 48, action: onOpenBookmarks)
                    .accessibilityLabel("Library")

                Spacer(minLength: 0)

                Button(action: onOpenTabs) {
                    Image(systemName: "square.on.square")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 48, height: 48)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Tabs, \(store.visibleTabs.count) open")
                .contextMenu {
                    Button(action: onNewTab) { Label("New Tab", systemImage: "plus") }
                    Button { store.setPrivateMode(!store.privateMode) } label: {
                        Label(store.privateMode ? "Exit Private Browsing" : "Private Browsing", systemImage: "hand.raised")
                    }
                    if let tab {
                        Button(role: .destructive) { store.close(tab) } label: { Label("Close This Tab", systemImage: "xmark") }
                    }
                }
            }
            .allowsHitTesting(!menuOpen)

            Spacer(minLength: 0)

            BrowserMoreMenu(
                menuOpen: $menuOpen,
                isCircleGlass: false,
                onNewTab: onNewTab,
                onOpenSwitcher: onOpenTabs,
                onOpenSheet: onOpenSheet
            )
        }
        .padding(.horizontal, 6)
        .frame(height: 48)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    @ViewBuilder
    private func historyItems(forward: Bool) -> some View {
        let webView = tab?.webView
        let list = webView?.backForwardList
        let items = forward ? (list?.forwardList ?? []) : Array((list?.backList ?? []).reversed())
        ForEach(Array(items.prefix(20)), id: \.self) { item in
            Button(item.title?.isEmpty == false ? item.title! : (item.url.host() ?? item.url.absoluteString)) {
                webView?.go(to: item)
            }
        }
    }
}

private struct BrowserMoreMenu: View {
    @Environment(BrowserStore.self) private var store
    @Binding var menuOpen: Bool
    let isCircleGlass: Bool
    let onNewTab: () -> Void
    let onOpenSwitcher: () -> Void
    let onOpenSheet: (BrowserSheet) -> Void

    private var tab: BrowserTab? { store.activeTab }

    var body: some View {
        let button = MoreMenuButton(isOpen: $menuOpen, elements: elements)
            .frame(width: 48, height: 48)

        if isCircleGlass {
            button
                .glassEffect(.regular.interactive(), in: .circle)
                .anchorPreference(key: DownloadDotAnchorKey.self, value: .bounds) { store.downloads.runningCount > 0 ? $0 : nil }
        } else {
            button
        }
    }

    private func elements() -> [UIMenuElement] {
        var groups: [UIMenuElement] = []
        if let tab, let url = tab.url { groups.append(quickActions(tab: tab, url: url)) }
        groups.append(section([
            item(store.privateMode ? "New Private Tab" : "New Tab", "plus", action: onNewTab),
            item("Show All Tabs (\(store.visibleTabs.count))", "square.on.square", action: onOpenSwitcher),
            item("Private Browsing", "hand.raised", state: store.privateMode ? .on : .off) {
                withAnimation(.smooth) { store.setPrivateMode(!store.privateMode) }
            }
        ]))
        var library = [item("Library", "books.vertical") { onOpenSheet(.library) }]
        if store.downloads.runningCount > 0 {
            library.append(item("Downloads (\(store.downloads.runningCount))", "arrow.down.circle") { onOpenSheet(.downloads) })
        }
        groups.append(section(library))
        if let tab, tab.url != nil {
            groups.append(section([
                item("Find on Page", "text.magnifyingglass") {
                    tab.stopInspecting()
                    tab.findOnPage()
                },
                item("Page Options", "slider.horizontal.3") { onOpenSheet(.pageMenu) }
            ]))
        }
        if !store.extensions.enabled.isEmpty {
            groups.append(section(store.extensions.enabled.map { ext in
                let icon = store.extensions.action(for: ext)?.icon(for: CGSize(width: 24, height: 24)) ?? ext.icon
                return UIAction(title: ext.name, image: icon ?? UIImage(systemName: "puzzlepiece.extension")) { _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { store.extensions.performAction(ext) }
                }
            }))
        }
        groups.append(section([item("Settings", "gearshape") { onOpenSheet(.settings) }]))
        return groups
    }

    private func quickActions(tab: BrowserTab, url: URL) -> UIMenu {
        let bookmarked = store.bookmarks.isBookmarked(url)
        let favorite = store.bookmarks.isFavorite(url)
        let inReadingList = store.readingList.contains(url)
        let menu = section([
            item(bookmarked ? "Bookmarked" : "Bookmark", bookmarked ? "bookmark.fill" : "bookmark") {
                store.bookmarks.toggleBookmark(title: tab.title, url: url)
                store.showToast(bookmarked ? "Removed Bookmark" : "Bookmarked")
            },
            item(favorite ? "Favorited" : "Favorite", favorite ? "star.fill" : "star") {
                store.bookmarks.toggleFavorite(title: tab.title, url: url)
                store.showToast(favorite ? "Removed from Favorites" : "Added to Favorites")
            },
            item(inReadingList ? "In Reading List" : "Read Later", "eyeglasses") {
                if inReadingList {
                    store.readingList.remove(url: url)
                    store.showToast("Removed from Reading List")
                } else {
                    store.addToReadingList(tab)
                }
            },
            item("Share", "square.and.arrow.up") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { Share.present([url]) }
            }
        ])
        menu.preferredElementSize = .medium
        return menu
    }

    private func section(_ children: [UIMenuElement]) -> UIMenu {
        UIMenu(options: .displayInline, children: children)
    }

    private func item(_ title: String, _ icon: String, state: UIMenuElement.State = .off, action: @escaping () -> Void) -> UIAction {
        UIAction(title: title, image: UIImage(systemName: icon), state: state) { _ in action() }
    }
}

// SwiftUI's Menu can't report when it's open, and the bar must ignore touches while the menu covers it.
private struct MoreMenuButton: UIViewRepresentable {
    @Binding var isOpen: Bool
    let elements: () -> [UIMenuElement]

    func makeUIView(context: Context) -> MenuButton {
        let button = MenuButton(type: .system)
        let symbol = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        button.setImage(UIImage(systemName: "ellipsis", withConfiguration: symbol), for: .normal)
        button.tintColor = .label
        button.accessibilityLabel = "More"
        button.showsMenuAsPrimaryAction = true
        button.preferredMenuElementOrder = .fixed
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak button] completion in
            completion(button?.elements() ?? [])
        }])
        return button
    }

    func updateUIView(_ button: MenuButton, context: Context) {
        button.elements = elements
        button.onOpenChange = { isOpen = $0 }
    }

    static func dismantleUIView(_ button: MenuButton, coordinator: ()) {
        guard button.isMenuOpen else { return }
        DispatchQueue.main.async { button.setMenuOpen(false) }
    }

    final class MenuButton: UIButton {
        var elements: () -> [UIMenuElement] = { [] }
        var onOpenChange: (Bool) -> Void = { _ in }
        private(set) var isMenuOpen = false

        func setMenuOpen(_ open: Bool) {
            isMenuOpen = open
            onOpenChange(open)
        }

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
            super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
            setMenuOpen(true)
        }

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
            super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
            if let animator {
                animator.addCompletion { [weak self] in self?.setMenuOpen(false) }
            } else {
                setMenuOpen(false)
            }
        }
    }
}

private struct DownloadDotAnchorKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

private struct DownloadDot: View {
    var body: some View {
        Color.clear
            .frame(width: 12, height: 12)
            .glassEffect(.regular.tint(.accentColor), in: .circle)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct AddressTextField: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let selectAll: Bool
    let pasteImage: (NSItemProvider) -> Void
    let submit: () -> Void

    func makeUIView(context: Context) -> Field {
        let field = Field()
        field.accessibilityIdentifier = "addressField"
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.keyboardType = .webSearch
        field.returnKeyType = .go
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.addTarget(field, action: #selector(Field.changed), for: .editingChanged)
        field.addTarget(field, action: #selector(Field.didSubmit), for: .editingDidEndOnExit)
        return field
    }

    func updateUIView(_ field: Field, context: Context) {
        field.input = self
        if field.text != text && field.markedTextRange == nil { field.text = text }
        field.placeholder = placeholder
        field.focusIfNeeded()
    }

    final class Field: UITextField {
        var input: AddressTextField?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            focusIfNeeded()
        }

        func focusIfNeeded() {
            guard window != nil, !isFirstResponder, input != nil else { return }
            if becomeFirstResponder(), input?.selectAll == true, hasText { selectAll(nil) }
        }

        @objc func changed() { input?.text = text ?? "" }
        @objc func didSubmit() { input?.submit() }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)), UIPasteboard.general.hasImages { return true }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            let board = UIPasteboard.general
            if board.hasImages, let provider = board.itemProviders.first(where: {
                $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            }) {
                input?.pasteImage(provider)
            } else {
                super.paste(sender)
            }
        }
    }
}

private struct ImageSearchControls<Content: View>: View {
    let attach: (SearchImage) -> Void
    let content: (@escaping (NSItemProvider) -> Void) -> Content
    @State private var camera = false
    @State private var photos = false
    @State private var files = false
    @State private var photo: PhotosPickerItem?
    @State private var failed = false
    @State private var busy = false
    @State private var cameraUnavailable = false
    @State private var preparation: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 7) {
            Menu {
                Button("Camera", systemImage: "camera", action: takePhoto)
                Button("Photos", systemImage: "photo.on.rectangle") { photos = true }
                Button("Files", systemImage: "folder") { files = true }
            } label: {
                Group {
                    if busy { ProgressView() } else { Image(systemName: "plus").font(.title3) }
                }
                .frame(width: 48, height: 48).contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("Add Image")
            content { provider in
                guard !busy else { return }
                prepare {
                    try await withCheckedThrowingContinuation { continuation in
                        provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, error in
                            if let error { continuation.resume(throwing: error) }
                            else { continuation.resume(returning: data) }
                        }
                    }
                }
            }
        }
        .disabled(busy)
        .onDisappear { preparation?.cancel() }
        .photosPicker(isPresented: $photos, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            prepare { try await item.loadTransferable(type: Data.self) }
        }
        .fileImporter(isPresented: $files, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url):
                prepare {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    return try Data(contentsOf: url, options: .mappedIfSafe)
                }
            case .failure: failed = true
            }
        }
        .fullScreenCover(isPresented: $camera) {
            SearchCamera { image in
                camera = false
                if let image { prepare { image.jpegData(compressionQuality: 0.95) } }
            }.ignoresSafeArea()
        }
        .alert("Camera Unavailable", isPresented: $cameraUnavailable) {
            Button("OK", role: .cancel) {}
        } message: { Text("Check camera access in Settings or choose an image from Photos or Files.") }
        .alert("Couldn’t Read Image", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: { Text("Choose another image and try again.") }
    }

    private func takePhoto() {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            cameraUnavailable = true
            return
        }
        Task {
            camera = await AVCaptureDevice.requestAccess(for: .video)
            cameraUnavailable = !camera
        }
    }

    private func prepare(_ read: @escaping @Sendable () async throws -> Data?) {
        busy = true
        preparation = Task {
            defer { busy = false }
            let image = await Task.detached(priority: .userInitiated) {
                guard let data = try? await read() else { return nil as SearchImage? }
                return SearchImage(data)
            }.value
            guard !Task.isCancelled else { return }
            if let image { attach(image) } else { failed = true }
        }
    }
}

private nonisolated struct SearchImage: Sendable {
    let thumbnail: UIImage
    private let body: Data
    private let boundary = UUID().uuidString

    init?(_ data: Data) {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.9) else { return nil }
        thumbnail = UIImage(cgImage: image).preparingThumbnail(of: CGSize(width: 128, height: 128)) ?? UIImage(cgImage: image)
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"encoded_image\"; filename=\"image.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
        body.append(jpeg)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        self.body = body
    }

    func request(for text: String) -> URLRequest {
        var components = URLComponents(string: "https://lens.google.com/v3/upload")!
        var items = [
            URLQueryItem(name: "ep", value: "ccm"),
            URLQueryItem(name: "st", value: String(Int64(Date().timeIntervalSince1970 * 1000)))
        ]
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            items.append(URLQueryItem(name: "q", value: query))
            items.append(URLQueryItem(name: "lns_mode", value: "mu"))
        }
        components.queryItems = items
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }
}

private struct SearchCamera: UIViewControllerRepresentable {
    let finish: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let finish: (UIImage?) -> Void
        init(_ finish: @escaping (UIImage?) -> Void) { self.finish = finish }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finish(nil) }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            finish(info[.originalImage] as? UIImage)
        }
    }
}

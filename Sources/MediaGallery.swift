import AVKit
import Combine
import ImageIO
import QuickLookThumbnailing
import SwiftUI

struct ViewerItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let kind: MediaKind
    let isLocal: Bool
    var title: String { url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent }
}

struct ViewerSession: Identifiable {
    let id = UUID()
    var items: [ViewerItem]
    var index: Int
    var referer: URL?
}

private actor MediaGate {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func withSlot<T: Sendable>(_ work: @Sendable () async -> T) async -> T {
        while running >= limit {
            await withCheckedContinuation { waiters.append($0) }
        }
        running += 1
        defer {
            running -= 1
            if !waiters.isEmpty { waiters.removeFirst().resume() }
        }
        return await work()
    }
}

nonisolated enum MediaLoader {
    nonisolated(unsafe) private static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 180
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    nonisolated(unsafe) private static let durations: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 300
        return cache
    }()
    nonisolated(unsafe) private static let fileInfos: NSCache<NSString, NSArray> = {
        let cache = NSCache<NSString, NSArray>()
        cache.countLimit = 300
        return cache
    }()
    private static let thumbGate = MediaGate(limit: 4)
    private static let durationGate = MediaGate(limit: 3)

    static func clearMemory() {
        images.removeAllObjects()
        durations.removeAllObjects()
        fileInfos.removeAllObjects()
    }

    static func invalidate(_ url: URL) {
        for size in [120, 160, 480] {
            images.removeObject(forKey: "thumb:\(url.path)#\(size)" as NSString)
        }
        for maxPixel in [480, 3200] {
            images.removeObject(forKey: "\(url.absoluteString)#\(maxPixel)" as NSString)
        }
        images.removeObject(forKey: "frame:\(url.absoluteString)" as NSString)
        durations.removeObject(forKey: url.absoluteString as NSString)
        fileInfos.removeObject(forKey: url.path as NSString)
    }

    static func cachedThumbnail(for url: URL, size: CGFloat) -> UIImage? {
        images.object(forKey: "thumb:\(url.path)#\(Int(size))" as NSString)
    }

    static func cachedDuration(of url: URL) -> Double? {
        durations.object(forKey: url.absoluteString as NSString)?.doubleValue
    }

    static func cachedFileInfo(for url: URL) -> (size: String?, date: String?)? {
        guard let hit = fileInfos.object(forKey: url.path as NSString), hit.count == 2 else { return nil }
        let size = hit[0] as? String
        let created = hit[1] as? Date
        return (size, created?.formatted(.relative(presentation: .named)))
    }

    private static func imageCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage { return cg.bytesPerRow * cg.height }
        return Int(image.size.width * image.size.height * image.scale * image.scale * 4)
    }

    private static func downsample(_ source: CGImageSource, maxPixel: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    @concurrent static func image(at url: URL, referer: URL?, maxPixel: Int, cacheToDisk: Bool = true) async -> UIImage? {
        let cacheKey = "\(url.absoluteString)#\(maxPixel)"
        if cacheToDisk, let hit = images.object(forKey: cacheKey as NSString) { return hit }
        let result: UIImage?
        if url.isFileURL {
            result = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { downsample($0, maxPixel: maxPixel) }
        } else if cacheToDisk, let cached = MediaDiskCache.cachedFile(for: url) {
            result = CGImageSourceCreateWithURL(cached.fileURL as CFURL, nil).flatMap { downsample($0, maxPixel: maxPixel) }
        } else {
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            if let referer { request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer") }
            guard let (data, response) = try? await ProfileStorage.anonymousNetwork.data(for: request) else { return nil }
            let okStatus = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? true
            guard okStatus else { return nil }
            result = CGImageSourceCreateWithData(data as CFData, nil).flatMap { downsample($0, maxPixel: maxPixel) }
            if result != nil && cacheToDisk {
                MediaDiskCache.store(data: data, for: url, response: response)
            }
        }
        if let result, cacheToDisk { images.setObject(result, forKey: cacheKey as NSString, cost: imageCost(result)) }
        return result
    }

    @concurrent static func thumbnail(for url: URL, size: CGFloat) async -> UIImage? {
        let cacheKey = "thumb:\(url.path)#\(Int(size))"
        if let hit = images.object(forKey: cacheKey as NSString) { return hit }
        return await thumbGate.withSlot {
            if Task.isCancelled { return nil }
            if let hit = images.object(forKey: cacheKey as NSString) { return hit }
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: size, height: size), scale: 2, representationTypes: .thumbnail)
            guard let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else { return nil }
            let image = representation.uiImage
            images.setObject(image, forKey: cacheKey as NSString, cost: imageCost(image))
            return image
        }
    }

    @concurrent static func duration(of url: URL) async -> Double? {
        let cacheKey = url.absoluteString
        if let hit = durations.object(forKey: cacheKey as NSString) { return hit.doubleValue }
        return await durationGate.withSlot {
            if Task.isCancelled { return nil }
            if let hit = durations.object(forKey: cacheKey as NSString) { return hit.doubleValue }
            guard let time = try? await AVURLAsset(url: url).load(.duration), time.isNumeric else { return nil }
            let seconds = time.seconds
            guard seconds.isFinite, seconds > 0 else { return nil }
            durations.setObject(NSNumber(value: seconds), forKey: cacheKey as NSString)
            return seconds
        }
    }

    @concurrent static func videoFrame(at url: URL, referer: URL?, cacheInMemory: Bool = true) async -> UIImage? {
        let key = "frame:\(url.absoluteString)" as NSString
        if cacheInMemory, let hit = images.object(forKey: key) { return hit }
        var options: [String: Any]?
        if let referer { options = ["AVURLAssetHTTPHeaderFieldsKey": ["Referer": referer.absoluteString]] }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url, options: options))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        guard let result = try? await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600)) else { return nil }
        let image = UIImage(cgImage: result.image)
        if cacheInMemory { images.setObject(image, forKey: key, cost: imageCost(image)) }
        return image
    }

    @concurrent static func preparePlayerItem(url: URL, isLocal: Bool, referer: URL?, isPrivate: Bool = false, cookieHeader: String? = nil, userAgent: String? = nil) async -> AVPlayerItem? {
        let asset: AVURLAsset
        var localPlayback = isLocal
        if isLocal {
            asset = AVURLAsset(url: url)
        } else if !isPrivate, !StreamDownloader.isPlaylist(url),
                  let caching = CachingResourceLoader.asset(for: url, referer: referer, cookieHeader: cookieHeader, userAgent: userAgent) {
            asset = caching
            localPlayback = MediaDiskCache.cachedFile(for: url) != nil
        } else {
            var headers: [String: String] = [:]
            if let referer { headers["Referer"] = referer.absoluteString }
            if let userAgent, !userAgent.isEmpty { headers["User-Agent"] = userAgent }
            if let cookieHeader, !cookieHeader.isEmpty { headers["Cookie"] = cookieHeader }
            let options: [String: Any]? = headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers]
            asset = AVURLAsset(url: url, options: options)
        }
        do {
            let (isPlayable, _) = try await asset.load(.isPlayable, .duration)
            if !isPlayable && !StreamDownloader.isPlaylist(url) { return nil }
        } catch {
            if isLocal { return nil }
        }
        let item = AVPlayerItem(asset: asset)
        if localPlayback { item.preferredForwardBufferDuration = 5 }
        return item
    }

    @concurrent static func configurePlaybackAudioSession() async -> AVAudioSession.Category? {
        let session = AVAudioSession.sharedInstance()
        let previous = session.category
        try? session.setCategory(.playback)
        try? session.setActive(true)
        return previous
    }

    @concurrent static func restoreAudioSession(category: AVAudioSession.Category?) async {
        guard let category else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(category)
    }

    @concurrent static func fileInfo(for url: URL) async -> (size: String?, date: String?) {
        let key = url.path as NSString
        if let hit = fileInfos.object(forKey: key), hit.count == 2 {
            let size = hit[0] as? String
            let created = hit[1] as? Date
            return (size, created?.formatted(.relative(presentation: .named)))
        }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
        let size = values?.fileSize.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        let created = values?.creationDate
        fileInfos.setObject([size ?? NSNull(), created ?? NSNull()] as NSArray, forKey: key)
        return (size, created?.formatted(.relative(presentation: .named)))
    }

    static func format(duration: Double) -> String {
        Duration.seconds(duration).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

struct LocalThumb: View {
    let url: URL
    var size: CGFloat = 160
    @State private var image: UIImage?
    @State private var loadedURL: URL?

    var body: some View {
        let cached = MediaLoader.cachedThumbnail(for: url, size: size)
        let shown = loadedURL == url ? (image ?? cached) : cached
        Color.clear
            .overlay {
                if let shown {
                    Image(uiImage: shown).resizable().scaledToFill()
                } else {
                    Rectangle().fill(.fill.tertiary)
                }
            }
            .clipped()
            .task(id: url) {
                loadedURL = url
                if let cached = MediaLoader.cachedThumbnail(for: url, size: size) {
                    image = cached
                    return
                }
                image = nil
                let next = await MediaLoader.thumbnail(for: url, size: size)
                if loadedURL == url { image = next }
            }
    }
}

struct RemoteThumb: View {
    let url: URL?
    var referer: URL?
    var isVideo = false
    var isPrivate = false
    @State private var image: UIImage?
    @State private var loadedURL: URL?

    var body: some View {
        let shown = loadedURL == url ? image : nil
        Color.clear
            .overlay {
                if let shown {
                    Image(uiImage: shown).resizable().scaledToFill()
                } else {
                    Rectangle().fill(.fill.tertiary)
                }
            }
            .clipped()
            .task(id: url) {
                loadedURL = url
                image = nil
                guard let url else { return }
                let next = isVideo
                    ? await MediaLoader.videoFrame(at: url, referer: referer, cacheInMemory: !isPrivate)
                    : await MediaLoader.image(at: url, referer: referer, maxPixel: 480, cacheToDisk: !isPrivate)
                if loadedURL == url { image = next }
            }
    }
}

struct DurationBadge: View {
    let url: URL
    @State private var seconds: Double?
    @State private var loadedURL: URL?

    var body: some View {
        let cached = MediaLoader.cachedDuration(of: url)
        let shown = loadedURL == url ? (seconds ?? cached) : cached
        HStack(spacing: 3) {
            Image(systemName: "play.fill").font(.system(size: 9))
            if let shown { Text(MediaLoader.format(duration: shown)).font(.caption2.monospacedDigit().weight(.semibold)) }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.black.opacity(0.55), in: .capsule)
        .padding(5)
        .accessibilityHidden(true)
        .task(id: url) {
            loadedURL = url
            if let cached = MediaLoader.cachedDuration(of: url) {
                seconds = cached
                return
            }
            seconds = nil
            let next = await MediaLoader.duration(of: url)
            if loadedURL == url { seconds = next }
        }
    }
}

struct MediaViewer: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var items: [ViewerItem]
    @State private var index: Int
    @State private var playback = VideoPlayback()
    @State private var chrome = true
    @State private var autoHid = false
    @State private var dismissDrag: CGFloat = 0
    @State private var priorAudioCategory: AVAudioSession.Category?
    @State private var activePiP = false
    @State private var deletingItem: ViewerItem?
    let referer: URL?
    var onDownload: ((ViewerItem) -> Void)?
    var onDelete: ((ViewerItem) -> Void)?

    init(session: ViewerSession, onDownload: ((ViewerItem) -> Void)? = nil, onDelete: ((ViewerItem) -> Void)? = nil) {
        _items = State(initialValue: session.items)
        _index = State(initialValue: min(max(session.index, 0), max(session.items.count - 1, 0)))
        referer = session.referer
        self.onDownload = onDownload
        self.onDelete = onDelete
    }

    private var current: ViewerItem? { items.indices.contains(index) ? items[index] : nil }

    var body: some View {
        ZStack {
            Color.black.opacity(1 - min(abs(dismissDrag) / 500, 0.7)).ignoresSafeArea()
            viewerContent
        }
        .overlay(alignment: .top) { topBar.modifier(ViewerChrome(visible: chrome)) }
        .overlay(alignment: .bottom) {
            if isVideo, playback.player != nil {
                VideoControls(playback: playback)
                    .modifier(ViewerChrome(visible: chrome))
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .top) {
            if let toast = store.toast {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.top, 58)
                    .allowsHitTesting(false)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .default : .smooth(duration: 0.2), value: chrome)
        .animation(reduceMotion ? .default : .spring(duration: 0.28, bounce: 0.05), value: store.toast)
        .onChange(of: store.toast) { _, newValue in
            if let newValue { UIAccessibility.post(notification: .announcement, argument: newValue) }
        }
        .statusBarHidden(!chrome)
        .environment(\.colorScheme, .dark)
        .sensoryFeedback(.selection, trigger: index)
        .onChange(of: index) { _, _ in
            dismissDrag = 0
            if autoHid { showChrome() }
        }
        .onChange(of: playback.ended) { _, ended in
            if ended { showChrome() }
        }
        .onChange(of: activePiP) { _, _ in showChrome() }
        .task(id: "\(index)#\(chrome)#\(playback.isPlaying)#\(playback.isScrubbing)#\(playback.interactions)#\(activePiP)") {
            guard isVideo, chrome, playback.isPlaying, !playback.isScrubbing, !activePiP, !voiceOver else { return }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            chrome = false
            autoHid = true
        }
        .confirmationDialog("Delete \(deletingItem?.title ?? "item")?", isPresented: Binding(
            get: { deletingItem != nil },
            set: { if !$0 { deletingItem = nil } }
        ), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let item = deletingItem {
                    deletingItem = nil
                    delete(item)
                }
            }
        }
        .alert("Already Downloaded", isPresented: Binding(
            get: { !store.downloads.duplicatePrompts.isEmpty },
            set: { if !$0 && !store.downloads.duplicatePrompts.isEmpty { store.downloads.resolveDuplicate(download: false) } }
        ), presenting: store.downloads.duplicatePrompts.first) { _ in
            Button("Download Again") { store.downloads.resolveDuplicate(download: true) }
            Button("Cancel", role: .cancel) { store.downloads.resolveDuplicate(download: false) }
        } message: { prompt in
            Text(prompt.message)
        }
        .task { priorAudioCategory = await MediaLoader.configurePlaybackAudioSession() }
        .onDisappear {
            guard !activePiP else { return }
            let previous = priorAudioCategory
            Task { await MediaLoader.restoreAudioSession(category: previous) }
        }
    }

    @ViewBuilder
    private var viewerContent: some View {
        if items.count == 1, let item = items.first {
            page(item, active: true)
                .ignoresSafeArea()
        } else {
            MediaPager(ids: items.map(\.id), index: $index) { position in
                page(items[position], active: position == index)
            }
            .ignoresSafeArea()
        }
    }

    @ViewBuilder
    private func page(_ item: ViewerItem, active: Bool) -> some View {
        if item.kind == .video {
            VideoPage(item: item, active: active, referer: referer, playback: playback, dismissDrag: dismissDrag, onTap: toggleChrome, onDrag: dragToDismiss, onPiPChanged: { activePiP = $0 })
        } else {
            ZoomableImage(item: item, active: active, referer: referer, dismissDrag: dismissDrag, onTap: toggleChrome, onDrag: dragToDismiss)
        }
    }

    private func toggleChrome() {
        chrome.toggle()
        autoHid = false
    }

    private func showChrome() {
        chrome = true
        autoHid = false
    }

    private func dragToDismiss(_ pan: UIPanGestureRecognizer) {
        let y = pan.translation(in: nil).y
        switch pan.state {
        case .began, .changed:
            dismissDrag = y
        case .ended where abs(y) > 110 || (abs(y) > 40 && abs(y + pan.velocity(in: nil).y * 0.2) > 360):
            dismiss()
        case .ended, .cancelled, .failed:
            withAnimation(reduceMotion ? .default : .spring(duration: 0.35, bounce: 0.15)) { dismissDrag = 0 }
        default:
            break
        }
    }

    private var isVideo: Bool { current?.kind == .video }

    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("Close")
            Spacer()
            if items.count > 1 {
                Text("\(index + 1) of \(items.count)")
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .padding(.horizontal, 14).frame(height: 36)
                    .glassEffect(.regular, in: .capsule)
            }
            Spacer()
            if let current {
                Menu {
                    Button { Share.present([current.url]) } label: { Label("Share", systemImage: "square.and.arrow.up") }
                    if current.isLocal {
                        Button { saveToPhotos(current) } label: { Label("Save to Photos", systemImage: "photo.badge.plus") }
                        Button(role: .destructive) { deletingItem = current } label: { Label("Delete", systemImage: "trash") }
                    } else {
                        Button { onDownload?(current) } label: { Label("Download", systemImage: "arrow.down.to.line") }
                        Button { UIPasteboard.general.url = current.url } label: { Label("Copy Address", systemImage: "doc.on.doc") }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.body.weight(.semibold)).frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("More Options")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
    }

    private func saveToPhotos(_ item: ViewerItem) {
        Task {
            do {
                try await PhotoSaver.save(item.url)
                store.showToast("Saved to Photos")
            } catch {
                store.showToast(error.localizedDescription)
            }
        }
    }

    private func delete(_ item: ViewerItem) {
        onDelete?(item)
        items.removeAll { $0.id == item.id }
        if items.isEmpty { dismiss() } else { index = min(index, items.count - 1) }
    }
}

private struct ViewerChrome: ViewModifier {
    let visible: Bool

    // Fade in place: removing the view would also close a menu opened from it.
    func body(content: Content) -> some View {
        content.opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible)
    }
}

// A paged TabView skips items on quick swipes and a paging ScrollView loses its place on rotation.
private struct MediaPager<Page: View>: UIViewControllerRepresentable {
    let ids: [ViewerItem.ID]
    @Binding var index: Int
    @ViewBuilder let page: (Int) -> Page

    final class Host: UIHostingController<AnyView> {
        let id: ViewerItem.ID

        init(id: ViewerItem.ID, view: AnyView) {
            self.id = id
            super.init(rootView: view)
            safeAreaRegions = []
            self.view.backgroundColor = .clear
        }

        required init?(coder: NSCoder) { nil }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var pager: MediaPager
        var environment: EnvironmentValues
        var shown: ViewerItem.ID?
        private let hosts = NSHashTable<Host>.weakObjects()

        init(pager: MediaPager, environment: EnvironmentValues) {
            self.pager = pager
            self.environment = environment
        }

        private func content(_ position: Int) -> AnyView {
            AnyView(pager.page(position).environment(\.self, environment))
        }

        private func host(_ position: Int) -> Host? {
            guard pager.ids.indices.contains(position) else { return nil }
            let host = Host(id: pager.ids[position], view: content(position))
            hosts.add(host)
            return host
        }

        private func neighbor(of controller: UIViewController, by step: Int) -> Host? {
            guard let id = (controller as? Host)?.id, let position = pager.ids.firstIndex(of: id) else { return nil }
            return host(position + step)
        }

        func show(in controller: UIPageViewController) {
            guard let host = host(pager.index) else { return }
            shown = host.id
            controller.setViewControllers([host], direction: .forward, animated: false)
        }

        func refresh() {
            for host in hosts.allObjects {
                if let position = pager.ids.firstIndex(of: host.id) { host.rootView = content(position) }
            }
        }

        func pageViewController(_ controller: UIPageViewController, viewControllerBefore current: UIViewController) -> UIViewController? { neighbor(of: current, by: -1) }

        func pageViewController(_ controller: UIPageViewController, viewControllerAfter current: UIViewController) -> UIViewController? { neighbor(of: current, by: 1) }

        func pageViewController(_ controller: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            guard completed, let id = (controller.viewControllers?.first as? Host)?.id, let position = pager.ids.firstIndex(of: id) else { return }
            shown = id
            pager.index = position
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(pager: self, environment: EnvironmentValues()) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        context.coordinator.environment = context.environment
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        context.coordinator.show(in: controller)
        return controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.pager = self
        coordinator.environment = context.environment
        coordinator.refresh()
        // Only a deletion changes the current item from outside the pager.
        if ids.indices.contains(index), coordinator.shown != ids[index] { coordinator.show(in: controller) }
    }
}

private struct ViewerPan: UIGestureRecognizerRepresentable {
    let shouldBegin: (CGPoint) -> Bool
    let handle: (UIPanGestureRecognizer) -> Void

    static func isVertical(_ delta: CGPoint) -> Bool { abs(delta.y) > abs(delta.x) }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(shouldBegin: shouldBegin)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        pan.maximumNumberOfTouches = 1
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.shouldBegin = shouldBegin
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        handle(recognizer)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var shouldBegin: (CGPoint) -> Bool

        init(shouldBegin: @escaping (CGPoint) -> Bool) { self.shouldBegin = shouldBegin }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            return shouldBegin(pan.translation(in: nil))
        }

        // The pager waits for this pan to decline before it turns the page.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && other.view is UIScrollView
        }
    }
}

private struct ZoomableImage: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: ViewerItem
    let active: Bool
    let referer: URL?
    let dismissDrag: CGFloat
    let onTap: () -> Void
    let onDrag: (UIPanGestureRecognizer) -> Void
    @State private var image: UIImage?
    @State private var loadFailed = false
    @State private var reloadToken = 0
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .offset(x: offset.width, y: offset.height + (scale == 1 ? dismissDrag : 0))
                        .accessibilityLabel(item.title)
                        .accessibilityAddTraits(.isImage)
                } else if loadFailed {
                    ContentUnavailableView {
                        Label("Couldn’t Load Image", systemImage: "photo")
                    } description: {
                        Text(item.title)
                    } actions: {
                        Button("Try Again") { reloadToken &+= 1 }
                            .buttonStyle(.bordered)
                    }
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(.rect)
            .gesture(magnify(in: proxy.size))
            .gesture(ViewerPan(shouldBegin: { canPan($0, in: proxy.size) }, handle: { pan($0, in: proxy.size) }))
            .onTapGesture(count: 2) { toggleZoom() }
            .onTapGesture { onTap() }
        }
        .task(id: "\(item.url.absoluteString)#\(reloadToken)") {
            image = nil
            loadFailed = false
            resetZoom()
            let isPrivate = store.activeTab?.isPrivate ?? store.privateMode
            let loaded = await MediaLoader.image(at: item.url, referer: referer, maxPixel: 3200, cacheToDisk: !isPrivate)
            guard !Task.isCancelled else { return }
            image = loaded
            loadFailed = loaded == nil
        }
        .onChange(of: active) { _, active in if !active { resetZoom() } }
    }

    private func resetZoom() {
        scale = 1; lastScale = 1; offset = .zero; lastOffset = .zero
    }

    private func clamp(_ value: CGSize, in size: CGSize) -> CGSize {
        let maxX = size.width * (scale - 1) / 2, maxY = size.height * (scale - 1) / 2
        return CGSize(width: min(max(value.width, -maxX), maxX), height: min(max(value.height, -maxY), maxY))
    }

    private func toggleZoom() {
        withAnimation(reduceMotion ? .default : .smooth(duration: 0.3)) {
            if scale > 1 { resetZoom() } else { scale = 2.5; lastScale = 2.5 }
        }
    }

    private func magnify(in size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { scale = min(max(lastScale * $0.magnification, 0.8), 6) }
            .onEnded { _ in
                withAnimation(reduceMotion ? .default : .smooth(duration: 0.25)) {
                    if scale < 1.15 { scale = 1; offset = .zero; lastOffset = .zero } else { offset = clamp(offset, in: size) }
                }
                lastScale = scale
                lastOffset = offset
            }
    }

    private func canPan(_ delta: CGPoint, in size: CGSize) -> Bool {
        let vertical = ViewerPan.isVertical(delta)
        guard scale > 1.05, !vertical else { return vertical }
        // Swiping past the edge of a zoomed photo turns the page.
        let maxX = size.width * (scale - 1) / 2 - 0.5
        return delta.x > 0 ? offset.width < maxX : offset.width > -maxX
    }

    private func pan(_ pan: UIPanGestureRecognizer, in size: CGSize) {
        guard scale > 1 else { return onDrag(pan) }
        switch pan.state {
        case .began, .changed:
            let delta = pan.translation(in: nil)
            offset = clamp(CGSize(width: lastOffset.width + delta.x, height: lastOffset.height + delta.y), in: size)
        default:
            lastOffset = offset
        }
    }
}

@Observable
private final class VideoPlayback {
    private(set) var player: AVPlayer?
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var isReady = false
    private(set) var isScrubbing = false
    private(set) var ended = false
    private(set) var failed = false
    private(set) var time = 0.0
    private(set) var duration = 0.0
    private(set) var interactions = 0
    var speed: Float = 1 {
        didSet {
            interactions += 1
            player?.defaultRate = speed
            if isPlaying { player?.rate = speed }
        }
    }
    @ObservationIgnored weak var pictureInPicture: AVPictureInPictureController?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observations: [AnyCancellable] = []
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var resumeAfterScrub = false

    func attach(_ next: AVPlayer) {
        guard player !== next else { return }
        if let player { detach(player) }
        player = next
        next.defaultRate = speed
        timeObserver = next.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] now in
            MainActor.assumeIsolated {
                guard let self, !self.seeking, !self.isScrubbing, now.isNumeric else { return }
                self.time = now.seconds
            }
        }
        observations = [
            next.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self] status in
                self?.isPlaying = status != .paused
                self?.isBuffering = status == .waitingToPlayAtSpecifiedRate
                if status == .playing { self?.ended = false }
            },
        ]
        guard let item = next.currentItem else { return }
        observations += [
            item.publisher(for: \.duration).receive(on: DispatchQueue.main).sink { [weak self] in
                self?.duration = $0.isNumeric ? $0.seconds : 0
            },
            item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self] in
                self?.failed = $0 == .failed
                self?.isReady = $0 == .readyToPlay
            },
            NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item).receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.ended = true
            },
        ]
    }

    func detach(_ old: AVPlayer) {
        guard player === old else { return }
        if let timeObserver { old.removeTimeObserver(timeObserver) }
        timeObserver = nil
        observations = []
        player = nil
        isPlaying = false; isBuffering = false; isReady = false; isScrubbing = false; ended = false; failed = false
        seeking = false; resumeAfterScrub = false
        time = 0; duration = 0
    }

    func togglePlay() {
        guard let player else { return }
        if isPlaying { return player.pause() }
        if ended || (duration > 0 && time >= duration - 0.1) { seek(to: 0) }
        player.play()
    }

    func skip(_ seconds: Double) {
        interactions += 1
        seek(to: time + seconds)
    }

    func scrub(_ editing: Bool) {
        isScrubbing = editing
        if editing {
            resumeAfterScrub = isPlaying
            player?.pause()
        } else if resumeAfterScrub {
            player?.play()
        }
    }

    func seek(to seconds: Double) {
        guard let player else { return }
        time = min(max(seconds, 0), duration)
        ended = false
        // A seek already running picks up the newest time when it lands.
        guard !seeking else { return }
        seeking = true
        let target = time
        let tolerance = CMTime(value: 1, timescale: 20)
        Task {
            await player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance)
            guard self.player === player else { return }
            seeking = false
            if time != target { seek(to: time) }
        }
    }
}

private struct VideoControls: View {
    let playback: VideoPlayback

    var body: some View {
        VStack(spacing: 4) {
            if playback.duration > 0 {
                HStack(spacing: 10) {
                    Text(MediaLoader.format(duration: playback.time.rounded(.down)))
                        .frame(minWidth: 38, alignment: .leading)
                    Slider(value: Binding(get: { min(playback.time, playback.duration) }, set: { playback.seek(to: $0) }), in: 0...playback.duration) {
                        playback.scrub($0)
                    }
                    .tint(.white)
                    .accessibilityLabel("Position")
                    .accessibilityValue("\(MediaLoader.format(duration: playback.time.rounded(.down))) of \(MediaLoader.format(duration: playback.duration))")
                    Text(MediaLoader.format(duration: playback.duration))
                        .frame(minWidth: 38, alignment: .trailing)
                }
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
            }
            ZStack {
                HStack(spacing: 12) {
                    button("Back 10 Seconds", "gobackward.10", font: .title3) { playback.skip(-10) }
                    button(playback.isPlaying ? "Pause" : "Play", playback.isPlaying ? "pause.fill" : "play.fill", font: .title) { playback.togglePlay() }
                    button("Forward 10 Seconds", "goforward.10", font: .title3) { playback.skip(10) }
                }
                HStack(spacing: 0) {
                    RoutePicker().frame(width: 44, height: 44)
                    Spacer()
                    Menu {
                        Picker("Playback Speed", selection: Binding(get: { playback.speed }, set: { playback.speed = $0 })) {
                            ForEach([0.5, 1, 1.25, 1.5, 2] as [Float], id: \.self) { speed in
                                Text("\(speed.formatted())×").tag(speed)
                            }
                        }
                    } label: {
                        symbol("gauge.with.dots.needle.67percent", font: .body)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Playback Speed")
                    .accessibilityValue("\(playback.speed.formatted())×")
                    if AVPictureInPictureController.isPictureInPictureSupported() {
                        button("Picture in Picture", "pip.enter", font: .body) { playback.pictureInPicture?.startPictureInPicture() }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 6)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .frame(maxWidth: 460)
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private func button(_ title: String, _ icon: String, font: Font, action: @escaping () -> Void) -> some View {
        Button(action: action) { symbol(icon, font: font) }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
    }

    private func symbol(_ icon: String, font: Font) -> some View {
        Image(systemName: icon)
            .font(font)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 44, height: 44)
            .contentShape(.rect)
    }
}

private struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = true
        picker.tintColor = .white
        return picker
    }

    func updateUIView(_ picker: AVRoutePickerView, context: Context) {}
}

private struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    let detached: Bool
    let playback: VideoPlayback
    let onPiPChanged: (Bool) -> Void

    final class LayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    final class Coordinator: NSObject, AVPictureInPictureControllerDelegate {
        // Keeps a floating video alive after the viewer closes.
        private static var floating: Coordinator?
        let view = LayerView()
        var pictureInPicture: AVPictureInPictureController?
        var onPiPChanged: (Bool) -> Void = { _ in }
        var isPiPActive = false
        var dismantled = false

        func stop() {
            let player = view.playerLayer.player
            view.playerLayer.player = nil
            player?.pause()
            player?.replaceCurrentItem(with: nil)
        }

        func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
            Self.floating = self
            isPiPActive = true
            onPiPChanged(true)
        }

        func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
            isPiPActive = false
            onPiPChanged(false)
            if dismantled { stop() }
            Self.floating = nil
        }

        func pictureInPictureController(_ controller: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
            completionHandler(!dismantled)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> LayerView {
        let coordinator = context.coordinator
        // Touches go to the page, which handles taps and drags.
        coordinator.view.isUserInteractionEnabled = false
        coordinator.pictureInPicture = AVPictureInPictureController(playerLayer: coordinator.view.playerLayer)
        coordinator.pictureInPicture?.delegate = coordinator
        return coordinator.view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onPiPChanged = onPiPChanged
        let target = detached && !coordinator.isPiPActive ? nil : player
        if view.playerLayer.player !== target { view.playerLayer.player = target }
        if playback.player === player { playback.pictureInPicture = coordinator.pictureInPicture }
    }

    static func dismantleUIView(_ view: LayerView, coordinator: Coordinator) {
        coordinator.dismantled = true
        if !coordinator.isPiPActive { coordinator.stop() }
    }
}

private struct VideoPage: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    let item: ViewerItem
    let active: Bool
    let referer: URL?
    let playback: VideoPlayback
    let dismissDrag: CGFloat
    let onTap: () -> Void
    let onDrag: (UIPanGestureRecognizer) -> Void
    let onPiPChanged: (Bool) -> Void
    @State private var player: AVPlayer?
    @State private var poster: UIImage?
    @State private var loadFailed = false
    @State private var reloadToken = 0
    @State private var detached = false
    @State private var resumeAfterSwap = false
    @State private var isPiPActive = false

    var body: some View {
        ZStack {
            Color.clear
            if let poster, !loadFailed, !isPiPActive {
                Image(uiImage: poster).resizable().scaledToFit().accessibilityHidden(true)
            }
            if let player {
                PlayerSurface(player: player, detached: detached, playback: playback) { pip in
                    isPiPActive = pip
                    onPiPChanged(pip)
                    if !pip, !active { teardown() }
                }
                .accessibilityElement()
                .accessibilityLabel(item.title)
                if active, playback.isBuffering || (!playback.isReady && poster == nil) { ProgressView().tint(.white) }
            } else if loadFailed {
                ContentUnavailableView {
                    Label("Couldn’t Play Video", systemImage: "video.slash")
                } description: {
                    Text(item.title)
                } actions: {
                    Button("Try Again") { reloadToken &+= 1 }
                        .buttonStyle(.bordered)
                }
            } else if poster == nil {
                ProgressView().tint(.white)
            }
        }
        .offset(y: dismissDrag)
        .contentShape(.rect)
        .onTapGesture { onTap() }
        .gesture(ViewerPan(shouldBegin: { ViewerPan.isVertical($0) }, handle: onDrag))
        .ignoresSafeArea()
        .task(id: item.url) {
            poster = item.isLocal ? await MediaLoader.thumbnail(for: item.url, size: 480) : nil
        }
        .task(id: "\(item.url.absoluteString)#\(active)#\(reloadToken)") {
            if active {
                if player == nil {
                    loadFailed = false
                    let isPrivate = store.activeTab?.isPrivate ?? store.privateMode
                    var cookieHeader: String?
                    var userAgent: String?
                    if !item.isLocal, let webView = store.activeTab?.webView {
                        let req = await DownloadManager.request(for: item.url, from: webView, referer: referer)
                        cookieHeader = req.value(forHTTPHeaderField: "Cookie")
                        userAgent = req.value(forHTTPHeaderField: "User-Agent")
                    }
                    guard let playerItem = await MediaLoader.preparePlayerItem(url: item.url, isLocal: item.isLocal, referer: referer, isPrivate: isPrivate, cookieHeader: cookieHeader, userAgent: userAgent) else {
                        if !Task.isCancelled { loadFailed = true }
                        return
                    }
                    guard !Task.isCancelled else { return }
                    let created = AVPlayer(playerItem: playerItem)
                    if item.isLocal { created.automaticallyWaitsToMinimizeStalling = false }
                    player = created
                }
                if let player { playback.attach(player) }
                if scenePhase == .active {
                    detached = false
                    player?.play()
                }
            } else {
                teardown()
            }
        }
        .onChange(of: item.url) { _, _ in teardown(force: true) }
        .onChange(of: playback.failed) { _, failed in
            guard active, failed else { return }
            teardown(force: true)
            loadFailed = true
        }
        .onChange(of: scenePhase) { _, phase in
            guard active, !isPiPActive else { return }
            switch phase {
            case .inactive:
                if let player, player.timeControlStatus != .paused {
                    resumeAfterSwap = true
                    player.pause()
                }
            case .background:
                if let player, player.timeControlStatus != .paused {
                    resumeAfterSwap = true
                    player.pause()
                }
                detached = true
            case .active:
                detached = false
                if resumeAfterSwap {
                    resumeAfterSwap = false
                    player?.play()
                }
            @unknown default:
                break
            }
        }
        .onDisappear { teardown() }
    }

    private func teardown(force: Bool = false) {
        resumeAfterSwap = false
        detached = false
        guard force || !isPiPActive else { return }
        if let player { playback.detach(player) }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}

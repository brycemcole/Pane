import AVKit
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
    nonisolated(unsafe) private static let durations = NSCache<NSString, NSNumber>()
    nonisolated(unsafe) private static let fileInfos = NSCache<NSString, NSArray>()
    private static let thumbGate = MediaGate(limit: 4)
    private static let durationGate = MediaGate(limit: 3)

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
    @State private var items: [ViewerItem]
    @State private var index: Int
    @State private var chrome = true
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
        .overlay(alignment: .top) { if isVideo || chrome { topBar.transition(.opacity) } }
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
        .statusBarHidden(!isVideo && !chrome)
        .environment(\.colorScheme, .dark)
        .sensoryFeedback(.selection, trigger: index)
        .onChange(of: index) { _, _ in dismissDrag = 0 }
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
            TabView(selection: $index) {
                ForEach(Array(items.enumerated()), id: \.element.id) { position, item in
                    Group {
                        if abs(position - index) <= 1 {
                            page(item, active: position == index)
                        } else {
                            Color.black
                        }
                    }
                    .tag(position)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
        }
    }

    @ViewBuilder
    private func page(_ item: ViewerItem, active: Bool) -> some View {
        if item.kind == .video {
            VideoPage(item: item, active: active, referer: referer, onPiPChanged: { activePiP = $0 })
        } else {
            ZoomableImage(item: item, referer: referer, dismissDrag: $dismissDrag, onTap: { chrome.toggle() }, onDismiss: { dismiss() })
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

private struct ZoomableImage: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: ViewerItem
    let referer: URL?
    @Binding var dismissDrag: CGFloat
    let onTap: () -> Void
    let onDismiss: () -> Void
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
            .simultaneousGesture(drag(in: proxy.size), isEnabled: scale <= 1.05)
            .highPriorityGesture(drag(in: proxy.size), isEnabled: scale > 1.05)
            .onTapGesture(count: 2) { toggleZoom() }
            .onTapGesture { onTap() }
        }
        .task(id: "\(item.url.absoluteString)#\(reloadToken)") {
            image = nil
            loadFailed = false
            scale = 1; lastScale = 1; offset = .zero; lastOffset = .zero
            let isPrivate = store.activeTab?.isPrivate ?? store.privateMode
            let loaded = await MediaLoader.image(at: item.url, referer: referer, maxPixel: 3200, cacheToDisk: !isPrivate)
            guard !Task.isCancelled else { return }
            image = loaded
            loadFailed = loaded == nil
        }
    }

    private func clamp(_ value: CGSize, in size: CGSize) -> CGSize {
        let maxX = size.width * (scale - 1) / 2, maxY = size.height * (scale - 1) / 2
        return CGSize(width: min(max(value.width, -maxX), maxX), height: min(max(value.height, -maxY), maxY))
    }

    private func toggleZoom() {
        withAnimation(reduceMotion ? .default : .smooth(duration: 0.3)) {
            if scale > 1 { scale = 1; lastScale = 1; offset = .zero; lastOffset = .zero } else { scale = 2.5; lastScale = 2.5 }
        }
    }

    private func magnify(in size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { scale = min(max(lastScale * $0.magnification, 0.8), 6) }
            .onEnded { _ in
                withAnimation(reduceMotion ? .default : .smooth(duration: 0.25)) {
                    if scale < 1.05 { scale = 1; offset = .zero; lastOffset = .zero } else { offset = clamp(offset, in: size) }
                }
                lastScale = scale
                lastOffset = offset
            }
    }

    private func drag(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                if scale > 1 {
                    offset = clamp(CGSize(width: lastOffset.width + value.translation.width, height: lastOffset.height + value.translation.height), in: size)
                } else if abs(value.translation.height) > abs(value.translation.width) || dismissDrag != 0 {
                    dismissDrag = value.translation.height
                }
            }
            .onEnded { value in
                if scale > 1 {
                    lastOffset = offset
                } else if abs(dismissDrag) > 110 || abs(value.predictedEndTranslation.height) > 360 && abs(dismissDrag) > 40 {
                    onDismiss()
                } else {
                    withAnimation(reduceMotion ? .default : .spring(duration: 0.35, bounce: 0.15)) { dismissDrag = 0 }
                }
            }
    }
}

private struct NativeVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer?
    let detached: Bool
    let onPiPChanged: (Bool) -> Void

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        var onPiPChanged: (Bool) -> Void
        var isPiPActive = false

        init(onPiPChanged: @escaping (Bool) -> Void) {
            self.onPiPChanged = onPiPChanged
        }

        func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            isPiPActive = true
            onPiPChanged(true)
        }

        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            isPiPActive = false
            onPiPChanged(false)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPiPChanged: onPiPChanged)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.delegate = context.coordinator
        controller.player = detached ? nil : player
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.entersFullScreenWhenPlaybackBegins = false
        controller.exitsFullScreenWhenPlaybackEnds = false
        controller.view.backgroundColor = .black
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.onPiPChanged = onPiPChanged
        let target = (detached && !context.coordinator.isPiPActive) ? nil : player
        if controller.player !== target {
            controller.player = target
        }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        guard !coordinator.isPiPActive else { return }
        controller.player?.pause()
        controller.player?.replaceCurrentItem(with: nil)
        controller.player = nil
    }
}

private struct VideoPage: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    let item: ViewerItem
    let active: Bool
    let referer: URL?
    var onPiPChanged: (Bool) -> Void = { _ in }
    @State private var player: AVPlayer?
    @State private var loadFailed = false
    @State private var reloadToken = 0
    @State private var detached = false
    @State private var resumeAfterSwap = false
    @State private var isPiPActive = false

    var body: some View {
        ZStack {
            Color.black
            if let player {
                NativeVideoPlayer(player: player, detached: detached) { pip in
                    isPiPActive = pip
                    onPiPChanged(pip)
                }
            } else if loadFailed {
                ContentUnavailableView {
                    Label("Couldn’t Play Video", systemImage: "video.slash")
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
        .ignoresSafeArea()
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
                if scenePhase == .active {
                    detached = false
                    player?.play()
                }
            } else {
                teardown()
            }
        }
        .onChange(of: item.url) { _, _ in teardown(force: true) }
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
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}

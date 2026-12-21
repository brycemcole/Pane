import AVFoundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum VideoExport: String, CaseIterable, Identifiable, Codable {
    case original, p1080, p720, smaller

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: "Original"
        case .p1080: "1080p"
        case .p720: "720p"
        case .smaller: "Smaller File"
        }
    }

    var subtitle: String {
        switch self {
        case .original: "Keep the file as downloaded"
        case .p1080: "High quality, up to 1080p"
        case .p720: "Smaller, up to 720p"
        case .smaller: "Smallest file size"
        }
    }

    var systemImage: String {
        switch self {
        case .original: "arrow.down.to.line"
        case .p1080: "rectangle"
        case .p720: "rectangle.compress.vertical"
        case .smaller: "arrow.down.right.and.arrow.up.left"
        }
    }
}

nonisolated enum VideoCompressor {
    typealias Progress = @Sendable (Double) -> Void

    static func transcode(_ url: URL, to mode: VideoExport, progress: Progress? = nil) async throws -> URL {
        guard mode != .original else { return url }
        let task = Task.detached(priority: .utility) {
            try await run(url, mode: mode, progress: progress)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private static func run(_ url: URL, mode: VideoExport, progress: Progress?) async throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "pane-compress-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let temp = tempDir.appending(path: "output.mp4")
        try await encode(url, mode: mode, to: temp, progress: progress)
        try Task.checkCancellation()
        let originalSize = FileSize.of(url)
        let newSize = FileSize.of(temp)
        guard newSize > 0, originalSize == 0 || newSize < originalSize * 95 / 100 else {
            throw NotSmaller(errorDescription: "Kept the original — \(mode.title) wouldn’t make this video smaller")
        }
        let ext = url.pathExtension.lowercased()
        let finalURL: URL
        if ext == "mp4" || ext == "m4v" {
            try replaceFile(at: url, with: temp)
            finalURL = url
        } else {
            let desired = url.deletingPathExtension().appendingPathExtension("mp4")
            let target = FileManager.default.fileExists(atPath: desired.path)
                ? Paths.unique(in: url.deletingLastPathComponent(), name: desired.lastPathComponent)
                : desired
            try FileManager.default.moveItem(at: temp, to: target)
            try? FileManager.default.removeItem(at: url)
            finalURL = target
        }
        return finalURL
    }

    static func replaceFile(at destination: URL, with source: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            do {
                _ = try fm.replaceItemAt(destination, withItemAt: source)
                return
            } catch {
                let backup = destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).bak")
                try fm.moveItem(at: destination, to: backup)
                do {
                    try fm.moveItem(at: source, to: destination)
                    try? fm.removeItem(at: backup)
                } catch {
                    try? fm.moveItem(at: backup, to: destination)
                    throw error
                }
                return
            }
        }
        try fm.moveItem(at: source, to: destination)
    }

    private static func encode(_ url: URL, mode: VideoExport, to output: URL, progress: Progress?) async throws {
        let asset = AVURLAsset(url: url)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw Failure("Can't compress this video on this device")
        }
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let (natural, transform, trackRate, frameRate) = try await video.load(.naturalSize, .preferredTransform, .estimatedDataRate, .nominalFrameRate)
        let seconds = try await asset.load(.duration).seconds

        let sourceWidth = abs(natural.width), sourceHeight = abs(natural.height)
        guard sourceWidth > 0, sourceHeight > 0 else { throw Failure("Can't compress this video on this device") }
        let (longCap, shortCap): (CGFloat, CGFloat) = switch mode {
        case .p1080, .smaller: (1920, 1080)
        case .p720: (1280, 720)
        case .original: (.greatestFiniteMagnitude, .greatestFiniteMagnitude)
        }
        let scale = min(1, longCap / max(sourceWidth, sourceHeight), shortCap / min(sourceWidth, sourceHeight))
        let width = max(2, Int((sourceWidth * scale / 2).rounded()) * 2)
        let height = max(2, Int((sourceHeight * scale / 2).rounded()) * 2)

        var sourceRate = Double(trackRate)
        if sourceRate <= 0, seconds > 0 { sourceRate = Double(FileSize.of(url)) * 8 / seconds }
        let fps = Double(frameRate > 0 ? min(frameRate, 60) : 30)
        let fpsFactor = fps <= 30 ? fps : 30 * sqrt(fps / 30)
        let pixels = Double(width * height)
        let hevc = mode == .smaller
        let ceiling = hevc ? min(3_500_000, pixels * fpsFactor * 0.032) : pixels * fpsFactor * 0.1
        let scaledSource = sourceRate * pixels / Double(sourceWidth * sourceHeight)
        let bitrate = Int(max(250_000, min(ceiling, scaledSource > 0 ? scaledSource * (hevc ? 0.45 : 0.7) : ceiling)))

        let codec = try await video.load(.formatDescriptions).first.map { CMFormatDescriptionGetMediaSubType($0) }
        if scale == 1, let codec {
            let alreadyHEVC = codec == kCMVideoCodecType_HEVC
            let efficient = sourceRate > 0 && sourceRate <= (hevc ? ceiling * 1.15 : Double(bitrate) * 1.15)
            if (hevc && alreadyHEVC && efficient) || (!hevc && alreadyHEVC) || (!hevc && codec == kCMVideoCodecType_H264 && efficient) {
                throw NotSmaller(errorDescription: "Kept the original — this video is already compressed")
            }
        }

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let videoOut = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        videoOut.alwaysCopiesSampleData = false
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalDurationKey: 2,
        ]
        if !hevc { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
            AVVideoCompressionPropertiesKey: compression,
        ])
        videoIn.transform = transform
        videoIn.expectsMediaDataInRealTime = false
        guard reader.canAdd(videoOut), writer.canAdd(videoIn) else { throw Failure("Can't compress this video on this device") }
        reader.add(videoOut)
        writer.add(videoIn)

        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(videoOut, videoIn)]
        if let audio {
            let detectedSampleRate: Double = (try? await audio.load(.formatDescriptions).first)
                .flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mSampleRate }
                .flatMap { $0 >= 22_050 && $0 <= 96_000 ? $0 : nil } ?? 48_000
            var stereo = AudioChannelLayout(
                mChannelLayoutTag: kAudioChannelLayoutTag_Stereo,
                mChannelBitmap: [],
                mNumberChannelDescriptions: 0,
                mChannelDescriptions: AudioChannelDescription()
            )
            let stereoData = Data(bytes: &stereo, count: MemoryLayout<AudioChannelLayout>.size)
            let audioOut = AVAssetReaderTrackOutput(track: audio, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: detectedSampleRate,
                AVNumberOfChannelsKey: 2,
                AVChannelLayoutKey: stereoData,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: detectedSampleRate,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: hevc ? 96_000 : 128_000,
            ])
            audioIn.expectsMediaDataInRealTime = false
            if reader.canAdd(audioOut), writer.canAdd(audioIn) {
                reader.add(audioOut)
                writer.add(audioIn)
                pairs.append((audioOut, audioIn))
            }
        }

        guard reader.startReading() else { throw reader.error ?? Failure("Can't read this video") }
        guard writer.startWriting() else { throw writer.error ?? Failure("Can't write the compressed video") }
        writer.startSession(atSourceTime: .zero)

        let cancelled = Flag()
        let progressReporter = ProgressReporter(duration: seconds, report: progress)
        let pumps = pairs.enumerated().map { index, pair in
            TrackPump(
                reader: reader,
                output: pair.0,
                input: pair.1,
                queue: DispatchQueue(label: "pane.compress.\(index)"),
                cancelled: cancelled,
                progress: index == 0 ? progressReporter : nil
            )
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let group = DispatchGroup()
                for pump in pumps {
                    group.enter()
                    pump.start { group.leave() }
                }
                group.notify(queue: .global()) { done.resume() }
            }
        } onCancel: {
            cancelled.set()
            for pump in pumps { pump.cancel() }
        }

        if cancelled.isSet {
            reader.cancelReading()
            writer.cancelWriting()
            throw CancellationError()
        }
        if reader.status == .failed || writer.status == .failed {
            writer.cancelWriting()
            throw reader.error ?? writer.error ?? Failure("Can't compress this video on this device")
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure("Can't compress this video on this device") }
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}

nonisolated struct NotSmaller: LocalizedError {
    let errorDescription: String?
}

nonisolated final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

nonisolated final class ProgressReporter: @unchecked Sendable {
    private let duration: Double
    private let report: VideoCompressor.Progress?
    private let lock = NSLock()
    private var reported = -1

    init(duration: Double, report: VideoCompressor.Progress?) {
        self.duration = duration
        self.report = report
    }

    func observe(_ buffer: CMSampleBuffer) {
        guard duration > 0, let report else { return }
        let percent = Int(min(1, max(0, buffer.presentationTimeStamp.seconds / duration)) * 100)
        let shouldReport: Bool = lock.withLock {
            guard percent != reported else { return false }
            reported = percent
            return true
        }
        if shouldReport { report(Double(percent) / 100) }
    }
}

nonisolated final class TrackPump: @unchecked Sendable {
    private let reader: AVAssetReader
    private let output: AVAssetReaderOutput
    private let input: AVAssetWriterInput
    private let queue: DispatchQueue
    private let cancelled: Flag
    private let progress: ProgressReporter?
    private let lock = NSLock()
    private var finished = false
    private var started = false
    private var pendingCompletion: (@Sendable () -> Void)?

    init(reader: AVAssetReader, output: AVAssetReaderOutput, input: AVAssetWriterInput, queue: DispatchQueue, cancelled: Flag, progress: ProgressReporter?) {
        self.reader = reader
        self.output = output
        self.input = input
        self.queue = queue
        self.cancelled = cancelled
        self.progress = progress
    }

    func start(completion: @escaping @Sendable () -> Void) {
        let alreadyFinished: Bool = lock.withLock {
            if finished || cancelled.isSet {
                finished = true
                return true
            }
            started = true
            pendingCompletion = completion
            return false
        }
        if alreadyFinished {
            queue.async { [input] in
                input.markAsFinished()
                completion()
            }
            return
        }
        input.requestMediaDataWhenReady(on: queue) { [self] in
            let done: (@Sendable () -> Void)? = lock.withLock {
                guard !finished else { return nil }
                while input.isReadyForMoreMediaData {
                    if !cancelled.isSet, reader.status == .reading, let buffer = output.copyNextSampleBuffer(), input.append(buffer) {
                        progress?.observe(buffer)
                        continue
                    }
                    finished = true
                    input.markAsFinished()
                    let callback = pendingCompletion
                    pendingCompletion = nil
                    return callback
                }
                return nil
            }
            done?()
        }
    }

    func cancel() {
        let (shouldFinishInput, done): (Bool, (@Sendable () -> Void)?) = lock.withLock {
            guard !finished else { return (false, nil) }
            finished = true
            let callback = pendingCompletion
            pendingCompletion = nil
            return (started, callback)
        }
        if shouldFinishInput {
            queue.async { [input] in
                input.markAsFinished()
                done?()
            }
        } else {
            done?()
        }
    }
}

nonisolated enum FileSize {
    static func of(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    static func label(from before: Int, to after: Int) -> String {
        let format = ByteCountFormatStyle(style: .file)
        return "\(before.formatted(format)) → \(after.formatted(format))"
    }
}

nonisolated enum ImageCompressor {
    private static let readableTypes: Set<String> = Set(CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])
    private static let writableTypes: Set<String> = Set(CGImageDestinationCopyTypeIdentifiers() as? [String] ?? [])

    static func canCompress(_ url: URL) -> Bool {
        guard MediaKind(url) == .image else { return false }
        let ext = url.pathExtension.lowercased()
        if ["svg", "gif"].contains(ext) { return false }
        guard let type = UTType(filenameExtension: ext), readableTypes.contains(type.identifier) else { return false }
        if ["webp", "png"].contains(ext), let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 1 {
            return false
        }
        return true
    }

    static func compress(_ url: URL, maxPixels: Int = 2560) async throws -> URL {
        let task = Task.detached(priority: .utility) { try run(url, maxPixels: maxPixels) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private static func encode(_ image: CGImage, as type: UTType, quality: Double, to url: URL) -> Int {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { return 0 }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? FileSize.of(url) : 0
    }

    private static func run(_ url: URL, maxPixels: Int) throws -> URL {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            throw VideoCompressor.Failure("Pane can’t read this image")
        }
        let longest = max(properties[kCGImagePropertyPixelWidth] as? Int ?? 0, properties[kCGImagePropertyPixelHeight] as? Int ?? 0)
        guard longest > 0 else { throw VideoCompressor.Failure("Pane can’t read this image") }
        let bitsPerPixel = Double(FileSize.of(url)) * 8 / Double(max(1, (properties[kCGImagePropertyPixelWidth] as? Int ?? 1) * (properties[kCGImagePropertyPixelHeight] as? Int ?? 1)))
        if longest <= maxPixels, bitsPerPixel > 0, bitsPerPixel < 1.2 {
            throw NotSmaller(errorDescription: "Kept the original — this photo is already well compressed")
        }
        func render(_ limit: Int) -> CGImage? {
            CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: min(longest, limit),
            ] as CFDictionary)
        }
        guard let image = render(maxPixels) else { throw VideoCompressor.Failure("Pane can’t read this image") }
        let alpha: Set<CGImageAlphaInfo> = [.first, .last, .premultipliedFirst, .premultipliedLast]
        let hasAlpha = alpha.contains(image.alphaInfo)
        let heic = writableTypes.contains(UTType.heic.identifier)
        var formats: [UTType] = heic ? [.heic] : []
        if !hasAlpha { formats.append(.jpeg) } else if !heic { formats.append(.png) }

        let before = FileSize.of(url)
        let target = before * 9 / 10
        let directory = url.deletingLastPathComponent()
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "pane-img-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        var best: (url: URL, size: Int)?
        func attempt(_ image: CGImage, quality: Double) {
            for type in formats {
                if Task.isCancelled { return }
                let candidate = tempDir.appending(path: "\(UUID().uuidString).\(type.preferredFilenameExtension ?? "img")")
                let size = encode(image, as: type, quality: quality, to: candidate)
                if size > 0, size < (best?.size ?? .max) {
                    if let old = best?.url { try? FileManager.default.removeItem(at: old) }
                    best = (candidate, size)
                } else {
                    try? FileManager.default.removeItem(at: candidate)
                }
            }
        }
        attempt(image, quality: 0.72)
        if (best?.size ?? .max) >= target { attempt(image, quality: 0.5) }
        if (best?.size ?? .max) >= target, longest > 1920, let smaller = render(1920) { attempt(smaller, quality: 0.6) }
        try Task.checkCancellation()

        guard let best, best.size < target || before == 0 else {
            throw NotSmaller(errorDescription: "Kept the original — this photo is already well compressed")
        }
        let desired = url.deletingPathExtension().appendingPathExtension(best.url.pathExtension)
        if desired == url {
            try VideoCompressor.replaceFile(at: url, with: best.url)
            return url
        }
        let final = FileManager.default.fileExists(atPath: desired.path)
            ? Paths.unique(in: directory, name: desired.lastPathComponent)
            : desired
        try FileManager.default.moveItem(at: best.url, to: final)
        try? FileManager.default.removeItem(at: url)
        return final
    }
}

enum AuthPopup {
    private static let hosts = [
        "appleid.apple.com",
        "idmsa.apple.com",
        "accounts.google.com",
        "accounts.youtube.com",
        "api.twitter.com",
        "api.x.com",
        "login.microsoftonline.com",
        "login.live.com",
    ]

    static func matches(_ url: URL?) -> Bool {
        guard let url else { return false }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "appleid" { return true }
        guard scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased(), !host.isEmpty else { return false }
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

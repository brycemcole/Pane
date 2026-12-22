import AVFoundation
import UIKit
import XCTest
@testable import Pane

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []
    var values: [Double] { lock.withLock { stored } }
    func add(_ value: Double) { lock.withLock { stored.append(value) } }
}

final class CompressionTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "compress-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testPresetExportBaseline() async throws {
        let source = try await makeVideo(named: "baseline.mp4")
        let before = FileSize.of(source)
        for preset in [AVAssetExportPreset1920x1080, AVAssetExportPreset1280x720, AVAssetExportPresetHEVCHighestQuality] {
            guard let session = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: preset) else { continue }
            let out = folder.appending(path: "\(UUID().uuidString).mp4")
            try await session.export(to: out, as: .mp4)
            print("BASELINE \(preset): \(before) -> \(FileSize.of(out)) bytes")
        }
    }

    func testVideoModesProduceSmallerFilesAndReplaceInPlace() async throws {
        for mode in [VideoExport.p1080, .p720, .smaller] {
            let source = try await makeVideo(named: "clip-\(mode.title).mp4")
            let before = FileSize.of(source)
            let result = try await VideoCompressor.transcode(source, to: mode)
            let after = FileSize.of(result)
            print("VIDEO \(mode.title): \(before) -> \(after) bytes (\(after * 100 / before)%)")
            XCTAssertEqual(result, source)
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
            XCTAssertLessThan(after, before * 8 / 10)
            let asset = AVURLAsset(url: result)
            let video = try await asset.loadTracks(withMediaType: .video).first
            let audio = try await asset.loadTracks(withMediaType: .audio)
            XCTAssertNotNil(video)
            XCTAssertFalse(audio.isEmpty)
            let duration = try await asset.load(.duration).seconds
            XCTAssertEqual(duration, 6, accuracy: 0.3)
            let size = try await video!.load(.naturalSize)
            print("VIDEO \(mode.title) size \(size)")
            if mode == .p720 { XCTAssertEqual(size.height, 720) }
        }
    }

    func testSmallerFileOutputIsSkippedOnSecondPass() async throws {
        let source = try await makeVideo(named: "twice.mp4")
        _ = try await VideoCompressor.transcode(source, to: .smaller)
        let size = FileSize.of(URL(fileURLWithPath: source.path))
        do {
            _ = try await VideoCompressor.transcode(source, to: .smaller)
            XCTFail("second pass should keep the original")
        } catch is NotSmaller {}
        XCTAssertEqual(FileSize.of(URL(fileURLWithPath: source.path)), size)
    }

    func testReplacementKeepsFilenameAndNoLeftovers() async throws {
        let source = try await makeVideo(named: "download.mp4")
        let before = FileSize.of(source)
        let result = try await VideoCompressor.transcode(source, to: .p720)
        XCTAssertEqual(result, source)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertLessThan(FileSize.of(source), before)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.filter { $0.hasPrefix(".") && !$0.contains(".sb-") } ?? ["x"]
        XCTAssertEqual(leftovers, [])
    }

    func testPhotoFormatsProduceSmallerFiles() async throws {
        let image = makeImage(width: 4032, height: 3024)
        let png = folder.appending(path: "photo-png.png")
        try image.pngData()!.write(to: png)
        let jpg = folder.appending(path: "photo-jpg.jpg")
        try image.jpegData(compressionQuality: 0.98)!.write(to: jpg)
        let heic = folder.appending(path: "photo-heic.heic")
        try image.heicData()!.write(to: heic)
        for file in [png, jpg, heic] {
            XCTAssertTrue(ImageCompressor.canCompress(file))
            let before = FileSize.of(file)
            let result = try await ImageCompressor.compress(file)
            let after = FileSize.of(result)
            print("IMAGE \(file.lastPathComponent): \(before) -> \(after) bytes (\(after * 100 / before)%) \(result.lastPathComponent)")
            XCTAssertEqual(result.deletingPathExtension().lastPathComponent, file.deletingPathExtension().lastPathComponent)
            if result.pathExtension != file.pathExtension {
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: result.path))
            XCTAssertLessThan(after, before * 9 / 10)
            XCTAssertNotNil(UIImage(contentsOfFile: result.path))
        }
    }

    func testWebPCompressesOrKeepsOriginal() async throws {
        let bundled = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sample", withExtension: "webp"))
        let webp = folder.appending(path: "sample.webp")
        try FileManager.default.copyItem(at: bundled, to: webp)
        XCTAssertTrue(ImageCompressor.canCompress(webp))
        let before = FileSize.of(webp)
        do {
            let result = try await ImageCompressor.compress(webp)
            print("IMAGE sample.webp: \(before) -> \(FileSize.of(result)) bytes \(result.lastPathComponent)")
            XCTAssertEqual(result.deletingPathExtension().lastPathComponent, webp.deletingPathExtension().lastPathComponent)
            XCTAssertLessThan(FileSize.of(result), before)
        } catch let error as NotSmaller {
            print("IMAGE sample.webp: \(before) bytes kept — \(error.localizedDescription)")
        }
        XCTAssertEqual(FileSize.of(webp), before)
    }

    func testAlreadySmallPhotoKeepsOriginal() async throws {
        let tiny = folder.appending(path: "tiny.png")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let flat = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        try flat.pngData()!.write(to: tiny)
        let before = FileSize.of(tiny)
        do {
            _ = try await ImageCompressor.compress(tiny)
            XCTFail("Expected NotSmaller")
        } catch let error as NotSmaller {
            print("IMAGE tiny.png: \(before) bytes kept — \(error.localizedDescription)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["tiny.png"])
    }

    func testVideoReportsProgressAndCancels() async throws {
        let source = try await makeVideo(named: "progress.mp4")
        let seen = Recorder()
        _ = try await VideoCompressor.transcode(source, to: .p720) { seen.add($0) }
        let values = seen.values
        print("PROGRESS updates \(values.count), last \(values.last ?? -1)")
        XCTAssertGreaterThan(values.count, 10)
        XCTAssertEqual(values, values.sorted())
        XCTAssertGreaterThan(values.last ?? 0, 0.9)

        let started = Recorder()
        let task = Task { try await VideoCompressor.transcode(source, to: .smaller) { started.add($0) } }
        while started.values.count < 3 { try await Task.sleep(for: .milliseconds(20)) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".") || $0.contains("HEVC") }
        XCTAssertEqual(leftovers, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    @MainActor
    func testBackgroundPauseResumesCompression() async throws {
        let video = try await makeVideo(named: "pause.mp4")
        let manager = DownloadManager()
        let item = DownloadItem(filename: "pause.mp4", directory: folder)
        item.export = .p720
        manager.items = [item]
        manager.startCompression(item, file: video, mode: .p720)
        while item.progress < 0.2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(item.state, .running)

        manager.suspendCompressions()
        XCTAssertTrue(item.exportPending)
        XCTAssertFalse(item.compressing)
        XCTAssertNil(item.compressionTask)
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path))

        manager.resumeCompressions()
        XCTAssertFalse(item.exportPending)
        for _ in 0..<1500 where item.state == .running { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(item.state, .finished)
        XCTAssertNotNil(item.fileURL)
    }

    @MainActor
    func testBatchCompressesMixedSelection() async throws {
        let video = try await makeVideo(named: "batch.mp4")
        let photo = folder.appending(path: "batch.png")
        try makeImage(width: 3000, height: 2000).pngData()!.write(to: photo)
        let text = folder.appending(path: "notes.txt")
        try Data("hello".utf8).write(to: text)
        let before = FileSize.of(video) + FileSize.of(photo)
        let manager = DownloadManager()
        let summary = await manager.compress(batch: [video, photo, text], videoMode: .p720)
        print("BATCH \(summary.message) (inputs \(before) bytes)")
        XCTAssertEqual(summary.compressed, 2)
        XCTAssertEqual(summary.unsupported, 1)
        XCTAssertGreaterThan(summary.saved, Int64(before / 2))
        XCTAssertNil(manager.batch)
        XCTAssertTrue(manager.compressing.isEmpty)
    }

    private func makeImage(width: Int, height: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            let cg = context.cgContext
            let colors = [UIColor.systemTeal.cgColor, UIColor.systemOrange.cgColor] as CFArray
            cg.drawLinearGradient(CGGradient(colorsSpace: nil, colors: colors, locations: nil)!, start: .zero, end: CGPoint(x: width, y: height), options: [])
            var seed: UInt64 = 42
            for _ in 0..<4000 {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let x = CGFloat(seed % UInt64(width)), y = CGFloat((seed >> 20) % UInt64(height))
                UIColor(hue: CGFloat(seed >> 40 & 0xff) / 255, saturation: 0.6, brightness: 0.9, alpha: 0.5).setFill()
                cg.fillEllipse(in: CGRect(x: x, y: y, width: 40, height: 40))
            }
        }
    }

    private func makeVideo(named name: String, width: Int = 1920, height: Int = 1080, seconds: Int = 6, bitrate: Int = 10_000_000) async throws -> URL {
        let url = folder.appending(path: name)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000,
        ])
        videoIn.expectsMediaDataInRealTime = false
        audioIn.expectsMediaDataInRealTime = false
        writer.add(videoIn)
        writer.add(audioIn)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let rate = 44_100.0, chunk = 1024
        var format = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var description: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        let frames = seconds * 30
        let totalSamples = Int(rate) * seconds
        let videoQueue = DispatchQueue(label: "fixture.video"), audioQueue = DispatchQueue(label: "fixture.audio")
        let group = DispatchGroup()
        group.enter()
        group.enter()
        var frame = 0
        videoIn.requestMediaDataWhenReady(on: videoQueue) {
            while videoIn.isReadyForMoreMediaData && frame < frames {
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
                let pixel = buffer!
                CVPixelBufferLockBaseAddress(pixel, [])
                let context = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
                let t = CGFloat(frame) / CGFloat(frames)
                let colors = [UIColor(hue: t, saturation: 0.7, brightness: 0.8, alpha: 1).cgColor, UIColor(hue: 1 - t, saturation: 0.5, brightness: 0.4, alpha: 1).cgColor] as CFArray
                context.drawLinearGradient(CGGradient(colorsSpace: nil, colors: colors, locations: nil)!, start: CGPoint(x: t * CGFloat(width), y: 0), end: CGPoint(x: CGFloat(width), y: CGFloat(height)), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                var seed = UInt64(frame / 3 + 7)
                for _ in 0..<300 {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let x = CGFloat(seed % UInt64(width)) + t * 200, y = CGFloat((seed >> 20) % UInt64(height))
                    context.setFillColor(UIColor(hue: CGFloat(seed >> 40 & 0xff) / 255, saturation: 0.8, brightness: 1, alpha: 0.7).cgColor)
                    context.fillEllipse(in: CGRect(x: x, y: y, width: 60, height: 60))
                }
                CVPixelBufferUnlockBaseAddress(pixel, [])
                adaptor.append(pixel, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
                frame += 1
                if frame == frames { videoIn.markAsFinished(); group.leave() }
            }
        }
        var start = 0
        audioIn.requestMediaDataWhenReady(on: audioQueue) {
            while audioIn.isReadyForMoreMediaData && start < totalSamples {
                var samples = [Int16](repeating: 0, count: chunk * 2)
                for i in 0..<chunk {
                    let value = Int16(sin(Double(start + i) * 2 * .pi * 440 / rate) * 8000)
                    samples[i * 2] = value
                    samples[i * 2 + 1] = value
                }
                var block: CMBlockBuffer?
                let bytes = samples.count * 2
                CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
                samples.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes) }
                var sample: CMSampleBuffer?
                CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: description!, sampleCount: chunk, presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: CMTimeScale(rate)), packetDescriptions: nil, sampleBufferOut: &sample)
                audioIn.append(sample!)
                start += chunk
                if start >= totalSamples { audioIn.markAsFinished(); group.leave() }
            }
        }
        await withCheckedContinuation { done in group.notify(queue: .global()) { done.resume() } }
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return url
    }
}

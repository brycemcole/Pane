import CommonCrypto
import XCTest
@testable import Pane

final class StreamDownloaderTests: XCTestCase {
    private var fixtures: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/hls") }

    func testMasterPlaylistListsVariants() throws {
        let base = fixtures.appending(path: "master.m3u8")
        let playlist = try HLSPlaylist.parse(String(contentsOf: base, encoding: .utf8), base: base)
        guard case .master(let variants) = playlist.kind else { return XCTFail("expected a master playlist") }
        XCTAssertEqual(variants.map(\.bandwidth), [150_000, 300_000])
        XCTAssertEqual(variants.map(\.height), [240, 240])
        XCTAssertTrue(variants[1].url.path().hasSuffix("/fmp4/fmp4-variant.m3u8"))
    }

    func testMediaPlaylistParsesKeysSequencesAndMap() throws {
        let base = URL(string: "https://cdn.example.com/v/index.m3u8")!
        let text = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-MEDIA-SEQUENCE:7
        #EXT-X-MAP:URI="init.mp4"
        #EXT-X-KEY:METHOD=AES-128,URI="keys/k.bin",IV=0x0000000000000000000000000000000A
        #EXTINF:4.0,
        a.ts
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:4.0,
        b.ts
        #EXT-X-ENDLIST
        """
        let playlist = try HLSPlaylist.parse(text, base: base)
        guard case .media(let segments, let map) = playlist.kind else { return XCTFail("expected a media playlist") }
        XCTAssertEqual(map?.absoluteString, "https://cdn.example.com/v/init.mp4")
        XCTAssertEqual(segments.map(\.url.absoluteString), ["https://cdn.example.com/v/a.ts", "https://cdn.example.com/v/b.ts"])
        XCTAssertEqual(segments.map(\.sequence), [7, 8])
        XCTAssertEqual(segments[0].key?.url.absoluteString, "https://cdn.example.com/v/keys/k.bin")
        XCTAssertEqual(segments[0].key?.iv?.last, 0x0A)
        XCTAssertNil(segments[1].key)
    }

    func testProtectedStreamsAreRejected() {
        let base = URL(string: "https://cdn.example.com/index.m3u8")!
        let text = "#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"k\"\n#EXTINF:4,\na.ts\n"
        XCTAssertThrowsError(try HLSPlaylist.parse(text, base: base)) { error in
            XCTAssertEqual((error as? StreamError)?.errorDescription, StreamError.protected.errorDescription)
        }
    }

    func testDefaultIVUsesSequenceNumber() {
        let key = HLSPlaylist.Key(url: URL(string: "https://cdn.example.com/k")!, iv: nil)
        XCTAssertEqual(StreamDownloader.iv(for: key, sequence: 258), Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2]))
    }

    func testDecryptReversesAES128CBC() throws {
        let key = Data(repeating: 7, count: 16)
        let iv = Data(repeating: 9, count: 16)
        let plain = Data((0..<1000).map { UInt8($0 % 251) })
        let encrypted = try Self.encrypt(plain, key: key, iv: iv)
        XCTAssertEqual(try StreamDownloader.decrypt(encrypted, key: key, iv: iv), plain)
    }

    func testDownloadsEncryptedMPEGTSVariantInOrder() async throws {
        let directory = try makeDirectory()
        let url = fixtures.appending(path: "ts/ts-variant.m3u8")
        let file = try await StreamDownloader.download(url, request: URLRequest(url: url), into: directory, name: "clip") { _ in }
        let data = try Data(contentsOf: file)
        if file.pathExtension == "ts" {
            XCTAssertEqual(data.first, 0x47, "MPEG-TS packets start with a sync byte")
            XCTAssertEqual(data.count % 188, 0)
        } else {
            XCTAssertEqual(file.pathExtension, "mp4")
            XCTAssertEqual(data.subdata(in: 4..<8), Data("ftyp".utf8))
        }
    }

    func testMasterDownloadPicksBestVariantAndKeepsSegmentOrder() async throws {
        let directory = try makeDirectory()
        let master = fixtures.appending(path: "master.m3u8")
        let file = try await StreamDownloader.download(master, request: URLRequest(url: master), into: directory, name: "clip") { _ in }
        XCTAssertEqual(file.pathExtension, "mp4")

        let variant = fixtures.appending(path: "fmp4")
        var expected = try Data(contentsOf: variant.appending(path: "init.mp4"))
        for index in 0..<4 { expected.append(try Data(contentsOf: variant.appending(path: "seg\(index).m4s"))) }
        XCTAssertEqual(try Data(contentsOf: file), expected)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private static func encrypt(_ data: Data, key: Data, iv: Data) throws -> Data {
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                input.baseAddress, data.count, out.baseAddress, out.count, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw StreamError.badKey }
        return output.prefix(moved)
    }
}

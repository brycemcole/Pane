import XCTest
@testable import Pane

final class AuditFixTests: XCTestCase {
    // MARK: - ZipArchive

    private func makeStoredZip(entries: [(name: String, content: Data, flags: UInt16, crcOverride: UInt32?)]) -> Data {
        var data = Data()
        var central = Data()

        func appendU16(_ value: UInt16, to target: inout Data) {
            target.append(UInt8(value & 0xFF))
            target.append(UInt8((value >> 8) & 0xFF))
        }
        func appendU32(_ value: UInt32, to target: inout Data) {
            target.append(UInt8(value & 0xFF))
            target.append(UInt8((value >> 8) & 0xFF))
            target.append(UInt8((value >> 16) & 0xFF))
            target.append(UInt8((value >> 24) & 0xFF))
        }

        for entry in entries {
            let localOffset = UInt32(data.count)
            let nameData = Data(entry.name.utf8)
            let crc = entry.crcOverride ?? ZipArchive.crc32(entry.content)
            let size = UInt32(entry.content.count)

            appendU32(0x0403_4B50, to: &data)
            appendU16(20, to: &data)
            appendU16(entry.flags, to: &data)
            appendU16(0, to: &data) // stored
            appendU16(0, to: &data)
            appendU16(0, to: &data)
            appendU32(crc, to: &data)
            appendU32(size, to: &data)
            appendU32(size, to: &data)
            appendU16(UInt16(nameData.count), to: &data)
            appendU16(0, to: &data)
            data.append(nameData)
            data.append(entry.content)

            appendU32(0x0201_4B50, to: &central)
            appendU16(0x0314, to: &central) // Unix
            appendU16(20, to: &central)
            appendU16(entry.flags, to: &central)
            appendU16(0, to: &central)
            appendU16(0, to: &central)
            appendU16(0, to: &central)
            appendU32(crc, to: &central)
            appendU32(size, to: &central)
            appendU32(size, to: &central)
            appendU16(UInt16(nameData.count), to: &central)
            appendU16(0, to: &central)
            appendU16(0, to: &central)
            appendU16(0, to: &central)
            appendU16(0, to: &central)
            appendU32(0, to: &central)
            appendU32(localOffset, to: &central)
            central.append(nameData)
        }

        let centralOffset = UInt32(data.count)
        data.append(central)

        appendU32(0x0605_4B50, to: &data)
        appendU16(0, to: &data)
        appendU16(0, to: &data)
        appendU16(UInt16(entries.count), to: &data)
        appendU16(UInt16(entries.count), to: &data)
        appendU32(UInt32(central.count), to: &data)
        appendU32(centralOffset, to: &data)
        appendU16(0, to: &data)
        return data
    }

    func testZipArchiveExtractsValidEntryAndVerifiesCRC32() throws {
        let payload = Data("hello pane".utf8)
        let archive = makeStoredZip(entries: [("manifest.json", payload, 0, nil)])
        let dest = FileManager.default.temporaryDirectory.appending(path: "zip-valid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dest) }

        try ZipArchive.extract(archive, to: dest)
        let extracted = try Data(contentsOf: dest.appending(path: "manifest.json"))
        XCTAssertEqual(extracted, payload)
    }

    func testZipArchiveRejectsBadCRC32() {
        let payload = Data("hello pane".utf8)
        let archive = makeStoredZip(entries: [("manifest.json", payload, 0, 0xDEADBEEF)])
        let dest = FileManager.default.temporaryDirectory.appending(path: "zip-crc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dest) }

        XCTAssertThrowsError(try ZipArchive.extract(archive, to: dest))
    }

    func testZipArchiveRejectsEncryptedFlag() {
        let payload = Data("secret".utf8)
        let archive = makeStoredZip(entries: [("file.txt", payload, 0x0001, nil)])
        let dest = FileManager.default.temporaryDirectory.appending(path: "zip-enc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dest) }

        XCTAssertThrowsError(try ZipArchive.extract(archive, to: dest))
    }

    func testZipArchiveRejectsPathTraversalAndRootOverwrite() {
        let traversal = makeStoredZip(entries: [("../escape.txt", Data("bad".utf8), 0, nil)])
        let rootOverwrite = makeStoredZip(entries: [(".", Data("bad".utf8), 0, nil)])
        let dest = FileManager.default.temporaryDirectory.appending(path: "zip-trav-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dest) }

        XCTAssertThrowsError(try ZipArchive.extract(traversal, to: dest))
        XCTAssertThrowsError(try ZipArchive.extract(rootOverwrite, to: dest))
    }

    // MARK: - PaneCloudMerge

    func testCloudMergePreservesBothSidesAndRespectsPrecedence() throws {
        let sharedID = UUID().uuidString
        let localOnlyID = UUID().uuidString
        let remoteOnlyID = UUID().uuidString

        let localJSON: [String: Any] = [
            "version": 1,
            "items": [
                ["id": sharedID, "title": "Local Title", "url": "https://example.com"],
                ["id": localOnlyID, "title": "Local Only", "url": "https://local.example"],
            ],
        ]
        let remoteJSON: [String: Any] = [
            "version": 1,
            "items": [
                ["id": sharedID, "title": "Remote Title", "url": "https://example.com"],
                ["id": remoteOnlyID, "title": "Remote Only", "url": "https://remote.example"],
            ],
        ]
        let localData = try JSONSerialization.data(withJSONObject: localJSON)
        let remoteData = try JSONSerialization.data(withJSONObject: remoteJSON)

        let mergedLocalWins = try XCTUnwrap(PaneCloudMerge.mergeJSON(area: "bookmarks", localData: localData, remoteData: remoteData, preferRemote: false))
        let dictLocalWins = try XCTUnwrap(try JSONSerialization.jsonObject(with: mergedLocalWins) as? [String: Any])
        let itemsLocalWins = try XCTUnwrap(dictLocalWins["items"] as? [[String: Any]])
        XCTAssertEqual(itemsLocalWins.count, 3)
        XCTAssertEqual(itemsLocalWins.first { ($0["id"] as? String) == sharedID }?["title"] as? String, "Local Title")
        XCTAssertTrue(itemsLocalWins.contains { ($0["id"] as? String) == remoteOnlyID })

        let mergedRemoteWins = try XCTUnwrap(PaneCloudMerge.mergeJSON(area: "bookmarks", localData: localData, remoteData: remoteData, preferRemote: true))
        let dictRemoteWins = try XCTUnwrap(try JSONSerialization.jsonObject(with: mergedRemoteWins) as? [String: Any])
        let itemsRemoteWins = try XCTUnwrap(dictRemoteWins["items"] as? [[String: Any]])
        XCTAssertEqual(itemsRemoteWins.count, 3)
        XCTAssertEqual(itemsRemoteWins.first { ($0["id"] as? String) == sharedID }?["title"] as? String, "Remote Title")
        XCTAssertTrue(itemsRemoteWins.contains { ($0["id"] as? String) == localOnlyID })
    }

    func testCloudMergeDownloadRecordsCombinesKeys() throws {
        let localData = try JSONSerialization.data(withJSONObject: ["a.mp4": ["source": "https://a.example"], "shared.mp4": ["source": "https://local.example"]])
        let remoteData = try JSONSerialization.data(withJSONObject: ["b.mp4": ["source": "https://b.example"], "shared.mp4": ["source": "https://remote.example"]])

        let merged = try XCTUnwrap(PaneCloudMerge.mergeJSON(area: "downloadRecords", localData: localData, remoteData: remoteData, preferRemote: false))
        let dict = try XCTUnwrap(try JSONSerialization.jsonObject(with: merged) as? [String: [String: String]])
        XCTAssertEqual(dict.count, 3)
        XCTAssertEqual(dict["a.mp4"]?["source"], "https://a.example")
        XCTAssertEqual(dict["b.mp4"]?["source"], "https://b.example")
        XCTAssertEqual(dict["shared.mp4"]?["source"], "https://local.example")
    }

    // MARK: - SiteInfoStore Security & Entities

    func testDecodeHTMLEntitiesDoesNotDoubleDecodeAmpersand() {
        XCTAssertEqual(SiteInfoStore.decodeHTMLEntities("&amp;lt;script&amp;gt;"), "&lt;script&gt;")
        XCTAssertEqual(SiteInfoStore.decodeHTMLEntities("&amp;#39;"), "&#39;")
        XCTAssertEqual(SiteInfoStore.decodeHTMLEntities("Tom &amp; Jerry&#39;s &ldquo;Show&rdquo;"), "Tom & Jerry's \u{201C}Show\u{201D}")
        XCTAssertEqual(SiteInfoStore.decodeHTMLEntities("&#x27;hex&#x27;"), "'hex'")
    }

    func testIsSafePublicHTTPURLBlocksPrivateAndNonHTTP() {
        XCTAssertTrue(SiteInfoStore.isSafePublicHTTPURL(URL(string: "https://example.com/rss.xml")!))
        XCTAssertFalse(SiteInfoStore.isSafePublicHTTPURL(URL(string: "http://localhost:8080/feed")!))
        XCTAssertFalse(SiteInfoStore.isSafePublicHTTPURL(URL(string: "http://127.0.0.1/admin")!))
        XCTAssertFalse(SiteInfoStore.isSafePublicHTTPURL(URL(string: "http://169.254.169.254/latest/meta-data")!))
        XCTAssertFalse(SiteInfoStore.isSafePublicHTTPURL(URL(string: "http://192.168.1.1/")!))
        XCTAssertFalse(SiteInfoStore.isSafePublicHTTPURL(URL(string: "http://10.0.0.5/")!))
        XCTAssertFalse(SiteInfoStore.isSafePublicHTTPURL(URL(string: "http://[::1]/")!))
        XCTAssertFalse(SiteInfoStore.isSafePublicHTTPURL(URL(string: "file:///etc/passwd")!))
    }

    // MARK: - Paths & CRX

    func testPathsUniqueSanitizesAndCapsLength() {
        let dir = FileManager.default.temporaryDirectory.appending(path: "paths-test-\(UUID().uuidString)")
        let longName = String(repeating: "a", count: 300) + ".mp4"
        let capped = Paths.unique(in: dir, name: longName)
        XCTAssertLessThanOrEqual(capped.lastPathComponent.utf8.count, 255)
        XCTAssertEqual(capped.pathExtension, "mp4")

        let dirty = Paths.unique(in: dir, name: "bad:name\u{0007}file.txt")
        XCTAssertFalse(dirty.lastPathComponent.contains(":"))
        XCTAssertFalse(dirty.lastPathComponent.contains("\u{0007}"))
    }

    func testCRXDownloadURLValidatesExtensionID() throws {
        let validID = String(repeating: "a", count: 32)
        let url = try CRX.downloadURL(for: validID)
        XCTAssertEqual(url.scheme, "https")
        XCTAssertThrowsError(try CRX.downloadURL(for: "not-a-valid-id"))
        XCTAssertThrowsError(try CRX.downloadURL(for: "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"))
    }

    // MARK: - BookmarkStore & HistoryStore

    @MainActor
    func testBookmarkStoreVisibilityCacheAndHistoryHostRemoval() {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: "pane.activeProfile")
        let tempProfile = UUID()
        defaults.set(tempProfile.uuidString, forKey: "pane.activeProfile")
        let supportDir = Paths.support
        defer {
            if let previous { defaults.set(previous, forKey: "pane.activeProfile") }
            else { defaults.removeObject(forKey: "pane.activeProfile") }
            defaults.removePersistentDomain(forName: "com.bryce.pane.profile.\(tempProfile.uuidString)")
            try? FileManager.default.removeItem(at: supportDir)
        }

        let bookmarks = BookmarkStore()
        let lockedFolder = bookmarks.addFolder(name: "Secret", favorite: false, locked: true)
        let secretURL = URL(string: "https://www.secret.example/page")!
        bookmarks.toggleBookmark(title: "Secret Page", url: secretURL)
        if let added = bookmarks.items.first(where: { $0.url == secretURL }) {
            bookmarks.move(added, to: lockedFolder)
        }
        XCTAssertTrue(bookmarks.isProtected(URL(string: "https://secret.example/other")!))
        XCTAssertFalse(bookmarks.isHiddenInSearch(secretURL)) // newly created locked folder starts unlocked
        bookmarks.lockAll()
        XCTAssertTrue(bookmarks.isHiddenInSearch(URL(string: "https://secret.example/other")!))

        let history = HistoryStore()
        history.record(URL(string: "https://www.example.com/a")!, title: "A")
        history.record(URL(string: "https://example.com/b")!, title: "B")
        history.record(URL(string: "https://mywww.example.com/c")!, title: "C")
        XCTAssertNotNil(history.latestVisit(forHost: "example.com"))
        XCTAssertNotNil(history.latestVisit(forHost: "mywww.example.com"))
        history.removeAll(forHost: "www.example.com")
        XCTAssertNil(history.latestVisit(forHost: "example.com"))
        XCTAssertNotNil(history.latestVisit(forHost: "mywww.example.com"))
    }
}

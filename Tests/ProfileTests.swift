import XCTest
import WebKit
@testable import Pane

@MainActor
final class ProfileTests: XCTestCase {
    func testPasscodeRejectsWrongValue() {
        let id = UUID()
        XCTAssertTrue(ProfilePasscode.set("123456", for: id))
        XCTAssertFalse(ProfilePasscode.verify("654321", for: id))
        XCTAssertTrue(ProfilePasscode.verify("123456", for: id))
    }

    func testProfilesHaveSeparateSettingsAndDirectories() {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: "pane.activeProfile")
        defer {
            if let previous { defaults.set(previous, forKey: "pane.activeProfile") }
            else { defaults.removeObject(forKey: "pane.activeProfile") }
        }
        let first = UUID(), second = UUID()
        defaults.set(first.uuidString, forKey: "pane.activeProfile")
        let firstPath = Paths.support
        PaneDefaults.store.set("first", forKey: "profileTest")
        defaults.set(second.uuidString, forKey: "pane.activeProfile")
        let secondPath = Paths.support
        XCTAssertNotEqual(firstPath, secondPath)
        XCTAssertNil(PaneDefaults.store.string(forKey: "profileTest"))
        PaneDefaults.store.set("second", forKey: "profileTest")
        defaults.set(first.uuidString, forKey: "pane.activeProfile")
        XCTAssertEqual(PaneDefaults.store.string(forKey: "profileTest"), "first")
        defaults.removePersistentDomain(forName: "com.bryce.pane.profile.\(first.uuidString)")
        defaults.removePersistentDomain(forName: "com.bryce.pane.profile.\(second.uuidString)")
        try? FileManager.default.removeItem(at: firstPath)
        try? FileManager.default.removeItem(at: secondPath)
    }

    func testWebsiteCookiesAreIsolated() async throws {
        let first = WKWebsiteDataStore(forIdentifier: UUID())
        let second = WKWebsiteDataStore(forIdentifier: UUID())
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: "example.com", .path: "/", .name: "profile-test", .value: "first"]))
        await first.httpCookieStore.setCookie(cookie)
        let firstCookies = await first.httpCookieStore.allCookies()
        let secondCookies = await second.httpCookieStore.allCookies()
        XCTAssertTrue(firstCookies.contains { $0.name == cookie.name })
        XCTAssertFalse(secondCookies.contains { $0.name == cookie.name })
        await first.httpCookieStore.delete(cookie)
    }
}

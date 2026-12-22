import XCTest
@testable import Pane

final class NetShieldTests: XCTestCase {
    func testParsesHostsFormatAndDeduplicates() {
        let text = """
        # comment line
        127.0.0.1 localhost
        0.0.0.0 0.0.0.0
        0.0.0.0 Ads.Example.com # trailing comment
        0.0.0.0 ads.example.com
        plain.tracker.net

        0.0.0.0 bad..host
        """
        XCTAssertEqual(NetShield.parse(text), ["ads.example.com", "plain.tracker.net"])
    }

    func testRejectsIPsAndSingleLabels() {
        XCTAssertFalse(NetShield.isValidHost("0.0.0.0"))
        XCTAssertFalse(NetShield.isValidHost("localhost"))
        XCTAssertFalse(NetShield.isValidHost("-.example.com."))
        XCTAssertTrue(NetShield.isValidHost("a-b.example.co"))
    }

    func testRulesEscapeDotsAndBlockThirdPartyLoads() throws {
        let rules = NetShield.rules(for: ["ads.example.com"][...])
        let trigger = try XCTUnwrap(rules.first?["trigger"] as? [String: Any])
        XCTAssertEqual(trigger["url-filter"] as? String, "^[a-z]+://([^/]+\\.)?ads\\.example\\.com[:/?]")
        XCTAssertEqual(trigger["load-type"] as? [String], ["third-party"])
        XCTAssertEqual(rules.count, 1)
    }

    func testBundledListIsValid() {
        XCTAssertTrue(NetShield.bundled.allSatisfy(NetShield.isValidHost))
        XCTAssertTrue(Set(NetShield.bundled).isSubset(of: Set(NetShield.domains())))
    }

    func testBundledRulesCompileInWebKit() async {
        let lists = await NetShield.lists()
        XCTAssertFalse(lists.isEmpty)
    }
}

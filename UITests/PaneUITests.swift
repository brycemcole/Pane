import XCTest

final class PaneUITests: XCTestCase {
    private let testPage = ProcessInfo.processInfo.environment["PANE_TEST_PAGE"] ?? ""

    private func launch(open url: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        if let url { app.launchArguments += ["-PaneOpen", url] }
        app.launch()
        return app
    }

    private func waitForTestPage(_ app: XCUIApplication) {
        let bar = app.buttons["addressBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 15))
        let loaded = NSPredicate(format: "label CONTAINS '127.0.0.1'")
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: loaded, object: bar)], timeout: 30), .completed, bar.label)
        sleep(3)
    }

    func testTypeLinkInAddressBar() throws {
        let app = launch()
        let bar = app.buttons["addressBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 15))
        bar.tap()
        let field = app.textFields["addressField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("example.com\n")
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        sleep(3)
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(bar.label.contains("example.com"), bar.label)
    }

    func testTabsRestoreAfterRelaunch() throws {
        var app = launch()
        let bar = app.buttons["addressBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 15))
        bar.tap()
        app.textFields["addressField"].typeText("example.org\n")
        sleep(4)
        XCUIDevice.shared.press(.home)
        sleep(2)
        app.terminate()
        app.launchArguments += ["-startupPage", "lastTab"]
        app.launch()
        let restored = app.buttons["addressBar"]
        XCTAssertTrue(restored.waitForExistence(timeout: 15))
        sleep(3)
        XCTAssertTrue(restored.label.contains("example.org"), restored.label)
    }

    func testScrollingOverVideoDoesNotOpenMenu() throws {
        let app = launch(open: testPage)
        waitForTestPage(app)
        let onVideo = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        for _ in 0..<3 {
            onVideo.press(forDuration: 0.3, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)))
            XCTAssertFalse(app.buttons["Download Video"].waitForExistence(timeout: 1.5), "menu opened while scrolling")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).press(forDuration: 0.2, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)))
            sleep(1)
        }
        app.swipeDown()
        app.swipeDown()
        sleep(2)
        onVideo.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Download Video"].waitForExistence(timeout: 4), "long press on video did not open menu")
    }

    func testTraceAndDownloadFromLinkedThumbnail() throws {
        let app = launch(open: testPage)
        waitForTestPage(app)
        let shot = XCUIScreen.main.screenshot()
        try? shot.pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/pane-trace-before.png"))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.52)).press(forDuration: 1.2)
        sleep(1)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/pane-trace-after.png"))
        let trace = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Trace & Download'")).firstMatch
        if !trace.waitForExistence(timeout: 5) {
            XCTFail("menu: " + app.buttons.allElementsBoundByIndex.prefix(20).map(\.label).joined(separator: " | "))
            return
        }
        trace.tap()
        sleep(25)
        XCTAssertEqual(app.state, .runningForeground)
    }

    func testSwipeUpOpensSwitcherAndSelectingTabSurvives() throws {
        let app = launch()
        let bar = app.buttons["addressBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 15))
        bar.tap()
        app.textFields["addressField"].typeText("example.com\n")
        sleep(5)
        for round in 0..<3 {
            let from = bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            from.press(forDuration: 0.1, thenDragTo: to)
            sleep(2)
            XCTAssertEqual(app.state, .runningForeground, "crashed opening switcher round \(round)")
            XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5), "switcher did not open round \(round)")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.2)).tap()
            sleep(2)
            XCTAssertEqual(app.state, .runningForeground, "crashed selecting tab round \(round)")
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
        }
    }
}

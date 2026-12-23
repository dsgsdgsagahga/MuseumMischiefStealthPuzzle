import XCTest

final class BrowserUITests: XCTestCase {
    private let app = XCUIApplication()
    private let policyURL = "https://gtappinfo.top/a-vdm-30/privacy-policy/"

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-simulate-entry-timeout", "-local-browser-page"]
    }

    override func tearDownWithError() throws {
        XCUIDevice.shared.orientation = .portrait
    }

    private func launchWithSavedAddress(_ address: String) throws {
        let data = try JSONEncoder().encode(["address": address, "token": "test"])
        let hex = data.map { String(format: "%02x", $0) }.joined()
        // NSArgumentDomain overrides the test suite only for the lifetime of this launch.
        app.launchArguments += ["-savedEntry", "<" + hex + ">"]
        app.launch()
    }

    private func assertFullScreen(_ browser: XCUIElement, landscape: Bool) {
        let window = app.windows.firstMatch
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = window.frame
            return !frame.isEmpty && (frame.width > frame.height) == landscape && frame.equalTo(browser.frame)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 8), .completed,
                       "Web view \(browser.frame), window \(window.frame)")
    }

    func testPolicyStaysVisibleAndClosesToPortraitGame() {
        app.launch()
        let policy = app.buttons["privacyPolicy"]
        XCTAssertTrue(policy.waitForExistence(timeout: 8))
        XCTAssertTrue(policy.isHittable)
        XCTAssertEqual(policy.label, "Privacy Policy")
        XCTAssertGreaterThanOrEqual(policy.frame.height, 44)
        let bottom = app.windows.firstMatch.frame.maxY
        XCTAssertLessThan(bottom - policy.frame.maxY, 65)
        let start = app.buttons["Begin your shift"]
        XCTAssertTrue(start.isHittable)
        XCTAssertLessThanOrEqual(start.frame.maxY, policy.frame.minY)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Night Desk"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        policy.tap()
        let browser = app.webViews[policyURL]
        XCTAssertTrue(browser.waitForExistence(timeout: 8))
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft, .landscapeRight] {
            XCUIDevice.shared.orientation = orientation
            assertFullScreen(browser, landscape: orientation.isLandscape)
            XCTAssertTrue(app.buttons["closePolicy"].isHittable)
        }
        app.buttons["closePolicy"].tap()
        XCTAssertTrue(policy.waitForExistence(timeout: 6))
        XCTAssertTrue(policy.isHittable)
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(window.height, window.width)
        app.swipeUp()
        XCTAssertTrue(policy.isHittable)
        start.tap()
        XCTAssertTrue(app.navigationBars["Galleries"].waitForExistence(timeout: 5))
        XCTAssertFalse(policy.exists)
    }

    func testSavedAddressShowsFullScreenBrowserWithoutClose() throws {
        try launchWithSavedAddress("https://example.test/entry")
        let browser = app.webViews["entryBrowser"]
        XCTAssertTrue(browser.waitForExistence(timeout: 8))
        XCTAssertTrue(browser.staticTexts["Browser test page"].waitForExistence(timeout: 8))
        XCUIDevice.shared.orientation = .landscapeRight
        assertFullScreen(browser, landscape: true)
        XCTAssertFalse(app.buttons["closePolicy"].exists)
        XCTAssertFalse(app.buttons["privacyPolicy"].exists)
    }

    func testFailedAutomaticLoadAllowsRetryAndGame() throws {
        app.launchArguments = ["-simulate-entry-timeout"]
        try launchWithSavedAddress("https://127.0.0.1:1/")
        let retry = app.buttons["Retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["closePolicy"].exists)
        retry.tap()
        let game = app.buttons["Open game"]
        XCTAssertTrue(game.waitForExistence(timeout: 10))
        game.tap()
        XCTAssertTrue(app.buttons["privacyPolicy"].waitForExistence(timeout: 6))
    }
}

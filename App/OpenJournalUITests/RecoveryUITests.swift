import XCTest

/// Check recovery key and Pair again with `-uitest-memory` (the demo server, its keyring and its pairing).
final class RecoveryUITests: XCTestCase {
    /// The demo journal's recovery key (`DemoKeyring.recoveryKey`, made-up).
    private static let demoKey = "0W3GE-1R70W-3GE1R-70W3G-E1R70-W3GE1-R70W3-GE1R7-0W3GE-1R70W-3ZRW8"

    @MainActor
    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory", "-AppleLanguages", "(en)", "-AppleLocale", "en_GB"] + arguments
        app.launch()
        return app
    }

    @MainActor
    private func openSettings(_ app: XCUIApplication) {
        let more = app.buttons["moreButton"]
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        let settings = app.buttons["settingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    }

    /// Waits until `element`'s label contains `text` (or no longer does, with `contains: false`).
    @MainActor
    private func waitForLabel(_ element: XCUIElement, _ text: String, contains: Bool = true) {
        let predicate = NSPredicate(format: contains ? "label CONTAINS %@" : "NOT (label CONTAINS %@)", text)
        wait(for: [expectation(for: predicate, evaluatedWith: element)], timeout: 10)
    }

    @MainActor
    private func type(_ text: String, into field: XCUIElement) {
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(text)
    }

    /// The server has no keyring and this iPhone no copy: Settings says so; the key must be typed twice, then it goes
    /// back and the row's line goes.
    @MainActor
    func testMissingKeyringIsPutBackAfterTypingTheKeyTwice() {
        let app = launch(["-uitest-keyring-missing"])
        openSettings(app)
        let row = app.buttons["checkRecoveryKeyRow"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let missing = "The server has no journal key. Check your recovery key to put it back."
        waitForLabel(row, missing)
        row.tap()
        XCTAssertTrue(app.navigationBars["Check recovery key"].waitForExistence(timeout: 5))
        let check = app.buttons["recoveryCheckButton"]
        XCTAssertFalse(check.isEnabled)

        type(Self.demoKey, into: app.secureTextFields["recoveryKeyField"])
        check.tap()
        let again = app.secureTextFields["recoveryKeyAgainField"]
        XCTAssertTrue(again.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["recoveryCheckTypeAgain"].exists)
        XCTAssertFalse(check.isEnabled)

        // Two different keys: nothing goes up.
        type("1040G-20810-40G20-81040-G2081-040G2-08104-0G208-1040G-20810-4E9D0", into: again)
        check.tap()
        let result = app.descendants(matching: .any)["recoveryCheckResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        XCTAssertTrue(result.label.contains("The two keys are not the same."), result.label)

        // The second field is empty again. The same key: it goes back.
        XCTAssertFalse(check.isEnabled)
        type(Self.demoKey, into: again)
        check.tap()
        let putBack = "The server had no journal key. OpenJournal put it back, locked with this recovery key."
        XCTAssertTrue(
            app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier == 'recoveryCheckResult' AND label CONTAINS %@", putBack)
            ).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(again.exists)

        app.navigationBars["Check recovery key"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        waitForLabel(row, missing, contains: false)
    }

    /// The server refuses this iPhone's token: the timeline's note offers Pair again. A new code pairs it again, the
    /// journal opens with Face ID, and the note goes.
    @MainActor
    func testPairAgainFromTheTimeline() {
        let app = launch(["-uitest-unpaired"])
        let pairAgain = app.buttons["pairAgainButton"]
        XCTAssertTrue(pairAgain.waitForExistence(timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any)["syncNote"].exists)
        pairAgain.tap()
        XCTAssertTrue(app.navigationBars["Pair again"].waitForExistence(timeout: 5))
        let pair = app.buttons["pairButton"]
        XCTAssertFalse(pair.isEnabled)
        type("DEMO-CODE", into: app.secureTextFields["inviteCodeField"])
        pair.tap()
        // The journal locks, then opens again on the new pairing: the note is gone.
        XCTAssertTrue(app.buttons["newEntryButton"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.navigationBars["Pair again"].exists)
        let note = app.descendants(matching: .any)["syncNote"]
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: note)
        wait(for: [gone], timeout: 10)
        XCTAssertFalse(pairAgain.exists)
    }
}

import XCTest

final class AddressesUITests: XCTestCase {
    @MainActor
    func testAddressesSheetOpensFromTheJournal() {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory"]
        app.launch()

        // Addresses is in the More menu at the top right.
        let more = app.buttons["moreButton"]
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        let button = app.buttons["addressesButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()

        XCTAssertTrue(app.navigationBars["Addresses"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["https://journal.example.test"].exists)
        XCTAssertTrue(app.textFields["serverHomeField"].exists)
        XCTAssertTrue(app.textFields["immichHomeField"].exists)
        XCTAssertTrue(app.staticTexts["At home, the token and the Immich key travel unencrypted on your Wi-Fi."].exists)
        XCTAssertTrue(app.staticTexts["Using away address"].waitForExistence(timeout: 5))

        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["newEntryButton"].waitForExistence(timeout: 5))
    }
}

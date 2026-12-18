import XCTest

final class AddressesUITests: XCTestCase {
    @MainActor
    func testAddressesSheetOpensFromTheJournal() {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory"]
        app.launch()

        let button = app.buttons["addressesButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 15))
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

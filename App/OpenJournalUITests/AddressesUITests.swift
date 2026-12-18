import XCTest

final class AddressesUITests: XCTestCase {
    @MainActor
    func testAddressesSheetOpensFromSettings() {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory"]
        app.launch()

        // Addresses is in Settings (More › Settings at the top right).
        let more = app.buttons["moreButton"]
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        let settings = app.buttons["settingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        let row = app.buttons["addressesRow"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()

        XCTAssertTrue(app.navigationBars["Addresses"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["https://journal.example.test"].exists)
        XCTAssertTrue(app.textFields["serverHomeField"].exists)
        XCTAssertTrue(app.textFields["immichHomeField"].exists)
        XCTAssertTrue(app.staticTexts["At home, the token and the Immich key travel unencrypted on your Wi-Fi."].exists)
        XCTAssertTrue(app.staticTexts["Using away address"].waitForExistence(timeout: 5))

        // Close the Addresses sheet, then Settings, before the timeline's "+".
        app.navigationBars["Addresses"].buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        app.buttons["settingsDoneButton"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForNonExistence(timeout: 5))
        let newEntry = app.buttons["newEntryButton"]
        XCTAssertTrue(newEntry.waitForExistence(timeout: 5))
        XCTAssertTrue(newEntry.isHittable)
    }
}

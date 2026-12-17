import XCTest

final class LaunchTests: XCTestCase {
    @MainActor
    func testLaunchShowsApp() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["OpenJournal"].waitForExistence(timeout: 10))
    }
}

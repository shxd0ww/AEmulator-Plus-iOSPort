import XCTest

final class SmokeTests: XCTestCase {
    func testLibraryAndSettingsRender() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["AEmulator Plus"].waitForExistence(timeout: 20))
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.staticTexts["Appearance"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Language"].exists)
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["AEmulator Plus"].waitForExistence(timeout: 10))
    }

    func testSystemImagesSheet() {
        let app = XCUIApplication()
        app.launch()
        let fab = app.buttons["Add firmware"]
        XCTAssertTrue(fab.waitForExistence(timeout: 20))
        fab.tap()
        let item = app.buttons["System images"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
        XCTAssertTrue(app.staticTexts["System images"].waitForExistence(timeout: 10))
    }

    func testHelpSheet() {
        let app = XCUIApplication()
        app.launch()
        let help = app.buttons["Supported files"]
        XCTAssertTrue(help.waitForExistence(timeout: 20))
        help.tap()
        XCTAssertTrue(app.staticTexts["Supported firmware"].waitForExistence(timeout: 10))
    }
}

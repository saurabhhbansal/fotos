#if APPSTORE
import XCTest

/// The pictures for the App Store entry (.github/workflows/screenshots.yml), of the App Store build with free photos. docs/app-store/listing.md
final class StoreScreenshots: XCTestCase {
    private func shot(_ name: String) {
        sleep(2)
        try? FileManager.default.createDirectory(atPath: "/tmp/store-shots", withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/store-shots/\(name).png"))
    }
    @MainActor private func launch(_ album: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-backup.consented", "YES", "-people.allowed", "<false/>", "-analysis.enabled", "<false/>", "-whatsnew.seen", "99.0"]
        app.launchEnvironment = ["HR_ACCOUNT_SAMPLE": "you@example.com"]
        if let album { app.launchEnvironment["HR_ALBUM_SHARE"] = album }
        app.launch()
        return app
    }
    /// iPhone: in the bar at the bottom. iPad: at the top or in the sidebar
    @MainActor private func open(_ tab: String, _ app: XCUIApplication) {
        let b = app.buttons[tab].firstMatch
        XCTAssertTrue(b.waitForExistence(timeout: 20), tab); b.tap()
    }

    @MainActor
    func testPictures() throws {
        continueAfterFailure = true
        let app = launch()
        let all = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Full Access"]
        if all.waitForExistence(timeout: 30) { all.tap() }
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 120), "photos")
        sleep(20)       // the first look at the photos is over, all tiles are sharp
        shot("1-library")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        let edit = app.buttons["viewer.edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 20)); shot("2-photo")
        edit.tap()
        XCTAssertTrue(app.images["editor.ready"].waitForExistence(timeout: 30)); shot("3-editor")

        app.terminate()
        let again = launch()
        XCTAssertTrue(again.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60))
        open("Collections", again); sleep(15); shot("4-collections")
        app.terminate()
    }
}
#endif

import XCTest

/// What the app is doing is said under "Library", and goes on being said after the app was left.
final class WorkTests: XCTestCase {
    private let dir = "/tmp/hr-shots"
    private func shot(_ name: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }

    @MainActor
    func testBackupIsSaidUnderLibrary() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = ["FOTOS_BACKUP_DEMO": "uploading"]
        app.launch()
        let later = app.buttons.matching(NSPredicate(format: "label ==[c] 'Not Now'")).firstMatch
        if later.waitForExistence(timeout: 6) { later.tap() }
        let line = app.staticTexts["library.subtitle"]
        XCTAssertTrue(line.waitForExistence(timeout: 20))
        let says = NSPredicate(format: "label CONTAINS[c] 'Backing Up'")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: says, evaluatedWith: line)], timeout: 15), .completed, "the running backup should be named: \(line.label)")
        shot("20-status-line")
        sleep(6)   // the app's own Live Activity (the simulator has no continued processing)
        // out of the app: Dynamic Island, then its long form
        XCUIDevice.shared.press(.home)
        sleep(3); shot("21-live-activity")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.028)).press(forDuration: 1.2)
        sleep(2); shot("22-live-activity-expanded")
        app.activate()
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        line.tap()
        XCTAssertTrue(app.navigationBars["Backup & Offline"].waitForExistence(timeout: 8), "the line leads to the backup page")
        let row = app.descendants(matching: .any)["backup.background"].firstMatch
        for _ in 0..<4 where !(row.exists && row.isHittable) { app.swipeUp() }
        row.tap()
        XCTAssertTrue(app.switches["background.continue"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.switches["background.notify"].exists)
        sleep(1); shot("23-background-activity")
    }
}

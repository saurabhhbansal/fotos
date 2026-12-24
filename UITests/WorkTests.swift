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

    /// The Portrait and the Live page of the editor, with depth and motion made up by the app
    @MainActor
    func testPortraitAndLive() throws {
        let app = XCUIApplication(), springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launchEnvironment = ["HR_EDIT_SAMPLE": "1"]
        app.launch()
        let later = app.buttons.matching(NSPredicate(format: "label ==[c] 'Not Now'")).firstMatch
        if later.waitForExistence(timeout: 6) { later.tap() }
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60)); sleep(3)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.32)).tap()
        let edit = app.buttons["viewer.edit"], ready = app.images["editor.ready"], done = app.buttons["editor.done"]
        XCTAssertTrue(edit.waitForExistence(timeout: 12)); sleep(1); edit.tap()
        XCTAssertTrue(ready.waitForExistence(timeout: 30))
        let portrait = app.buttons["editor.mode.portrait"], live = app.buttons["editor.mode.live"]
        XCTAssertTrue(portrait.waitForExistence(timeout: 10) && live.exists)
        // the order of Photos: Portrait, Live, Adjust, Filters, Crop, Tools
        let order = ["portrait", "live", "adjust", "filter", "crop", "tools"].map { app.buttons["editor.mode.\($0)"].frame.minX }
        XCTAssertEqual(order, order.sorted(), "the tabs stand as in Photos")

        portrait.tap(); sleep(1)
        shot("30-portrait")
        let on = app.descendants(matching: .any)["editor.portrait"].firstMatch, number = app.staticTexts["editor.aperture"], dial = app.descendants(matching: .any)["editor.aperture.dial"].firstMatch
        XCTAssertEqual(number.label, "ƒ2.8", "as it was taken")
        on.tap(); sleep(1)
        XCTAssertTrue(done.isEnabled, "Portrait is on")
        let middle = dial.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 75, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.2)
        sleep(1)
        XCTAssertNotEqual(number.label, "ƒ2.8", "the ruler sets the aperture")
        ready.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.4)).tap(); sleep(2)
        shot("30a-portrait-depth")
        app.buttons["editor.portrait.light"].tap(); sleep(1)
        let wheel = app.descendants(matching: .any)["editor.light"].firstMatch
        XCTAssertTrue(wheel.waitForExistence(timeout: 5))
        let natural = wheel.value as? String
        let top = wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
        top.press(forDuration: 0.05, thenDragTo: top.withOffset(CGVector(dx: -106, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.2)
        sleep(2)
        shot("30b-portrait-light")
        XCTAssertEqual(wheel.value as? String, "CONTOUR LIGHT", "two lamps further")
        XCTAssertNotEqual(natural, wheel.value as? String)
        top.withOffset(CGVector(dx: 53, dy: 7)).tap(); sleep(2)
        XCTAssertEqual(wheel.value as? String, "STAGE LIGHT", "a tap on the next lamp")
        shot("30c-portrait-stage")

        live.tap(); sleep(3)
        let frames = app.descendants(matching: .any)["editor.live.frames"].firstMatch, key = app.buttons["editor.live.key"]
        XCTAssertTrue(frames.waitForExistence(timeout: 10))
        shot("31-live")
        XCTAssertFalse(key.exists, "nothing else chosen yet")
        frames.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).tap(); sleep(2)
        XCTAssertTrue(key.waitForExistence(timeout: 5), "another frame can become the key photo")
        shot("31a-live-frame")
        XCTAssertEqual(frames.value as? String, "Original", "only looked at so far")
        key.tap(); sleep(2)
        XCTAssertFalse(key.exists)
        XCTAssertNotEqual(frames.value as? String, "Original")
        app.buttons["editor.live.sound"].tap()
        let tag = app.descendants(matching: .any)["editor.live"].firstMatch
        tag.tap(); sleep(1)
        XCTAssertFalse(app.buttons["editor.live.sound"].isEnabled, "a still photo has no sound")
        shot("31b-live-off")
        tag.tap(); sleep(1)
        // saved, and opened again as it was left
        done.tap()
        for name in ["Modify", "Allow"] where springboard.buttons[name].waitForExistence(timeout: 4) { springboard.buttons[name].tap(); break }
        XCTAssertTrue(edit.waitForExistence(timeout: 90), "saved"); sleep(2); edit.tap()
        XCTAssertTrue(ready.waitForExistence(timeout: 40)); sleep(1)
        XCTAssertFalse(done.isEnabled, "nothing changed yet")
        portrait.tap(); sleep(1)
        XCTAssertTrue(app.buttons["editor.portrait.light"].exists && app.staticTexts["editor.aperture"].exists)
        XCTAssertNotEqual(number.label, "ƒ2.8", "the aperture is remembered")
        shot("32-portrait-again")
        app.buttons["editor.cancel"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
    }
}

import XCTest

/// Calm walks through the app for a screen recording (.github/workflows/record.yml). Not a test of anything.
final class RecordTests: XCTestCase {
    override func setUp() { continueAfterFailure = true }
    private func mark(_ s: String) {
        let line = String(format: "%.2f %@ %@\n", Date().timeIntervalSince1970, name, s)
        if let h = FileHandle(forWritingAtPath: "/tmp/rec/marks.txt") { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
    }
    private func shot(_ n: String) {
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/rec/\(n).png")); mark("shot \(n)")
    }
    private func wait(_ s: Double) { usleep(UInt32(s * 1_000_000)) }
    @MainActor private func start(_ env: [String: String] = [:], _ args: [String] = ["-analysis.enabled", "<false/>", "-people.allowed", "<false/>"]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-backup.consented", "YES", "-whatsnew.seen", "99.0"] + args
        app.launchEnvironment = env.merging(["HR_ACCOUNT_SAMPLE": "you@example.com"]) { a, _ in a }
        app.launch()
        return app
    }
    /// A finger that moves slowly: up (the page goes down) or down
    @MainActor private func drag(_ app: XCUIApplication, _ from: Double, _ to: Double, _ v: Double = 700) {
        let a = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from)), b = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to))
        a.press(forDuration: 0.02, thenDragTo: b, withVelocity: XCUIGestureVelocity(v), thenHoldForDuration: 0)
    }
    @MainActor private func saved(_ app: XCUIApplication) {
        XCTAssertTrue(app.tabBars.buttons["Collections"].waitForExistence(timeout: 60)); sleep(6)
        app.tabBars.buttons["Collections"].tap()
        let pin = app.buttons["pin.recentlySaved"]
        XCTAssertTrue(pin.waitForExistence(timeout: 30)); sleep(5); mark("collections"); shot("collections")
        pin.tap()
        XCTAssertTrue(app.staticTexts["collection.count"].waitForExistence(timeout: 15)); sleep(3)
    }

    @MainActor func testA_Library() throws {
        let app = start()
        let all = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Full Access"]
        if all.waitForExistence(timeout: 30) { all.tap() }
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 120)); sleep(20)
        shot("library"); mark("go")
        drag(app, 0.35, 0.75); wait(0.3); drag(app, 0.35, 0.75); wait(1); drag(app, 0.7, 0.3, 1200); wait(1.5)
        mark("end"); app.terminate()
    }
    @MainActor func testB_Mosaic() throws {
        let app = start(); saved(app)
        mark("go"); wait(1)
        let layout = app.buttons["collection.layout"]
        XCTAssertTrue(layout.waitForExistence(timeout: 10)); layout.tap(); mark("mosaic"); wait(2); shot("mosaic-top")
        drag(app, 0.75, 0.35, 500); wait(0.3); drag(app, 0.75, 0.35, 500); wait(1.5); shot("mosaic")
        mark("end"); app.terminate()
    }
    @MainActor func testC_Memory() throws {
        let app = start(); saved(app)
        app.buttons["collection.more"].tap()
        let video = app.buttons["Play Memory Video"]
        XCTAssertTrue(video.waitForExistence(timeout: 5)); wait(0.8); mark("go"); video.tap(); wait(13); mark("played")
        let play = app.buttons["memory.play"], middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        for _ in 0..<3 where !play.exists { middle.tap(); _ = play.waitForExistence(timeout: 3) }
        mark("controls"); play.tap(); wait(1); shot("memory-player")
        app.buttons["memory.customize"].tap()
        let look = app.buttons["Customize Look"]
        XCTAssertTrue(look.waitForExistence(timeout: 5)); wait(1); mark("menu"); shot("memory-menu"); look.tap()
        XCTAssertTrue(app.buttons["looks.done"].waitForExistence(timeout: 5)); wait(1.5); mark("looks"); shot("memory-looks-1")
        for i in 2...4 { app.swipeLeft(); wait(1.2); shot("memory-looks-\(i)") }
        app.buttons["looks.done"].tap(); wait(2)
        mark("end"); app.terminate()
    }
    @MainActor func testD_Activity() throws {
        let app = start(["HR_ALBUM_SHARE": "talkAlbum"])
        XCTAssertTrue(app.tabBars.buttons["Collections"].waitForExistence(timeout: 60)); sleep(10)
        app.tabBars.buttons["Collections"].tap(); sleep(4)
        let album = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Summer'")).firstMatch
        for _ in 0..<6 where !(album.exists && album.isHittable) { drag(app, 0.7, 0.45, 900) }
        sleep(1); shot("shared-albums"); album.tap(); sleep(3); mark("go"); shot("shared-album"); wait(1)
        app.buttons["collection.activity"].tap()
        let like = app.buttons["talk.like"].firstMatch
        XCTAssertTrue(like.waitForExistence(timeout: 10)); wait(2)
        like.tap(); mark("liked"); wait(2); shot("activity")
        drag(app, 0.75, 0.45, 500); wait(1.5); shot("activity-2")
        app.buttons["activity.updates"].tap(); wait(2.5); shot("updates")
        mark("end"); print(app.debugDescription.prefix(3000)); app.terminate()
    }
    @MainActor func testE_Comment() throws {
        let app = start(["HR_ALBUM_SHARE": "talkPhoto"])
        let like = app.buttons["talk.like"].firstMatch
        XCTAssertTrue(like.waitForExistence(timeout: 90)); sleep(4); mark("go"); shot("shared-photo"); wait(1)
        like.tap(); mark("liked"); wait(1.2)
        app.buttons["talk.comments"].firstMatch.tap(); wait(1.5); shot("comments-open")
        let field = app.descendants(matching: .any)["comment.field"].firstMatch
        field.tap(); wait(1); mark("type"); field.typeText("Beautiful!"); wait(0.6)
        app.buttons["comment.send"].tap(); mark("sent"); wait(2.5); shot("comments")
        mark("end"); app.terminate()
    }
    @MainActor func testF_People() throws {
        let app = start(["HR_ASK_PEOPLE": "new"], ["-analysis.enabled", "<true/>"])
        let yes = app.buttons["people.ask.yes"]
        XCTAssertTrue(yes.waitForExistence(timeout: 90)); sleep(2); mark("go"); shot("people"); wait(2)
        drag(app, 0.6, 0.4, 400); wait(2); shot("people-2"); mark("end")
        app.terminate()
    }
    /// Touch and hold a video in the library: it plays above the menu
    @MainActor func testG_Hold() throws {
        let app = start()
        let all = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Full Access"]
        if all.waitForExistence(timeout: 30) { all.tap() }
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 120)); sleep(20)
        shot("hold-before"); mark("go")
        let video = app.images.matching(NSPredicate(format: "label BEGINSWITH 'Video'")).firstMatch
        XCTAssertTrue(video.waitForExistence(timeout: 10)); print(video.frame)
        video.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1.3)
        for i in 1...4 { wait(0.7); shot("hold-\(i)") }
        mark("end"); app.terminate()
    }
}

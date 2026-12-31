import XCTest

/// Two installed apps, the one with the old ID and the one with the new: scripts/check-move-apps.sh installs both and runs these, nothing else does.
/// Photos are allowed by tapping, as people do it: simctl can't give full access.
final class MoveTests: XCTestCase {
    private let old = XCUIApplication(bundleIdentifier: "org.homeroll.drime"), new = XCUIApplication(bundleIdentifier: "dev.saurabhbansal.fotos")
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private let file = "/tmp/fotos-move-test"

    override func setUp() { continueAfterFailure = false }
    override func tearDown() {
        shot("end")
        if (testRun?.failureCount ?? 0) > 0 { for a in [old, new, springboard] where a.state == .runningForeground { print(a.debugDescription) } }
        old.terminate(); new.terminate()
    }

    private func shot(_ name: String) {
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/move-\(self.name.contains("Screens") ? "screens" : "data")-\(name).png"))
    }
    @discardableResult private func tap(_ q: [XCUIElement], timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let e = q.first(where: { $0.exists && $0.isHittable }) { e.tap(); return true }
            usleep(300_000)
        }
        return false
    }
    private var allow: [XCUIElement] { ["Allow Full Access", "Allow Access to All Photos"].map { springboard.buttons[$0] } }

    /// Starts the app with one of the steps of `MoveArchive.test()` and waits for its answer, while iOS may ask for the photos
    private func step(_ app: XCUIApplication, _ what: String, ask: Bool = false) throws -> String {
        try? FileManager.default.removeItem(atPath: file + ".done")
        app.terminate()
        app.launchArguments = ["-backup.consented", "YES"]
        app.launchEnvironment = ["HR_MOVE": what, "HR_MOVE_FILE": file]
        if ask { app.launchEnvironment["FOTOS_TEST_ASK_PHOTOS"] = "1" }
        app.launch()
        if ask { XCTAssertTrue(tap(allow, timeout: 60), "iOS asks for the photos (\(what))") }
        let end = Date().addingTimeInterval(120)
        while Date() < end {
            if let d = try? String(contentsOfFile: file + ".done", encoding: .utf8) { print("MOVE \(what): \(d)"); return d }
            usleep(500_000)
        }
        shot("no-answer-\(what)")
        XCTFail("no answer to \(what); state \(app.state.rawValue)")
        return ""
    }
    private func everything(_ device: String) -> String { "\(device) arrived true caption At the lake cloud 1 ada true days 17" }

    /// Only the data
    @MainActor func testData() throws {
        try? FileManager.default.removeItem(atPath: file)
        let out = try step(old, "out", ask: true)
        XCTAssertTrue(out.hasSuffix(" resting true"), out)
        XCTAssertEqual(try step(new, "in", ask: true), "ok")
        XCTAssertEqual(try step(new, "look"), everything(String(out.split(separator: " ")[0])))
    }

    /// The way the owner goes: menu, Export Everything, the new app in the share sheet, open that once more
    @MainActor func testScreens() throws {
        let device = try step(old, "fill", ask: true)
        old.terminate(); old.launchEnvironment = [:]; old.launch()
        XCTAssertTrue(old.tabBars.buttons["Collections"].waitForExistence(timeout: 60)); sleep(3)
        old.tabBars.buttons["Collections"].tap()
        XCTAssertTrue(tap([old.buttons["collections.account"]], timeout: 30))
        let move = old.descendants(matching: .any)["account.move"].firstMatch
        XCTAssertTrue(old.descendants(matching: .any)["account.search"].firstMatch.waitForExistence(timeout: 20))
        for _ in 0..<6 where !(move.exists && move.isHittable) { old.swipeUp() }
        XCTAssertTrue(move.isHittable, "the menu offers the move, because the new app is there"); move.tap()
        let export = old.buttons["move.export"]
        XCTAssertTrue(export.waitForExistence(timeout: 10)); sleep(2); shot("1-export"); export.tap()

        let sheet = old.otherElements["ActivityListView"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 60), "the share sheet"); sleep(3); shot("2-share")
        let cells = old.cells.allElementsBoundByIndex.map(\.label)
        print("MOVE share sheet: \(cells)")
        XCTAssertEqual(cells.filter { $0.contains("Fotos") && !$0.contains("Export") }.count, 1, "one Fotos to choose, the other app")
        XCTAssertTrue(tap([old.cells["Fotos"].firstMatch, old.cells.matching(NSPredicate(format: "label CONTAINS 'Fotos' AND NOT label CONTAINS 'Export'")).firstMatch], timeout: 10))

        XCTAssertTrue(new.wait(for: .runningForeground, timeout: 60), "the new app opens")
        XCTAssertTrue(tap(allow, timeout: 60), "iOS asks for the photos")
        let again = new.descendants(matching: .any)["consent.again"].firstMatch
        XCTAssertTrue(again.waitForExistence(timeout: 90), "everything is read"); shot("3-ready")
        new.terminate(); new.launch()
        XCTAssertTrue(new.staticTexts["arrived.title"].waitForExistence(timeout: 60), "it says that everything is here"); sleep(1); shot("4-arrived")
        old.activate()
        XCTAssertTrue(old.staticTexts["moved.title"].waitForExistence(timeout: 30), "the old app rests"); sleep(1); shot("5-old")
        XCTAssertEqual(try step(new, "look"), everything(device))
    }
}

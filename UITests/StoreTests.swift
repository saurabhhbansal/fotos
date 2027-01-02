#if APPSTORE
import StoreKitTest
import XCTest

/// The App Store build only (.github/workflows/store.yml): the tips, bought from a store that Xcode plays (Tips.storekit), and that nothing
/// leads to the donation page or to a newer version elsewhere.
final class StoreTests: XCTestCase {
    private func shot(_ name: String) {
        try? FileManager.default.createDirectory(atPath: "/tmp/hr-shots", withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/hr-shots/\(name).png"))
    }

    @MainActor
    func testTips() throws {
        continueAfterFailure = false
        let store = try SKTestSession(configurationFileNamed: "Tips")
        store.resetToDefaultState(); store.clearTransactions(); store.disableDialogs = true
        let app = XCUIApplication(), any = app.descendants(matching: .any)
        app.launchArguments = ["-backup.consented", "YES", "-people.allowed", "<false/>", "-analysis.enabled", "<false/>"]
        app.launchEnvironment = ["HR_ACCOUNT_SAMPLE": "you@example.com"]
        let ask = addUIInterruptionMonitor(withDescription: "Photos") { a in
            let all = a.buttons["Allow Full Access"]
            guard all.exists else { return false }
            all.tap(); return true
        }
        defer { removeUIInterruptionMonitor(ask) }
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Collections"].waitForExistence(timeout: 90)); sleep(3)
        app.tabBars.buttons["Collections"].tap()
        let me = app.buttons["collections.account"]
        XCTAssertTrue(me.waitForExistence(timeout: 30)); XCTAssertEqual(me.label, "Account"); me.tap()

        let delete = any["drime.delete"].firstMatch, about = any["account.about"].firstMatch
        XCTAssertTrue(app.buttons["account.refresh"].waitForExistence(timeout: 15))
        let cloud = any["account.cloud"].firstMatch
        for _ in 0..<4 where !(cloud.exists && cloud.isHittable) { app.swipeUp() }
        cloud.tap()
        XCTAssertTrue(any["cloud.drime"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(any["cloud.pCloud"].exists, "the store sees only what works")
        any["cloud.drime"].firstMatch.tap()
        XCTAssertTrue(delete.waitForExistence(timeout: 10)); delete.tap()
        XCTAssertTrue(app.buttons["delete.continue"].waitForExistence(timeout: 10), "the way to delete the account at Drime"); sleep(1); shot("store-1-delete")
        app.navigationBars["Delete Drime Account"].buttons.element(boundBy: 0).tap()
        app.navigationBars["Drime"].buttons.element(boundBy: 0).tap()
        app.navigationBars["Cloud"].buttons.element(boundBy: 0).tap()
        for _ in 0..<4 where !(about.exists && about.isHittable) { app.swipeUp() }
        XCTAssertTrue(about.waitForExistence(timeout: 10)); about.tap()

        XCTAssertTrue(any["account.log"].firstMatch.waitForExistence(timeout: 30))
        XCTAssertFalse(any["about.star"].exists, "no way to GitHub")
        XCTAssertTrue(any["about.privacy"].firstMatch.exists, "the policy")
        XCTAssertFalse(any["about.author"].firstMatch.exists && app.links["about.author"].exists, "the name leads nowhere")
        let support = any["settings.support"].firstMatch
        XCTAssertTrue(support.waitForExistence(timeout: 20), "the store has the tips"); sleep(1); shot("store-2-about")
        support.tap()

        let said = any["tip.message"].firstMatch
        for id in ["small", "medium", "large", "huge"] {
            let b = app.buttons["dev.saurabhbansal.fotos.tip.\(id)"]
            XCTAssertTrue(b.waitForExistence(timeout: 10), id); b.tap()
            XCTAssertTrue(app.staticTexts["Thank you for your support!"].waitForExistence(timeout: 20), id)
            XCTAssertTrue(b.isEnabled, "can be bought again")
        }
        XCTAssertEqual(store.allTransactions().count, 4); shot("store-3-tips")

        // a child asks, the parent allows it later
        store.askToBuyEnabled = true
        app.buttons["dev.saurabhbansal.fotos.tip.small"].tap()
        XCTAssertTrue(app.staticTexts["Your tip waits to be allowed. Nothing else is needed from you here."].waitForExistence(timeout: 20)); shot("store-4-waiting")
        let waiting = try XCTUnwrap(store.allTransactions().first { $0.pendingAskToBuyConfirmation })
        try store.approveAskToBuyTransaction(identifier: waiting.identifier)
        XCTAssertTrue(app.staticTexts["Thank you for your support!"].waitForExistence(timeout: 20)); XCTAssertTrue(said.exists)
    }
}
#endif

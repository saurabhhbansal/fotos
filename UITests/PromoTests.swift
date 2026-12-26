import XCTest

/// Films the app for the promo video. Nothing here is a check: a step that does not work is noted and the next one follows.
final class PromoTests: XCTestCase {
    private let out = "/tmp/hr-shots", bus = "/tmp/hr-site"
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private let app = XCUIApplication()

    // MARK: Tools

    private func note(_ s: String) {
        let u = URL(fileURLWithPath: out + "/notes.txt"), old = (try? String(contentsOf: u, encoding: .utf8)) ?? ""
        try? (old + String(format: "%.2f  ", Date().timeIntervalSince1970) + s + "\n").write(to: u, atomically: true, encoding: .utf8)
    }
    private func shot(_ n: String) {
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(out)/\(n).png")); note("shot \(n)")
        try? app.debugDescription.write(toFile: "\(out)/\(n).tree.txt", atomically: true, encoding: .utf8)
    }
    private func mac(_ s: String, _ limit: Int = 100) {
        try? FileManager.default.removeItem(atPath: "\(bus)/mac.done")
        try? s.write(toFile: "\(bus)/mac.tmp", atomically: true, encoding: .utf8)
        try? FileManager.default.moveItem(atPath: "\(bus)/mac.tmp", toPath: "\(bus)/mac.want")
        for _ in 0..<limit where !FileManager.default.fileExists(atPath: "\(bus)/mac.done") { usleep(100_000) }
        note(s)
    }
    private func film(_ name: String, _ look: String = "light", _ act: () -> Void) {
        mac("look \(look)"); sleep(2); mac("film \(name)"); usleep(900_000)
        act(); sleep(2); mac("cut"); shot("\(name)-end")
    }
    private func ask(_ step: String, _ args: String = "", wait: TimeInterval = 0) {
        try? FileManager.default.removeItem(atPath: "\(bus)/\(step).done")
        try? args.write(toFile: "\(bus)/\(step).go", atomically: true, encoding: .utf8); note("ask \(step)")
        let end = Date().addingTimeInterval(wait)
        while Date() < end, !FileManager.default.fileExists(atPath: "\(bus)/\(step).done") { allowDelete(); usleep(400_000) }
    }
    @discardableResult private func allowDelete() -> Bool {
        if let b = [springboard.alerts.buttons["Delete"], app.alerts.buttons["Delete"], springboard.buttons["Delete"]].map(\.firstMatch).first(where: { $0.exists && $0.isHittable }) { b.tap(); return true }
        return false
    }
    private func waitDelete(_ pause: UInt32 = 1_200_000) {
        for _ in 0..<40 {
            if [springboard.alerts.buttons["Delete"], app.alerts.buttons["Delete"]].map(\.firstMatch).contains(where: { $0.exists }) { usleep(pause); allowDelete(); return }
            usleep(250_000)
        }
        note("NOT FOUND: the question about deleting")
    }
    @discardableResult
    private func tap(_ q: [XCUIElement], _ what: String, _ timeout: TimeInterval = 6) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            let q = q.map(\.firstMatch)
            if let e = q.first(where: { $0.exists && $0.isHittable }) { e.tap(); return true }
            if let e = q.first(where: { $0.exists }), Date() > end.addingTimeInterval(-timeout / 2) { e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); return true }
            usleep(200_000)
        }
        note("NOT FOUND: \(what)"); return false
    }
    private func button(_ words: String...) -> [XCUIElement] { words.flatMap { [app.buttons[$0], app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", $0)).firstMatch] } }
    private var any: XCUIElementQuery { app.descendants(matching: .any) }
    private var library: [XCUIElement] { [app.tabBars.buttons["Library"], app.buttons["library.newest"], app.buttons["Library"]] }
    private var collections: [XCUIElement] { [app.tabBars.buttons["Collections"], app.buttons["Collections"]] }
    private func at(_ x: Double, _ y: Double) -> XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
    private func drag(_ a: (Double, Double), _ b: (Double, Double), _ speed: Double = 900, hold: Double = 0) {
        at(a.0, a.1).press(forDuration: 0.03, thenDragTo: at(b.0, b.1), withVelocity: XCUIGestureVelocity(rawValue: speed), thenHoldForDuration: hold)
    }
    private func back() { tap([app.navigationBars.buttons["BackButton"], app.buttons["BackButton"], app.navigationBars.buttons["Back"], app.buttons["Back"]], "back", 4); sleep(1) }
    private func closeSheet() { if !tap([app.buttons["Close"]], "Close", 2) { app.swipeDown(velocity: .fast) }; sleep(1) }
    private func closeViewer() {
        if !tap([app.buttons["viewer.back"], app.buttons["BackButton"], app.buttons["Back"]], "close the viewer", 4) { drag((0.5, 0.4), (0.5, 0.9), 1300) }
        sleep(2)
    }
    /// The newest photo on the screen of the Library, or the one so many before it
    private func newest(_ before: Int = 0) -> XCUIElement? {
        let t = app.images.matching(identifier: "tile.sharp").allElementsBoundByIndex.filter { $0.exists && $0.frame.midY < app.frame.height * 0.9 && $0.frame.minY > 60 }
            .sorted { ($0.frame.midY.rounded(), $0.frame.midX) > ($1.frame.midY.rounded(), $1.frame.midX) }
        return t.count > before ? t[before] : t.first
    }
    private func press(_ e: XCUIElement?) { if let e { e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() } else { note("no tile"); at(0.5, 0.45).tap() } }

    private func begin(_ pins: String = "hidden,trash,recentlySaved,favorites", _ more: [String: String] = [:], share: Bool = true) {
        continueAfterFailure = true; executionTimeAllowance = 3000
        for d in [out, bus] { try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true) }
        mac("enroll")
        app.launchArguments = ["-pinned", pins, "-AppleTheme", "system", "-whatsnew.seen", "99"]
        app.launchEnvironment = ["HR_SITE_SHOTS": "1", "HR_SHOW_TOUCHES": "1"].merging(more) { $1 }
        app.launch()
        tap(["Allow Full Access", "Allow Access to All Photos", "Allow"].map { springboard.buttons[$0] }, "photos access", 60)
        _ = app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60); sleep(6)
    }
    private func prepare() {
        ask("fast"); ask("backup"); sleep(2); ask("backedup", wait: 300); ask("favorites", wait: 20); ask("albums", wait: 30); sleep(3)
    }
    private func analysed(_ limit: TimeInterval) {
        let start = Date()
        while Date().timeIntervalSince(start) < limit {
            if let d = FileManager.default.contents(atPath: "/tmp/hr-analysis.json"), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], j["due"] as? Int == 0, (j["total"] as? Int ?? 0) > 0 { break }
            sleep(2)
        }
        note("analysed after \(Int(Date().timeIntervalSince(start))) s: \((try? String(contentsOfFile: "/tmp/hr-analysis.json", encoding: .utf8)) ?? "-")")
    }
    private func top() { tap(library, "Library"); sleep(1); tap(library, "Library"); sleep(2) }

    // MARK: 1. Start, backup, library, deleting, sharing

    @MainActor func testStart() throws {
        begin()
        let line = app.staticTexts["library.subtitle"]
        ask("backup"); sleep(3)
        film("backup") { sleep(3); if tap([line], "the line under Library") { sleep(6) } }
        closeSheet()
        ask("backedup", wait: 480); sleep(1); ask("favorites", wait: 20); ask("albums", wait: 30); sleep(3)

        film("library") {
            drag((0.5, 0.35), (0.5, 0.75)); usleep(600_000); drag((0.5, 0.35), (0.5, 0.78), 1300); sleep(1)
            tap([app.segmentedControls.buttons["Months"], app.buttons["Months"]], "Months"); sleep(1)
            drag((0.5, 0.35), (0.5, 0.7)); usleep(700_000)
            tap([app.segmentedControls.buttons["Years"], app.buttons["Years"]], "Years"); sleep(1)
            drag((0.5, 0.35), (0.5, 0.6)); usleep(700_000)
            tap([app.segmentedControls.buttons["All"], app.buttons["All"]], "All"); sleep(1)
        }
        top()
        film("viewer") {
            press(newest(7)); sleep(2)
            drag((0.8, 0.45), (0.2, 0.45), 1100); usleep(900_000); drag((0.8, 0.45), (0.2, 0.45), 1100); usleep(900_000)
            drag((0.5, 0.6), (0.5, 0.25), 1000); sleep(3)
            drag((0.5, 0.6), (0.5, 0.35), 700); sleep(2)
        }
        drag((0.5, 0.3), (0.5, 0.8), 1000); sleep(1)
        film("shareoptions") {
            app.buttons["viewer.share"].firstMatch.press(forDuration: 0.9); usleep(900_000)
            if tap(button("Share Options"), "Share Options") {
                sleep(1); let s = app.switches["Unedited Original"]
                if s.waitForExistence(timeout: 4) { s.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap() }; sleep(1)
                tap([app.navigationBars["Options"].buttons["Share"], app.navigationBars.buttons["Share"]], "Share"); sleep(5)
            }
        }
        for _ in 0..<2 { tap([app.buttons["Close"], app.navigationBars.buttons["Cancel"], app.buttons["Cancel"]], "close the share sheet", 2) }
        if app.buttons["viewer.share"].firstMatch.exists == false { app.swipeDown(velocity: .fast); sleep(1) }
        film("menu") { tap([app.buttons["viewer.more"]], "More"); sleep(2) }
        at(0.5, 0.95).tap(); sleep(1); closeViewer(); top()

        film("select") {
            tap([app.buttons["library.select"]], "Select"); usleep(800_000)
            if let a = newest(9), let b = newest(4) {
                a.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.05, thenDragTo: b.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), withVelocity: 500, thenHoldForDuration: 0.2)
            }
            sleep(1); tap([app.buttons["More"]], "More", 3); sleep(1)
            if tap(button("Adjust Info"), "Adjust Info", 3) { sleep(2) }
        }
        at(0.5, 0.97).tap(); sleep(1); at(0.5, 0.97).tap(); sleep(1); tap([app.buttons["library.cancel"]], "Cancel", 4); sleep(1); top()

        film("delete") {
            press(newest(3)); sleep(2)
            tap([app.buttons["Delete"], app.buttons["trash"]], "Delete"); sleep(2)
            tap([app.buttons["Delete Photo"], app.sheets.buttons.firstMatch], "Delete Photo", 4)
            waitDelete(); sleep(2)
        }
        closeViewer(); tap(collections, "Collections"); sleep(3)
        film("trash") {
            sleep(1); tap([app.buttons["pin.trash"]], "Recently Deleted"); sleep(5)
            tap([app.buttons.matching(identifier: "trash.item").firstMatch], "the deleted photo"); sleep(2)
            tap([app.buttons.matching(NSPredicate(format: "identifier == 'trash.restore' OR label == 'Recover'")).firstMatch], "Recover"); sleep(1)
            tap([app.buttons["trash.confirm"], app.buttons["Recover to Drime"]], "Recover to Drime", 4); sleep(2)
        }
        // out of the app: the same library everywhere
        let messages = XCUIApplication(bundleIdentifier: "com.apple.MobileSMS")
        messages.launch(); sleep(4)
        _ = tap([messages.buttons["Continue"], messages.buttons["Not Now"], messages.buttons["OK"]], "a welcome (fine)", 3)
        if tap([messages.cells.firstMatch], "a conversation") {
            sleep(2)
            film("messages") {
                if tap([messages.buttons["add"], messages.buttons["Add"], messages.buttons["plus"], messages.buttons["Apps"], messages.buttons["appMenuButton"]], "plus") {
                    sleep(1)
                    if tap([messages.buttons["Photos"], messages.staticTexts["Photos"], messages.cells["Photos"]], "Photos in Messages") {
                        sleep(2); messages.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.64)).tap(); sleep(3)
                    }
                }
            }
        }
    }

    // MARK: 2. Albums, sharing, Hidden, assistants

    @MainActor func testAlbums() throws {
        begin(); prepare()
        ask("family", "IMG_2169 IMG_2306 IMG_2106 IMG_2076 IMG_2364 IMG_2028 IMG_2200 IMG_2218", wait: 30)
        ask("share", "IMG_2015 IMG_2022 IMG_2039 IMG_2018 IMG_2041 IMG_2050 IMG_2058", wait: 90); sleep(3)
        tap(collections, "Collections"); sleep(3)
        film("collections") {
            for _ in 0..<3 { drag((0.5, 0.72), (0.5, 0.34), 700); sleep(1) }
        }
        for _ in 0..<4 { app.swipeDown(velocity: .fast) }; sleep(1)
        film("shared") {
            tap([app.buttons["section.sharedAlbums"], app.buttons["section.albums"]], "Shared Albums"); sleep(2)
            tap([app.segmentedControls.buttons["Shared"]], "Shared", 2); sleep(1)
            tap([app.staticTexts["Family Weekend"], app.buttons.matching(NSPredicate(format: "label CONTAINS 'Family Weekend'")).firstMatch], "the family's album"); sleep(3)
            drag((0.5, 0.75), (0.5, 0.5)); sleep(1)
        }
        back(); sleep(1)
        film("sharedmore") {
            tap([app.staticTexts["Norway"], app.buttons.matching(NSPredicate(format: "label CONTAINS 'Norway'")).firstMatch], "Norway"); sleep(1)
            drag((0.5, 0.75), (0.5, 0.45)); usleep(400_000)
            ask("sharemore", "IMG_2076 IMG_2353 IMG_2029 IMG_2296 IMG_2327", wait: 25); sleep(2)
        }
        back()
        film("activity") { tap([app.segmentedControls.buttons["Activity"]], "Activity"); sleep(3) }
        ask("agentready", "IMG_2237 IMG_2062 IMG_2025", wait: 40)
        tap([app.segmentedControls.buttons["Personal"]], "Personal", 4); sleep(2)
        film("ai") {
            sleep(2); ask("agent", wait: 20); sleep(3)
            if tap([app.staticTexts["Dogs"], app.buttons.matching(NSPredicate(format: "label CONTAINS 'Dogs'")).firstMatch], "Dogs", 10) { sleep(3) }
        }
        back(); back(); app.swipeDown(velocity: .fast); sleep(1)
        if tap([app.buttons["Account"], app.buttons["collections.account"]], "Account"), tap([any["account.agents"]], "AI") {
            sleep(1)
            film("rights") {
                sleep(1); tap([any["agents.rights"]], "What They May Do"); sleep(1)
                for s in ["agents.allowChanges", "agents.sharePeople", "agents.shareLocations"] {
                    let e = app.switches[s]; if e.waitForExistence(timeout: 2) { if e.value as? String != "1" { e.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap() }; usleep(700_000) } else { note("no \(s)") }
                }
                sleep(1)
            }
            back()
            film("agentactivity") { tap([any["agents.activity"]], "Activity"); sleep(3) }
            back(); back(); closeSheet()
        }
        // one photo hidden by hand, then the album
        top()
        film("hide") {
            tap([app.buttons["library.select"]], "Select"); usleep(700_000)
            press(newest(8)); usleep(500_000); press(newest(7)); usleep(500_000); press(newest(5)); usleep(700_000)
            tap([app.buttons["More"]], "More", 3); sleep(1)
            tap([app.buttons["Hide"]], "Hide", 4); sleep(1)
            tap(button("Hide "), "Hide Photos", 4); waitDelete(); sleep(3)
        }
        tap([app.buttons["library.cancel"]], "Cancel", 2)
        ask("hide", "IMG_2351 IMG_2184 IMG_2250 IMG_2312 IMG_2102 IMG_2152", wait: 90); sleep(2)
        tap(collections, "Collections"); sleep(2); app.swipeDown(velocity: .fast); sleep(1)
        film("hidden") { sleep(1); if tap([app.buttons["pin.hidden"]], "Hidden") { sleep(6) } }
        back()
    }

    /// Deleting and getting it back, with nothing before it
    @MainActor func testDelete() throws {
        begin(); prepare(); shot("before")
        press(newest(3)); sleep(5); shot("open")
        film("delete") {
            sleep(1)
            if !tap([app.buttons["viewer.trash"], app.buttons["Delete"], app.buttons["trash"]], "Delete", 5) { at(0.885, 0.925).tap() }
            sleep(2); shot("asked")
            tap([app.buttons["Delete Photo"], app.sheets.buttons.firstMatch], "Delete Photo", 5)
            waitDelete(); sleep(2)
        }
        closeViewer(); shot("after"); tap(collections, "Collections"); sleep(4); shot("collections")
        film("trash") {
            sleep(1); tap([app.buttons["pin.trash"]], "Recently Deleted"); sleep(6); shot("trash-list")
            tap([app.buttons.matching(identifier: "trash.item").firstMatch], "the deleted photo"); sleep(3); shot("trash-photo")
            tap([app.buttons.matching(NSPredicate(format: "identifier == 'trash.restore' OR label == 'Recover'")).firstMatch], "Recover"); sleep(2); shot("trash-ask")
            tap([app.buttons["trash.confirm"], app.buttons["Recover to Drime"], app.buttons["Recover Photo"]], "Recover to Drime", 5); sleep(3)
        }
    }

    @MainActor func testShare() throws {
        begin()
        // the pages of sharing an album, with the app's own example behind them
        for page in ["choose", "linked", "new"] {
            app.terminate(); app.launchEnvironment = ["HR_ALBUM_SHARE": page, "HR_SHOW_TOUCHES": "1", "HR_SITE_SHOTS": "1"]; app.launch()
            if page == "new" {
                let name = app.textFields.firstMatch
                guard name.waitForExistence(timeout: 20) else { note("no new album"); continue }
                sleep(2)
                film("newshared") {
                    name.tap(); for c in "Lisbon 2026" { name.typeText(String(c)) }; name.typeText("\n")
                    let mail = app.textFields["E-mail address"]
                    if mail.waitForExistence(timeout: 8) { sleep(1); mail.tap(); mail.typeText("anna@example.com"); sleep(1); tap(button("Can view", "Permission"), "Permission", 3); sleep(2) }
                }
            } else if app.buttons["albumShare.link"].waitForExistence(timeout: 20) {
                sleep(2)
                film("link-\(page)") {
                    sleep(1); tap([app.buttons["albumShare.link"]], "Share a Link"); sleep(2)
                    if page == "choose" { let s = app.switches["Require Password"]; if s.waitForExistence(timeout: 3) { s.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap() }; sleep(2) }
                }
            } else { note("no page \(page)") }
        }
    }

    // MARK: 3. Search, people, memories, map

    @MainActor func testSmart() throws {
        begin("map,duplicates,receipts,pets,hidden"); prepare()
        analysed(420)
        tap([app.tabBars.buttons["Search"], app.buttons["Search"]], "Search"); sleep(2)
        let field = app.searchFields.firstMatch
        if field.waitForExistence(timeout: 6), !app.keyboards.firstMatch.exists { field.tap() }
        _ = tap([app.buttons["Continue"], app.keyboards.buttons["Continue"]], "keyboard tip (fine)", 4)
        if app.keyboards.firstMatch.exists { field.typeText("a"); sleep(3) }
        tap([app.buttons["Close"], app.buttons["Cancel"], app.buttons["close"]], "close the search", 4); sleep(1); tap(library, "Library"); sleep(2)
        film("search") {
            tap([app.tabBars.buttons["Search"], app.buttons["Search"]], "Search"); sleep(1)
            if !app.keyboards.firstMatch.exists { field.tap() }
            for w in ["dog in a blanket", "harbor coffee"] {
                for c in w { field.typeText(String(c)); usleep(20_000) }
                sleep(4); if w != "harbor coffee" { tap([app.buttons["Clear text"], field.buttons.firstMatch], "clear", 3); usleep(500_000); if !app.keyboards.firstMatch.exists { field.tap() } }
            }
        }
        field.typeText("\n"); sleep(1)
        if tap([app.images["tile.sharp"], app.images["Photo"]], "the receipt", 3) { sleep(3); shot("receipt"); closeViewer() }
        tap([app.buttons["Close"], app.buttons["Cancel"], app.buttons["close"]], "close the search", 4); sleep(1)
        tap(collections, "Collections"); sleep(3); shot("smart-collections")
        if tap([app.buttons["pin.map"]], "Map") { sleep(8); shot("map-first"); back() }
        film("map") { tap([app.buttons["pin.map"]], "Map"); sleep(3); app.pinch(withScale: 0.12, velocity: -2.2); sleep(3); drag((0.35, 0.5), (0.75, 0.55), 500); sleep(4) }
        back()
        film("receipts") { tap([app.buttons["pin.receipts"]], "Receipts"); sleep(4) }
        back()
        film("pets") { tap([app.buttons["pin.pets"]], "Pets"); sleep(4) }
        back(); for _ in 0..<2 { app.swipeDown(velocity: .fast) }; sleep(1)
        for _ in 0..<40 where app.staticTexts["No Memories"].exists { sleep(1) }
        shot("memories-row")
        if tap([app.buttons["section.memories"]], "Memories") {
            sleep(3)
            film("memories") {
                sleep(1); drag((0.5, 0.7), (0.5, 0.45), 600); sleep(1); drag((0.5, 0.4), (0.5, 0.65), 600); sleep(1)
                tap([app.buttons["memories.card"]], "a memory"); sleep(11); at(0.5, 0.4).tap(); sleep(3)
            }
            shot("memory-player")
            tap([app.buttons["Close"], app.buttons["xmark"], app.buttons["Schließen"]], "close the memory", 4); sleep(2)
            film("memorycreate") {
                tap([app.navigationBars.buttons["Create"], app.buttons["Create"]], "Create"); sleep(2)
                let f = app.textFields.firstMatch, v = app.textViews.firstMatch, e = f.exists ? f : v
                if e.waitForExistence(timeout: 4) { e.tap(); for c in "Mountains" { e.typeText(String(c)) } }
                sleep(1); tap([app.navigationBars.buttons["Create"].firstMatch, app.buttons.matching(identifier: "Create").element(boundBy: 1)], "Create it"); sleep(9)
            }
            shot("memory-own"); at(0.5, 0.4).tap(); sleep(1)
            tap([app.buttons["Close"], app.buttons["xmark"]], "close the own memory", 4); sleep(1); back()
        }
        for _ in 0..<7 where !(app.buttons["section.people"].exists && app.buttons["section.people"].frame.midY < app.frame.height * 0.6 && app.buttons["section.people"].frame.midY > 100) { drag((0.5, 0.7), (0.5, 0.5), 600); sleep(1) }
        film("people") {
            tap([app.buttons["section.people"]], "People"); sleep(2)
            tap([app.buttons["people.tile"], app.buttons["Unnamed"]], "a person"); sleep(3)
            tap([app.buttons["collection.more"], app.buttons["More"]], "More", 4); sleep(1)
            if tap(button("Add Name"), "Add Name", 4) { sleep(1); let f = app.textFields.firstMatch; if f.waitForExistence(timeout: 3) { f.typeText("Mia"); sleep(1); tap([app.buttons["Save"]], "Save", 4) }; sleep(3) }
        }
        back(); back(); shot("smart-end")
        film("reorder") {
            for _ in 0..<7 where !(app.buttons["Reorder"].exists && app.buttons["Reorder"].isHittable) { drag((0.5, 0.75), (0.5, 0.25), 1300); usleep(500_000) }
            tap([app.buttons["Reorder"]], "Reorder"); sleep(3)
        }
    }

    // MARK: 4. Editing

    private func edit(_ e: XCUIElement?) -> Bool {
        press(e); sleep(3)
        guard tap([app.buttons["viewer.edit"]], "Edit") else { return false }
        let ok = app.images["editor.ready"].waitForExistence(timeout: 30); sleep(1); return ok
    }
    private func leaveEditor() {
        tap([app.buttons["editor.cancel"]], "Cancel"); sleep(1); tap([app.buttons["Discard Changes"], app.buttons["Discard"]], "Discard", 3); sleep(2)
        closeViewer()
    }
    @MainActor func testEdit() throws {
        begin("hidden,trash,recentlySaved,favorites", ["HR_EDIT_LINGER": "0.6"]); analysed(90)
        if edit(newest(0)) {        // the red boat
            tap([app.buttons["editor.mode.tools"]], "Tools"); sleep(1)
            film("cleanup", "dark") {
                usleep(700_000); tap([app.buttons["editor.tool.clean"]], "Clean Up"); sleep(3)
                let p = app.images["editor.ready"].firstMatch
                func on(_ x: Double, _ y: Double) -> XCUICoordinate { p.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
                for (a, b) in [((0.10, 0.52), (0.29, 0.51)), ((0.36, 0.60), (0.09, 0.58)), ((0.11, 0.66), (0.36, 0.69))] {
                    on(a.0, a.1).press(forDuration: 0.05, thenDragTo: on(b.0, b.1), withVelocity: 240, thenHoldForDuration: 0.05); usleep(200_000)
                }
                sleep(1); tap([app.buttons["editor.clean.go"]], "remove")
                let keep = app.buttons["editor.tool.done"], ends = Date().addingTimeInterval(90)
                while !(keep.exists && keep.isEnabled && !app.buttons["editor.clean.go"].exists), Date() < ends { usleep(300_000) }
                sleep(2)
            }
        }
        app.terminate(); app.launch(); sleep(7)
        press(newest(2)); sleep(4); shot("pug")
        film("spatial", "dark") { tap([app.buttons["viewer.spatial"]], "Spatial"); sleep(9) }
        app.terminate(); app.launch(); sleep(7)
        if edit(newest(3)) {
            film("markup", "dark") {
                tap([app.buttons["editor.markup"]], "Markup"); sleep(3)
                drag((0.3, 0.42), (0.7, 0.42), 500); drag((0.7, 0.42), (0.62, 0.38), 400); drag((0.7, 0.42), (0.62, 0.46), 400); sleep(1)
            }
        }
    }

    @MainActor func testEditOld() throws {
        begin()
        // Portrait and Styles, with depth made up by the app
        app.terminate(); app.launchEnvironment["HR_EDIT_SAMPLE"] = "1"; app.launch(); sleep(6)
        if edit(newest(2)) {
            film("portrait", "dark") {
                tap([app.buttons["editor.mode.portrait"]], "Portrait"); sleep(1)
                tap([app.buttons["editor.portrait.depth"]], "Depth", 3); drag((0.5, 0.84), (0.75, 0.84), 200); sleep(1)
                tap([app.buttons["editor.portrait.light"]], "Light", 3); drag((0.5, 0.82), (0.3, 0.82), 250); sleep(1)
                tap([app.buttons["editor.mode.styles"]], "Styles"); sleep(1); drag((0.6, 0.79), (0.35, 0.79), 300); sleep(1); drag((0.6, 0.79), (0.35, 0.79), 300); sleep(1)
                tap([app.buttons["editor.mode.live"]], "Live", 3); sleep(3)
            }
            leaveEditor()
        }
        // the clip
        app.terminate(); app.launchEnvironment["HR_EDIT_SAMPLE"] = nil; app.launchArguments = ["-pinned", "videos,hidden", "-whatsnew.seen", "99", "-AppleTheme", "system"]; app.launch(); sleep(6)
        tap(collections, "Collections"); sleep(3)
        if tap([app.buttons["pin.videos"]], "Videos") {
            sleep(3); at(0.17, 0.62).tap(); sleep(3)
            if !app.buttons["video.playback"].exists { tap([app.images["tile.sharp"]], "the clip", 4); sleep(3) }
            shot("video")
            film("videoedit", "dark") {
                sleep(2); tap([app.buttons["viewer.edit"]], "Edit")
                let strip = any["editor.trim"].firstMatch; _ = strip.waitForExistence(timeout: 20); sleep(1)
                strip.coordinate(withNormalizedOffset: CGVector(dx: 0.985, dy: 0.5)).press(forDuration: 0.1, thenDragTo: strip.coordinate(withNormalizedOffset: CGVector(dx: 0.68, dy: 0.5)), withVelocity: 200, thenHoldForDuration: 0.1); sleep(1)
                tap([app.buttons["editor.speed"]], "Speed", 3); sleep(2)
            }
        }
    }

    // MARK: 5. Room on the iPhone, the menu, the first start, the backup outside the app

    @MainActor func testMenu() throws {
        begin(); prepare()
        tap(collections, "Collections"); sleep(2)
        if tap([app.buttons["Account"], app.buttons["collections.account"]], "Account") {
            sleep(1)
            film("account") { sleep(1); drag((0.5, 0.75), (0.5, 0.35), 700); sleep(2); drag((0.5, 0.4), (0.5, 0.8), 900); sleep(1) }
            if tap([any["account.backup"]], "Backup") {
                sleep(1)
                film("backuppage") { sleep(1); tap([any["backup.when"]], "When"); sleep(2) }
                at(0.3, 0.93).tap(); sleep(1); back()
            }
            if tap([any["account.search"]], "Search & People") { sleep(1); film("searchpage") { sleep(1); tap([app.buttons["info.search"]], "info", 3); sleep(3) }; at(0.5, 0.93).tap(); sleep(1); back() }
            if tap([any["account.storage"]], "Storage") {
                sleep(1)
                if tap([any["storage.freeup"]], "Free Up Space") { sleep(2); shot("freeup-page"); back() }
                let sw = app.switches["optimize.auto"]
                _ = sw.waitForExistence(timeout: 6); ask("storageopen", wait: 10); sleep(4); shot("storage-start")
                film("storage") {
                    sleep(2); ask("storageapp", wait: 10); usleep(900_000)
                    if sw.value as? String != "1" { sw.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap() }
                    if tap([any["optimize.review"].firstMatch], "Review", 20) { usleep(1_600_000); tap([app.buttons["optimize.remove"], app.buttons["Remove from iPhone"]], "Remove", 6); usleep(1_300_000) }
                    ask("storagesettings", wait: 15); sleep(2)
                }
            }
        }
        // the very first start
        app.terminate(); app.launchArguments = ["-backup.consented", "NO", "-whatsnew.seen", "0"]; app.launchEnvironment = ["HR_WHATS_NEW": "1", "DRIME_OAUTH_CLIENT_ID": "promo", "HR_SHOW_TOUCHES": "1"]; app.launch()
        if app.buttons["whatsnew.continue"].waitForExistence(timeout: 40) {
            sleep(1)
            film("welcome") { sleep(2); drag((0.5, 0.7), (0.5, 0.3), 700); sleep(2); tap([app.buttons["whatsnew.continue"]], "Continue"); sleep(3) }
        } else { note("no welcome") }
        app.terminate(); app.launchArguments = ["-backup.consented", "YES", "-whatsnew.seen", "99"]; app.launchEnvironment = ["HR_NEWER": "v9.1", "HR_ACCOUNT_SAMPLE": "you@example.com"]; app.launch(); sleep(6)
        // the backup goes on outside the app
        app.terminate(); app.launchArguments = ["-whatsnew.seen", "99"]; app.launchEnvironment = ["FOTOS_BACKUP_DEMO": "uploading"]; app.launch()
        _ = tap(button("Not Now", "Not now"), "no question (fine)", 5); sleep(9)
        film("island") {
            sleep(1); XCUIDevice.shared.press(.home); sleep(3)
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.028)).press(forDuration: 1.2); sleep(4)
        }
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap(); sleep(2)
    }

    /// Our widgets on the Home Screen, and what an assistant proposes
    @MainActor func testHome() throws {
        begin(); prepare(); analysed(240)
        tap(collections, "Collections"); sleep(3)
        for _ in 0..<60 where app.staticTexts["No Memories"].exists { sleep(1) }
        sleep(15)
        XCUIDevice.shared.press(.home); sleep(2)
        func add(_ page: Int, _ n: String) {
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.76)).press(forDuration: 2.2); sleep(2)
            guard tap([springboard.buttons["Edit"]], "Edit", 4) else { return }
            sleep(1); guard tap([springboard.buttons["Add Widget"]], "Add Widget", 4) else { return }
            sleep(3); let f = springboard.searchFields.firstMatch
            if f.waitForExistence(timeout: 5) { f.tap(); f.typeText("Photos"); sleep(3) }
            shotBoard("gallery-\(n)")
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.291)).tap(); sleep(3)
            for _ in 0..<page { springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.6)).press(forDuration: 0.05, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.6))); sleep(1) }
            shotBoard("widget-\(n)")
            tap([springboard.buttons["Add Widget"], springboard.buttons[" Add Widget"], springboard.buttons.matching(NSPredicate(format: "label CONTAINS 'Add Widget'")).firstMatch], "Add this widget", 4); sleep(2)
            tap([springboard.buttons["Done"]], "Done", 4); sleep(3)
        }
        add(1, "medium"); shotBoard("home-1")
        film("widgets") { add(4, "more") }
        sleep(20); shotBoard("home-2")
        film("home") { sleep(1); springboard.swipeLeft(); sleep(1); springboard.swipeRight(); sleep(2) }
        app.terminate(); app.launchEnvironment["HR_AGENTS_DEMO"] = "1"; app.launch(); sleep(8)
        tap(collections, "Collections"); sleep(2)
        if tap([app.buttons["Account"], app.buttons["collections.account"]], "Account"), tap([any["account.agents"]], "AI") {
            sleep(1)
            film("proposal") {
                sleep(1); tap([any["agents.activity"]], "Activity"); sleep(2)
                tap([any["agents.request"]], "the proposal"); sleep(4)
            }
        }
    }
    private func shotBoard(_ n: String) {
        shot(n); try? springboard.debugDescription.write(toFile: "\(out)/\(n).tree.txt", atomically: true, encoding: .utf8)
    }
}

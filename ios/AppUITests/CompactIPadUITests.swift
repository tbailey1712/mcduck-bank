import XCTest

/// Drives the real app on an iPad simulator at compact width (the Debug launch arguments `-forceCompact` and
/// `-flipCompactAfter` put the window in the compact size class, which is what Slide Over or a narrow Split View gives).
/// Run with ios/scripts/test-ipad-ui.sh (needs the emulators; it is not part of test-app.sh).
final class CompactIPadUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ extra: [String]) {
        app = XCUIApplication()
        app.launchArguments = ["-environment", "emulator", "-testUser", "manager-1", "-skipNotificationPrompt"] + extra
        app.launch()
    }

    private func shot(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["UI_SHOT_DIR"] else { return }
        let png = XCUIScreen.main.screenshot().pngRepresentation
        try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    private var back: XCUIElement { app.buttons["BackButton"] }

    /// Goes Back until the list of sections is on screen: its rows are there and no Back control is. Back can be out of
    /// reach for a moment while a screen moves, so each try waits for it.
    private func showSectionList() {
        for _ in 0..<3 where !sectionListIsUp {
            guard waitForHittableBack() else { break }
            back.tap(); sleepBriefly()
        }
        XCTAssertTrue(row("Customers").waitForExistence(timeout: 10), "the section list is not reachable")
    }
    private var sectionListIsUp: Bool { !back.exists && ["Customers", "Activity", "Settings"].allSatisfy { row($0).exists } }
    private func waitForHittableBack() -> Bool {
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"), object: back)
        return XCTWaiter().wait(for: [hittable], timeout: 5) == .completed
    }

    private func row(_ title: String) -> XCUIElement { app.staticTexts[title].firstMatch }
    private func sleepBriefly() { Thread.sleep(forTimeInterval: 0.8) }

    // a, b: first screen, every section opens, Back, opens again.
    func test_compact_everySectionOpensAndReopensAfterBack() {
        launch(["-forceCompact"])
        XCTAssertTrue(back.waitForExistence(timeout: 30), "compact: a detail screen with Back is first")
        sleepBriefly()
        shot("compact-1-first-screen")
        back.tap(); sleepBriefly()
        XCTAssertTrue(row("Customers").waitForExistence(timeout: 10))
        shot("compact-2-section-list")
        for title in ["Home", "Requests", "Customers", "Activity", "Settings"] {
            for round in 1...2 {
                showSectionList()
                row(title).tap()
                XCTAssertTrue(back.waitForExistence(timeout: 10), "\(title) (open \(round)): no Back control, no way to the list")
                sleepBriefly()
                shot("compact-3-\(title.lowercased())-open\(round)")
            }
        }
    }

    // c: Customers, a pushed account, and the way back to the list of sections.
    func test_compact_customersAndAnAccountHaveWayBack() {
        launch(["-forceCompact"])
        XCTAssertTrue(back.waitForExistence(timeout: 30))
        showSectionList()
        row("Customers").tap()
        XCTAssertTrue(app.staticTexts["Robin"].waitForExistence(timeout: 15))
        XCTAssertTrue(back.exists, "Customers list: no Back to the sections")
        shot("compact-4-customers")
        app.staticTexts["Robin"].tap()
        XCTAssertTrue(app.buttons["Add transaction"].waitForExistence(timeout: 15))
        shot("compact-5-account")
        XCTAssertTrue(back.exists)
        back.tap(); sleepBriefly()                                   // account -> customers list
        XCTAssertTrue(app.staticTexts["Robin"].waitForExistence(timeout: 10))
        XCTAssertTrue(back.exists, "back on the Customers list there must still be a way to the sections")
        back.tap(); sleepBriefly()                                   // customers list -> sections
        XCTAssertTrue(row("Activity").waitForExistence(timeout: 10))
        shot("compact-6-back-at-sections")
    }

    // A recent row on a customer's page opens its details.
    func test_customerPage_recentRowOpensItsDetails() {
        launch(["-startTab", "customers", "-openCustomer", "member-1"])
        let recent = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Allowance'")).firstMatch
        for _ in 0..<4 where !recent.exists { app.swipeUp() }
        XCTAssertTrue(recent.waitForExistence(timeout: 30), "no recent row on the customer's page")
        recent.tap()
        XCTAssertTrue(app.buttons["Close details"].waitForExistence(timeout: 10), "the details did not open")
    }

    // d: a sending sheet open across regular -> compact -> regular (the size is driven through a control file, no wall-clock waits).
    func test_sheetSurvivesRegularCompactRegular() {
        let file = NSTemporaryDirectory() + "compact-control-\(UUID().uuidString).txt"
        setSize("regular", file: file)
        launch(["-startTab", "customers", "-openCustomer", "member-1", "-compactControlFile", file])
        let add = app.buttons["Add transaction"]
        XCTAssertTrue(add.waitForExistence(timeout: 30))
        add.tap()
        let amount = app.textFields["Amount in dollars"]
        XCTAssertTrue(amount.waitForExistence(timeout: 10))
        amount.tap(); amount.typeText("25.00")
        let note = app.textFields["Description, optional"]
        note.tap(); note.typeText("Allowance")
        app.buttons["Review"].tap()
        XCTAssertTrue(app.buttons["Add entry"].waitForExistence(timeout: 10), "on the confirmation step")
        shot("flip-1-regular-before")
        setSize("compact", file: file)
        Thread.sleep(forTimeInterval: 4)                              // let the size class change settle
        shot("flip-2-compact")
        XCTAssertTrue(app.buttons["Add entry"].exists, "the sheet and its step survive going compact")
        setSize("regular", file: file)
        Thread.sleep(forTimeInterval: 4)
        shot("flip-3-regular-after")
        XCTAssertTrue(app.buttons["Add entry"].exists, "the sheet and its step survive going back to regular")
        app.buttons.matching(NSPredicate(format: "label == 'Back' AND identifier != 'BackButton'")).firstMatch.tap()   // the sheet's own Back
        XCTAssertTrue(app.textFields["Amount in dollars"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["Amount in dollars"].value as? String, "25.00", "the typed amount survived")
    }

    // R8: compact -> Back -> widen -> open a sending sheet -> narrow again -> widen again. The sheet and the typed input survive.
    private func setSize(_ text: String, file: String) { try? text.write(toFile: file, atomically: true, encoding: .utf8) }

    func test_sheetOpenedAfterBackSurvivesTheNextResize() {
        let file = NSTemporaryDirectory() + "compact-control-\(UUID().uuidString).txt"
        setSize("regular", file: file)
        launch(["-startTab", "customers", "-openCustomer", "member-1", "-compactControlFile", file])
        XCTAssertTrue(app.buttons["Add transaction"].waitForExistence(timeout: 30))
        setSize("compact", file: file)
        XCTAssertTrue(back.waitForExistence(timeout: 15), "compact: a Back control appears")
        sleepBriefly()
        showSectionList()                                            // Back until the section list: the sidebar pick is now nil
        setSize("regular", file: file)
        // Back popped the account too, so regular again shows the Customers list beside the sidebar.
        XCTAssertTrue(app.staticTexts["Robin"].waitForExistence(timeout: 15), "regular again: the Customers list is shown")
        app.staticTexts["Robin"].tap()
        let add = app.buttons["Add transaction"]
        XCTAssertTrue(add.waitForExistence(timeout: 15), "the account opens")
        XCTAssertTrue(add.isHittable)
        add.tap()
        let amount = app.textFields["Amount in dollars"]
        XCTAssertTrue(amount.waitForExistence(timeout: 10))
        amount.tap(); amount.typeText("25.00")
        let note = app.textFields["Description, optional"]
        note.tap(); note.typeText("Allowance")
        app.buttons["Review"].tap()
        XCTAssertTrue(app.buttons["Add entry"].waitForExistence(timeout: 10))
        shot("r8-1-regular-sheet-open")
        setSize("compact", file: file)
        Thread.sleep(forTimeInterval: 4)
        shot("r8-2-narrow-again")
        XCTAssertTrue(app.buttons["Add entry"].exists, "narrowing again must not drop the sheet")
        setSize("regular", file: file)
        Thread.sleep(forTimeInterval: 4)
        shot("r8-3-widened-again")
        XCTAssertTrue(app.buttons["Add entry"].exists, "widening again must not drop the sheet")
        app.buttons.matching(NSPredicate(format: "label == 'Back' AND identifier != 'BackButton'")).firstMatch.tap()
        XCTAssertEqual(app.textFields["Amount in dollars"].value as? String, "25.00", "the typed amount survived")
        XCTAssertEqual(app.textFields["Description, optional"].value as? String, "Allowance", "the typed description survived")
    }
}

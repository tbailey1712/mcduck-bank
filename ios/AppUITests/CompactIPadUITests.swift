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

    /// The list of sections is on screen when its Customers row is.
    private func showSectionList() {
        for _ in 0..<3 where back.exists && back.isHittable { back.tap(); sleepBriefly() }
        XCTAssertTrue(row("Customers").waitForExistence(timeout: 10), "the section list is not reachable")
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

    // d: a sending sheet open across regular -> compact -> regular.
    func test_sheetSurvivesRegularCompactRegular() {
        launch(["-startTab", "customers", "-openCustomer", "member-1", "-flipCompactAfter", "60", "-compactSeconds", "40"])
        let launchedAt = Date()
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
        // Regular until 60 s after launch, compact from 60 s to 100 s, regular again after that.
        XCTAssertLessThan(Date().timeIntervalSince(launchedAt), 55, "typing took too long to reach the sheet before the flip")
        Thread.sleep(forTimeInterval: max(0, 72 - Date().timeIntervalSince(launchedAt)))
        shot("flip-2-compact")
        XCTAssertTrue(app.buttons["Add entry"].exists, "the sheet and its step survive going compact")
        Thread.sleep(forTimeInterval: max(0, 112 - Date().timeIntervalSince(launchedAt)))
        shot("flip-3-regular-after")
        XCTAssertTrue(app.buttons["Add entry"].exists, "the sheet and its step survive going back to regular")
        app.buttons.matching(NSPredicate(format: "label == 'Back' AND identifier != 'BackButton'")).firstMatch.tap()   // the sheet's own Back
        XCTAssertTrue(app.textFields["Amount in dollars"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["Amount in dollars"].value as? String, "25.00", "the typed amount survived")
    }
}

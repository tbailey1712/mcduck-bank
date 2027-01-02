import XCTest

/// Undo and Cancel on a completed request are swipe actions (and a long-press or right-click menu) of its row; the other
/// controls of the same list each act alone. On the stand-in manager's made-up data (`-standInRole manager`: nothing is
/// signed in and nothing is sent). Run with ios/scripts/test-ipad-ui.sh, like the other UI tests.
final class RequestsSwipeUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ extra: [String] = []) {
        app = XCUIApplication()
        app.launchArguments = ["-environment", "emulator", "-standInRole", "manager", "-startTab", "requests", "-skipNotificationPrompt"] + extra
        app.launch()
        XCTAssertTrue(app.buttons["Completed"].waitForExistence(timeout: 30))
    }

    private func shot(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["UI_SHOT_DIR"] else { return }
        let png = XCUIScreen.main.screenshot().pngRepresentation
        try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    /// The status line of the stand-in's approved request (the only one with an entry, so the only one with both actions).
    private var approved: XCUIElement { app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Approved · '")).firstMatch }
    /// Undo and Cancel exist only as swipe or menu buttons, and the sheet's Cancel only while it is open.
    private var undo: XCUIElement { app.buttons["Undo"].firstMatch }
    private var cancel: XCUIElement { app.buttons["Cancel"].firstMatch }

    /// Opens Completed and scrolls until the approved request is well on screen.
    private func showApproved() {
        app.buttons["Completed"].tap()
        XCTAssertTrue(app.buttons["Completed"].waitForExistence(timeout: 5))
        for _ in 0..<4 where !(approved.exists && approved.isHittable && approved.frame.maxY < app.frame.height * 0.8) {
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(approved.isHittable, "the approved request is not reachable")
    }

    private func assertSheet(_ title: String) {
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 10), "no \"\(title)\" sheet")
    }

    func test_swipeRevealsUndoAndCancel_andUndoOpensItsSheet() {
        launch()
        XCTAssertFalse(approved.exists, "folded by default")
        showApproved()
        shot("requests-open")
        XCTAssertFalse(undo.exists, "no Undo on the card itself")
        approved.swipeLeft()
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        XCTAssertTrue(cancel.exists)
        shot("requests-swiped")
        undo.tap()
        assertSheet("Undo request")
        shot("requests-undo-sheet")
    }

    func test_menuOffersTheSameTwo_andCancelOpensItsSheet() {
        launch()
        showApproved()
        approved.press(forDuration: 1.2)
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "no menu")
        XCTAssertTrue(cancel.exists)
        shot("requests-menu")
        cancel.tap()
        assertSheet("Cancel request")
    }

    /// A List row may pass a tap anywhere in it to its buttons: here every button must need its own tap.
    func test_eachControlOfTheListActsAlone() {
        launch()
        let waiting = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Approve ' AND label CONTAINS 'for Robin'")).firstMatch
        XCTAssertTrue(waiting.waitForExistence(timeout: 10))
        app.staticTexts["Withdrawal"].firstMatch.tap()                                     // the card itself
        XCTAssertFalse(app.buttons["Confirm"].waitForExistence(timeout: 2), "a tap on the card opened a sheet")
        XCTAssertFalse(approved.exists, "a tap on the card unfolded Completed")
        waiting.tap()
        assertSheet("Approve request")
        cancel.tap()
        let reject = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reject ' AND label CONTAINS 'for Robin'")).firstMatch
        XCTAssertTrue(reject.waitForExistence(timeout: 5))
        reject.tap()
        assertSheet("Reject request")
        cancel.tap()
        app.buttons["Completed"].tap()
        XCTAssertTrue(app.staticTexts["Swipe left on a request to undo or cancel it."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Confirm"].exists, "the header only unfolds")
        app.buttons["Completed"].tap()
        XCTAssertTrue(approved.waitForNonExistence(timeout: 5), "the header folds again")
    }
}

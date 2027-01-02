import XCTest
@testable import BankCore

final class LaunchIntroTests: XCTestCase {
    func test_aColdStartHoldsUntilTheAnimationIsOver() {
        let intro = LaunchIntro()
        XCTAssertEqual(LaunchIntro.duration, 1.6)
        XCTAssertTrue(intro.holds(elapsed: 0, reduceMotion: false))
        XCTAssertTrue(intro.holds(elapsed: 1.59, reduceMotion: false))
        XCTAssertFalse(intro.holds(elapsed: 1.6, reduceMotion: false))
    }

    func test_reduceMotionNeverHolds() {
        XCTAssertFalse(LaunchIntro().holds(elapsed: 0, reduceMotion: true))
        XCTAssertFalse(LaunchIntro().holds(elapsed: 1, reduceMotion: true))
    }

    /// After a sign-out, back from Google, in a second window: the loading screen is there only while there is work.
    func test_aLaterLoadingScreenNeverHolds() {
        var intro = LaunchIntro()
        intro.finish()
        XCTAssertFalse(intro.holds(elapsed: 0, reduceMotion: false))
        XCTAssertFalse(intro.holds(elapsed: 1, reduceMotion: false))
    }
}

import XCTest
import BankCore
@testable import McDuckBank

/// The two ends of the opening animation: it takes over from the launch screen and leaves the emblem whole, without a jump.
final class BrandPoseTests: XCTestCase {
    func test_theFirstFrameIsTheLaunchScreensWheelAlone() {
        let first = BrandPose(elapsed: 0, playsIntro: true)
        XCTAssertEqual(first.wheelAngle, 0)
        XCTAssertEqual(first.wheelTravel, 0)
        XCTAssertEqual(first.ring, 0)
        XCTAssertEqual(first.duckRise, 0)
    }

    func test_theIntroEndsOnTheFinishedEmblem() {
        XCTAssertEqual(BrandPose(elapsed: LaunchIntro.duration, playsIntro: true), .finished)
        let before = BrandPose(elapsed: LaunchIntro.duration - 0.001, playsIntro: true)
        XCTAssertEqual(before.wheelAngle, 360, accuracy: 0.1)     // upright
        XCTAssertEqual(before.wheelTravel, 1)
        XCTAssertEqual(before.ring, 1)
        XCTAssertEqual(before.duckRise, 1, accuracy: 0.001)
    }

    func test_afterTheIntroOrWithoutItOnlyTheWheelTurnsOnceInSixSeconds() {
        XCTAssertEqual(BrandPose(elapsed: 0, playsIntro: false), .finished)
        var quarter = BrandPose.finished
        quarter.wheelAngle = 90
        XCTAssertEqual(BrandPose(elapsed: 1.5, playsIntro: false), quarter)
        XCTAssertEqual(BrandPose(elapsed: LaunchIntro.duration + 1.5, playsIntro: true).wheelAngle, 90, accuracy: 0.001)
    }
}

import XCTest
@testable import BankCore

final class CentralDateTests: XCTestCase {
    // 2026-12-21T04:30:00Z is 22:30 on 2026-12-20 in Chicago.
    private let now = Date(timeIntervalSince1970: 1_797_827_400)

    func testNowFixture() {
        XCTAssertEqual(ISO8601DateFormatter().date(from: "2026-12-21T04:30:00Z"), now)
    }

    func testTodayUsesCentralTime() {
        XCTAssertEqual(CentralDate.today(now: now), "2026-12-20")
        XCTAssertEqual(CentralDate.string(from: now), "2026-12-20")
    }

    func testSummerOffset() {
        let d = ISO8601DateFormatter().date(from: "2026-07-01T04:30:00Z")!
        XCTAssertEqual(CentralDate.string(from: d), "2026-06-30")
    }

    func testValidity() {
        XCTAssertTrue(CentralDate.isValidBusinessDate("2026-12-20", now: now))
        XCTAssertTrue(CentralDate.isValidBusinessDate("2020-02-29", now: now))
        XCTAssertFalse(CentralDate.isValidBusinessDate("2026-12-21", now: now))
        XCTAssertFalse(CentralDate.isValidBusinessDate("2026-02-30", now: now))
        XCTAssertFalse(CentralDate.isValidBusinessDate("2025-02-29", now: now))
        XCTAssertFalse(CentralDate.isValidBusinessDate("2026-13-01", now: now))
        XCTAssertFalse(CentralDate.isValidBusinessDate("2026-1-5", now: now))
        XCTAssertFalse(CentralDate.isValidBusinessDate("", now: now))
        XCTAssertFalse(CentralDate.isValidBusinessDate("not-a-date", now: now))
        XCTAssertFalse(CentralDate.isValidBusinessDate("2026-12-20 ", now: now))
    }
}

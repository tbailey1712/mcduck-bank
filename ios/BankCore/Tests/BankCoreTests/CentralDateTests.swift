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

    func testCentralMidnightBoundary() {
        let f = ISO8601DateFormatter()
        XCTAssertEqual(CentralDate.string(from: f.date(from: "2026-12-21T05:59:59Z")!), "2026-12-20")
        XCTAssertEqual(CentralDate.string(from: f.date(from: "2026-12-21T06:00:00Z")!), "2026-12-21")
        // Spring-forward and fall-back days
        XCTAssertEqual(CentralDate.string(from: f.date(from: "2026-03-08T05:59:59Z")!), "2026-03-07")
        XCTAssertEqual(CentralDate.string(from: f.date(from: "2026-03-08T06:00:00Z")!), "2026-03-08")
        XCTAssertEqual(CentralDate.string(from: f.date(from: "2026-11-01T04:59:59Z")!), "2026-10-31")
        XCTAssertEqual(CentralDate.string(from: f.date(from: "2026-11-01T05:00:00Z")!), "2026-11-01")
        XCTAssertFalse(CentralDate.isValidBusinessDate("2026-12-20x", now: now))
    }

    func testDateFromString_isNoonCentral_andRoundTrips() {
        let d = CentralDate.date(from: "2026-12-20")
        XCTAssertNotNil(d)
        XCTAssertEqual(d.map(CentralDate.string(from:)), "2026-12-20")
        XCTAssertEqual(d, ISO8601DateFormatter().date(from: "2026-12-20T18:00:00Z"), "noon in Chicago (UTC-6 in winter)")
        XCTAssertEqual(CentralDate.date(from: "2026-07-04").map(CentralDate.string(from:)), "2026-07-04")
        XCTAssertNil(CentralDate.date(from: "2026-02-30"))
        XCTAssertNil(CentralDate.date(from: "tomorrow"))
    }
}

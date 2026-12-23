import XCTest
@testable import BankCore

final class DisplayTextTests: XCTestCase {
    func test_shortDate() {
        XCTAssertEqual(DisplayText.shortDate(businessDate: "2026-12-01"), "Dec 1")
        XCTAssertEqual(DisplayText.shortDate(businessDate: "2026-11-28"), "Nov 28")
        XCTAssertNil(DisplayText.shortDate(businessDate: "nonsense"))
        XCTAssertNil(DisplayText.shortDate(businessDate: "2026-13-01"))
    }

    func test_sentText() {
        let now = Date(timeIntervalSince1970: 1_766_000_000)   // Dec 17 2025, Central
        XCTAssertEqual(DisplayText.sentText(createdAt: now.addingTimeInterval(-60), now: now), "Sent today")
        XCTAssertEqual(DisplayText.sentText(createdAt: now.addingTimeInterval(-3 * 86_400), now: now), "Sent Dec 14")
    }

    func test_spokenMoney() {
        XCTAssertEqual(DisplayText.spoken(Cents(value: 100_000)), "1,000 dollars")
        XCTAssertEqual(DisplayText.spoken(Cents(value: 2_005)), "20 dollars and 5 cents")
        XCTAssertEqual(DisplayText.spoken(Cents(value: 101)), "1 dollar and 1 cent")
        XCTAssertEqual(DisplayText.spoken(Cents(value: 50)), "50 cents")
        XCTAssertEqual(DisplayText.spoken(Cents(value: 0)), "0 dollars")
        XCTAssertEqual(DisplayText.spoken(Cents(value: -500)), "minus 5 dollars")
    }

    func test_initials() {
        XCTAssertEqual(DisplayText.initials("Robin"), "R")
        XCTAssertEqual(DisplayText.initials("robin smith"), "RS")
        XCTAssertEqual(DisplayText.initials("a b c"), "AB")
        XCTAssertEqual(DisplayText.initials("  "), "?")
    }
}

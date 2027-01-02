import XCTest
@testable import BankCore

final class EntryToneTests: XCTestCase {
    private func row(_ type: EntryType?, _ direction: Direction, reversedBy: String? = nil) -> LedgerRow {
        LedgerRow(id: "r", userId: "member-1", amount: Cents(value: 500), direction: direction, type: type,
                  rawType: type?.rawValue ?? "mystery", description: "", timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                  businessDate: "2023-11-14", transferId: "t", balanceAfter: nil, requestId: nil, reverses: nil, reversedBy: reversedBy)
    }

    func test_moneyFollowsItsDirection() {
        XCTAssertEqual(row(.deposit, .credit).tone, .moneyIn)
        for type in [EntryType.withdrawal, .serviceCharge, .bankfee] { XCTAssertEqual(row(type, .debit).tone, .moneyOut) }
    }
    func test_interestHasItsOwnTone_whenItCredits() {
        XCTAssertEqual(row(.interest, .credit).tone, .interest)
        XCTAssertEqual(row(.interest, .debit).tone, .moneyOut)
        XCTAssertEqual(row(.interest, .credit, reversedBy: "r1").tone, .void)
    }
    func test_aReversalIsACorrection_whicheverWayTheMoneyWent() {
        XCTAssertEqual(row(.reversal, .credit).tone, .correction)
        XCTAssertEqual(row(.reversal, .debit).tone, .correction)
    }
    func test_aReversedEntryIsVoid() {
        XCTAssertEqual(row(.withdrawal, .debit, reversedBy: "r1").tone, .void)
        XCTAssertEqual(row(.deposit, .credit, reversedBy: "r1").tone, .void)
    }
    func test_anUnknownTypeFollowsItsDirection() {
        XCTAssertEqual(row(nil, .credit).tone, .moneyIn)
        XCTAssertEqual(row(nil, .debit).tone, .moneyOut)
    }
}

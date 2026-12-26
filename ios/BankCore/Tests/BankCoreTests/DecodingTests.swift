import XCTest
@testable import BankCore

final class DecodingTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func nativeRow() -> [String: Any] {
        ["user_id": "member-1", "amount_cents": 1250, "direction": "credit",
         "transaction_type": "deposit", "description": "Allowance", "timestamp": date,
         "business_date": "2026-12-01", "transfer_id": "key-1", "balance_after_cents": 5000,
         "request_id": NSNull(), "reverses": NSNull(), "reversed_by": NSNull(),
         "created_by": "pat-1"]
    }

    func test_nativeLedgerRowDecodes() throws {
        let row = try Decode.ledgerRow(id: "key-1_0", nativeRow())
        XCTAssertEqual(row.id, "key-1_0")
        XCTAssertEqual(row.amount, Cents(value: 1250))
        XCTAssertEqual(row.direction, .credit)
        XCTAssertEqual(row.type, .deposit)
        XCTAssertEqual(row.balanceAfter, Cents(value: 5000))
        XCTAssertNil(row.requestId)
        XCTAssertEqual(row.timestamp, date)
    }

    func test_migratedLedgerRowDecodes() throws {
        var d = nativeRow()
        d["legacy_amount"] = 12.5
        d["balance_after_cents"] = nil
        d["description"] = ""
        let row = try Decode.ledgerRow(id: "old-1", d)
        XCTAssertNil(row.balanceAfter)
        XCTAssertEqual(row.description, "")
    }

    func test_legacyComment_keptVerbatim_otherwiseNil_andNeverFailsTheRow() throws {
        var d = nativeRow()
        XCTAssertNil(try Decode.ledgerRow(id: "a", d).legacyComment, "absent")
        d["legacy_comment"] = "  Robin said: thanks for the chores!  "
        XCTAssertEqual(try Decode.ledgerRow(id: "a", d).legacyComment, "  Robin said: thanks for the chores!  ")
        d["legacy_comment"] = NSNull()
        XCTAssertNil(try Decode.ledgerRow(id: "a", d).legacyComment, "null")
        d["legacy_comment"] = 42
        XCTAssertNil(try Decode.ledgerRow(id: "a", d).legacyComment, "a number")
    }

    func test_legacyFieldsMap_isIgnored() throws {
        var d = nativeRow()
        d["legacy_fields"] = ["note": "Sam's old note", "count": 3, "when": date] as [String: Any]
        let row = try Decode.ledgerRow(id: "a", d)
        XCTAssertEqual(row.amount, Cents(value: 1250))
        XCTAssertNil(row.legacyComment)
    }

    func test_bankfeeAndUnknownType() throws {
        var d = nativeRow()
        d["transaction_type"] = "bankfee"
        XCTAssertEqual(try Decode.ledgerRow(id: "a", d).type, .bankfee)
        d["transaction_type"] = "mystery"
        let row = try Decode.ledgerRow(id: "a", d)
        XCTAssertNil(row.type)
        XCTAssertEqual(row.rawType, "mystery")
    }

    func test_fractionOrStringAmountThrows() {
        for bad: Any in [12.5, "1250", true] {
            var d = nativeRow()
            d["amount_cents"] = bad
            XCTAssertThrowsError(try Decode.ledgerRow(id: "a", d)) {
                XCTAssertEqual(($0 as? DecodeError)?.field, "amount_cents")
            }
        }
    }

    func test_wholeNumbersOfAnyNumericTypeDecode() throws {
        let values: [Any] = [1250, Int64(1250), NSNumber(value: 1250), NSNumber(value: 1250.0), 1250.0, Int32(1250)]
        for v in values {
            var d = nativeRow()
            d["amount_cents"] = v
            XCTAssertEqual(try Decode.ledgerRow(id: "a", d).amount, Cents(value: 1250))
        }
    }

    func test_percentsAreExact() throws {
        let bank = try Decode.bank(id: "bank-1", [
            "name": "Family", "allow_new_users": true,
            "interest_rate_annual_percent": 2.25,
            "interest_premium_percent": -2.14,
            "interest_benchmark_percent": 2,
        ])
        XCTAssertEqual(bank.ratePercent, Decimal(string: "2.25"))
        XCTAssertEqual(bank.premiumPercent, Decimal(string: "-2.14"))
        XCTAssertEqual(bank.benchmarkPercent, Decimal(string: "2"))
        let viaNumber = try Decode.bank(id: "b", [
            "name": "F", "allow_new_users": false,
            "interest_rate_annual_percent": NSNumber(value: 4.35),
            "interest_premium_percent": 0.1, "interest_benchmark_percent": 4.25,
        ])
        XCTAssertEqual(viaNumber.ratePercent, Decimal(string: "4.35"))
        XCTAssertEqual(viaNumber.premiumPercent, Decimal(string: "0.1"))
    }

    func test_accountPhotoURL_tolerant() throws {
        func photo(_ v: Any?) throws -> URL? {
            var d: [String: Any] = ["balance_cents": 0, "held_cents": 0, "displayName": "Robin"]
            if let v { d["photoURL"] = v }
            return try Decode.account(id: "robin", d).photoURL
        }
        XCTAssertEqual(try photo("https://example.com/robin.jpg"), URL(string: "https://example.com/robin.jpg"))
        XCTAssertEqual(try photo("HTTPS://example.com/sam.png"), URL(string: "HTTPS://example.com/sam.png"))
        XCTAssertNil(try photo(nil), "missing")
        XCTAssertNil(try photo(NSNull()), "null")
        XCTAssertNil(try photo(""), "empty")
        XCTAssertNil(try photo("   "), "blank")
        XCTAssertNil(try photo(42), "non-string")
        XCTAssertNil(try photo(["url": "https://example.com/pat.jpg"]), "wrong shape")
        XCTAssertNil(try photo("http://example.com/jo.jpg"), "not https")
        XCTAssertNil(try photo("ftp://example.com/jo.jpg"), "not https")
        XCTAssertNil(try photo("not a url at all"), "unparsable")
        XCTAssertNil(try photo("https://"), "no host")
        XCTAssertNil(try photo("/relative/pat.jpg"), "no scheme")
    }

    func test_accountLastLoginAt_lenient() throws {
        struct Stamp: TimestampLike { var dateValue: Date }
        func login(_ v: Any?) throws -> Date? {
            var d: [String: Any] = ["balance_cents": 0, "held_cents": 0, "displayName": "Robin"]
            if let v { d["last_login_at"] = v }
            return try Decode.account(id: "member-1", d).lastLoginAt
        }
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(try login(Stamp(dateValue: when)), when)
        XCTAssertNil(try login(nil), "absent")
        XCTAssertNil(try login(NSNull()), "null")
        XCTAssertNil(try login("yesterday"), "wrong type")
        XCTAssertNil(try login(42), "number")
    }

    func test_accountInterestBearing_onlyARealTrueCounts() throws {
        func flag(_ v: Any?) throws -> Bool {
            var d: [String: Any] = ["balance_cents": 0, "held_cents": 0, "displayName": "Robin"]
            if let v { d["interest_bearing"] = v }
            return try Decode.account(id: "member-1", d).interestBearing
        }
        XCTAssertTrue(try flag(true))
        XCTAssertFalse(try flag(false))
        XCTAssertFalse(try flag(nil), "missing")
        XCTAssertFalse(try flag("true"), "a string")
        XCTAssertFalse(try flag(1), "a number")
        XCTAssertFalse(try flag(NSNull()), "null")
    }

    func test_accountAvailableAndMigratedProfile() throws {
        let a = try Decode.account(id: "member-1", ["balance_cents": 10000, "held_cents": 2500])
        XCTAssertEqual(a.available, Cents(value: 7500))
        XCTAssertEqual(a.displayName, "")
        let neg = try Decode.account(id: "m", ["balance_cents": -500, "held_cents": 0,
                                               "displayName": "Robin", "email": "robin@example.com",
                                               "createdAt": "not a timestamp"])
        XCTAssertEqual(neg.available, Cents(value: -500))
        XCTAssertEqual(neg.displayName, "Robin")
    }

    func test_requestAbsentOptionalsAndTimestampLike() throws {
        struct FakeStamp: TimestampLike { var dateValue: Date }
        let r = try Decode.request(id: "req-1", [
            "user_id": "member-1", "amount_cents": 500, "description": "Game", "status": "approved",
            "created_at": FakeStamp(dateValue: date), "transfer_id": "t-1",
            "reversed_by_transfer_id": "t-2",
        ])
        XCTAssertEqual(r.status, .approved)
        XCTAssertEqual(r.createdAt, date)
        XCTAssertNil(r.reason)
        XCTAssertEqual(r.transferId, "t-1")
        XCTAssertEqual(r.reversedByTransferId, "t-2")
    }

    func test_requestDecisionFieldsAreOptional_andUpdatedAtIsLenientForTheWaitingList() throws {
        let r = try Decode.request(id: "req-1", [
            "user_id": "member-1", "amount_cents": 500, "status": "pending", "created_at": date,
        ])
        XCTAssertNil(r.decidedAt)
        XCTAssertNil(r.decidedBy)
        XCTAssertEqual(r.updatedAt, date, "an older pending request without updated_at still reads")
        let d = try Decode.request(id: "req-2", [
            "user_id": "member-1", "amount_cents": 500, "status": "approved", "created_at": date,
            "updated_at": date.addingTimeInterval(60), "decided_at": date.addingTimeInterval(30), "decided_by": "manager-1",
        ])
        XCTAssertEqual(d.decidedAt, date.addingTimeInterval(30))
        XCTAssertEqual(d.decidedBy, "manager-1")
        XCTAssertEqual(d.updatedAt, date.addingTimeInterval(60))
    }

    func test_decidedRequestNeedsUpdatedAt_decisionFieldsStayOptional() throws {
        let base: [String: Any] = ["user_id": "member-1", "amount_cents": 500, "status": "cancelled", "created_at": date]
        XCTAssertThrowsError(try Decode.decidedRequest(id: "req-1", base)) {
            XCTAssertEqual($0 as? DecodeError, DecodeError(path: "withdrawal_tasks/req-1", field: "updated_at"))
        }
        var ok = base
        ok["updated_at"] = date.addingTimeInterval(5)
        let r = try Decode.decidedRequest(id: "req-1", ok)
        XCTAssertNil(r.decidedAt)
        XCTAssertNil(r.decidedBy)
        XCTAssertEqual(r.updatedAt, date.addingTimeInterval(5))
        var bad = ok
        bad["updated_at"] = "yesterday"
        XCTAssertThrowsError(try Decode.decidedRequest(id: "req-1", bad))
    }

    func test_rateChangeAndSettings() throws {
        let rc = try Decode.rateChange(id: "rc-1", [
            "status": "superseded", "current_rate_percent": 2, "proposed_rate_percent": 2.5,
            "benchmark_percent": 4.5, "premium_percent": -2, "created_at": date,
        ])
        XCTAssertEqual(rc.status, .superseded)
        XCTAssertEqual(rc.proposedPercent, Decimal(string: "2.5"))
        let s = try Decode.settings([
            "house_account_uid": "pat-1", "manager_uids": ["pat-1"],
            "latest_benchmark_percent": 4.33, "latest_benchmark_date": "2026-12-10",
        ])
        XCTAssertEqual(s.managerUids, ["pat-1"])
        XCTAssertNil(s.pendingRateChangeId)
        XCTAssertEqual(s.latestBenchmarkPercent, Decimal(string: "4.33"))
    }

    func test_auditNativeAndMigrated() throws {
        let native = try Decode.audit(id: "a1", [
            "action": "transaction.create", "actor_uid": "pat-1", "target_uid": "member-1",
            "created_at": date,
        ])
        XCTAssertEqual(native.action, "transaction.create")
        XCTAssertEqual(native.summary, "transaction.create")
        XCTAssertEqual(native.at, date)
        XCTAssertEqual(native.targetUid, "member-1")
        let migrated = try Decode.audit(id: "a2", ["event_type": "login", "timestamp": date, "user_id": "member-1"])
        XCTAssertEqual(migrated.action, "login")
        XCTAssertEqual(migrated.actorUid, "member-1")
        XCTAssertEqual(migrated.at, date)
    }

    func test_missingRequiredFieldNamesTheField() {
        var d = nativeRow()
        d["direction"] = nil
        XCTAssertThrowsError(try Decode.ledgerRow(id: "a", d)) {
            XCTAssertEqual(($0 as? DecodeError)?.field, "direction")
        }
    }

    func test_listSkipsBadDocumentAndReportsIt() {
        let good = ["user_id": "m", "amount_cents": 5, "description": "x", "status": "pending", "created_at": date] as [String: Any]
        var bad = good
        bad["status"] = "weird"
        let result = Decode.list([("a", good), ("b", bad), ("c", good)], Decode.request)
        XCTAssertEqual(result.items.map(\.id), ["a", "c"])
        XCTAssertEqual(result.skipped, [DecodeError(path: "withdrawal_tasks/b", field: "status")])
    }

    func test_everyTwoDecimalPercentDecodesExactly() throws {
        for hundredths in -2000...10000 {
            let sign = hundredths < 0 ? "-" : ""
            let a = abs(hundredths)
            let text = "\(sign)\(a / 100).\(String(format: "%02d", a % 100))"
            let dbl = Double(text)!
            let want = Decimal(string: text)
            for value: Any in [dbl, NSNumber(value: dbl)] {
                let bank = try Decode.bank(id: "b", ["name": "F", "allow_new_users": true,
                    "interest_rate_annual_percent": value, "interest_premium_percent": 0,
                    "interest_benchmark_percent": 0])
                XCTAssertEqual(bank.ratePercent, want, text)
            }
        }
    }

    func test_migratedAuditActorIsUserIdAndTargetIsNested() throws {
        let withTarget = try Decode.audit(id: "m1", [
            "event_type": "balance_adjusted", "timestamp": date, "user_id": "pat-1",
            "target": ["target_id": "member-1"] as [String: Any]])
        XCTAssertEqual(withTarget.actorUid, "pat-1")
        XCTAssertEqual(withTarget.targetUid, "member-1")
        let without = try Decode.audit(id: "m2", ["event_type": "login", "timestamp": date, "user_id": "pat-1"])
        XCTAssertEqual(without.actorUid, "pat-1")
        XCTAssertNil(without.targetUid)
        let native = try Decode.audit(id: "n", ["action": "x", "actor_uid": "pat-1", "target_uid": "member-1",
                                                "user_id": "other", "created_at": date])
        XCTAssertEqual(native.actorUid, "pat-1")
        XCTAssertEqual(native.targetUid, "member-1")
    }

    func test_nonPositiveAmountAndNegativeHeldThrow() {
        for bad in [0, -5] {
            var d = nativeRow()
            d["amount_cents"] = bad
            XCTAssertThrowsError(try Decode.ledgerRow(id: "a", d)) {
                XCTAssertEqual(($0 as? DecodeError)?.field, "amount_cents")
            }
        }
        XCTAssertThrowsError(try Decode.account(id: "a", ["balance_cents": 0, "held_cents": -1])) {
            XCTAssertEqual(($0 as? DecodeError)?.field, "held_cents")
        }
        XCTAssertNoThrow(try Decode.account(id: "a", ["balance_cents": -100, "held_cents": 0]))
    }
}

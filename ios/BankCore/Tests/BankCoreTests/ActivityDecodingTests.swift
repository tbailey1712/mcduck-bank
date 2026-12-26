import XCTest
@testable import BankCore

/// What an audit entry's `details` give the Activity sentences (contract 3.9, and the old app's shapes).
final class ActivityDecodingTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func native(_ action: String, target: String? = "member-1", _ details: Any?) throws -> AuditEntry {
        var d: [String: Any] = ["action": action, "actor_uid": "manager-1", "created_at": date]
        if let target { d["target_uid"] = target }
        if let details { d["details"] = details }
        return try Decode.audit(id: "a", d)
    }
    private func leg(_ uid: String, _ type: String, _ cents: Int, _ text: String) -> [String: Any] {
        ["uid": uid, "type": type, "direction": "credit", "amount_cents": cents, "description": text]
    }

    func test_transferDetails_takeTheLegOnTheTargetsAccount() throws {
        let e = try native("withdrawal_request.approve", ["legs": [leg("member-1", "withdrawal", 2000, "Birthday gift"), leg("manager-1", "deposit", 2000, "Birthday gift")],
                                                          "request_id": "r", "reverses": NSNull(), "release_hold_cents": 2000, "skip_funds_check": false] as [String: Any])
        XCTAssertEqual(e.details.amount, Cents(value: 2000))
        XCTAssertEqual(e.details.entryType, "withdrawal")
        let house = try native("transaction.create", target: "manager-1", ["legs": [leg("member-1", "withdrawal", 900, "x"), leg("manager-1", "deposit", 700, "y")]])
        XCTAssertEqual(house.details.amount, Cents(value: 700), "the leg whose uid is the target, not the first")
        let first = try native("transaction.create", target: nil, ["legs": [leg("member-1", "deposit", 300, "Allowance")]])
        XCTAssertEqual(first.details.amount, Cents(value: 300))
        XCTAssertEqual(first.details.text, "Allowance")
    }

    func test_reversal_reasonIsTheLegDescription() throws {
        let e = try native("transaction.reverse", target: "member-3", ["legs": [leg("member-3", "reversal", 150, "Charged by mistake")]])
        XCTAssertEqual(e.details.reason, "Charged by mistake")
        XCTAssertNil(e.details.text)
        XCTAssertEqual(e.details.entryType, "reversal")
    }

    func test_requestDetails() throws {
        let create = try native("withdrawal_request.create", ["amount_cents": 2000, "description": "Birthday gift"])
        XCTAssertEqual(create.details.amount, Cents(value: 2000))
        XCTAssertEqual(create.details.text, "Birthday gift")
        let reject = try native("withdrawal_request.reject", ["amount_cents": 2000, "reason": "Not now"])
        XCTAssertEqual(reject.details.reason, "Not now")
        let cancel = try native("withdrawal_request.cancel", ["amount_cents": 500])
        XCTAssertNil(cancel.details.reason)
    }

    func test_rateDetails() throws {
        let propose = try native("rate_change.propose", target: nil, ["benchmark_percent": 4.14, "premium_percent": -1.89, "proposed_rate_percent": 2.25, "current_rate_percent": 2])
        XCTAssertEqual(propose.details.rate, Decimal(string: "2.25"))
        XCTAssertEqual(propose.details.previousRate, Decimal(2))
        let approve = try native("rate_change.approve", target: nil, ["from_rate_percent": 2, "to_rate_percent": 2.25, "benchmark_percent": 4.14, "premium_percent": -1.89])
        XCTAssertEqual(approve.details.rate, Decimal(string: "2.25"))
        XCTAssertEqual(approve.details.previousRate, Decimal(2))
        let first = try native("rate_change.approve", target: nil, ["from_rate_percent": NSNull(), "to_rate_percent": 2.25])
        XCTAssertNil(first.details.previousRate)
        let reject = try native("rate_change.reject", target: nil, ["proposed_rate_percent": NSNull()])
        XCTAssertNil(reject.details.rate)
    }

    func test_settingsAndStatementsDetails() throws {
        XCTAssertEqual(try native("bank.settings", target: nil, ["allow_new_users": true]).details.allowNewUsers, true)
        XCTAssertEqual(try native("bank.settings", target: nil, ["allow_new_users": false]).details.allowNewUsers, false)
        let s = try native("statements.send", target: nil, ["year": 2026, "month": 11, "uid": NSNull()])
        XCTAssertEqual(s.details.year, 2026)
        XCTAssertEqual(s.details.month, 11)
        XCTAssertNil(try native("statements.send", target: nil, ["year": 2026, "month": 13]).details.month)
    }

    func test_malformedOrMissingDetails_neverFailTheEntry() throws {
        for bad: Any? in [nil, NSNull(), "oops", 5, ["amount_cents": "x", "legs": "no"] as [String: Any], ["amount_cents": 0] as [String: Any]] {
            let e = try native("withdrawal_request.create", bad)
            XCTAssertNil(e.details.amount)
        }
    }

    func test_archiveDetails_dollarsBecomeWholeCents() throws {
        func old(_ type: String, _ details: [String: Any], user: String = "manager-1") throws -> AuditEntry {
            try Decode.audit(id: "m", ["event_type": type, "timestamp": date, "user_id": user, "details": details])
        }
        XCTAssertEqual(try old("withdrawal_request_approved", ["amount": 20, "customer_id": "member-1"]).details.amount, Cents(value: 2000))
        XCTAssertEqual(try old("withdrawal_request_approved", ["amount": 20.1, "customer_id": "member-1"]).details.amount, Cents(value: 2010))
        XCTAssertEqual(try old("withdrawal_request_approved", ["amount": 19.99]).details.amount, Cents(value: 1999))
        XCTAssertNil(try old("withdrawal_request_approved", ["amount": 20.005]).details.amount, "not a whole number of cents: left out, never rounded")
        XCTAssertNil(try old("withdrawal_request_approved", ["amount": 0]).details.amount)
        XCTAssertNil(try old("withdrawal_request_approved", ["amount": -5]).details.amount)
        XCTAssertNil(try old("withdrawal_request_approved", ["amount": "20"]).details.amount)
        XCTAssertNil(try old("withdrawal_request_approved", [:]).details.amount)
        let created = try old("transaction_created", ["transaction_id": "t", "account_affected": "member-1",
            "transaction_details": ["amount": 25, "transaction_type": "deposit", "description": "Allowance"] as [String: Any]])
        XCTAssertEqual(created.details.amount, Cents(value: 2500))
        XCTAssertEqual(created.details.entryType, "deposit")
        XCTAssertEqual(created.details.text, "Allowance")
        XCTAssertEqual(created.targetUid, "member-1", "the old app named the account in the details")
        let deleted = try old("transaction_deleted", ["account_affected": "member-1", "deleted_transaction": ["amount": 12, "transaction_type": "withdrawal"] as [String: Any]])
        XCTAssertEqual(deleted.details.amount, Cents(value: 1200))
        let rejected = try old("withdrawal_request_rejected", ["amount": 5, "rejection_reason": "Not now", "customer_id": "member-2"])
        XCTAssertEqual(rejected.details.reason, "Not now")
        XCTAssertEqual(rejected.targetUid, "member-2")
        XCTAssertEqual(try old("cloud_function_executed", ["function_name": "calculateInterest"]).details.functionName, "calculateInterest")
        XCTAssertNil(try old("login_denied", ["account_affected": "unknown"]).targetUid)
    }

    func test_oldBankLoginDenied_keepsTheAddressForTheRowNote() throws {
        let e = try Decode.audit(id: "m", ["event_type": "login_denied", "timestamp": date, "user_id": "unknown",
                                           "details": ["email": "pat@example.com", "account_affected": "unknown"]])
        XCTAssertEqual(e.details.email, "pat@example.com")
        XCTAssertEqual(ActivityText.row(for: e, names: [:]).note, "pat@example.com")
    }

    func test_nativeEntryNeverTakesATargetFromTheDetails() throws {
        let e = try native("transaction.create", target: nil, ["customer_id": "member-9"])
        XCTAssertNil(e.targetUid)
    }

    private func old(_ type: String, _ details: [String: Any], user: String = "manager-1") throws -> AuditEntry {
        try Decode.audit(id: "m", ["event_type": type, "timestamp": date, "user_id": user, "details": details])
    }

    /// src/services/withdrawalDepositService.js: the house deposit the old app logged for every approved withdrawal. Its
    /// `customer_id` is the customer who withdrew, NOT the account the deposit went to.
    func test_oldHouseDeposit_isAboutTheHouseAccount_notTheCustomer() throws {
        let e = try old("transaction_created", ["id": "t", "user_id": "manager-1", "amount": 15, "transaction_type": "deposit",
            "description": "House deposit from customer withdrawal (Robin, Movie tickets)", "linked_withdrawal_id": "w", "customer_id": "member-1",
            "created_by": "withdrawal_deposit_service", "request_type": "house_deposit", "initiated_by": "withdrawal_service"], user: "system")
        XCTAssertEqual(e.actorUid, "system")
        XCTAssertEqual(e.targetUid, "manager-1")
        XCTAssertEqual(e.details.amount, Cents(value: 1500))
        XCTAssertEqual(e.details.entryType, "deposit")
        let sentence = ActivityText.sentence(for: e, names: ["manager-1": "Pat", "member-1": "Robin"])
        XCTAssertEqual(sentence, "The bank deposited $15.00 into Pat's account: House deposit from customer withdrawal (Robin, Movie tickets).")
        XCTAssertFalse(sentence.contains("Robin's account"))
    }

    func test_transactionCreated_neverTakesTheCustomerAsTheAccount() throws {
        XCTAssertNil(try old("transaction_created", ["amount": 15, "transaction_type": "deposit", "customer_id": "member-1"], user: "system").targetUid)
        XCTAssertEqual(try old("transaction_created", ["account_affected": "member-2", "customer_id": "member-1", "user_id": "manager-1"]).targetUid, "member-2",
                       "account_affected first")
        XCTAssertEqual(try old("transaction_created", ["transaction_details": ["user_id": "member-2", "amount": 5] as [String: Any]]).targetUid, "member-2")
    }

    func test_customerIdIsTheTarget_onlyForWithdrawalRequests() throws {
        for type in ["withdrawal_request_created", "withdrawal_request_approved", "withdrawal_request_rejected", "withdrawal_request_cancelled"] {
            XCTAssertEqual(try old(type, ["customer_id": "member-1"]).targetUid, "member-1", type)
        }
        for type in ["transaction_edited", "transaction_deleted", "user_updated", "config_updated"] {
            XCTAssertNil(try old(type, ["customer_id": "member-1"]).targetUid, type)
        }
    }

    func test_accountEditedNamesTheAccountOfAnEdit() throws {
        XCTAssertEqual(try old("transaction_edited", ["account_edited": "member-2"]).targetUid, "member-2")
        XCTAssertEqual(try old("transaction_deleted", ["account_affected": "member-2"]).targetUid, "member-2")
    }

    func test_createdAtIsPreferredOverTimestamp() throws {
        let later = date.addingTimeInterval(500)
        let e = try Decode.audit(id: "x", ["action": "a", "created_at": later, "timestamp": date])
        XCTAssertEqual(e.at, later)
    }

    func test_interestBearingDetail_mustBeARealBoolean() throws {
        XCTAssertEqual(try native("account.interest_bearing", target: "member-1", ["interest_bearing": true]).details.interestBearing, true)
        XCTAssertEqual(try native("account.interest_bearing", target: "member-1", ["interest_bearing": false]).details.interestBearing, false)
        XCTAssertNil(try native("account.interest_bearing", target: "member-1", ["interest_bearing": 1]).details.interestBearing)
        XCTAssertNil(try native("account.interest_bearing", target: "member-1", ["interest_bearing": "true"]).details.interestBearing)
        XCTAssertNil(try native("account.interest_bearing", target: "member-1", [:]).details.interestBearing)
    }

    func test_allowNewUsersMustBeARealBoolean() throws {
        XCTAssertNil(try native("bank.settings", target: nil, ["allow_new_users": 1]).details.allowNewUsers)
        XCTAssertNil(try native("bank.settings", target: nil, ["allow_new_users": "true"]).details.allowNewUsers)
    }

    func test_supersededBy_saysWhetherAnotherProposalTookItsPlace() throws {
        XCTAssertEqual(try native("rate_change.supersede", target: nil, ["superseded_by": "rc-2"]).details.hasSuccessor, true)
        XCTAssertEqual(try native("rate_change.supersede", target: nil, ["superseded_by": NSNull()]).details.hasSuccessor, false)
        XCTAssertNil(try native("rate_change.supersede", target: nil, ["other": 1]).details.hasSuccessor)
        let e = try native("rate_change.supersede", target: nil, ["superseded_by": "rc-secret-id"])
        XCTAssertFalse(ActivityText.sentence(for: e, names: [:]).contains("rc-secret-id"))
    }

    func test_anEventNameInCapitals_stillChoosesTheTargetByEvent() throws {
        XCTAssertEqual(try old("TRANSACTION_CREATED", ["user_id": "manager-1", "customer_id": "member-1"], user: "system").targetUid, "manager-1")
        XCTAssertEqual(try old("Withdrawal_Request_Approved", ["customer_id": "member-1"]).targetUid, "member-1")
    }

    func test_anEmptySupersededBy_isNoSuccessor() throws {
        XCTAssertEqual(try native("rate_change.supersede", target: nil, ["superseded_by": ""]).details.hasSuccessor, false)
    }

    func test_absurdOldAmounts_areLeftOut_neverGarbage() throws {
        for amount: Any in [1e30, 1e16, 1e14, 9.1e13, Double.greatestFiniteMagnitude, 1e300] {
            XCTAssertNil(try old("withdrawal_request_approved", ["amount": amount]).details.amount, "\(amount)")
        }
        XCTAssertEqual(try old("withdrawal_request_approved", ["amount": 9e13]).details.amount, Cents(value: 9_000_000_000_000_000))
    }
}

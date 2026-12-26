import XCTest
@testable import BankCore

final class ActivityTextTests: XCTestCase {
    private let names = ["manager-1": "Pat", "member-1": "Robin", "member-2": "Sam", "member-3": "Jo"]
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func e(_ action: String, actor: String? = "manager-1", target: String? = nil, _ details: AuditDetails = AuditDetails()) -> AuditEntry {
        AuditEntry(id: "x", at: date, actorUid: actor, action: action, targetUid: target, summary: action, details: details)
    }
    private func said(_ entry: AuditEntry) -> String { ActivityText.sentence(for: entry, names: names) }
    private func cents(_ n: Int) -> Cents { Cents(value: n) }

    func test_signInAndRefusalAndManagerReversalsHavePlainWording() {
        XCTAssertEqual(said(e("auth.sign_in", actor: "member-1", target: "member-1")), "Signed in")
        XCTAssertEqual(said(e("auth.sign_in_refused", actor: "member-1", target: nil,
                              AuditDetails(email: "pat@example.com"))), "Sign-in refused: pat@example.com")
        XCTAssertEqual(said(e("auth.sign_in_refused", actor: nil)), "Sign-in refused")
        XCTAssertEqual(said(e("withdrawal_request.reopen", target: "member-9",
                              AuditDetails(amount: cents(2000), reason: "Counted wrong"))), "Request reopened: $20.00: Counted wrong")
        XCTAssertEqual(said(e("withdrawal_request.reopen", target: "member-9")), "Request reopened")
        XCTAssertEqual(said(e("withdrawal_request.cancel_by_manager", target: "member-9",
                              AuditDetails(amount: cents(2000), reason: "Not needed"))), "Request cancelled by banker: $20.00: Not needed")
        XCTAssertEqual(said(e("withdrawal_request.cancel_by_manager", target: "member-9",
                              AuditDetails(amount: cents(2000)))), "Request cancelled by banker: $20.00")
        XCTAssertEqual(said(e("withdrawal_request.cancel_by_manager", target: "member-9",
                              AuditDetails(reason: "Not needed"))), "Request cancelled by banker: Not needed")
        // The target's name is known: the line says whose request.
        XCTAssertEqual(said(e("withdrawal_request.reopen", target: "member-1",
                              AuditDetails(amount: cents(2000), reason: "Counted wrong"))), "Robin's request reopened: $20.00: Counted wrong")
        XCTAssertEqual(said(e("withdrawal_request.reopen", target: "member-1")), "Robin's request reopened")
        XCTAssertEqual(said(e("withdrawal_request.cancel_by_manager", target: "member-1",
                              AuditDetails(amount: cents(2000), reason: "Not needed"))), "Robin's request cancelled by banker: $20.00: Not needed")
        XCTAssertEqual(said(e("withdrawal_request.cancel_by_manager", target: "member-1")), "Robin's request cancelled by banker")
        // No target at all: unchanged.
        XCTAssertEqual(said(e("withdrawal_request.reopen", target: nil)), "Request reopened")
        XCTAssertFalse(said(e("withdrawal_request.reopen", target: "member-1")).contains("nil"))
    }

    func test_newAuditDetailsDecodeLeniently() throws {
        func entry(_ action: String, _ details: [String: Any]) throws -> AuditEntry {
            try Decode.audit(id: "a", ["created_at": Date(timeIntervalSince1970: 1_700_000_000), "action": action, "details": details])
        }
        XCTAssertEqual(try entry("auth.sign_in_refused", ["email": "pat@example.com", "code": "registration-closed"]).details.email, "pat@example.com")
        XCTAssertNil(try entry("auth.sign_in_refused", ["email": NSNull(), "code": "no-email"]).details.email)
        let r = try entry("withdrawal_request.cancel_by_manager", ["previous_status": "approved", "amount_cents": 2000, "reason": "Not needed",
                                                                    "reversed_transfer_id": "t1", "reversal_transfer_id": NSNull()])
        XCTAssertEqual(r.details.amount, cents(2000))
        XCTAssertEqual(r.details.reason, "Not needed")
        let odd = try entry("withdrawal_request.reopen", ["amount_cents": "x", "reason": 5, "email": 7])
        XCTAssertNil(odd.details.amount)
        XCTAssertNil(odd.details.reason)
        XCTAssertNil(odd.details.email, "wrong-typed email")
    }

    /// Every action in contract 3.9, in every variant the data can take.
    func test_sentenceForEachKnownAction() {
        let table: [(String, AuditEntry, String)] = [
            ("account.create", e("account.create", actor: "member-1", target: "member-1"), "Robin's account was created."),
            ("account.create, no target: the actor's", e("account.create", actor: "member-1"), "Robin's account was created."),
            ("account.create, nobody known", e("account.create", actor: "ghost"), "An account was created."),
            ("manager.promote", e("manager.promote", target: "member-2"), "Pat made Sam a manager."),
            ("manager.promote, themselves", e("manager.promote", target: "manager-1"), "Pat became a manager."),
            ("withdrawal_request.create", e("withdrawal_request.create", actor: "member-1", target: "member-1",
                AuditDetails(amount: cents(2000), text: "Birthday gift")), "Robin asked to withdraw $20.00: Birthday gift."),
            ("withdrawal_request.create, nothing else", e("withdrawal_request.create", actor: "member-1", target: "member-1"),
                "Robin asked to withdraw money."),
            ("withdrawal_request.cancel, by the owner", e("withdrawal_request.cancel", actor: "member-1", target: "member-1",
                AuditDetails(amount: cents(2000))), "Robin cancelled a withdrawal request for $20.00."),
            ("withdrawal_request.cancel, by a manager", e("withdrawal_request.cancel", target: "member-1",
                AuditDetails(amount: cents(2000))), "Pat cancelled Robin's withdrawal request for $20.00."),
            ("withdrawal_request.reject", e("withdrawal_request.reject", target: "member-1",
                AuditDetails(amount: cents(2000), reason: "Too much this week")), "Pat rejected Robin's withdrawal of $20.00: Too much this week."),
            ("withdrawal_request.reject, no reason", e("withdrawal_request.reject", target: "member-1",
                AuditDetails(amount: cents(2000))), "Pat rejected Robin's withdrawal of $20.00."),
            ("withdrawal_request.approve", e("withdrawal_request.approve", target: "member-1",
                AuditDetails(amount: cents(2000), entryType: "withdrawal", text: "Birthday gift")), "Pat approved Robin's withdrawal of $20.00."),
            ("withdrawal_request.approve, no amount", e("withdrawal_request.approve", target: "member-1"), "Pat approved Robin's withdrawal."),
            ("transaction.create deposit", e("transaction.create", target: "member-1",
                AuditDetails(amount: cents(2500), entryType: "deposit", text: "Deposit")), "Pat deposited $25.00 into Robin's account."),
            ("transaction.create deposit, own words", e("transaction.create", target: "member-1",
                AuditDetails(amount: cents(2500), entryType: "deposit", text: "Birthday money")), "Pat deposited $25.00 into Robin's account: Birthday money."),
            ("transaction.create withdrawal", e("transaction.create", target: "member-1",
                AuditDetails(amount: cents(500), entryType: "withdrawal", text: "Withdrawal")), "Pat withdrew $5.00 from Robin's account."),
            ("transaction.create service_charge", e("transaction.create", target: "member-3",
                AuditDetails(amount: cents(150), entryType: "service_charge", text: "Service charge")), "Pat charged a $1.50 service charge to Jo's account."),
            ("transaction.create interest (the job)", e("transaction.create", actor: "system:interest", target: "member-1",
                AuditDetails(amount: cents(146), entryType: "interest", text: "Monthly interest (2.00% a year)")), "Interest of $1.46 was paid to Robin."),
            ("transaction.create interest, no amount", e("transaction.create", actor: "system:interest", target: "member-1",
                AuditDetails(entryType: "interest")), "Interest was paid to Robin."),
            ("transaction.create interest by a manager", e("transaction.create", target: "member-1",
                AuditDetails(amount: cents(500), entryType: "interest", text: "Interest")), "Interest of $5.00 was paid to Robin."),
            ("transaction.create other type", e("transaction.create", target: "member-1",
                AuditDetails(amount: cents(300), entryType: "bonus")), "Pat added a $3.00 entry to Robin's account."),
            ("transaction.create, nothing known", e("transaction.create", target: "member-1"), "Pat added an entry to Robin's account."),
            ("transaction.reverse", e("transaction.reverse", target: "member-3",
                AuditDetails(amount: cents(150), entryType: "reversal", reason: "Charged by mistake")),
                "Pat reversed a $1.50 entry on Jo's account: Charged by mistake."),
            ("transaction.reverse, no amount", e("transaction.reverse", target: "member-3", AuditDetails(reason: "Oops.")),
                "Pat reversed an entry on Jo's account: Oops."),
            ("rate_change.propose", e("rate_change.propose", AuditDetails(rate: Decimal(string: "2.25"), previousRate: Decimal(2))),
                "Pat proposed changing the rate to 2.25% a year."),
            ("rate_change.propose by the check", e("rate_change.propose", actor: "system:rate_check", AuditDetails(rate: Decimal(string: "2.25"))),
                "The bank proposed changing the rate to 2.25% a year."),
            ("rate_change.propose, no rate", e("rate_change.propose"), "Pat proposed a rate change."),
            ("rate_change.supersede, replaced", e("rate_change.supersede", AuditDetails(hasSuccessor: true)), "Pat replaced a pending rate change."),
            ("rate_change.supersede by the check, replaced", e("rate_change.supersede", actor: "system:rate_check", AuditDetails(hasSuccessor: true)),
                "The bank replaced a pending rate change."),
            ("rate_change.supersede, withdrawn", e("rate_change.supersede", AuditDetails(hasSuccessor: false)), "Pat withdrew a pending rate change."),
            ("rate_change.supersede, not said", e("rate_change.supersede"), "Pat withdrew a pending rate change."),
            ("rate_change.approve", e("rate_change.approve", AuditDetails(rate: Decimal(string: "2.25"), previousRate: Decimal(2))),
                "Pat approved changing the rate from 2.00% a year to 2.25% a year."),
            ("rate_change.approve, same rate", e("rate_change.approve", AuditDetails(rate: Decimal(2), previousRate: Decimal(2))),
                "Pat approved keeping the rate at 2.00% a year."),
            ("rate_change.approve, no previous", e("rate_change.approve", AuditDetails(rate: Decimal(string: "2.25"))),
                "Pat approved the new rate of 2.25% a year."),
            ("rate_change.approve, nothing", e("rate_change.approve"), "Pat approved a rate change."),
            ("rate_change.reject", e("rate_change.reject", AuditDetails(rate: Decimal(string: "2.25"))), "Pat rejected the proposed rate of 2.25% a year."),
            ("rate_change.reject, nothing", e("rate_change.reject"), "Pat rejected a rate change."),
            ("bank.settings on", e("bank.settings", AuditDetails(allowNewUsers: true)), "Pat opened registration."),
            ("bank.settings off", e("bank.settings", AuditDetails(allowNewUsers: false)), "Pat closed registration."),
            ("account.interest_bearing on", e("account.interest_bearing", target: "member-1", AuditDetails(interestBearing: true)),
                "Pat turned interest on for Robin's account."),
            ("account.interest_bearing off", e("account.interest_bearing", target: "member-1", AuditDetails(interestBearing: false)),
                "Pat turned interest off for Robin's account."),
            ("account.interest_bearing, nothing", e("account.interest_bearing", target: "member-1"), "Pat changed interest on Robin's account."),
            ("bank.settings, nothing", e("bank.settings"), "Pat changed a bank setting."),
            ("statements.send, everyone", e("statements.send", AuditDetails(year: 2026, month: 11)), "Pat asked for statements for November 2026 to be sent."),
            ("statements.send, one account", e("statements.send", target: "member-1", AuditDetails(year: 2026, month: 11)),
                "Pat asked for Robin's statement for November 2026 to be sent."),
            ("statements.send by the job", e("statements.send", actor: "system:statements", AuditDetails(year: 2026, month: 11)),
                "The bank asked for statements for November 2026 to be sent."),
            ("statements.send, no month", e("statements.send"), "Pat asked for statements to be sent."),
            ("statements.send, unknown account", e("statements.send", target: "ghost", AuditDetails(year: 2026, month: 11)),
                "Pat asked for an account's statement for November 2026 to be sent."),
        ]
        for (name, entry, want) in table { XCTAssertEqual(said(entry), want, name) }
    }

    /// Every `event_type` the old app wrote (src/services/auditService.js and its callers).
    func test_sentenceForEachMigratedEventType() {
        let table: [(String, AuditEntry, String)] = [
            ("login_success", e("login_success", actor: "member-1"), "Robin signed in."),
            ("login_failure", e("login_failure", actor: "member-1"), "Robin could not sign in."),
            ("logout", e("logout", actor: "member-1"), "Robin signed out."),
            ("transaction_created", e("transaction_created", target: "member-1", AuditDetails(amount: cents(2500), entryType: "deposit")),
                "Pat deposited $25.00 into Robin's account."),
            ("transaction_created, interest", e("transaction_created", target: "member-1", AuditDetails(amount: cents(146), entryType: "interest")),
                "Interest of $1.46 was paid to Robin."),
            ("transaction_edited", e("transaction_edited", target: "member-1"), "Pat edited an entry on Robin's account."),
            ("transaction_deleted", e("transaction_deleted", target: "member-1", AuditDetails(amount: cents(1200))),
                "Pat deleted a $12.00 entry from Robin's account."),
            ("transaction_deleted, no amount", e("transaction_deleted", target: "member-1"), "Pat deleted an entry from Robin's account."),
            ("withdrawal_request_created", e("withdrawal_request_created", actor: "member-1", AuditDetails(amount: cents(2000), text: "Birthday gift")),
                "Robin asked to withdraw $20.00: Birthday gift."),
            ("withdrawal_request_approved", e("withdrawal_request_approved", target: "member-1", AuditDetails(amount: cents(2000))),
                "Pat approved Robin's withdrawal of $20.00."),
            ("withdrawal_request_rejected", e("withdrawal_request_rejected", target: "member-1", AuditDetails(amount: cents(2000), reason: "Not now")),
                "Pat rejected Robin's withdrawal of $20.00: Not now."),
            ("withdrawal_request_cancelled", e("withdrawal_request_cancelled", actor: "member-1", target: "member-1", AuditDetails(amount: cents(2000))),
                "Robin cancelled a withdrawal request for $20.00."),
            ("user_created", e("user_created", target: "member-1"), "Robin's account was created."),
            ("user_created, no target: not the actor's", e("user_created", actor: "manager-1"), "An account was created."),
            ("bankfee", e("transaction_created", target: "member-1", AuditDetails(amount: cents(250), entryType: "bankfee")),
                "A $2.50 bank fee was charged to Robin's account."),
            ("bankfee, no amount", e("transaction_created", target: "member-1", AuditDetails(entryType: "bankfee")),
                "A bank fee was charged to Robin's account."),
            ("type in capitals", e("transaction_created", target: "member-1", AuditDetails(amount: cents(2500), entryType: "DEPOSIT")),
                "Pat deposited $25.00 into Robin's account."),
            ("old house deposit: the house account, by the system", e("transaction_created", actor: "system", target: "manager-1",
                AuditDetails(amount: cents(1500), entryType: "deposit", text: "House deposit from customer withdrawal (Robin, Movie tickets)")),
                "The bank deposited $15.00 into Pat's account: House deposit from customer withdrawal (Robin, Movie tickets)."),
            ("old deposit that says nothing of whose account", e("transaction_created", actor: "system",
                AuditDetails(amount: cents(1500), entryType: "deposit")), "The bank deposited $15.00 into an account."),
            ("cancel, nobody named", e("withdrawal_request.cancel", actor: "member-1", AuditDetails(amount: cents(500))),
                "Robin cancelled a withdrawal request for $5.00."),
            ("user_updated", e("user_updated", target: "member-2"), "Pat updated Sam's account."),
            ("user_updated, no target", e("user_updated"), "Pat updated an account."),
            ("config_updated", e("config_updated"), "Pat changed a bank setting."),
            ("cloud_function_executed, interest", e("cloud_function_executed", AuditDetails(functionName: "calculateInterest")), "Pat ran the monthly interest."),
            ("cloud_function_executed, statements", e("cloud_function_executed", AuditDetails(functionName: "sendMonthlyStatements")),
                "Pat sent the monthly statements."),
            ("cloud_function_executed, other", e("cloud_function_executed", AuditDetails(functionName: "x")), "Pat ran a bank job."),
            ("profile_updated", e("profile_updated", actor: "member-1"), "Robin updated their profile."),
            ("unauthorized_access_attempt", e("unauthorized_access_attempt", actor: "member-1"),
                "Robin tried to do something they were not allowed to do."),
            ("permission_denied", e("permission_denied", actor: "member-1"), "Robin was refused permission to do something."),
            ("login_denied", e("login_denied", actor: "unknown"), "Someone was not allowed to sign in."),
            ("account_merged", e("account_merged", actor: "member-1"), "Robin's accounts were merged."),
            ("account_merged, nobody known", e("account_merged", actor: nil), "Two accounts were merged."),
            ("upper case is the same event", e("LOGIN_SUCCESS", actor: "member-1"), "Robin signed in."),
        ]
        for (name, entry, want) in table { XCTAssertEqual(said(entry), want, name) }
    }

    func test_aNameThatIsOnlySpaces_isNoName() {
        let blank = ["member-1": "   "]
        XCTAssertEqual(ActivityText.sentence(for: e("login_success", actor: "member-1"), names: blank), "Someone signed in.")
        XCTAssertEqual(ActivityText.actorLabel(for: e("login_success", actor: "member-1"), names: blank), "Someone")
    }

    func test_unknownAction_showsRawAction() {
        XCTAssertEqual(said(e("widget.frobnicate", target: "member-1")), "widget.frobnicate")
        XCTAssertEqual(said(e("mystery_event", actor: "member-1")), "mystery_event")
        XCTAssertEqual(said(e("")), "Unknown activity")
    }

    func test_aPersonWithNoAccount_isSomeoneOrAnAccount_neverTheUid() {
        let ghost = "ghost-uid-123"
        let cases: [AuditEntry] = [
            e("withdrawal_request.create", actor: ghost, target: ghost, AuditDetails(amount: cents(2000))),
            e("withdrawal_request.approve", target: ghost, AuditDetails(amount: cents(2000))),
            e("transaction.create", target: ghost, AuditDetails(amount: cents(2500), entryType: "deposit")),
            e("transaction.create", actor: ghost, target: "member-1", AuditDetails(amount: cents(2500), entryType: "deposit")),
            e("manager.promote", target: ghost), e("login_success", actor: ghost), e("statements.send", target: ghost, AuditDetails(year: 2026, month: 11)),
            e("transaction.create", actor: "system:interest", target: ghost, AuditDetails(amount: cents(146), entryType: "interest")),
        ]
        for c in cases { XCTAssertFalse(said(c).contains(ghost), said(c)) }
        XCTAssertEqual(said(cases[0]), "Someone asked to withdraw $20.00.")
        XCTAssertEqual(said(cases[1]), "Pat approved an account's withdrawal of $20.00.")
        XCTAssertEqual(said(cases[2]), "Pat deposited $25.00 into an account.")
        XCTAssertEqual(said(cases[3]), "Someone deposited $25.00 into Robin's account.")
        XCTAssertEqual(said(cases[4]), "Pat made an account a manager.")
        XCTAssertEqual(said(cases[5]), "Someone signed in.")
        XCTAssertEqual(said(cases[7]), "Interest of $1.46 was paid to an account.")
    }

    func test_systemActionsSayTheBank_andNoActorIsSomeone() {
        XCTAssertEqual(said(e("rate_change.propose", actor: "system:rate_check", AuditDetails(rate: Decimal(string: "1.5")))),
                       "The bank proposed changing the rate to 1.50% a year.")
        XCTAssertEqual(ActivityText.actorLabel(for: e("x", actor: "system:interest"), names: names), "System")
        XCTAssertEqual(ActivityText.actorLabel(for: e("x", actor: "manager-1"), names: names), "Pat")
        XCTAssertEqual(ActivityText.actorLabel(for: e("x", actor: "nobody"), names: names), "Someone")
        XCTAssertEqual(ActivityText.actorLabel(for: e("x", actor: nil), names: names), "Someone")
    }

    func test_anAmountTheEntryDoesNotHave_isLeftOut_notGuessed() {
        XCTAssertEqual(said(e("withdrawal_request.reject", target: "member-1")), "Pat rejected Robin's withdrawal.")
        XCTAssertEqual(said(e("transaction.reverse", target: "member-3", AuditDetails(reason: "x"))), "Pat reversed an entry on Jo's account: x.")
        XCTAssertFalse(said(e("withdrawal_request.cancel", target: "member-1")).contains("$"))
    }

    func test_reasonsAreShownAsWritten_andNotGivenASecondFullStop() {
        XCTAssertEqual(said(e("withdrawal_request.reject", target: "member-1", AuditDetails(amount: cents(100), reason: "Ask Mom!"))),
                       "Pat rejected Robin's withdrawal of $1.00: Ask Mom!")
        XCTAssertEqual(said(e("withdrawal_request.reject", target: "member-1", AuditDetails(amount: cents(100), reason: "  not now  "))),
                       "Pat rejected Robin's withdrawal of $1.00: not now.")
    }

    func test_nothingButTheSentenceReachesThePerson_noKeysTokensOrIds() throws {
        let native = try Decode.audit(id: "doc-id-77", [
            "action": "withdrawal_request.approve", "actor_uid": "manager-1", "target_uid": "member-1",
            "ref_id": "transfer-ref-9", "created_at": date,
            "details": ["legs": [["uid": "member-1", "type": "withdrawal", "direction": "debit", "amount_cents": 2000, "description": "Birthday gift"]],
                        "request_id": "req-id-5", "reverses": NSNull(), "release_hold_cents": 2000, "skip_funds_check": false,
                        "idempotency_key": "key-abc", "token": "tok-secret"] as [String: Any]])
        let s = said(native)
        XCTAssertEqual(s, "Pat approved Robin's withdrawal of $20.00.")
        for secret in ["doc-id-77", "transfer-ref-9", "req-id-5", "key-abc", "tok-secret", "Birthday"] { XCTAssertFalse(s.contains(secret)) }
    }

    func test_timeText_isCentral() {
        // 2026-12-20 15:42 UTC is 9:42 AM in Chicago (CST); 2026-07-01 17:05 UTC is 12:05 PM (CDT).
        XCTAssertEqual(ActivityText.timeText(Date(timeIntervalSince1970: 1_797_781_320)), "9:42 AM")
        XCTAssertEqual(ActivityText.timeText(Date(timeIntervalSince1970: 1_782_925_500)), "12:05 PM")
        XCTAssertEqual(ActivityText.timeText(Date(timeIntervalSince1970: 1_797_746_400)), "12:00 AM")
    }
}

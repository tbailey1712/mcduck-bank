import XCTest
@testable import BankCore

final class ActivityRowTextTests: XCTestCase {
    private let names = ["manager-1": "Pat", "member-1": "Robin", "member-2": "Sam", "member-3": "Jo"]
    private let date = Date(timeIntervalSince1970: 1_700_000_000)
    private var t: String { ActivityText.timeText(date) }

    private func e(_ action: String, actor: String? = "manager-1", target: String? = nil, _ details: AuditDetails = AuditDetails()) -> AuditEntry {
        AuditEntry(id: "x", at: date, actorUid: actor, action: action, targetUid: target, summary: action, details: details)
    }
    private func cents(_ n: Int) -> Cents { Cents(value: n) }
    private func row(_ entry: AuditEntry) -> ActivityRowText { ActivityText.row(for: entry, names: names) }
    private func detail(_ entry: AuditEntry) -> String { ActivityText.detail(for: entry, names: names) }
    private func byLine(_ entry: AuditEntry, _ names: [String: String]? = nil) -> String? { ActivityText.byLine(for: entry, names: names ?? self.names) }

    func test_approvedWithdrawalIsMoneyOut() {
        let entry = e("withdrawal_request.approve", target: "member-1", AuditDetails(amount: cents(2000)))
        XCTAssertEqual(row(entry), ActivityRowText(title: "Withdrawal approved", about: "Robin", value: .money(cents(2000), .debit), note: nil, tone: .moneyOut))
        XCTAssertEqual(detail(entry), "Robin · \(t)")
        XCTAssertEqual(byLine(entry), "By: Pat")
    }
    func test_interestIsMoneyInFromTheSystem() {
        let entry = e("transaction.create", actor: "system:interest", target: "member-1", AuditDetails(amount: cents(167), entryType: "interest"))
        XCTAssertEqual(row(entry), ActivityRowText(title: "Interest paid", about: "Robin", value: .money(cents(167), .credit), note: nil, tone: .moneyIn))
        XCTAssertEqual(detail(entry), "Robin · \(t)")
        XCTAssertEqual(byLine(entry), "By: System")
    }
    func test_reversalShowsItsReasonAndUnsignedMoney() {
        let entry = e("transaction.reverse", target: "member-2", AuditDetails(amount: cents(2500), reason: "  Entered twice by mistake "))
        XCTAssertEqual(row(entry), ActivityRowText(title: "Entry reversed", about: "Sam", value: .money(cents(2500), nil), note: "Entered twice by mistake", tone: .correction))
    }
    func test_requestByTheMemberLeavesTheDoerOut() {
        let entry = e("withdrawal_request.create", actor: "member-1", target: "member-1", AuditDetails(amount: cents(2000), text: "Bike"))
        XCTAssertEqual(row(entry), ActivityRowText(title: "Withdrawal requested", about: "Robin", value: .money(cents(2000), nil), note: "Bike", tone: .asked))
        XCTAssertEqual(detail(entry), "Robin · \(t)")
        XCTAssertNil(byLine(entry))
    }
    func test_signInHasNoValue() {
        let entry = e("auth.sign_in", actor: "member-2", target: "member-2")
        XCTAssertEqual(row(entry), ActivityRowText(title: "Signed in", about: "Sam", value: nil, note: nil, tone: .plain))
        XCTAssertEqual(detail(entry), "Sam · \(t)")
        XCTAssertNil(byLine(entry))
    }
    func test_ratesAndSwitches() {
        XCTAssertEqual(row(e("rate_change.approve", AuditDetails(rate: Decimal(string: "4.25"), previousRate: Decimal(string: "4.0")))),
                       ActivityRowText(title: "Rate change approved", about: nil, value: .text("4.00% \u{2192} 4.25%"), note: nil, tone: .asked))
        XCTAssertEqual(row(e("rate_change.approve", AuditDetails(rate: Decimal(string: "4.25")))).value, .text("4.25%"), "previous unknown: the new rate alone")
        let kept = row(e("rate_change.approve", AuditDetails(rate: Decimal(string: "4.25"), previousRate: Decimal(string: "4.25"))))
        XCTAssertEqual(kept.title, "Rate kept"); XCTAssertEqual(kept.value, .text("4.25%"))
        XCTAssertEqual(detail(e("rate_change.approve", AuditDetails(rate: Decimal(string: "4.25")))), "\(t)")
        XCTAssertEqual(byLine(e("rate_change.approve", AuditDetails(rate: Decimal(string: "4.25")))), "By: Pat")
        XCTAssertEqual(row(e("account.interest_bearing", target: "member-1", AuditDetails(interestBearing: false))),
                       ActivityRowText(title: "Interest turned off", about: "Robin", value: .text("Off"), note: nil, tone: .plain))
        XCTAssertEqual(row(e("account.interest_bearing", target: "member-1", AuditDetails(interestBearing: true))).value, .text("On"))
        XCTAssertEqual(row(e("statements.send", AuditDetails(year: 2026, month: 12))),
                       ActivityRowText(title: "Statements requested", about: nil, value: .text("Dec 2026"), note: nil, tone: .plain))
        XCTAssertNil(row(e("statements.send", AuditDetails(year: 2026, month: 13))).value)
        XCTAssertNil(row(e("statements.send")).value)
    }
    func test_depositNoteOnlyWhenSomethingWasTyped() {
        let plain = e("transaction.create", target: "member-1", AuditDetails(amount: cents(2500), entryType: "deposit", text: "Deposit"))
        XCTAssertEqual(row(plain), ActivityRowText(title: "Deposit", about: "Robin", value: .money(cents(2500), .credit), note: nil, tone: .moneyIn))
        let typed = e("transaction.create", target: "member-1", AuditDetails(amount: cents(2500), entryType: "deposit", text: "Birthday gift"))
        XCTAssertEqual(row(typed).note, "Birthday gift")
        XCTAssertNil(row(e("withdrawal_request.reject", target: "member-1", AuditDetails(amount: cents(500), reason: "   "))).note)
    }
    func test_noAmountMeansNoValue() {
        XCTAssertNil(row(e("withdrawal_request.approve", target: "member-1")).value)
        XCTAssertNil(row(e("rate_change.propose")).value)
        XCTAssertEqual(row(e("account.interest_bearing", target: "member-1")), ActivityRowText(title: "Interest changed", about: "Robin", value: nil, note: nil, tone: .plain))
    }
    func test_unknownAndBlankActions() {
        XCTAssertEqual(row(e("foo.bar")), ActivityRowText(title: "foo.bar", about: nil, value: nil, note: nil, tone: .plain))
        XCTAssertEqual(row(e("   ")).title, "Unknown activity")
    }
    func test_withoutNamesNothingRawIsShown() {
        let entry = e("withdrawal_request.approve", target: "member-1", AuditDetails(amount: cents(2000)))
        XCTAssertNil(ActivityText.row(for: entry, names: [:]).about)
        let line = ActivityText.detail(for: entry, names: [:])
        XCTAssertEqual(line, "An account · \(t)")
        XCTAssertFalse(line.contains("member-1")); XCTAssertFalse(line.contains("nil"))
        XCTAssertEqual(byLine(entry, [:]), "By: Someone")
    }
    func test_targetWithoutAKnownName_isAnAccount_andTheDoerIsShown() {
        let entry = e("withdrawal_request.approve", target: "member-1", AuditDetails(amount: cents(2000)))
        XCTAssertNil(ActivityText.row(for: entry, names: ["manager-1": "Pat"]).about)
        XCTAssertEqual(ActivityText.detail(for: entry, names: ["manager-1": "Pat"]), "An account · \(t)")
        XCTAssertEqual(byLine(entry, ["manager-1": "Pat"]), "By: Pat")
        let self_ = e("auth.sign_in", actor: "member-1", target: "member-1")
        XCTAssertEqual(ActivityText.detail(for: self_, names: [:]), "\(t)")
    }
    func test_refusedSignInWithTheSameUidAsDoerAndTarget_isNotAnAccount() {
        let entry = e("auth.sign_in_refused", actor: "stranger-1", target: "stranger-1", AuditDetails(email: "pat@example.com"))
        let line = ActivityText.detail(for: entry, names: [:])
        XCTAssertEqual(line, "\(t)")
        XCTAssertEqual(byLine(entry, [:]), "By: Someone")
        XCTAssertFalse(line.contains("An account")); XCTAssertFalse(line.contains("stranger-1")); XCTAssertFalse(line.contains("nil"))
        XCTAssertEqual(ActivityText.row(for: entry, names: [:]).note, "pat@example.com")
    }
    func test_ownRequestWithNoKnownName_isJustTheTimeAndSomeone() {
        let entry = e("withdrawal_request.create", actor: "member-1", target: "member-1", AuditDetails(amount: cents(2000)))
        XCTAssertEqual(ActivityText.detail(for: entry, names: [:]), "\(t)")
    }
    func test_ownEntryWithNoKnownNameStillSaysSomeone() {
        let own = e("withdrawal_request.create", actor: "member-1", target: "member-1", AuditDetails(amount: cents(2000)))
        let refused = e("auth.sign_in_refused", actor: "stranger-1", target: "stranger-1", AuditDetails(email: "pat@example.com"))
        for entry in [own, refused] {
            let line = byLine(entry, [:])
            XCTAssertEqual(line, "By: Someone")
            for raw in ["member-1", "stranger-1", "nil"] { XCTAssertFalse(line!.contains(raw)) }
        }
    }
    func test_refusedSignInShowsTheAddress() {
        XCTAssertEqual(row(e("auth.sign_in_refused", actor: nil, AuditDetails(email: "pat@example.com"))),
                       ActivityRowText(title: "Sign-in refused", about: nil, value: nil, note: "pat@example.com", tone: .plain))
        XCTAssertNil(row(e("auth.sign_in_refused", actor: nil)).note)
    }
    func test_oldBankDeniedSignInShowsTheAddressToo() {
        XCTAssertEqual(row(e("login_denied", AuditDetails(email: "pat@example.com"))).note, "pat@example.com")
        XCTAssertNil(row(e("login_denied")).note)
    }
    func test_valuesAndDirectionsForEveryMoneyAndRateRow() {
        func value(_ action: String, type: String? = nil) -> ActivityValue? {
            row(e(action, target: "member-1", AuditDetails(amount: cents(1234), entryType: type))).value
        }
        XCTAssertEqual(value("transaction.create", type: "withdrawal"), .money(cents(1234), .debit))
        XCTAssertEqual(value("transaction.create", type: "service_charge"), .money(cents(1234), .debit))
        XCTAssertEqual(value("transaction.create", type: "bankfee"), .money(cents(1234), .debit))
        XCTAssertEqual(value("transaction.create", type: "adjustment"), .money(cents(1234), nil))
        XCTAssertEqual(value("withdrawal_request.cancel"), .money(cents(1234), nil))
        XCTAssertEqual(value("withdrawal_request.reopen"), .money(cents(1234), nil))
        XCTAssertEqual(value("withdrawal_request.cancel_by_manager"), .money(cents(1234), nil))
        XCTAssertEqual(value("transaction_deleted"), .money(cents(1234), nil))
        let rate = AuditDetails(rate: Decimal(string: "4.25"))
        XCTAssertEqual(row(e("rate_change.propose", rate)).value, .text("4.25%"))
        XCTAssertEqual(row(e("rate_change.reject", rate)).value, .text("4.25%"))
    }
    func test_theSentenceIsStillThere() {
        let entry = e("withdrawal_request.approve", target: "member-1", AuditDetails(amount: cents(2000)))
        XCTAssertEqual(ActivityText.sentence(for: entry, names: names), "Pat approved Robin's withdrawal of $20.00.")
    }

    /// One line per row of the spec's table, in the table's order.
    func test_everyActionInTheSpecTableHasItsTitle() {
        func title(_ action: String, _ d: AuditDetails = AuditDetails()) -> String { row(e(action, target: "member-1", d)).title }
        func type(_ type: String) -> AuditDetails { AuditDetails(entryType: type) }
        XCTAssertEqual(title("account.create"), "Account created")
        XCTAssertEqual(title("user_created"), "Account created")
        XCTAssertEqual(title("manager.promote"), "Made a manager")
        XCTAssertEqual(title("withdrawal_request.create"), "Withdrawal requested")
        XCTAssertEqual(title("withdrawal_request_created"), "Withdrawal requested")
        XCTAssertEqual(title("withdrawal_request.cancel"), "Request cancelled")
        XCTAssertEqual(title("withdrawal_request_cancelled"), "Request cancelled")
        XCTAssertEqual(title("withdrawal_request.reject"), "Withdrawal rejected")
        XCTAssertEqual(title("withdrawal_request_rejected"), "Withdrawal rejected")
        XCTAssertEqual(title("withdrawal_request.approve"), "Withdrawal approved")
        XCTAssertEqual(title("withdrawal_request_approved"), "Withdrawal approved")
        XCTAssertEqual(title("withdrawal_request.reopen"), "Request reopened")
        XCTAssertEqual(title("withdrawal_request.cancel_by_manager"), "Request cancelled by banker")
        XCTAssertEqual(title("transaction.create", type("interest")), "Interest paid")
        XCTAssertEqual(title("transaction_created", type("interest")), "Interest paid")
        XCTAssertEqual(title("transaction.create", type("deposit")), "Deposit")
        XCTAssertEqual(title("transaction_created", type("deposit")), "Deposit")
        XCTAssertEqual(title("transaction.create", type("withdrawal")), "Withdrawal")
        XCTAssertEqual(title("transaction.create", type("service_charge")), "Service charge")
        XCTAssertEqual(title("transaction.create", type("bankfee")), "Bank fee")
        XCTAssertEqual(title("transaction.create", type("adjustment")), "Entry added")
        XCTAssertEqual(title("transaction.create"), "Entry added")
        XCTAssertEqual(title("transaction.reverse"), "Entry reversed")
        XCTAssertEqual(title("rate_change.propose"), "Rate change proposed")
        XCTAssertEqual(title("rate_change.supersede", AuditDetails(hasSuccessor: true)), "Rate change replaced")
        XCTAssertEqual(title("rate_change.supersede", AuditDetails(hasSuccessor: false)), "Rate change withdrawn")
        XCTAssertEqual(title("rate_change.supersede"), "Rate change withdrawn")
        XCTAssertEqual(title("rate_change.approve"), "Rate change approved")
        XCTAssertEqual(title("rate_change.approve", AuditDetails(rate: 4, previousRate: 4)), "Rate kept")
        XCTAssertEqual(title("rate_change.reject"), "Rate change rejected")
        XCTAssertEqual(title("bank.settings", AuditDetails(allowNewUsers: true)), "Registration opened")
        XCTAssertEqual(title("bank.settings", AuditDetails(allowNewUsers: false)), "Registration closed")
        XCTAssertEqual(title("bank.settings"), "Bank setting changed")
        XCTAssertEqual(title("account.interest_bearing", AuditDetails(interestBearing: true)), "Interest turned on")
        XCTAssertEqual(title("account.interest_bearing", AuditDetails(interestBearing: false)), "Interest turned off")
        XCTAssertEqual(title("account.interest_bearing"), "Interest changed")
        XCTAssertEqual(title("statements.send"), "Statements requested")
        XCTAssertEqual(title("auth.sign_in"), "Signed in")
        XCTAssertEqual(title("login_success"), "Signed in")
        XCTAssertEqual(title("LOGIN_SUCCESS"), "Signed in")
        XCTAssertEqual(title("auth.sign_in_refused"), "Sign-in refused")
        XCTAssertEqual(title("login_denied"), "Sign-in refused")
        XCTAssertEqual(title("login_failure"), "Sign-in failed")
        XCTAssertEqual(title("logout"), "Signed out")
        XCTAssertEqual(title("transaction_edited"), "Entry edited")
        XCTAssertEqual(title("transaction_deleted"), "Entry deleted")
        XCTAssertEqual(title("user_updated"), "Account updated")
        XCTAssertEqual(title("config_updated"), "Bank setting changed")
        XCTAssertEqual(title("cloud_function_executed", AuditDetails(functionName: "calculateInterest")), "Monthly interest run")
        XCTAssertEqual(title("cloud_function_executed", AuditDetails(functionName: "sendMonthlyStatements")), "Statements sent")
        XCTAssertEqual(title("cloud_function_executed"), "Bank job run")
        XCTAssertEqual(title("profile_updated"), "Profile updated")
        XCTAssertEqual(title("unauthorized_access_attempt"), "Permission refused")
        XCTAssertEqual(title("permission_denied"), "Permission refused")
        XCTAssertEqual(title("account_merged"), "Accounts merged")
        XCTAssertEqual(title("widget.frobnicate"), "widget.frobnicate")
    }

    /// The tone of every line of the spec's table, in the same order as the titles above.
    func test_everyActionInTheSpecTableHasItsTone() {
        func tone(_ action: String, _ d: AuditDetails = AuditDetails()) -> EntryTone { row(e(action, target: "member-1", d)).tone }
        func type(_ type: String) -> AuditDetails { AuditDetails(entryType: type) }
        XCTAssertEqual(tone("account.create"), .plain)
        XCTAssertEqual(tone("user_created"), .plain)
        XCTAssertEqual(tone("manager.promote"), .plain)
        XCTAssertEqual(tone("withdrawal_request.create"), .asked)
        XCTAssertEqual(tone("withdrawal_request_created"), .asked)
        XCTAssertEqual(tone("withdrawal_request.cancel"), .void)
        XCTAssertEqual(tone("withdrawal_request_cancelled"), .void)
        XCTAssertEqual(tone("withdrawal_request.reject"), .void)
        XCTAssertEqual(tone("withdrawal_request_rejected"), .void)
        XCTAssertEqual(tone("withdrawal_request.approve"), .moneyOut)
        XCTAssertEqual(tone("withdrawal_request_approved"), .moneyOut)
        XCTAssertEqual(tone("withdrawal_request.reopen"), .correction)
        XCTAssertEqual(tone("withdrawal_request.cancel_by_manager"), .correction)
        XCTAssertEqual(tone("transaction.create", type("interest")), .moneyIn)
        XCTAssertEqual(tone("transaction_created", type("interest")), .moneyIn)
        XCTAssertEqual(tone("transaction.create", type("deposit")), .moneyIn)
        XCTAssertEqual(tone("transaction_created", type("deposit")), .moneyIn)
        XCTAssertEqual(tone("transaction.create", type("withdrawal")), .moneyOut)
        XCTAssertEqual(tone("transaction.create", type("service_charge")), .moneyOut)
        XCTAssertEqual(tone("transaction.create", type("bankfee")), .moneyOut)
        XCTAssertEqual(tone("transaction.create", type("adjustment")), .plain)
        XCTAssertEqual(tone("transaction.create"), .plain)
        XCTAssertEqual(tone("transaction.reverse"), .correction)
        XCTAssertEqual(tone("rate_change.propose"), .asked)
        XCTAssertEqual(tone("rate_change.supersede", AuditDetails(hasSuccessor: true)), .void)
        XCTAssertEqual(tone("rate_change.supersede", AuditDetails(hasSuccessor: false)), .void)
        XCTAssertEqual(tone("rate_change.supersede"), .void)
        XCTAssertEqual(tone("rate_change.approve"), .asked)
        XCTAssertEqual(tone("rate_change.approve", AuditDetails(rate: 4, previousRate: 4)), .asked, "Rate kept")
        XCTAssertEqual(tone("rate_change.reject"), .void)
        XCTAssertEqual(tone("bank.settings", AuditDetails(allowNewUsers: true)), .plain)
        XCTAssertEqual(tone("bank.settings", AuditDetails(allowNewUsers: false)), .plain)
        XCTAssertEqual(tone("bank.settings"), .plain)
        XCTAssertEqual(tone("account.interest_bearing", AuditDetails(interestBearing: true)), .plain)
        XCTAssertEqual(tone("account.interest_bearing", AuditDetails(interestBearing: false)), .plain)
        XCTAssertEqual(tone("account.interest_bearing"), .plain)
        XCTAssertEqual(tone("statements.send"), .plain)
        XCTAssertEqual(tone("auth.sign_in"), .plain)
        XCTAssertEqual(tone("login_success"), .plain)
        XCTAssertEqual(tone("LOGIN_SUCCESS"), .plain)
        XCTAssertEqual(tone("auth.sign_in_refused"), .plain)
        XCTAssertEqual(tone("login_denied"), .plain)
        XCTAssertEqual(tone("login_failure"), .plain)
        XCTAssertEqual(tone("logout"), .plain)
        XCTAssertEqual(tone("transaction_edited"), .correction)
        XCTAssertEqual(tone("transaction_deleted"), .correction)
        XCTAssertEqual(tone("user_updated"), .plain)
        XCTAssertEqual(tone("config_updated"), .plain)
        XCTAssertEqual(tone("cloud_function_executed", AuditDetails(functionName: "calculateInterest")), .plain)
        XCTAssertEqual(tone("cloud_function_executed", AuditDetails(functionName: "sendMonthlyStatements")), .plain)
        XCTAssertEqual(tone("cloud_function_executed"), .plain)
        XCTAssertEqual(tone("profile_updated"), .plain)
        XCTAssertEqual(tone("unauthorized_access_attempt"), .plain)
        XCTAssertEqual(tone("permission_denied"), .plain)
        XCTAssertEqual(tone("account_merged"), .plain)
        XCTAssertEqual(tone("widget.frobnicate"), .plain)
        XCTAssertEqual(tone("   "), .plain)
    }
}

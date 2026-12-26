import XCTest
@testable import BankCore

@MainActor
final class InterestFlagModelTests: XCTestCase {
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")

    private func account(_ id: String, _ name: String, email: String = "x@example.com", interest: Bool = true) -> Account {
        Account(id: id, displayName: name, email: email, balance: Cents(value: 0), held: Cents(value: 0), interestBearing: interest)
    }
    private func settings() -> BankSettings {
        BankSettings(houseAccountUid: "manager-1", managerUids: ["manager-1"], pendingRateChangeId: nil,
                     latestBenchmarkPercent: nil, latestBenchmarkDate: nil)
    }

    /// A customers model, started, whose accounts and settings have not been delivered yet.
    private func make(uid: String = "member-1") -> (InterestFlagModel, FakeBankReading, FakeBankCalling) {
        let reads = FakeBankReading(), calls = FakeBankCalling()
        let customers = CustomersModel(identity: pat, reads: reads, timeZone: TimeZone(identifier: "America/Chicago")!)
        customers.start()
        return (InterestFlagModel(uid: uid, customers: customers, calls: calls), reads, calls)
    }
    private func loaded(uid: String = "member-1", interest: Bool = true) -> (InterestFlagModel, FakeBankReading, FakeBankCalling) {
        let (m, reads, calls) = make(uid: uid)
        reads.settingsListeners.push(.loaded(settings()))
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", interest: interest), account("manager-1", "Pat", interest: false)]))
        return (m, reads, calls)
    }
    private func sent(_ calls: FakeBankCalling) -> [(key: OperationKey, uid: String, on: Bool)] {
        calls.calls.compactMap { if case .setInterestBearing(let k, let u, let on) = $0 { return (k, u, on) } else { return nil } }
    }

    func test_isOn_followsTheAccount() {
        let (m, reads, _) = make()
        XCTAssertNil(m.isOn, "nil until the accounts have loaded")
        XCTAssertFalse(m.canChange)
        reads.settingsListeners.push(.loaded(settings()))
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", interest: true)]))
        XCTAssertEqual(m.isOn, true)
        XCTAssertTrue(m.canChange)
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", interest: false)]))
        XCTAssertEqual(m.isOn, false)
    }

    func test_set_sendsExactlyOneCall() async {
        let (m, _, calls) = loaded()
        await m.set(false)
        let s = sent(calls)
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s.first?.uid, "member-1")
        XCTAssertEqual(s.first?.on, false)
        XCTAssertFalse(m.isChanging)
        XCTAssertEqual(m.isOn, true, "the switch shows the account, not the value asked for")
    }

    func test_set_theValueTheAccountShows_sendsNothing() async {
        let (m, _, calls) = loaded(interest: true)
        await m.set(true)
        XCTAssertTrue(sent(calls).isEmpty)
    }

    func test_set_whileOneIsOut_sendsNothingMore() async {
        let (m, _, calls) = loaded()
        let held = calls.enqueuePending(.setInterestBearing)
        let t = Task { await m.set(false) }
        await held.waitUntilEntered()
        XCTAssertTrue(m.isChanging)
        XCTAssertFalse(m.canChange)
        await m.set(false)
        await m.set(true)
        held.succeed(())
        await t.value
        XCTAssertEqual(sent(calls).count, 1)
    }

    func test_house_cannotBeChanged() async {
        let (m, _, calls) = loaded(uid: "manager-1")
        XCTAssertTrue(m.isHouse)
        XCTAssertFalse(m.canChange)
        await m.set(true)
        XCTAssertTrue(sent(calls).isEmpty)
    }

    func test_notTheHouse() {
        let (m, _, _) = loaded()
        XCTAssertFalse(m.isHouse)
    }

    func test_offline_keepsTheKey_andSaysItCouldNotConfirm() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.setInterestBearing, BankError.offline)
        await m.set(false)
        XCTAssertTrue(m.outcomeUnknown)
        XCTAssertEqual(m.failureText, "We could not confirm that the change was saved. The switch shows what the bank says now. Trying again uses the same request, so it cannot be applied twice.")
        await m.set(false)
        let s = sent(calls)
        XCTAssertEqual(s.count, 2)
        XCTAssertEqual(s[0].key, s[1].key)
        XCTAssertFalse(m.outcomeUnknown)
        XCTAssertNil(m.failureText)
    }

    func test_retryableFailure_isUnknownToo() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.setInterestBearing, BankError.retryable(code: "unavailable", message: "Try again."))
        await m.set(false)
        XCTAssertTrue(m.outcomeUnknown)
        XCTAssertEqual(m.failureText, "We could not confirm that the change was saved. The switch shows what the bank says now. Trying again uses the same request, so it cannot be applied twice.")
        await m.set(false)
        let s = sent(calls)
        XCTAssertEqual(s[0].key, s[1].key)
    }

    func test_settledAttempt_isDropped_soALaterChangeUsesANewKey() async {
        let (m, reads, calls) = loaded()
        calls.enqueueError(.setInterestBearing, BankError.offline)
        await m.set(false)
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", interest: false), account("manager-1", "Pat", interest: false)]))
        XCTAssertFalse(m.outcomeUnknown)
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", interest: true), account("manager-1", "Pat", interest: false)]))
        await m.set(false)
        let s = sent(calls)
        XCTAssertEqual(s.count, 2)
        XCTAssertNotEqual(s[0].key, s[1].key)
        XCTAssertNil(m.failureText)
    }

    func test_valueShownWhileTheCallIsOut_thenOfflineReply_isSettled() async {
        let (m, reads, calls) = loaded()
        let held = calls.enqueuePending(.setInterestBearing)
        let t = Task { await m.set(false) }
        await held.waitUntilEntered()
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", interest: false), account("manager-1", "Pat", interest: false)]))
        held.fail(BankError.offline)
        await t.value
        XCTAssertFalse(m.outcomeUnknown)
        XCTAssertNil(m.failureText)
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", interest: true), account("manager-1", "Pat", interest: false)]))
        await m.set(false)
        let s = sent(calls)
        XCTAssertEqual(s.count, 2)
        XCTAssertNotEqual(s[0].key, s[1].key)
    }

    func test_valueShownThenFlippedBackWhileTheCallIsOut_thenOfflineReply_isSettled() async {
        let (m, reads, calls) = loaded()
        let held = calls.enqueuePending(.setInterestBearing)
        let t = Task { await m.set(false) }
        await held.waitUntilEntered()
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", interest: false), account("manager-1", "Pat", interest: false)]))
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", interest: true), account("manager-1", "Pat", interest: false)]))
        held.fail(BankError.offline)
        await t.value
        XCTAssertFalse(m.outcomeUnknown)
        XCTAssertNil(m.failureText)
        await m.set(false)
        let s = sent(calls)
        XCTAssertEqual(s.count, 2)
        XCTAssertNotEqual(s[0].key, s[1].key)
    }

    func test_observersAreReleasedWithTheirModel_andTwoModelsBothWork() async {
        let reads = FakeBankReading(), calls = FakeBankCalling()
        let customers = CustomersModel(identity: pat, reads: reads, timeZone: TimeZone(identifier: "America/Chicago")!)
        customers.start()
        reads.settingsListeners.push(.loaded(settings()))
        let accounts = [account("member-1", "Robin"), account("member-2", "Sam"), account("manager-1", "Pat", interest: false)]
        var a: InterestFlagModel? = InterestFlagModel(uid: "member-1", customers: customers, calls: calls)
        let b = InterestFlagModel(uid: "member-2", customers: customers, calls: calls)
        reads.accountsListeners.push(.loaded(accounts))
        XCTAssertEqual(customers.accountObserverCount, 2)
        await a?.set(false)
        await b.set(false)
        XCTAssertEqual(sent(calls).map(\.uid), ["member-1", "member-2"])
        a = nil
        reads.accountsListeners.push(.loaded(accounts))
        XCTAssertEqual(customers.accountObserverCount, 1)
        // The one that is left still settles an attempt: offline, the target shown, flipped back, a new key.
        calls.enqueueError(.setInterestBearing, BankError.offline)
        await b.set(false)
        XCTAssertTrue(b.outcomeUnknown)
        reads.accountsListeners.push(.loaded([account("member-1", "Robin"), account("member-2", "Sam", interest: false), account("manager-1", "Pat", interest: false)]))
        reads.accountsListeners.push(.loaded(accounts))
        XCTAssertFalse(b.outcomeUnknown)
        await b.set(false)
        let s = sent(calls).filter { $0.uid == "member-2" }
        XCTAssertEqual(s.count, 3)
        XCTAssertNotEqual(s[1].key, s[2].key)
    }

    func test_waitsForTheHouseUid_beforeAllowingAChange() async {
        let (m, reads, calls) = make(uid: "manager-1")
        reads.accountsListeners.push(.loaded([account("member-1", "Robin"), account("manager-1", "Pat", interest: false)]))
        XCTAssertFalse(m.canChange, "the house uid is not known yet")
        await m.set(true)
        XCTAssertTrue(sent(calls).isEmpty)
        reads.settingsListeners.push(.loaded(settings()))
        XCTAssertFalse(m.canChange, "now known to be the house")
        let (member, reads2, _) = make()
        reads2.accountsListeners.push(.loaded([account("member-1", "Robin")]))
        XCTAssertFalse(member.canChange)
        reads2.settingsListeners.push(.loaded(settings()))
        XCTAssertTrue(member.canChange)
    }

    func test_refusal_showsTheServersMessage_andTheNextAttemptUsesANewKey() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.setInterestBearing, BankError.refused("The house account does not earn interest."))
        await m.set(false)
        XCTAssertFalse(m.outcomeUnknown)
        XCTAssertEqual(m.failureText, "The house account does not earn interest.")
        await m.set(false)
        let s = sent(calls)
        XCTAssertEqual(s.count, 2)
        XCTAssertNotEqual(s[0].key, s[1].key)
        XCTAssertNil(m.failureText)
    }

    func test_listenerShowingTheAskedValue_settlesAnUnknownOutcome() async {
        let (m, reads, calls) = loaded()
        calls.enqueueError(.setInterestBearing, BankError.offline)
        await m.set(false)
        XCTAssertTrue(m.outcomeUnknown)
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", interest: false), account("manager-1", "Pat", interest: false)]))
        XCTAssertFalse(m.outcomeUnknown)
        XCTAssertNil(m.failureText)
    }

    func test_questions() {
        let (m, _, _) = loaded()
        XCTAssertEqual(m.question(turningOn: true), "Pay interest to Robin? The account is paid with everyone else on the 1st of each month.")
        XCTAssertEqual(m.question(turningOn: false),
                       "Stop paying interest to Robin? The account is skipped on the 1st of each month until this is turned back on. Interest already paid stays.")
    }

    func test_question_usesTheEmailWhenTheNameIsEmpty() {
        let (m, reads, _) = make()
        reads.settingsListeners.push(.loaded(settings()))
        reads.accountsListeners.push(.loaded([account("member-1", " ", email: "robin@example.com")]))
        XCTAssertEqual(m.question(turningOn: true), "Pay interest to robin@example.com? The account is paid with everyone else on the 1st of each month.")
    }

    func test_labelAndHouseNote() {
        XCTAssertEqual(InterestFlagModel.label, "Interest bearing account")
        XCTAssertEqual(InterestFlagModel.houseNote, "The house account does not earn interest.")
    }
}

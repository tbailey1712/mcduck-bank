import XCTest
@testable import BankCore

/// A request that leaves the waiting list and later comes back is a new appearance: the key, error and decision of the
/// old one are dropped, and a late answer to the old call is not written onto the new one. An item that only stayed, or
/// left and never came back, keeps its key (a lost reply is retried with the same key, so money is never paid twice).
@MainActor
final class CameBackKeysTests: XCTestCase {
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func account() -> Account {
        Account(id: "member-1", displayName: "Robin", email: "robin@example.com", balance: Cents(value: 100_000), held: Cents(value: 2_000))
    }
    private func request(_ id: String = "req-1") -> WithdrawalRequest {
        WithdrawalRequest(id: id, userId: "member-1", amount: Cents(value: 2_000), description: "Birthday gift", status: .pending,
                          createdAt: t0, reason: nil, transferId: nil, reversedByTransferId: nil)
    }
    private func rate(_ id: String = "rc-1") -> RateChange {
        RateChange(id: id, status: .pending, currentPercent: Decimal(string: "2.00")!, proposedPercent: Decimal(string: "2.25")!,
                   benchmarkPercent: Decimal(string: "4.14")!, premiumPercent: Decimal(string: "-1.89")!, createdAt: t0)
    }
    private func loaded(requests: [WithdrawalRequest] = [], rates: [RateChange] = []) -> (RequestsModel, FakeBankReading, FakeBankCalling) {
        let reads = FakeBankReading()
        let calls = FakeBankCalling()
        let m = RequestsModel(identity: pat, reads: reads, calls: calls)
        m.start()
        reads.pendingRequestsListeners.push(.loaded(requests))
        reads.accountsListeners.push(.loaded([account()]))
        reads.pendingRateChangesListeners.push(.loaded(rates))
        return (m, reads, calls)
    }
    private func keys(_ calls: FakeBankCalling) -> [String] { calls.calls.compactMap { $0.key?.value } }

    // MARK: the key survives what is not a return

    func test_stayedInTheList_keepsTheKey() async {
        let (m, reads, calls) = loaded(requests: [request()])
        calls.enqueueError(.approveWithdrawalRequest, BankError.offline)
        await m.approve(request())
        reads.pendingRequestsListeners.push(.loaded([request(), request("req-2")]))   // another item arrives
        reads.pendingRequestsListeners.push(.loaded([request(), request("req-2")]))
        await m.approve(request())
        XCTAssertEqual(keys(calls).count, 2)
        XCTAssertEqual(Set(keys(calls)).count, 1, "a plain retry after a lost reply reuses the key")
    }

    func test_leftWhileInFlight_neverReturned_keepsTheKeyForARetry() async {
        let (m, reads, calls) = loaded(requests: [request()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let first = Task { @MainActor in await m.approve(self.request()) }
        await held.waitUntilEntered()
        reads.pendingRequestsListeners.push(.loaded([]))
        held.fail(BankError.offline)
        await first.value
        XCTAssertEqual(m.lockedDecision(for: "req-1"), .approved)
        XCTAssertTrue(m.canRelease("req-1"))
        XCTAssertNotNil(m.errors["req-1"])
    }

    // MARK: a return is a new appearance

    func test_cameBackAfterALostReply_dropsKeyErrorAndDecision() async {
        let (m, reads, calls) = loaded(requests: [request()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let first = Task { @MainActor in await m.approve(self.request()) }
        await held.waitUntilEntered()
        reads.pendingRequestsListeners.push(.loaded([]))
        held.fail(BankError.offline)
        await first.value
        XCTAssertNotNil(m.errors["req-1"])
        reads.pendingRequestsListeners.push(.loaded([request()]))     // undone: waiting again
        XCTAssertNil(m.errors["req-1"])
        XCTAssertNil(m.lockedDecision(for: "req-1"))
        XCTAssertNil(m.decision(for: "req-1"))
        XCTAssertFalse(m.isStale("req-1"))
        XCTAssertTrue(m.canApprove("req-1") && m.canReject("req-1"))
        await m.approve(request())
        XCTAssertEqual(Set(keys(calls)).count, 2, "the next tap is a new action")
    }

    func test_cameBackWhileTheOldCallIsInFlight_aLateSuccessIsNotApprovedOnTheNewAppearance() async {
        let (m, reads, calls) = loaded(requests: [request()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let first = Task { @MainActor in await m.approve(self.request()) }
        await held.waitUntilEntered()
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.pendingRequestsListeners.push(.loaded([request()]))
        held.succeed("t-old")
        await first.value
        XCTAssertNil(m.decision(for: "req-1"), "the old call's answer is not this appearance's decision")
        XCTAssertEqual(m.badgeCount, 1)
        XCTAssertTrue(m.canApprove("req-1"))
        XCTAssertFalse(m.isWorking("req-1"))
    }

    func test_cameBackWhileTheOldCallIsInFlight_aLateFailureLeavesNothingOnTheNewAppearance() async {
        let (m, reads, calls) = loaded(requests: [request()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let first = Task { @MainActor in await m.approve(self.request()) }
        await held.waitUntilEntered()
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.pendingRequestsListeners.push(.loaded([request()]))
        held.fail(BankError.offline)
        await first.value
        XCTAssertNil(m.errors["req-1"])
        XCTAssertNil(m.lockedDecision(for: "req-1"))
        await m.reject(request(), reason: nil)         // the other decision is open on the new appearance
        XCTAssertEqual(calls.calls.count, 2)
    }

    func test_lateAnswerOfTheOldCall_doesNotEndTheNewCallsBusyState() async {
        let (m, reads, calls) = loaded(requests: [request()])
        let heldOld = calls.enqueuePending(.approveWithdrawalRequest)
        let old = Task { @MainActor in await m.approve(self.request()) }
        await heldOld.waitUntilEntered()
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.pendingRequestsListeners.push(.loaded([request()]))
        let heldNew = calls.enqueuePending(.approveWithdrawalRequest)
        let new = Task { @MainActor in await m.approve(self.request()) }
        await heldNew.waitUntilEntered()
        heldOld.succeed("t-old")
        await old.value
        XCTAssertTrue(m.isWorking("req-1"), "the new call is still out")
        heldNew.succeed("t-new")
        await new.value
        XCTAssertEqual(m.decision(for: "req-1"), .approved)
    }

    func test_rateChange_cameBack_isNew() async {
        let (m, reads, calls) = loaded(rates: [rate()])
        let held = calls.enqueuePending(.approveRateChange)
        let first = Task { @MainActor in await m.approveRate(self.rate()) }
        await held.waitUntilEntered()
        reads.pendingRateChangesListeners.push(.loaded([]))
        held.fail(BankError.offline)
        await first.value
        XCTAssertNotNil(m.lockedDecision(for: "rc-1"))
        reads.pendingRateChangesListeners.push(.loaded([rate()]))
        XCTAssertNil(m.lockedDecision(for: "rc-1"))
        await m.approveRate(rate())
        XCTAssertEqual(Set(keys(calls)).count, 2)
    }

    // MARK: a stale delivery from the saved copy is not a return

    func test_absenceFromTheSavedCopy_isNotALeave_soAReturnKeepsTheKey() async {
        let (m, reads, calls) = loaded(requests: [request()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let first = Task { @MainActor in await m.approve(self.request()) }
        await held.waitUntilEntered()
        reads.pushesFromCache = true
        reads.pendingRequestsListeners.push(.loaded([]))              // the saved copy does not have it
        reads.pushesFromCache = false
        reads.pendingRequestsListeners.push(.loaded([request()]))     // the server does
        held.fail(BankError.offline)
        await first.value
        XCTAssertEqual(m.lockedDecision(for: "req-1"), .approved, "it never really left: the lost reply is retried with its key")
        await m.approve(request())
        XCTAssertEqual(Set(keys(calls)).count, 1)
    }

    func test_absenceFromTheSavedCopy_whileIdle_keepsTheKeyOfAnEarlierLostReply() async {
        let (m, reads, calls) = loaded(requests: [request()])
        calls.enqueueError(.approveWithdrawalRequest, BankError.offline)
        await m.approve(request())
        reads.pushesFromCache = true
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.pushesFromCache = false
        reads.pendingRequestsListeners.push(.loaded([request()]))
        await m.approve(request())
        XCTAssertEqual(Set(keys(calls)).count, 1)
    }

    func test_confirmedLeave_thenReturn_whileIdle_isNew() async {
        let (m, reads, calls) = loaded(requests: [request()])
        calls.enqueueError(.approveWithdrawalRequest, BankError.offline)
        await m.approve(request())
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.pendingRequestsListeners.push(.loaded([request()]))
        await m.approve(request())
        XCTAssertEqual(Set(keys(calls)).count, 2)
    }

    // MARK: Home's cancel

    private func home() -> (HomeModel, FakeBankReading, FakeBankCalling) {
        let reads = FakeBankReading()
        let calls = FakeBankCalling()
        let m = HomeModel(identity: robin, accountUid: "member-1", reads: reads, calls: calls)
        m.start()
        reads.requestsListeners.push(.loaded([request()]))
        return (m, reads, calls)
    }

    func test_cancel_stayedInTheList_keepsTheKey() async {
        let (m, reads, calls) = home()
        calls.enqueueError(.cancelWithdrawalRequest, BankError.offline)
        await m.cancel(request())
        reads.requestsListeners.push(.loaded([request(), request("req-2")]))
        await m.cancel(request())
        XCTAssertEqual(Set(keys(calls)).count, 1)
    }

    func test_cancel_cameBack_isANewAction() async {
        let (m, reads, calls) = home()
        calls.enqueueError(.cancelWithdrawalRequest, BankError.offline)
        await m.cancel(request())
        XCTAssertNotNil(m.actionError)
        reads.requestsListeners.push(.loaded([]))
        reads.requestsListeners.push(.loaded([request()]))
        XCTAssertNil(m.actionError, "the old error is not this appearance's")
        XCTAssertNil(m.actionErrorRequestId)
        await m.cancel(request())
        XCTAssertEqual(Set(keys(calls)).count, 2)
    }

    func test_cancel_absenceFromTheSavedCopy_keepsTheKey() async {
        let (m, reads, calls) = home()
        calls.enqueueError(.cancelWithdrawalRequest, BankError.offline)
        await m.cancel(request())
        reads.pushesFromCache = true
        reads.requestsListeners.push(.loaded([]))
        reads.pushesFromCache = false
        reads.requestsListeners.push(.loaded([request()]))
        await m.cancel(request())
        XCTAssertEqual(Set(keys(calls)).count, 1)
    }

    func test_cancel_cameBackWhileTheOldCallIsInFlight_lateFailureIsNotShown() async {
        let (m, reads, calls) = home()
        let held = calls.enqueuePending(.cancelWithdrawalRequest)
        let first = Task { @MainActor in await m.cancel(self.request()) }
        await held.waitUntilEntered()
        reads.requestsListeners.push(.loaded([]))
        reads.requestsListeners.push(.loaded([request()]))
        held.fail(BankError.offline)
        await first.value
        XCTAssertNil(m.actionError)
        XCTAssertFalse(m.cancelling.contains("req-1"))
        await m.cancel(request())
        XCTAssertEqual(Set(keys(calls)).count, 2)
    }

    // MARK: fix round 1

    func test_leaveSeenFromTheSavedCopy_thenConfirmedByTheServer_thenReturn_isNew() async {
        let (m, reads, calls) = loaded(requests: [request(), request("req-2")])
        calls.enqueueError(.approveWithdrawalRequest, BankError.offline)
        await m.approve(request())
        reads.pushesFromCache = true
        reads.pendingRequestsListeners.push(.loaded([request("req-2")]))
        reads.pushesFromCache = false
        reads.pendingRequestsListeners.push(.loaded([request("req-2")]))     // the server says the same: it is gone
        reads.pendingRequestsListeners.push(.loaded([request(), request("req-2")]))
        XCTAssertNil(m.lockedDecision(for: "req-1"))
        await m.approve(request())
        XCTAssertEqual(Set(keys(calls)).count, 2)
    }

    func test_leaveAcrossStopAndStart_isStillALeave() async {
        let (m, reads, calls) = loaded(requests: [request()])
        calls.enqueueError(.approveWithdrawalRequest, BankError.offline)
        await m.approve(request())
        m.stop()
        m.start()
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.accountsListeners.push(.loaded([account()]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        reads.pendingRequestsListeners.push(.loaded([request()]))
        await m.approve(request())
        XCTAssertEqual(Set(keys(calls)).count, 2)
    }

    func test_leaveAcrossRetry_isStillALeave() async {
        let (m, reads, calls) = loaded(requests: [request()])
        calls.enqueueError(.approveWithdrawalRequest, BankError.offline)
        await m.approve(request())
        m.retry()
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.accountsListeners.push(.loaded([account()]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        reads.pendingRequestsListeners.push(.loaded([request()]))
        await m.approve(request())
        XCTAssertEqual(Set(keys(calls)).count, 2)
    }

    func test_aConfirmedDeliveryThatSkippedADocument_cannotProveALeave() async {
        let (m, reads, calls) = loaded(requests: [request(), request("req-2")])
        calls.enqueueError(.approveWithdrawalRequest, BankError.offline)
        await m.approve(request())
        reads.requestsSkipped = 1                                           // req-1 may be the unreadable one
        reads.pendingRequestsListeners.push(.loaded([request("req-2")]))
        reads.requestsSkipped = 0
        reads.pendingRequestsListeners.push(.loaded([request(), request("req-2")]))
        await m.approve(request())
        XCTAssertEqual(Set(keys(calls)).count, 1)
    }

    func test_cancel_leaveFromTheSavedCopyThenConfirmed_thenReturn_isNew() async {
        let (m, reads, calls) = home()
        calls.enqueueError(.cancelWithdrawalRequest, BankError.offline)
        await m.cancel(request())
        reads.pushesFromCache = true
        reads.requestsListeners.push(.loaded([]))
        reads.pushesFromCache = false
        reads.requestsListeners.push(.loaded([]))
        reads.requestsListeners.push(.loaded([request()]))
        await m.cancel(request())
        XCTAssertEqual(Set(keys(calls)).count, 2)
    }

    func test_cancel_leaveAcrossStopAndStart_isStillALeave() async {
        let (m, reads, calls) = home()
        calls.enqueueError(.cancelWithdrawalRequest, BankError.offline)
        await m.cancel(request())
        m.stop()
        m.start()
        reads.requestsListeners.push(.loaded([]))
        reads.requestsListeners.push(.loaded([request()]))
        await m.cancel(request())
        XCTAssertEqual(Set(keys(calls)).count, 2)
    }

    func test_cancel_confirmedDeliveryWithSkipped_cannotProveALeave() async {
        let (m, reads, calls) = home()
        calls.enqueueError(.cancelWithdrawalRequest, BankError.offline)
        await m.cancel(request())
        reads.requestsSkipped = 1
        reads.requestsListeners.push(.loaded([]))
        reads.requestsSkipped = 0
        reads.requestsListeners.push(.loaded([request()]))
        await m.cancel(request())
        XCTAssertEqual(Set(keys(calls)).count, 1)
    }
}

import XCTest
@testable import BankCore

@MainActor
final class RequestsModelTests: XCTestCase {
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func account(_ id: String = "member-1", _ name: String = "Robin", balance: Int = 100_000, held: Int = 2_000) -> Account {
        Account(id: id, displayName: name, email: "\(name.lowercased())@example.com", balance: Cents(value: balance), held: Cents(value: held))
    }
    private func request(_ id: String = "req-1", uid: String = "member-1", cents: Int = 2_000, at: TimeInterval = 0) -> WithdrawalRequest {
        WithdrawalRequest(id: id, userId: uid, amount: Cents(value: cents), description: "Birthday gift", status: .pending,
                          createdAt: t0.addingTimeInterval(at), reason: nil, transferId: nil, reversedByTransferId: nil)
    }
    private func rate(_ id: String = "rc-1", at: TimeInterval = 0) -> RateChange {
        RateChange(id: id, status: .pending, currentPercent: Decimal(string: "2.00")!, proposedPercent: Decimal(string: "2.25")!,
                   benchmarkPercent: Decimal(string: "4.14")!, premiumPercent: Decimal(string: "-1.89")!, createdAt: t0.addingTimeInterval(at))
    }

    private func make(_ identity: Identity? = nil) -> (RequestsModel, FakeBankReading, FakeBankCalling) {
        let reads = FakeBankReading()
        let calls = FakeBankCalling()
        return (RequestsModel(identity: identity ?? pat, reads: reads, calls: calls), reads, calls)
    }

    /// Starts the model with the three listeners delivered.
    private func loaded(requests: [WithdrawalRequest] = [], accounts: [Account] = [], rates: [RateChange] = [])
        -> (RequestsModel, FakeBankReading, FakeBankCalling) {
        let (m, reads, calls) = make()
        m.start()
        reads.pendingRequestsListeners.push(.loaded(requests))
        reads.accountsListeners.push(.loaded(accounts))
        reads.pendingRateChangesListeners.push(.loaded(rates))
        return (m, reads, calls)
    }

    private func ids(_ m: RequestsModel) -> [String]? {
        if case .loaded(let all) = m.items { return all.map(\.id) }
        return nil
    }

    /// A tap that must be ignored returns at once. If it instead joins the call in flight it would wait for it, so the test
    /// checks that it came back (an assertion, not a hang) before it releases the held call.
    private func assertReturnsAtOnce(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                                     _ tap: @escaping @MainActor () async -> Void) async {
        let done = Box()
        let t = Task { @MainActor in await tap(); done.value = true }
        for _ in 0..<200 where !done.value { await Task.yield() }
        XCTAssertTrue(done.value, "\(what) did not return at once", file: file, line: line)
        _ = t
    }
    private final class Box: @unchecked Sendable { var value = false }

    // MARK: the list

    func test_combinesRequestsAndRateChanges() {
        let (m, reads, _) = make()
        m.start()
        XCTAssertEqual(m.items, .loading)
        reads.pendingRequestsListeners.push(.loaded([request("new", at: 200), request("old", at: 100)]))
        XCTAssertEqual(m.items, .loading, "two listeners are still missing")
        reads.accountsListeners.push(.loaded([account()]))
        XCTAssertEqual(m.items, .loading)
        reads.pendingRateChangesListeners.push(.loaded([rate("rc-1", at: 500)]))
        XCTAssertEqual(ids(m), ["rc-1", "old", "new"], "rate changes on top, then requests oldest first")
        XCTAssertEqual(m.badgeCount, 3)
    }

    func test_ownerAvailableComesFromAccountsListener() {
        let (m, _, _) = loaded(requests: [request()], accounts: [account(balance: 100_000, held: 2_000)])
        guard case .loaded(let all) = m.items, case .withdrawal(_, let owner)? = all.first else { return XCTFail("no item") }
        XCTAssertEqual(owner?.displayName, "Robin")
        XCTAssertEqual(RequestsModel.ownerAmountsText(owner), "Available $980.00 · Balance $1,000.00")
        XCTAssertEqual(RequestsModel.ownerName(owner), "Robin")
    }

    func test_ownerMissing_stillListedAndApprovable() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [])
        guard case .loaded(let all) = m.items, case .withdrawal(_, let owner)? = all.first else { return XCTFail("no item") }
        XCTAssertNil(owner)
        XCTAssertEqual(RequestsModel.ownerName(owner), "Unknown account")
        XCTAssertNil(RequestsModel.ownerAmountsText(owner))
        XCTAssertFalse(RequestsModel.exceedsBalance(request(), owner: nil))
        XCTAssertTrue(m.canApprove("req-1"))
        await m.approve(request())
        XCTAssertEqual(calls.calls.count, 1)
    }

    func test_eitherListenerFailing_showsError() {
        for failing in 0..<3 {
            let (m, reads, _) = make()
            m.start()
            // The other two deliver first, then one fails: the list is an error, never the two good halves.
            if failing != 0 { reads.pendingRequestsListeners.push(.loaded([request()])) }
            if failing != 1 { reads.accountsListeners.push(.loaded([account()])) }
            if failing != 2 { reads.pendingRateChangesListeners.push(.loaded([rate()])) }
            switch failing {
            case 0: reads.pendingRequestsListeners.push(.failed(.offline))
            case 1: reads.accountsListeners.push(.failed(.offline))
            default: reads.pendingRateChangesListeners.push(.failed(.offline))
            }
            XCTAssertEqual(m.items, .failed(.offline), "listener \(failing)")
            XCTAssertEqual(m.badgeCount, 0)
        }
    }

    func test_failingListener_beforeTheOthersDeliver_isAlreadyAnError() {
        let (m, reads, _) = make()
        m.start()
        reads.pendingRateChangesListeners.push(.failed(.offline))
        XCTAssertEqual(m.items, .failed(.offline))
    }

    func test_retryRestartsAllThreeListeners() {
        let (m, reads, _) = loaded(requests: [request()], accounts: [account()])
        reads.pendingRateChangesListeners.push(.failed(.offline))
        XCTAssertEqual(m.items, .failed(.offline))
        m.retry()
        XCTAssertEqual(m.items, .loading)
        XCTAssertEqual(reads.pendingRequestsListeners.startedCount, 2)
        XCTAssertEqual(reads.accountsListeners.startedCount, 2)
        XCTAssertEqual(reads.pendingRateChangesListeners.startedCount, 2)
        XCTAssertEqual(reads.pendingRequestsListeners.activeCount, 1)
        reads.pendingRequestsListeners.push(.loaded([request()]))
        reads.accountsListeners.push(.loaded([account()]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        XCTAssertEqual(ids(m), ["req-1"])
    }

    func test_stopStopsListenersAndIgnoresLateDeliveries() {
        let (m, reads, _) = loaded(requests: [request()], accounts: [account()])
        m.stop()
        XCTAssertEqual(reads.pendingRequestsListeners.activeCount, 0)
        XCTAssertEqual(reads.accountsListeners.activeCount, 0)
        XCTAssertEqual(reads.pendingRateChangesListeners.activeCount, 0)
    }

    func test_emptyQueue_isLoadedAndEmpty() {
        let (m, _, _) = loaded()
        XCTAssertEqual(m.items, .loaded([]))
        XCTAssertEqual(m.badgeCount, 0)
    }

    func test_exceedsBalance_isSaidOnTheCard_butApproveStaysAvailable() {
        let low = account(balance: 1_500, held: 2_000)
        let r = request(cents: 2_000)
        XCTAssertTrue(RequestsModel.exceedsBalance(r, owner: low))
        XCTAssertEqual(RequestsModel.exceedsBalanceText(owner: low), "Robin's pending requests ($20.00) are more than the balance ($15.00), so the bank will refuse to approve this.")
        XCTAssertFalse(RequestsModel.exceedsBalance(r, owner: account(balance: 2_000)))   // exactly the balance is fine
        let (m, _, _) = loaded(requests: [r], accounts: [low])
        XCTAssertTrue(m.canApprove("req-1"))
    }

    // MARK: approve

    func test_approve_usesOneKey_andDisablesBothButtons() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let first = Task { @MainActor in await m.approve(self.request()) }
        await held.waitUntilEntered()
        XCTAssertTrue(m.working.contains("req-1"))
        XCTAssertTrue(m.isWorking("req-1"))
        XCTAssertFalse(m.canApprove("req-1"))
        XCTAssertFalse(m.canReject("req-1"))
        await assertReturnsAtOnce("a second Approve tap") { await m.approve(self.request()) }
        await assertReturnsAtOnce("Reject while Approve is out") { await m.reject(self.request(), reason: "no") }
        XCTAssertEqual(calls.calls.count, 1, "one call only")
        held.succeed("transfer-1")
        await first.value
        XCTAssertEqual(calls.calls.count, 1, "one call only")
        guard case .approveWithdrawalRequest(let key, let id)? = calls.calls.first else { return XCTFail("wrong call") }
        XCTAssertEqual(id, "req-1")
        XCTAssertEqual(key.value.count, 36)
        XCTAssertFalse(m.working.contains("req-1"))
    }

    func test_secondApproveTap_makesNoSecondCall() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let first = Task { @MainActor in await m.approve(self.request()) }
        await held.waitUntilEntered()
        await assertReturnsAtOnce("second tap") { await m.approve(self.request()) }
        await assertReturnsAtOnce("third tap") { await m.approve(self.request()) }
        XCTAssertEqual(calls.calls.count, 1)
        held.succeed("t")
        await first.value
        await m.approve(request())      // after success, before the listener removes it
        XCTAssertEqual(calls.calls.count, 1)
    }

    func test_afterSuccess_itemStaysDisabledAsApproved_untilTheListenerRemovesIt() async {
        let (m, reads, calls) = loaded(requests: [request(), request("req-2", at: 10)], accounts: [account()])
        await m.approve(request())
        XCTAssertEqual(ids(m), ["req-1", "req-2"], "not removed optimistically")
        XCTAssertEqual(m.decision(for: "req-1"), .approved)
        XCTAssertEqual(m.decision(for: "req-1")?.text, "Approved")
        XCTAssertFalse(m.canApprove("req-1"))
        XCTAssertFalse(m.canReject("req-1"))
        XCTAssertEqual(m.badgeCount, 1, "a decided item no longer awaits a decision")
        await m.reject(request(), reason: nil)
        await m.approve(request())
        XCTAssertEqual(calls.calls.count, 1)
        XCTAssertTrue(m.canApprove("req-2"), "other items stay usable")
        reads.pendingRequestsListeners.push(.loaded([request("req-2", at: 10)]))
        XCTAssertEqual(ids(m), ["req-2"])
        XCTAssertNil(m.decision(for: "req-1"))
    }

    func test_afterReject_showsRejected() async {
        let (m, _, _) = loaded(requests: [request()], accounts: [account()])
        await m.reject(request(), reason: nil)
        XCTAssertEqual(m.decision(for: "req-1")?.text, "Rejected")
        XCTAssertEqual(ids(m), ["req-1"])
    }

    func test_otherItemsStayUsableWhileOneIsWorking() async {
        let (m, _, calls) = loaded(requests: [request(), request("req-2", at: 10)], accounts: [account()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let first = Task { @MainActor in await m.approve(self.request()) }
        await held.waitUntilEntered()
        XCTAssertTrue(m.canApprove("req-2"))
        await m.reject(request("req-2", at: 10), reason: nil)
        XCTAssertEqual(calls.calls.count, 2)
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertNotEqual(keys[0], keys[1])
        held.succeed("t")
        await first.value
    }

    func test_alreadyDecided_showsServerMessage() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        calls.enqueueError(.approveWithdrawalRequest, BankError.refused("This request has already been decided."))
        await m.approve(request())
        XCTAssertEqual(m.errors["req-1"], .refused("This request has already been decided."))
        XCTAssertEqual(m.errors["req-1"]?.message, "This request has already been decided.")
        XCTAssertFalse(m.working.contains("req-1"))
        XCTAssertEqual(ids(m), ["req-1"], "the listener decides when it leaves")
        XCTAssertNil(m.decision(for: "req-1"))
        // A refusal ends the action: the next tap is a new action with a new key.
        calls.enqueueError(.approveWithdrawalRequest, BankError.refused("This request has already been decided."))
        await m.approve(request())
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 2)
        XCTAssertNotEqual(keys[0], keys[1])
    }

    func test_timeoutThenTryAgain_reusesTheKey() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        let timeout = BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again.")
        calls.enqueueError(.approveWithdrawalRequest, timeout)
        await m.approve(request())
        XCTAssertEqual(m.errors["req-1"], timeout)
        XCTAssertEqual(calls.calls.count, 1, "no automatic resend")
        XCTAssertTrue(m.canApprove("req-1"))
        await m.approve(request())
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[0], keys[1])
        XCTAssertNil(m.errors["req-1"], "the error clears when the retry starts")
        XCTAssertEqual(m.decision(for: "req-1"), .approved)
    }

    func test_offlineThenTryAgain_reusesTheKey() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        calls.enqueueError(.rejectWithdrawalRequest, BankError.offline)
        await m.reject(request(), reason: "Not now")
        await m.reject(request(), reason: "Not now")
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[0], keys[1])
    }

    func test_afterUnknownOutcome_onlyTheSameDecisionCanBeSent() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        calls.enqueueError(.approveWithdrawalRequest, BankError.offline)
        await m.approve(request())
        XCTAssertTrue(m.canApprove("req-1"))
        XCTAssertFalse(m.canReject("req-1"), "the approval may have landed")
        XCTAssertEqual(m.lockedDecision(for: "req-1"), .approved)
        await m.reject(request(), reason: nil)
        XCTAssertEqual(calls.calls.count, 1)
    }

    func test_tryAgainAfterUnknownOutcome_canResendTheKeptNote() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        calls.enqueueError(.rejectWithdrawalRequest, BankError.offline)
        await m.reject(request(), reason: "  Later  ")
        XCTAssertEqual(m.keptReason(for: "req-1"), "Later")
        await m.reject(request(), reason: m.keptReason(for: "req-1"))
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys[0], keys[1])
        XCTAssertNil(m.keptReason(for: "req-1"), "nothing kept after success")
    }

    func test_changingTheNoteAfterUnknownOutcome_isANewAction() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        calls.enqueueError(.rejectWithdrawalRequest, BankError.offline)
        await m.reject(request(), reason: "First")
        await m.reject(request(), reason: "Second")
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertNotEqual(keys[0], keys[1], "the server would refuse the same key with different input")
    }

    func test_memberCannotDecide() async {
        let (m, reads, calls) = make(robin)
        m.start()
        reads.pendingRequestsListeners.push(.loaded([request()]))
        reads.accountsListeners.push(.loaded([account()]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        await m.approve(request())
        XCTAssertEqual(calls.calls, [])
    }

    // MARK: reject

    func test_rejectBlankReason_sendsNoReason() async {
        let (m, _, calls) = loaded(requests: [request(), request("req-2", at: 1), request("req-3", at: 2)], accounts: [account()])
        await m.reject(request(), reason: nil)
        await m.reject(request("req-2", at: 1), reason: "")
        await m.reject(request("req-3", at: 2), reason: "  \n ")
        XCTAssertEqual(calls.calls.count, 3)
        for call in calls.calls {
            guard case .rejectWithdrawalRequest(_, _, let reason) = call else { return XCTFail("wrong call") }
            XCTAssertNil(reason, "no reason field, not an empty string")
        }
    }

    func test_rejectReason_isTrimmed() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        await m.reject(request(), reason: "  Too much this month \n")
        guard case .rejectWithdrawalRequest(_, _, let reason)? = calls.calls.first else { return XCTFail("no call") }
        XCTAssertEqual(reason, "Too much this month")
    }

    func test_rejectReason_limitIsCountedLikeTheServer() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        let ok = String(repeating: "\u{1F600}", count: 250)        // 500 UTF-16 units
        XCTAssertNil(RequestsModel.reasonProblem(ok))
        XCTAssertNil(RequestsModel.reasonProblem("  " + ok + "  "))   // trimmed first
        let tooLong = ok + "a"
        XCTAssertEqual(RequestsModel.reasonProblem(tooLong), "Text must be at most 500 characters.")
        await m.reject(request(), reason: tooLong)
        XCTAssertEqual(calls.calls, [], "never sent")
        XCTAssertEqual(m.errors["req-1"], .refused("Text must be at most 500 characters."))
        await m.reject(request(), reason: ok)
        XCTAssertEqual(calls.calls.count, 1)
        XCTAssertNil(m.errors["req-1"])
    }

    // MARK: rate changes

    func test_rateCard_showsFourFigures() {
        let f = RequestsModel.figures(rate())
        XCTAssertEqual(f.fedRate, "4.14%")
        XCTAssertEqual(f.fedFundsPremium, "-1.89%", "the premium keeps its minus sign")
        XCTAssertEqual(f.currentRate, "2.00%")
        XCTAssertEqual(f.proposedRate, "2.25%")
        let whole = RateChange(id: "x", status: .pending, currentPercent: 2, proposedPercent: 0, benchmarkPercent: 4,
                               premiumPercent: Decimal(string: "-4")!, createdAt: t0)
        let g = RequestsModel.figures(whole)
        XCTAssertEqual([g.fedRate, g.fedFundsPremium, g.currentRate, g.proposedRate], ["4.00%", "-4.00%", "2.00%", "0.00%"])
        let positive = RateChange(id: "y", status: .pending, currentPercent: 2, proposedPercent: Decimal(string: "5.5")!, benchmarkPercent: 4,
                                  premiumPercent: Decimal(string: "1.5")!, createdAt: t0)
        XCTAssertEqual(RequestsModel.figures(positive).fedFundsPremium, "1.50%")
        XCTAssertEqual(RequestsModel.rateTakesEffectText, "If approved, the rate changes now. Interest is next paid at the monthly run.")
    }

    func test_approveRate_andRejectRate_followTheSameRules() async {
        let (m, _, calls) = loaded(requests: [], accounts: [], rates: [rate()])
        let held = calls.enqueuePending(.approveRateChange)
        let first = Task { @MainActor in await m.approveRate(self.rate()) }
        await held.waitUntilEntered()
        XCTAssertFalse(m.canApprove("rc-1"))
        XCTAssertFalse(m.canReject("rc-1"))
        await assertReturnsAtOnce("second Approve tap") { await m.approveRate(self.rate()) }
        await assertReturnsAtOnce("Reject while Approve is out") { await m.rejectRate(self.rate()) }
        XCTAssertEqual(calls.calls.count, 1)
        held.succeed()
        await first.value
        XCTAssertEqual(m.decision(for: "rc-1"), .approved)
        XCTAssertEqual(ids(m), ["rc-1"])
        await m.rejectRate(rate())
        XCTAssertEqual(calls.calls.count, 1)
    }

    func test_rejectRate_callsRejectOnce() async {
        let (m, _, calls) = loaded(rates: [rate()])
        await m.rejectRate(rate())
        guard case .rejectRateChange(_, let id)? = calls.calls.first else { return XCTFail("no call") }
        XCTAssertEqual(id, "rc-1")
        XCTAssertEqual(m.decision(for: "rc-1"), .rejected)
    }

    func test_supersededRateChange_dropsOut() {
        let (m, reads, _) = loaded(requests: [request()], accounts: [account()], rates: [rate("rc-1")])
        XCTAssertEqual(ids(m), ["rc-1", "req-1"])
        XCTAssertEqual(m.badgeCount, 2)
        // A newer proposal replaced it: the listener now holds only the new one.
        reads.pendingRateChangesListeners.push(.loaded([rate("rc-2", at: 100)]))
        XCTAssertEqual(ids(m), ["rc-2", "req-1"])
        reads.pendingRateChangesListeners.push(.loaded([]))
        XCTAssertEqual(ids(m), ["req-1"])
        XCTAssertEqual(m.badgeCount, 1)
    }

    func test_supersededWhileDecisionInFlight_showsTheServerMessage_andCanBeDismissed() async {
        let (m, reads, calls) = loaded(rates: [rate("rc-1")])
        let held = calls.enqueuePending(.approveRateChange)
        let first = Task { @MainActor in await m.approveRate(self.rate()) }
        await held.waitUntilEntered()
        reads.pendingRateChangesListeners.push(.loaded([]))
        XCTAssertEqual(ids(m), ["rc-1"], "kept while its decision is out, so the answer has a place to show")
        held.fail(BankError.refused("This rate change has already been decided or replaced."))
        await first.value
        XCTAssertEqual(m.errors["rc-1"]?.message, "This rate change has already been decided or replaced.")
        XCTAssertTrue(m.isStale("rc-1"))
        XCTAssertFalse(m.canApprove("rc-1"))
        XCTAssertFalse(m.canReject("rc-1"))
        XCTAssertEqual(m.badgeCount, 0)
        m.dismissStale("rc-1")
        XCTAssertEqual(ids(m), [])
        XCTAssertNil(m.errors["rc-1"])
    }

    func test_removedByListenerWhileInFlight_thenSucceeds_leavesAtOnce() async {
        let (m, reads, calls) = loaded(requests: [request()], accounts: [account()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let first = Task { @MainActor in await m.approve(self.request()) }
        await held.waitUntilEntered()
        reads.pendingRequestsListeners.push(.loaded([]))
        XCTAssertEqual(ids(m), ["req-1"])
        held.succeed("t")
        await first.value
        XCTAssertEqual(ids(m), [])
        XCTAssertNil(m.decision(for: "req-1"))
    }

    // MARK: badge and words

    func test_badgeCount_countsItemsAwaitingDecision() async {
        let (m, reads, _) = make()
        m.start()
        XCTAssertEqual(m.badgeCount, 0)
        reads.pendingRequestsListeners.push(.loaded([request()]))
        XCTAssertEqual(m.badgeCount, 0, "not loaded yet")
        reads.accountsListeners.push(.loaded([account()]))
        reads.pendingRateChangesListeners.push(.loaded([rate()]))
        XCTAssertEqual(m.badgeCount, 2)
        reads.pendingRequestsListeners.push(.loaded([]))
        XCTAssertEqual(m.badgeCount, 1)
    }

    func test_confirmationAndLabelsNameThePersonAndAmount() {
        XCTAssertEqual(RequestsModel.approveLabel(request(), owner: account()), "Approve 20 dollars for Robin")
        XCTAssertEqual(RequestsModel.rejectLabel(request(cents: 2_050), owner: account("member-2", "Sam")), "Reject 20 dollars and 50 cents for Sam")
    }

    // MARK: releasing a kept decision (fix round 1)

    private let internalError = BankError.retryable(code: "internal", message: "The server could not complete this request.")

    func test_internalOnApprove_withoutRelease_theOtherDecisionStaysImpossible() async {
        let (m, _, calls) = loaded(rates: [rate()])
        calls.enqueueError(.approveRateChange, internalError)
        await m.approveRate(rate())
        XCTAssertFalse(m.canReject("rc-1"))
        await m.rejectRate(rate())
        XCTAssertEqual(calls.calls.count, 1)
    }

    func test_internalOnApproveRate_release_thenRejectSendsOneRejectWithANewKey() async {
        let (m, _, calls) = loaded(rates: [rate()])
        calls.enqueueError(.approveRateChange, internalError)
        await m.approveRate(rate())
        XCTAssertTrue(m.canRelease("rc-1"))
        m.releaseDecision("rc-1")
        XCTAssertNil(m.lockedDecision(for: "rc-1"))
        XCTAssertTrue(m.canApprove("rc-1"))
        XCTAssertTrue(m.canReject("rc-1"))
        XCTAssertNil(m.errors["rc-1"])
        XCTAssertFalse(m.canRelease("rc-1"))
        await m.rejectRate(rate())
        guard calls.calls.count == 2 else { return XCTFail("expected two calls, got \(calls.calls)") }
        guard case .approveRateChange(let k1, _) = calls.calls[0], case .rejectRateChange(let k2, "rc-1") = calls.calls[1] else {
            return XCTFail("expected approve then reject, got \(calls.calls)")
        }
        XCTAssertNotEqual(k1, k2)
        XCTAssertEqual(m.decision(for: "rc-1"), .rejected, "behaves as any decided card")
        XCTAssertFalse(m.canApprove("rc-1"))
        XCTAssertFalse(m.canReject("rc-1"))
        XCTAssertEqual(m.badgeCount, 0)
    }

    func test_internalOnApproveWithdrawal_release_thenReject_sendsOneRejectWithANewKey() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        calls.enqueueError(.approveWithdrawalRequest, internalError)
        await m.approve(request())
        m.releaseDecision("req-1")
        await m.reject(request(), reason: nil)
        XCTAssertEqual(calls.calls.count, 2)
        let keys = calls.calls.compactMap { $0.key }
        guard keys.count == 2 else { return XCTFail("expected two calls, got \(calls.calls)") }
        XCTAssertNotEqual(keys[0], keys[1])
        XCTAssertEqual(m.decision(for: "req-1"), .rejected)
    }

    func test_release_isOnlyOfferedAfterAFailedAttempt() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        XCTAssertFalse(m.canRelease("req-1"), "nothing to release yet")
        m.releaseDecision("req-1")
        XCTAssertTrue(m.canApprove("req-1"))
        calls.enqueueError(.approveWithdrawalRequest, BankError.offline)
        await m.approve(request())
        XCTAssertTrue(m.canRelease("req-1"))
        await m.approve(request())      // succeeds on the same key
        XCTAssertFalse(m.canRelease("req-1"))
    }

    func test_releaseWhileACallIsInFlight_doesNothing() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let first = Task { @MainActor in await m.approve(self.request()) }
        await held.waitUntilEntered()
        XCTAssertFalse(m.canRelease("req-1"))
        m.releaseDecision("req-1")
        XCTAssertEqual(m.lockedDecision(for: "req-1"), .approved)
        held.fail(internalError)
        await first.value
        XCTAssertEqual(m.lockedDecision(for: "req-1"), .approved, "the key survived")
        XCTAssertFalse(m.canReject("req-1"))
        await m.approve(request())
        let keys = calls.calls.compactMap { $0.key }
        guard keys.count == 2 else { return XCTFail("expected two calls, got \(calls.calls)") }
        XCTAssertEqual(keys[0], keys[1])
    }

    func test_afterRelease_serverSaysAlreadyDecided_showsItsMessage() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        calls.enqueueError(.approveWithdrawalRequest, internalError)
        await m.approve(request())
        m.releaseDecision("req-1")
        calls.enqueueError(.rejectWithdrawalRequest, BankError.refused("This request has already been decided."))
        await m.reject(request(), reason: nil)
        XCTAssertEqual(m.errors["req-1"]?.message, "This request has already been decided.")
        XCTAssertNil(m.decision(for: "req-1"))
        XCTAssertEqual(ids(m), ["req-1"], "the listener decides when it leaves")
    }

    // MARK: pins found by review (these describe behaviour the code already had)

    func test_eachCardHasItsOwnOwner() {
        let sam = account("member-2", "Sam", balance: 5_000, held: 100)
        let (m, _, _) = loaded(requests: [request("a", uid: "member-2", cents: 100, at: 1), request("b", uid: "member-1", at: 2)],
                               accounts: [account(), sam])
        guard case .loaded(let all) = m.items else { return XCTFail("not loaded") }
        XCTAssertEqual(all.count, 2)
        for item in all {
            guard case .withdrawal(let r, let owner) = item else { return XCTFail("not a withdrawal") }
            XCTAssertEqual(owner?.id, r.userId)
            let expected = r.userId == "member-2" ? "Available $49.00 · Balance $50.00" : "Available $980.00 · Balance $1,000.00"
            XCTAssertEqual(RequestsModel.ownerAmountsText(owner), expected)
            XCTAssertEqual(RequestsModel.ownerName(owner), r.userId == "member-2" ? "Sam" : "Robin")
        }
    }

    func test_beforeTheAccountsListenerDelivers_listIsLoading_notEmptyOrPartial() {
        let (m, reads, _) = make()
        m.start()
        reads.pendingRequestsListeners.push(.loaded([request()]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        XCTAssertEqual(m.items, .loading)
        XCTAssertEqual(m.badgeCount, 0)
        reads.accountsListeners.push(.loaded([account()]))
        XCTAssertEqual(ids(m), ["req-1"])
    }

    func test_deliveriesAfterStop_areIgnored_forAllThreeListeners() {
        let (m, reads, _) = loaded(requests: [request()], accounts: [account()], rates: [rate()])
        let before = m.items
        m.stop()
        reads.pendingRequestsListeners.pushToStopped(.loaded([]))
        reads.accountsListeners.pushToStopped(.failed(.offline))
        reads.pendingRateChangesListeners.pushToStopped(.loaded([rate("rc-9")]))
        XCTAssertEqual(m.items, before)
        XCTAssertEqual(m.badgeCount, 2)
    }

    func test_startAfterStop_doesNotShowTheOldListAsLoaded() {
        let (m, _, _) = loaded(requests: [request()], accounts: [account()], rates: [rate()])
        m.stop()
        m.start()
        XCTAssertEqual(m.items, .loading)
    }

    func test_aNonBankErrorThrow_isAnUnknownOutcome_keyKept() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        calls.enqueueError(.approveWithdrawalRequest, FakeFailure())
        await m.approve(request())
        XCTAssertEqual(m.errors["req-1"]?.isRetryable, true)
        XCTAssertEqual(m.lockedDecision(for: "req-1"), .approved)
        XCTAssertTrue(m.canApprove("req-1"))
        await m.approve(request())
        let keys = calls.calls.compactMap { $0.key }
        guard keys.count == 2 else { return XCTFail("expected two calls, got \(calls.calls)") }
        XCTAssertEqual(keys[0], keys[1])
    }

    // MARK: server's rule for the over-balance note (ledger.js: refused when held > balance)

    func test_noteIsTrueToTheServersRule_heldMoreThanBalance() {
        // Two requests of $15 against $20: each is below the balance, together they are not.
        let owner = account(balance: 2_000, held: 3_000)
        let r = request(cents: 1_500)
        XCTAssertTrue(RequestsModel.exceedsBalance(r, owner: owner))
        XCTAssertEqual(RequestsModel.exceedsBalanceText(owner: owner),
                       "Robin's pending requests ($30.00) are more than the balance ($20.00), so the bank will refuse to approve this.")
        XCTAssertFalse(RequestsModel.exceedsBalance(r, owner: account(balance: 3_000, held: 3_000)), "held equal to balance is accepted")
        XCTAssertTrue(RequestsModel.exceedsBalance(request(cents: 2_000), owner: account(balance: 1_500, held: 2_000)))
    }

    func test_proposedText_namesTheCentralDay() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(RequestsModel.proposedText(createdAt: now, now: now), "Proposed today")
        XCTAssertEqual(RequestsModel.proposedText(createdAt: now.addingTimeInterval(-3 * 86_400), now: now), "Proposed Nov 11")
    }

    func test_decisionOfAnItemThatLeft_isForgotten() async {
        let (m, reads, calls) = loaded(requests: [request()], accounts: [account()])
        calls.enqueueError(.approveWithdrawalRequest, BankError.offline)
        await m.approve(request())
        XCTAssertTrue(m.canRelease("req-1"))
        reads.pendingRequestsListeners.push(.loaded([]))
        XCTAssertNil(m.errors["req-1"])
        XCTAssertNil(m.lockedDecision(for: "req-1"))
    }

    func test_signInRefusalOnTryAgain_keepsTheKeyOfTheUnknownDecision() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        calls.enqueueError(.approveWithdrawalRequest, BankError.offline)
        await m.approve(request())
        calls.enqueueError(.approveWithdrawalRequest, BankError.notSignedIn)
        await m.approve(request())
        XCTAssertTrue(m.canApprove("req-1"))
        XCTAssertFalse(m.canReject("req-1"), "the first attempt may have gone through: only the same decision can be retried")
        await m.approve(request())
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 3)
        XCTAssertEqual(Set(keys).count, 1)
    }

    func test_signInRefusalOnAFirstDecision_endsTheAction() async {
        let (m, _, calls) = loaded(requests: [request()], accounts: [account()])
        calls.enqueueError(.approveWithdrawalRequest, BankError.notSignedIn)
        await m.approve(request())
        await m.approve(request())
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 2)
        XCTAssertNotEqual(keys[0], keys[1])
    }

    // MARK: completed requests, undo and cancel

    private func done(_ id: String, _ status: RequestStatus, transfer: String? = "t-1", reversedBy: String? = nil,
                      decidedAt: TimeInterval? = nil, updatedAt: TimeInterval = 100, uid: String = "member-1") -> WithdrawalRequest {
        WithdrawalRequest(id: id, userId: uid, amount: Cents(value: 2_500), description: "Birthday gift", status: status,
                          createdAt: t0, reason: nil, transferId: transfer, reversedByTransferId: reversedBy,
                          decidedAt: decidedAt.map { t0.addingTimeInterval($0) }, updatedAt: t0.addingTimeInterval(updatedAt),
                          decidedBy: "manager-1")
    }
    private func page(_ rs: [WithdrawalRequest], next: Int? = nil, skipped: Int = 0) -> Result<RequestPage, Error> {
        .success(RequestPage(requests: rs, next: next.map { FakeBankReading.fakeRequestCursor($0) }, skipped: skipped))
    }
    /// Started, the three listeners delivered, the first completed page answered and applied.
    private func withCompleted(_ rs: [WithdrawalRequest], pending: [WithdrawalRequest] = [], next: Int? = nil)
        async -> (RequestsModel, FakeBankReading, FakeBankCalling) {
        let reads = FakeBankReading()
        let calls = FakeBankCalling()
        reads.decidedPageResult = page(rs, next: next)
        let m = RequestsModel(identity: pat, reads: reads, calls: calls, now: { Date(timeIntervalSince1970: 1_700_000_000 + 86_400 * 30) })
        m.start()
        reads.pendingRequestsListeners.push(.loaded(pending))
        reads.accountsListeners.push(.loaded([account()]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        await m.waitForCompleted()
        return (m, reads, calls)
    }
    private func completedItems(_ m: RequestsModel) -> [RequestsModel.CompletedItem] {
        if case .loaded(let all) = m.completed { return all }
        return []
    }

    func test_completed_ordersAndLabels() async {
        let rows = [
            done("a", .approved, transfer: "t-1", decidedAt: 500, updatedAt: 600),
            done("b", .approved, transfer: "t-2", reversedBy: "t-3", decidedAt: 400, updatedAt: 450),
            done("c", .rejected, transfer: nil, decidedAt: nil, updatedAt: 300),
            done("d", .cancelled, transfer: nil, decidedAt: nil, updatedAt: 200),
        ]
        let (m, reads, _) = await withCompleted(rows)
        let items = completedItems(m)
        XCTAssertEqual(items.map(\.id), ["a", "b", "c", "d"], "the server's order (newest change first) is kept")
        XCTAssertEqual(items.map(\.statusText), ["Approved", "Approved, reversed", "Rejected", "Cancelled"])
        XCTAssertEqual(items.map(\.ownerName), Array(repeating: "Robin", count: 4))
        XCTAssertEqual(reads.decidedPageCalls.count, 1)
        XCTAssertNil(reads.decidedPageCalls[0].after)
        XCTAssertEqual(reads.decidedPageCalls[0].limit, RequestsModel.completedPageSize)
        // now is 30 days after t0 (2023-11-14 Central): the date comes from decidedAt, else updatedAt.
        let day: (TimeInterval) -> String = { DisplayText.shortDate(businessDate: CentralDate.string(from: self.t0.addingTimeInterval($0))) ?? "?" }
        XCTAssertEqual(items[0].dateText, day(500))
        XCTAssertEqual(items[2].dateText, day(300))
        // and "today" for a change made today
        let today = RequestsModel.completedDateText(done("x", .approved, decidedAt: 10), now: t0.addingTimeInterval(20))
        XCTAssertEqual(today, "Today")
        let fallback = RequestsModel.completedDateText(done("y", .cancelled, transfer: nil, decidedAt: nil, updatedAt: 86_400 * 5), now: t0.addingTimeInterval(86_400 * 5))
        XCTAssertEqual(fallback, "Today", "no decidedAt: updatedAt")
    }

    func test_actionsOffered() async {
        let rows = [
            done("with-transfer", .approved, transfer: "t-1"),
            done("reversed", .approved, transfer: nil, reversedBy: "t-9"),
            done("reversed-with-transfer", .approved, transfer: "t-1", reversedBy: "t-9"),
            done("rejected", .rejected, transfer: nil),
            done("cancelled", .cancelled, transfer: nil),
            done("no-entry", .approved, transfer: nil),
        ]
        let (m, _, _) = await withCompleted(rows)
        let by = Dictionary(uniqueKeysWithValues: completedItems(m).map { ($0.id, $0) })
        XCTAssertEqual([by["with-transfer"]!.canUndo, by["with-transfer"]!.canCancel], [true, true])
        XCTAssertEqual([by["reversed"]!.canUndo, by["reversed"]!.canCancel], [true, true])
        XCTAssertEqual(by["reversed"]!.statusText, "Approved, reversed")
        XCTAssertEqual([by["reversed-with-transfer"]!.canUndo, by["reversed-with-transfer"]!.canCancel], [true, true])
        XCTAssertEqual([by["rejected"]!.canUndo, by["rejected"]!.canCancel], [true, false])
        XCTAssertEqual([by["cancelled"]!.canUndo, by["cancelled"]!.canCancel], [true, false])
        XCTAssertEqual([by["no-entry"]!.canUndo, by["no-entry"]!.canCancel], [false, false])
        XCTAssertEqual(by["no-entry"]!.statusText, "Approved")
    }

    func test_undo_sendsKeyAndReason_thenReloadsCompletedAndWaiting() async {
        let (m, reads, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        XCTAssertEqual(reads.decidedPageCalls.count, 1)
        reads.decidedPageResult = page([])           // after the undo the request is no longer completed
        await m.undo("req-1", reason: "  Wrong amount \n")
        await m.waitForCompleted()
        guard case .reopenWithdrawalRequest(let key, let id, let reason)? = calls.calls.first else { return XCTFail("no call") }
        XCTAssertFalse(key.value.isEmpty)
        XCTAssertEqual(id, "req-1")
        XCTAssertEqual(reason, "Wrong amount")
        XCTAssertEqual(reads.decidedPageCalls.count, 2, "reloaded from the first page")
        XCTAssertNil(reads.decidedPageCalls[1].after)
        XCTAssertEqual(completedItems(m).map(\.id), [])
        XCTAssertNil(m.completedErrors["req-1"])
        XCTAssertFalse(m.isWorking("req-1"))
        // it appears in the waiting list through the pending listener, not by hand
        XCTAssertEqual(ids(m), [])
        reads.pendingRequestsListeners.push(.loaded([request("req-1")]))
        XCTAssertEqual(ids(m), ["req-1"])
    }

    func test_cancelDecided_sendsKeyAndReason_andReloads() async {
        let (m, reads, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        reads.decidedPageResult = page([done("req-1", .cancelled, transfer: "t-1", reversedBy: "t-2")])
        await m.cancelDecided("req-1", reason: "Not allowed")
        await m.waitForCompleted()
        guard case .cancelDecidedWithdrawalRequest(_, "req-1", "Not allowed")? = calls.calls.first else { return XCTFail("no call") }
        XCTAssertEqual(reads.decidedPageCalls.count, 2)
        XCTAssertEqual(completedItems(m).map(\.statusText), ["Cancelled"])
    }

    func test_approveAndReject_reloadCompleted() async {
        let (m, reads, _) = await withCompleted([], pending: [request(), request("req-2", at: 1)])
        await m.approve(request())
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 2)
        await m.reject(request("req-2", at: 1), reason: nil)
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 3)
    }

    func test_undo_unknownOutcome_keepsKey_onlySameActionRetries() async {
        let (m, _, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        calls.enqueueError(.reopenWithdrawalRequest, BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again."))
        await m.undo("req-1", reason: "Wrong")
        XCTAssertNotNil(m.completedErrors["req-1"])
        XCTAssertEqual(m.keptCompletedAction(for: "req-1"), .undo)
        XCTAssertEqual(m.keptCompletedReason(for: "req-1"), "Wrong")
        XCTAssertTrue(m.canUndo("req-1"))
        XCTAssertFalse(m.canCancelDecided("req-1"), "the undo may have landed")
        await m.cancelDecided("req-1", reason: "Wrong")
        XCTAssertEqual(calls.calls.count, 1, "refused locally")
        await m.undo("req-1", reason: "Wrong")
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[0], keys[1])
        XCTAssertNil(m.keptCompletedAction(for: "req-1"), "nothing kept after success")
        XCTAssertNil(m.completedErrors["req-1"])
    }

    func test_completedIsFoldedAtFirst_andStaysAsLeft() async {
        let (m, _, _) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        XCTAssertFalse(m.showsCompleted)
        XCTAssertEqual(completedItems(m).count, 1, "folded, but loaded")
        m.showsCompleted = true
        m.stop(); m.start(); XCTAssertTrue(m.showsCompleted)
        m.retry(); XCTAssertTrue(m.showsCompleted)
    }

    func test_foldingKeepsAFailedUndo() async {
        let (m, _, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        m.showsCompleted = true
        calls.enqueueError(.reopenWithdrawalRequest, BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again."))
        await m.undo("req-1", reason: "Wrong")
        XCTAssertNotNil(m.completedErrors["req-1"])
        XCTAssertEqual(m.keptCompletedAction(for: "req-1"), .undo)
        m.showsCompleted = false
        m.showsCompleted = true
        XCTAssertNotNil(m.completedErrors["req-1"])
        XCTAssertEqual(m.keptCompletedAction(for: "req-1"), .undo)
    }

    func test_undo_changingTheReasonAfterUnknownOutcome_isANewAction() async {
        let (m, _, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        calls.enqueueError(.reopenWithdrawalRequest, BankError.offline)
        await m.undo("req-1", reason: "First")
        await m.undo("req-1", reason: "Second")
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertNotEqual(keys[0], keys[1])
    }

    func test_undo_refusedByServer_showsMessage_andClearsKey() async {
        let (m, _, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        let msg = "Robin has only $5.00 available; this request needs $25.00."
        calls.enqueueError(.reopenWithdrawalRequest, BankError.refused(msg))
        await m.undo("req-1", reason: "Wrong")
        XCTAssertEqual(m.completedErrors["req-1"], .refused(msg))
        XCTAssertEqual(m.completedErrors["req-1"]?.message, msg, "verbatim")
        XCTAssertNil(m.keptCompletedAction(for: "req-1"))
        XCTAssertTrue(m.canCancelDecided("req-1"), "a definite refusal frees the other action")
        await m.undo("req-1", reason: "Wrong")
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertNotEqual(keys[0], keys[1], "a new key")
    }

    func test_cancelDecided_refusedMessageForANoEntryRequest_isShownAsIs() async {
        let (m, _, calls) = await withCompleted([done("req-1", .approved, transfer: nil)])
        let msg = "This request's entry cannot be found. Correct it with an ordinary entry."
        calls.enqueueError(.cancelDecidedWithdrawalRequest, BankError.refused(msg))
        await m.cancelDecided("req-1", reason: "Mistake")
        XCTAssertEqual(m.completedErrors["req-1"]?.message, msg)
        XCTAssertEqual(calls.calls.count, 1, "the model does not second-guess; the server refused")
    }

    func test_emptyReason_notSent() async {
        let (m, _, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        await m.undo("req-1", reason: "")
        await m.undo("req-1", reason: "  \n ")
        await m.cancelDecided("req-1", reason: "   ")
        XCTAssertEqual(calls.calls, [])
        XCTAssertNil(m.keptCompletedAction(for: "req-1"))
    }

    func test_reasonTooLong_notSent_andShown() async {
        let (m, _, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        await m.undo("req-1", reason: String(repeating: "a", count: 501))
        XCTAssertEqual(calls.calls, [])
        XCTAssertEqual(m.completedErrors["req-1"], .refused("Text must be at most 500 characters."))
    }

    func test_secondTap_whileInFlight_makesNoSecondCall_andOtherActionIsRefused() async {
        let (m, _, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        let held = calls.enqueuePending(.reopenWithdrawalRequest)
        let first = Task { @MainActor in await m.undo("req-1", reason: "Wrong") }
        await held.waitUntilEntered()
        XCTAssertTrue(m.isWorking("req-1"))
        XCTAssertFalse(m.canUndo("req-1"))
        XCTAssertFalse(m.canCancelDecided("req-1"))
        await assertReturnsAtOnce("second undo") { await m.undo("req-1", reason: "Wrong") }
        await assertReturnsAtOnce("cancel while undo is out") { await m.cancelDecided("req-1", reason: "Wrong") }
        XCTAssertEqual(calls.calls.count, 1)
        held.succeed()
        await first.value
        XCTAssertFalse(m.isWorking("req-1"))
    }

    func test_pendingApproveKeptKey_blocksUndoOnTheSameRequest() async {
        let (m, _, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")], pending: [request()])
        calls.enqueueError(.approveWithdrawalRequest, BankError.offline)
        await m.approve(request())
        XCTAssertFalse(m.canUndo("req-1"))
        await m.undo("req-1", reason: "Wrong")
        await m.cancelDecided("req-1", reason: "Wrong")
        XCTAssertEqual(calls.calls.count, 1)
    }

    func test_undoKeptKey_blocksApproveUntilTheRequestShowsAsWaiting() async {
        let (m, reads, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        calls.enqueueError(.reopenWithdrawalRequest, BankError.offline)
        await m.undo("req-1", reason: "Wrong")
        XCTAssertFalse(m.canApprove("req-1"), "the undo may have landed, and the request is not listed as waiting")
        XCTAssertFalse(m.canReject("req-1"))
        reads.pendingRequestsListeners.push(.loaded([request()]))     // the listener shows it waiting: the undo landed
        XCTAssertTrue(m.canApprove("req-1"))
        XCTAssertTrue(m.canReject("req-1"))
        await m.approve(request())
        XCTAssertEqual(calls.calls.count, 2)
    }

    func test_completedErrorSurvivesWaitingListChanges() async {
        let (m, reads, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")], pending: [request("other")])
        calls.enqueueError(.reopenWithdrawalRequest, BankError.refused("This request is still waiting."))
        await m.undo("req-1", reason: "Wrong")
        reads.pendingRequestsListeners.push(.loaded([]))
        XCTAssertEqual(m.completedErrors["req-1"]?.message, "This request is still waiting.")
    }

    func test_memberNeverLoadsOrActs() async {
        let reads = FakeBankReading()
        let calls = FakeBankCalling()
        let m = RequestsModel(identity: robin, reads: reads, calls: calls)
        m.start()
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 0)
        await m.undo("req-1", reason: "x")
        XCTAssertEqual(calls.calls, [])
    }

    func test_completedPageFails_showsRetry_withoutHidingWaiting() async {
        let reads = FakeBankReading()
        reads.decidedPageResult = .failure(BankError.offline)
        let m = RequestsModel(identity: pat, reads: reads, calls: FakeBankCalling())
        m.start()
        reads.pendingRequestsListeners.push(.loaded([request()]))
        reads.accountsListeners.push(.loaded([account()]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        await m.waitForCompleted()
        XCTAssertEqual(m.completed, .failed(.offline))
        XCTAssertEqual(ids(m), ["req-1"], "the waiting list is unaffected")
        // the reverse: a waiting-list failure does not touch completed
        reads.decidedPageResult = page([done("a", .rejected, transfer: nil)])
        m.retry()
        reads.pendingRequestsListeners.push(.loaded([request()]))
        reads.accountsListeners.push(.loaded([account()]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        await m.waitForCompleted()
        XCTAssertEqual(completedItems(m).map(\.id), ["a"])
        reads.pendingRateChangesListeners.push(.failed(.offline))
        XCTAssertEqual(m.items, .failed(.offline))
        XCTAssertEqual(completedItems(m).map(\.id), ["a"])
    }

    func test_completedSkippedRow_showsNotice() async {
        let reads = FakeBankReading()
        reads.decidedPageResult = page([done("a", .rejected, transfer: nil)], skipped: 1)
        let m = RequestsModel(identity: pat, reads: reads, calls: FakeBankCalling())
        m.start()
        await m.waitForCompleted()
        XCTAssertTrue(m.hasSkippedEntries)
        XCTAssertEqual(RequestsModel.skippedNotice, "Some entries could not be shown.")
        XCTAssertEqual(completedItems(m).count, 1)
    }

    func test_loadMoreCompleted_pagesWithTheCursor_andDoesNotDuplicate() async {
        let (m, reads, _) = await withCompleted([done("a", .rejected, transfer: nil), done("b", .rejected, transfer: nil)], next: 7)
        XCTAssertTrue(m.canLoadMoreCompleted)
        reads.enqueueDecidedPage(page([done("b", .rejected, transfer: nil), done("c", .cancelled, transfer: nil)]))
        await m.loadMoreCompleted()
        XCTAssertEqual(reads.decidedPageCalls.last?.after, 7)
        XCTAssertEqual(completedItems(m).map(\.id), ["a", "b", "c"])
        XCTAssertFalse(m.canLoadMoreCompleted, "no cursor: the end")
    }

    func test_loadMoreCompleted_failureKeepsTheListAndAllowsRetry() async {
        let (m, reads, _) = await withCompleted([done("a", .rejected, transfer: nil)], next: 3)
        reads.enqueueDecidedPage(.failure(BankError.offline))
        await m.loadMoreCompleted()
        XCTAssertEqual(completedItems(m).map(\.id), ["a"])
        XCTAssertEqual(m.completedLoadMoreError, .offline)
        XCTAssertTrue(m.canLoadMoreCompleted)
        reads.enqueueDecidedPage(page([done("b", .rejected, transfer: nil)]))
        await m.loadMoreCompleted()
        XCTAssertNil(m.completedLoadMoreError)
        XCTAssertEqual(completedItems(m).map(\.id), ["a", "b"])
    }

    func test_stopStart_reloadsCompleted() async {
        let (m, reads, _) = await withCompleted([done("a", .rejected, transfer: nil)])
        m.stop()
        reads.decidedPageResult = page([done("z", .cancelled, transfer: nil)])
        m.start()
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 2)
        XCTAssertEqual(completedItems(m).map(\.id), ["z"])
    }

    func test_staleCompletedPage_afterStop_isIgnored() async {
        let reads = FakeBankReading()
        let gate = reads.holdNextDecidedPage()
        reads.decidedPageResult = page([done("old", .rejected, transfer: nil)])
        let m = RequestsModel(identity: pat, reads: reads, calls: FakeBankCalling())
        m.start()
        for _ in 0..<20 { await Task.yield() }
        m.stop()
        gate.release()
        await m.waitForCompleted()
        XCTAssertEqual(m.completed, .loading)
    }

    func test_ownerNameFollowsTheAccountsListener() async {
        let (m, reads, _) = await withCompleted([done("a", .rejected, transfer: nil, uid: "member-2")])
        XCTAssertEqual(completedItems(m).first?.ownerName, "Unknown account")
        reads.accountsListeners.push(.loaded([account("member-2", "Sam")]))
        XCTAssertEqual(completedItems(m).first?.ownerName, "Sam")
    }

    // MARK: fix round 1: reloads around failed or uncertain undo and cancel

    /// Two pages loaded: "a" on page one, "p2" on page two.
    private func withTwoPages() async -> (RequestsModel, FakeBankReading, FakeBankCalling) {
        let (m, reads, calls) = await withCompleted([done("a", .approved, transfer: "t-1")], next: 7)
        reads.enqueueDecidedPage(page([done("p2", .approved, transfer: "t-2")]))
        await m.loadMoreCompleted()
        XCTAssertEqual(completedItems(m).map(\.id), ["a", "p2"])
        return (m, reads, calls)
    }

    func test_undoRefusedOnPageTwoItem_keepsRowListAndMessage() async {
        let (m, reads, calls) = await withTwoPages()
        let msg = "Robin has only $5.00 available; this request needs $25.00."
        calls.enqueueError(.reopenWithdrawalRequest, BankError.refused(msg))
        let reloads = reads.decidedPageCalls.count
        await m.undo("p2", reason: "Wrong")
        XCTAssertEqual(reads.decidedPageCalls.count, reloads, "no reload after a refusal")
        XCTAssertEqual(completedItems(m).map(\.id), ["a", "p2"])
        XCTAssertEqual(m.completedErrors["p2"]?.message, msg)
    }

    func test_undoTimeoutOnPageTwoItem_keepsKey_retryReusesIt() async {
        let (m, reads, calls) = await withTwoPages()
        calls.enqueueError(.reopenWithdrawalRequest, BankError.offline)
        let reloads = reads.decidedPageCalls.count
        await m.undo("p2", reason: "Wrong")
        XCTAssertEqual(reads.decidedPageCalls.count, reloads, "no reload after an unknown outcome")
        XCTAssertEqual(m.keptCompletedAction(for: "p2"), .undo)
        XCTAssertNotNil(m.completedErrors["p2"])
        reads.decidedPageResult = page([done("a", .approved, transfer: "t-1")])
        await m.undo("p2", reason: "Wrong")
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[0], keys[1])
    }

    func test_keptCancel_isClearedWhenALaterReloadShowsItCancelled() async {
        let (m, reads, calls) = await withCompleted([done("a", .approved, transfer: "t-1"), done("b", .rejected, transfer: nil)])
        calls.enqueueError(.cancelDecidedWithdrawalRequest, BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again."))
        await m.cancelDecided("a", reason: "Wrong")
        XCTAssertEqual(m.keptCompletedAction(for: "a"), .cancel)
        XCTAssertFalse(m.canUndo("a"))
        reads.decidedPageResult = page([done("a", .cancelled, transfer: "t-1", reversedBy: "t-2")])   // it had landed
        await m.undo("b", reason: "Other")                      // another row's success reloads
        await m.waitForCompleted()
        XCTAssertNil(m.keptCompletedAction(for: "a"))
        XCTAssertNil(m.completedErrors["a"])
        XCTAssertTrue(m.canUndo("a"))
    }

    func test_keptAttempt_survivesAnotherRowsSuccessfulAction() async {
        let (m, reads, calls) = await withCompleted([done("a", .approved, transfer: "t-1"), done("b", .rejected, transfer: nil)], next: 5)
        calls.enqueueError(.reopenWithdrawalRequest, BankError.offline)
        await m.undo("a", reason: "Wrong")
        reads.decidedPageResult = page([done("a", .approved, transfer: "t-1")], next: 5)   // b left; a is unchanged
        await m.undo("b", reason: "Other")
        XCTAssertEqual(m.keptCompletedAction(for: "a"), .undo)
        XCTAssertNotNil(m.completedErrors["a"])
        // absent from a first page that has more pages proves nothing either
        reads.decidedPageResult = page([], next: 5)
        await m.refreshCompleted()
        XCTAssertEqual(m.keptCompletedAction(for: "a"), .undo)
        // absent from a complete list: the undo landed
        reads.decidedPageResult = page([])
        await m.refreshCompleted()
        XCTAssertNil(m.keptCompletedAction(for: "a"))
        XCTAssertNil(m.completedErrors["a"])
    }

    func test_refreshFailureWithLoadedList_keepsList_andSetsRefreshError() async {
        let (m, reads, _) = await withCompleted([done("a", .rejected, transfer: nil)])
        XCTAssertNil(m.completedRefreshError)
        reads.decidedPageResult = .failure(BankError.offline)
        await m.refreshCompleted()
        XCTAssertEqual(completedItems(m).map(\.id), ["a"])
        XCTAssertEqual(m.completedRefreshError, .offline)
        reads.decidedPageResult = page([done("a", .rejected, transfer: nil)])
        await m.refreshCompleted()
        XCTAssertNil(m.completedRefreshError)
    }

    func test_firstLoadFailure_isStillFailed_notARefreshError() async {
        let reads = FakeBankReading()
        reads.decidedPageResult = .failure(BankError.offline)
        let m = RequestsModel(identity: pat, reads: reads, calls: FakeBankCalling())
        m.start()
        await m.waitForCompleted()
        XCTAssertEqual(m.completed, .failed(.offline))
        XCTAssertNil(m.completedRefreshError)
    }

    func test_reasonProblem_doesNotOverwriteAKeptAttemptsError() async {
        let (m, _, calls) = await withCompleted([done("a", .approved, transfer: "t-1")])
        calls.enqueueError(.reopenWithdrawalRequest, BankError.offline)
        await m.undo("a", reason: "Wrong")
        await m.undo("a", reason: String(repeating: "x", count: 501))
        XCTAssertEqual(m.completedErrors["a"], .offline)
        XCTAssertEqual(calls.calls.count, 1)
    }

    // MARK: fix round 2

    func test_keptUndo_clearedWhenTheRequestAppearsInTheWaitingList() async {
        let (m, reads, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")], next: 5)
        calls.enqueueError(.reopenWithdrawalRequest, BankError.offline)
        await m.undo("req-1", reason: "Wrong")
        XCTAssertEqual(m.keptCompletedAction(for: "req-1"), .undo)
        reads.decidedPageResult = page([], next: 5)
        await m.refreshCompleted()
        XCTAssertEqual(m.keptCompletedAction(for: "req-1"), .undo, "more pages: not proof")
        reads.pendingRequestsListeners.push(.loaded([request()]))   // the listener shows it waiting
        XCTAssertNil(m.keptCompletedAction(for: "req-1"))
        XCTAssertNil(m.completedErrors["req-1"])
        XCTAssertTrue(m.canDecide("req-1"))
    }

    func test_keptAttempt_endsOnStop_andStartIsClean() async {
        let (m, reads, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        calls.enqueueError(.reopenWithdrawalRequest, BankError.offline)
        await m.undo("req-1", reason: "Wrong")
        XCTAssertNotNil(m.keptCompletedAction(for: "req-1"))
        m.stop()
        XCTAssertNil(m.keptCompletedAction(for: "req-1"))
        XCTAssertNil(m.completedErrors["req-1"])
        m.start()
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.accountsListeners.push(.loaded([account()]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        await m.waitForCompleted()
        XCTAssertNil(m.keptCompletedAction(for: "req-1"))
        XCTAssertTrue(m.canUndo("req-1"))
    }

    func test_inFlightUndo_whenStopped_doesNotWriteStaleState() async {
        let (m, _, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        let held = calls.enqueuePending(.reopenWithdrawalRequest)
        let t = Task { @MainActor in await m.undo("req-1", reason: "Wrong") }
        await held.waitUntilEntered()
        m.stop()
        held.fail(BankError.offline)
        await t.value
        XCTAssertNil(m.keptCompletedAction(for: "req-1"))
        XCTAssertNil(m.completedErrors["req-1"])
        XCTAssertFalse(m.isWorking("req-1"))
    }

    func test_completedRefreshError_clearedByStop_andByALoadingReload() async {
        let (m, reads, _) = await withCompleted([done("a", .rejected, transfer: nil)])
        reads.decidedPageResult = .failure(BankError.offline)
        await m.refreshCompleted()
        XCTAssertEqual(m.completedRefreshError, .offline)
        m.stop()
        XCTAssertNil(m.completedRefreshError)
        m.start()
        await m.waitForCompleted()
        XCTAssertEqual(m.completed, .failed(.offline))
        reads.decidedPageResult = page([done("a", .rejected, transfer: nil)])
        await m.refreshCompleted()
        reads.decidedPageResult = .failure(BankError.offline)
        await m.refreshCompleted()
        XCTAssertEqual(m.completedRefreshError, .offline)
        m.retry()                                     // a loading reload begins
        XCTAssertNil(m.completedRefreshError)
    }

    func test_settleAfterLoadMoreReachesTheEnd_clearsALandedKeptUndo() async {
        let (m, reads, calls) = await withCompleted([done("a", .approved, transfer: "t-1")], next: 7)
        calls.enqueueError(.reopenWithdrawalRequest, BankError.offline)
        await m.undo("a", reason: "Wrong")
        reads.decidedPageResult = page([done("b", .rejected, transfer: nil)], next: 7)   // a is gone, more pages
        await m.refreshCompleted()
        XCTAssertEqual(m.keptCompletedAction(for: "a"), .undo)
        reads.enqueueDecidedPage(page([done("c", .rejected, transfer: nil)]))            // the end
        await m.loadMoreCompleted()
        XCTAssertNil(m.keptCompletedAction(for: "a"))
        XCTAssertNil(m.completedErrors["a"])
    }

    func test_refusalOnAListedRow_isDroppedByASuccessfulRefresh() async {
        let (m, _, calls) = await withCompleted([done("a", .approved, transfer: "t-1")])
        calls.enqueueError(.reopenWithdrawalRequest, BankError.refused("This request is still waiting."))
        await m.undo("a", reason: "Wrong")
        XCTAssertNotNil(m.completedErrors["a"])
        await m.refreshCompleted()
        XCTAssertNil(m.completedErrors["a"])
        XCTAssertEqual(completedItems(m).map(\.id), ["a"])
    }

    func test_refusedApproveAndReject_doNotReloadCompleted() async {
        let (m, reads, calls) = await withCompleted([], pending: [request(), request("req-2", at: 1)])
        calls.enqueueError(.approveWithdrawalRequest, BankError.refused("Not enough available balance."))
        calls.enqueueError(.rejectWithdrawalRequest, BankError.refused("This request has already been decided."))
        await m.approve(request())
        await m.reject(request("req-2", at: 1), reason: nil)
        XCTAssertEqual(reads.decidedPageCalls.count, 1)
    }

    // MARK: fix round 3

    func test_undoLandedAndListedWaitingWhileInFlight_endsAsUnknownOutcome() async {
        let (m, reads, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        let held = calls.enqueuePending(.reopenWithdrawalRequest)
        let t = Task { @MainActor in await m.undo("req-1", reason: "Wrong") }
        await held.waitUntilEntered()
        reads.pendingRequestsListeners.push(.loaded([request()]))     // the listener already shows it waiting
        held.fail(BankError.offline)                                  // the answer was lost
        await t.value
        XCTAssertNil(m.keptCompletedAction(for: "req-1"))
        XCTAssertNil(m.completedErrors["req-1"])
        XCTAssertTrue(m.canDecide("req-1"))
    }

    func test_loadMoreEnd_doesNotDropRefusalsOfRowsItDidNotRead() async {
        let (m, reads, calls) = await withCompleted([done("a", .approved, transfer: "t-1")], next: 7)
        calls.enqueueError(.reopenWithdrawalRequest, BankError.refused("This request is still waiting."))
        await m.undo("a", reason: "Wrong")
        reads.enqueueDecidedPage(page([done("b", .rejected, transfer: nil)]))
        await m.loadMoreCompleted()
        XCTAssertNotNil(m.completedErrors["a"])
    }

    func test_lateAnswerAfterStopStart_writesNothingAndReloadsNothing() async {
        let (m, reads, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        let held = calls.enqueuePending(.reopenWithdrawalRequest)
        let t = Task { @MainActor in await m.undo("req-1", reason: "Wrong") }
        await held.waitUntilEntered()
        m.stop()
        m.start()
        await m.waitForCompleted()
        let reads0 = reads.decidedPageCalls.count
        held.succeed()
        await t.value
        XCTAssertNil(m.keptCompletedAction(for: "req-1"))
        XCTAssertNil(m.completedErrors["req-1"])
        XCTAssertEqual(reads.decidedPageCalls.count, reads0, "no reload from a stale answer")
        XCTAssertFalse(m.isWorking("req-1"))
    }

    // MARK: final wave: the completed list refreshes itself

    func test_waitingItemLeavesWithoutALocalDecision_readsTheFirstPageOnce() async {
        let (m, reads, _) = await withCompleted([], pending: [request(), request("req-2", at: 1)])
        XCTAssertEqual(reads.decidedPageCalls.count, 1)
        reads.pendingRequestsListeners.push(.loaded([request("req-2", at: 1)]))   // decided or cancelled elsewhere
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 2)
        XCTAssertNil(reads.decidedPageCalls[1].after)
        reads.pendingRequestsListeners.push(.loaded([request("req-2", at: 1), request("req-3", at: 2)]))   // arriving reads nothing
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 2)
    }

    func test_severalWaitingItemsLeavingInOneDelivery_readOnce() async {
        let (m, reads, _) = await withCompleted([], pending: [request(), request("req-2", at: 1), request("req-3", at: 2)])
        reads.pendingRequestsListeners.push(.loaded([request("req-3", at: 2)]))
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 2)
    }

    func test_aRateChangeLeaving_readsNothing() async {
        let reads = FakeBankReading()
        reads.decidedPageResult = page([])
        let m = RequestsModel(identity: pat, reads: reads, calls: FakeBankCalling())
        m.start()
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.accountsListeners.push(.loaded([account()]))
        reads.pendingRateChangesListeners.push(.loaded([rate()]))
        await m.waitForCompleted()
        reads.pendingRateChangesListeners.push(.loaded([]))
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 1)
    }

    func test_localApprove_thenTheListenerRemovesIt_readsExactlyOnce() async {
        let (m, reads, _) = await withCompleted([], pending: [request()])
        await m.approve(request())
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 2)
        reads.pendingRequestsListeners.push(.loaded([]))
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 2, "the listener's removal of a locally decided item is not a second read")
    }

    func test_localApprove_listenerRemovesItWhileTheCallIsInFlight_readsExactlyOnce() async {
        let (m, reads, calls) = await withCompleted([], pending: [request()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let t = Task { @MainActor in await m.approve(self.request()) }
        await held.waitUntilEntered()
        reads.pendingRequestsListeners.push(.loaded([]))
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 1, "no read while the local decision is out")
        held.succeed("t-1")
        await t.value
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 2)
    }

    func test_localReject_thenTheListenerRemovesIt_readsExactlyOnce() async {
        let (m, reads, _) = await withCompleted([], pending: [request()])
        await m.reject(request(), reason: nil)
        await m.waitForCompleted()
        reads.pendingRequestsListeners.push(.loaded([]))
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 2)
    }

    func test_refreshCompletedIfStale_readsOnce_andKeepsTheList() async {
        let (m, reads, _) = await withCompleted([done("a", .rejected, transfer: nil)])
        let gate = reads.holdNextDecidedPage()
        m.refreshCompletedIfStale()
        await gate.waitUntilEntered()
        XCTAssertEqual(completedItems(m).map(\.id), ["a"], "no skeleton")
        XCTAssertTrue(m.isRefreshingCompleted)
        m.refreshCompletedIfStale()           // one is already running
        gate.release()
        await m.waitForCompleted()
        XCTAssertFalse(m.isRefreshingCompleted)
        XCTAssertEqual(reads.decidedPageCalls.count, 2)
    }

    func test_refreshCompletedIfStale_isANoOp_forAMember_whileStopped_andDuringTheFirstLoad() async {
        let mreads = FakeBankReading()
        let member = RequestsModel(identity: robin, reads: mreads, calls: FakeBankCalling())
        member.start()
        member.refreshCompletedIfStale()
        await member.waitForCompleted()
        XCTAssertEqual(mreads.decidedPageCalls.count, 0)

        let (m, reads, _) = await withCompleted([])
        m.stop()
        m.refreshCompletedIfStale()
        await m.waitForCompleted()
        XCTAssertEqual(reads.decidedPageCalls.count, 1)

        let reads2 = FakeBankReading()
        let gate = reads2.holdNextDecidedPage()
        let first = RequestsModel(identity: pat, reads: reads2, calls: FakeBankCalling())
        first.start()
        await gate.waitUntilEntered()
        first.refreshCompletedIfStale()      // the first load is still running
        gate.release()
        await first.waitForCompleted()
        XCTAssertEqual(reads2.decidedPageCalls.count, 1)
    }

    func test_actionsReturnBeforeTheCompletedReloadFinishes() async {
        let (m, reads, _) = await withCompleted([done("a", .approved, transfer: "t-1")], pending: [request()])
        for step in 0..<3 {
            let gate = reads.holdNextDecidedPage()
            let finished = Box()
            let t = Task { @MainActor in
                switch step {
                case 0: await m.approve(self.request())
                case 1: await m.undo("a", reason: "Wrong")
                default: await m.cancelDecided("a", reason: "Wrong")
                }
                finished.value = true
            }
            for _ in 0..<500 where !finished.value { await Task.yield() }
            XCTAssertTrue(finished.value, "step \(step) waited for the reload")
            XCTAssertFalse(m.isWorking(step == 0 ? "req-1" : "a"))
            gate.release()
            await m.waitForCompleted()
            _ = t
        }
    }

    func test_actionsReportSuccessExplicitly() async {
        let (m, _, calls) = await withCompleted([done("a", .approved, transfer: "t-1"), done("b", .approved, transfer: "t-2")],
                                                pending: [request(), request("req-2", at: 1)])
        let okApprove = await m.approve(request())
        XCTAssertTrue(okApprove)
        calls.enqueueError(.rejectWithdrawalRequest, BankError.refused("This request has already been decided."))
        let okReject = await m.reject(request("req-2", at: 1), reason: nil)
        XCTAssertFalse(okReject)
        let okUndo = await m.undo("a", reason: "Wrong")
        XCTAssertTrue(okUndo)
        calls.enqueueError(.cancelDecidedWithdrawalRequest, BankError.offline)
        let okCancel = await m.cancelDecided("b", reason: "Wrong")
        XCTAssertFalse(okCancel)
        let blank = await m.undo("b", reason: "  ")
        XCTAssertFalse(blank, "nothing was sent")
    }

    func test_aModelThatDeclinesToSend_returnsFalse() async {
        let (m, _, calls) = await withCompleted([], pending: [request()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let first = Task { @MainActor in await m.approve(self.request()) }
        await held.waitUntilEntered()
        let second = await m.approve(request())
        let other = await m.reject(request(), reason: "no")
        XCTAssertFalse(second)
        XCTAssertFalse(other)
        held.succeed("t-1")
        let ok = await first.value
        XCTAssertTrue(ok)
        XCTAssertEqual(calls.calls.count, 1)
    }

    func test_approveAndRejectRate_reportSuccess() async {
        let (m, _, _) = loaded(requests: [], accounts: [account()], rates: [rate("rc-1"), rate("rc-2", at: 1)])
        let a = await m.approveRate(rate("rc-1"))
        let r = await m.rejectRate(rate("rc-2", at: 1))
        XCTAssertTrue(a)
        XCTAssertTrue(r)
    }

    func test_aRetryTheServerAnswersWithAStoredSuccess_countsAsSuccess() async {
        let (m, _, calls) = await withCompleted([done("a", .approved, transfer: "t-1")])
        calls.enqueueError(.reopenWithdrawalRequest, BankError.offline)
        let first = await m.undo("a", reason: "Wrong")
        XCTAssertFalse(first)
        let retry = await m.undo("a", reason: "Wrong")      // same key; the fake answers success (a replay)
        XCTAssertTrue(retry)
    }

    func test_unavailableReason_forAnApprovedRequestWithNoEntryAtAll() async {
        let rows = [
            done("none", .approved, transfer: nil),
            done("entry", .approved, transfer: "t-1"),
            done("reversed", .approved, transfer: nil, reversedBy: "t-9"),
            done("rejected", .rejected, transfer: nil),
        ]
        let (m, _, _) = await withCompleted(rows)
        let by = Dictionary(uniqueKeysWithValues: completedItems(m).map { ($0.id, $0) })
        XCTAssertEqual(by["none"]?.unavailableReason, "This request's entry cannot be found. Correct it with an ordinary entry.")
        XCTAssertNil(by["entry"]?.unavailableReason)
        XCTAssertNil(by["reversed"]?.unavailableReason)
        XCTAssertNil(by["rejected"]?.unavailableReason)
    }

    // MARK: what the swipe and the menu offer

    func testCompletedActionsOffersUndoThenCancel() async {
        let (m, _, _) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        XCTAssertEqual(completedItems(m).map { m.completedActions(for: $0) }, [[.undo, .cancel]])
    }

    func testCompletedActionsFollowsTheItem() async {
        let rows = [
            done("reversed", .approved, transfer: nil, reversedBy: "t-9"),
            done("rejected", .rejected, transfer: nil),
            done("cancelled", .cancelled, transfer: nil),
            done("no-entry", .approved, transfer: nil),
        ]
        let (m, _, _) = await withCompleted(rows)
        let by = Dictionary(uniqueKeysWithValues: completedItems(m).map { ($0.id, $0) })
        XCTAssertEqual(m.completedActions(for: by["reversed"]!), [.undo, .cancel])
        XCTAssertEqual(m.completedActions(for: by["rejected"]!), [.undo], "there is no entry to cancel")
        XCTAssertEqual(m.completedActions(for: by["cancelled"]!), [.undo])
        XCTAssertNotNil(by["no-entry"]!.unavailableReason)
        XCTAssertEqual(m.completedActions(for: by["no-entry"]!), [])
        // The model's own rules count too: after stop() nothing can be sent, whatever the row allows.
        let row = by["reversed"]!
        m.stop()
        XCTAssertEqual(m.completedActions(for: row), [])
    }

    func testCompletedActionsIsEmptyWhileWorking() async {
        let (m, _, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1"), done("req-2", .approved, transfer: "t-2")])
        let rows = completedItems(m)
        let held = calls.enqueuePending(.reopenWithdrawalRequest)
        let sending = Task { @MainActor in await m.undo("req-1", reason: "Wrong") }
        await held.waitUntilEntered()
        XCTAssertTrue(m.isWorking("req-1"))
        XCTAssertEqual(m.completedActions(for: rows[0]), [])
        XCTAssertEqual(m.completedActions(for: rows[1]), [.undo, .cancel], "another row is not affected")
        held.succeed()
        await sending.value
    }

    func testCompletedActionsIsEmptyWhileAnActionIsKept() async {
        let (m, _, calls) = await withCompleted([done("req-1", .approved, transfer: "t-1")])
        calls.enqueueError(.reopenWithdrawalRequest, BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again."))
        await m.undo("req-1", reason: "Wrong")
        XCTAssertFalse(m.isWorking("req-1"))
        XCTAssertEqual(m.keptCompletedAction(for: "req-1"), .undo)
        XCTAssertEqual(completedItems(m).map { m.completedActions(for: $0) }, [[]], "the visible Try again is the only way on")
    }
}

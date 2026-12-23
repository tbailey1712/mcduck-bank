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
        XCTAssertEqual(m.items, .loading, "accounts are still missing")
        reads.accountsListeners.push(.loaded([account()]))
        XCTAssertEqual(ids(m), ["old", "new"], "requests and accounts are enough; rates are not waited for")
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
        XCTAssertEqual(RequestsModel.approveQuestion(request(), owner: nil), "Approve $20.00 for Unknown account?")
        XCTAssertFalse(RequestsModel.exceedsBalance(request(), owner: nil))
        XCTAssertTrue(m.canApprove("req-1"))
        await m.approve(request())
        XCTAssertEqual(calls.calls.count, 1)
    }

    func test_requestsOrAccountsFailing_showsError() {
        for failing in 0..<2 {
            let (m, reads, _) = make()
            m.start()
            // The others deliver first, then one fails: the list is an error, never the good halves.
            if failing != 0 { reads.pendingRequestsListeners.push(.loaded([request()])) }
            if failing != 1 { reads.accountsListeners.push(.loaded([account()])) }
            reads.pendingRateChangesListeners.push(.loaded([rate()]))
            if failing == 0 { reads.pendingRequestsListeners.push(.failed(.offline)) } else { reads.accountsListeners.push(.failed(.offline)) }
            XCTAssertEqual(m.items, .failed(.offline), "listener \(failing)")
            XCTAssertEqual(m.badgeCount, 0)
        }
    }

    func test_requestsFailing_beforeTheOthersDeliver_isAlreadyAnError() {
        let (m, reads, _) = make()
        m.start()
        reads.pendingRequestsListeners.push(.failed(.offline))
        XCTAssertEqual(m.items, .failed(.offline))
    }

    // MARK: the rate-change list is not fatal

    func test_ratesStillLoading_requestsShowAtOnce_noNotice() {
        let (m, reads, _) = make()
        m.start()
        reads.pendingRequestsListeners.push(.loaded([request()]))
        XCTAssertEqual(m.items, .loading, "accounts missing")
        reads.accountsListeners.push(.loaded([account()]))
        XCTAssertEqual(ids(m), ["req-1"])
        XCTAssertNil(m.ratesNotice, "still loading is not a failure")
        XCTAssertEqual(m.badgeCount, 1)
    }

    func test_ratesLoadedEmpty_noNotice() {
        let (m, _, _) = loaded(requests: [request()], accounts: [account()], rates: [])
        XCTAssertEqual(ids(m), ["req-1"])
        XCTAssertNil(m.ratesNotice)
    }

    func test_ratesLoadedWithOne_listedFirst() {
        let (m, _, _) = loaded(requests: [request()], accounts: [account()], rates: [rate("rc-1")])
        XCTAssertEqual(ids(m), ["rc-1", "req-1"])
        XCTAssertNil(m.ratesNotice)
    }

    func test_ratesFailed_requestsStayWithNotice() {
        let (m, reads, _) = make()
        m.start()
        reads.pendingRateChangesListeners.push(.failed(.offline))
        XCTAssertEqual(m.items, .loading)
        reads.pendingRequestsListeners.push(.loaded([request()]))
        reads.accountsListeners.push(.loaded([account()]))
        XCTAssertEqual(ids(m), ["req-1"])
        XCTAssertEqual(m.ratesNotice, "Rate proposals could not be loaded.")
        XCTAssertEqual(RequestsModel.ratesNoticeText, "Rate proposals could not be loaded.")
        XCTAssertEqual(m.badgeCount, 1)
    }

    func test_ratesFailedAfterLoading_dropsProposalAndShowsNotice() {
        let (m, reads, _) = loaded(requests: [request()], accounts: [account()], rates: [rate("rc-1")])
        reads.pendingRateChangesListeners.push(.failed(.offline))
        XCTAssertEqual(ids(m), ["req-1"])
        XCTAssertEqual(m.ratesNotice, RequestsModel.ratesNoticeText)
    }

    func test_ratesRecover_noticeGoesAndProposalAppears() {
        let (m, reads, _) = loaded(requests: [request()], accounts: [account()])
        reads.pendingRateChangesListeners.push(.failed(.offline))
        XCTAssertNotNil(m.ratesNotice)
        reads.pendingRateChangesListeners.push(.loaded([rate("rc-1")]))
        XCTAssertNil(m.ratesNotice)
        XCTAssertEqual(ids(m), ["rc-1", "req-1"])
    }

    func test_requestsFailed_failsEvenWhenRatesLoaded() {
        let (m, reads, _) = loaded(requests: [request()], accounts: [account()], rates: [rate("rc-1")])
        reads.pendingRequestsListeners.push(.failed(.offline))
        XCTAssertEqual(m.items, .failed(.offline))
        XCTAssertNil(m.ratesNotice, "no notice on a failed screen")
    }

    func test_ratesFailedAndRequestsFailed_screenFails() {
        let (m, reads, _) = make()
        m.start()
        reads.pendingRateChangesListeners.push(.failed(.offline))
        reads.pendingRequestsListeners.push(.failed(.offline))
        XCTAssertEqual(m.items, .failed(.offline))
    }

    func test_retryRestartsAllThreeListeners() {
        let (m, reads, _) = loaded(requests: [request()], accounts: [account()])
        reads.pendingRateChangesListeners.push(.failed(.offline))
        XCTAssertNotNil(m.ratesNotice)
        m.retry()
        XCTAssertNil(m.ratesNotice)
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
        XCTAssertEqual(RequestsModel.approveQuestion(request(), owner: account()), "Approve $20.00 for Robin?")
        XCTAssertEqual(RequestsModel.approveLabel(request(), owner: account()), "Approve 20 dollars for Robin")
        XCTAssertEqual(RequestsModel.approveRateQuestion(rate()), "Approve a rate of 2.25% a year?")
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
}

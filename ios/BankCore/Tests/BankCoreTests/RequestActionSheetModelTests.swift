import XCTest
@testable import BankCore

@MainActor
final class RequestActionSheetModelTests: XCTestCase {
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private var robin: Account {
        Account(id: "member-1", displayName: "Robin", email: "robin@example.com", balance: Cents(value: 5_000), held: Cents(value: 1_000))
    }
    private var patAccount: Account {
        Account(id: "manager-1", displayName: "Pat", email: "pat@example.com", balance: Cents(value: 0), held: Cents(value: 0))
    }
    private func waiting(_ id: String = "req-1") -> WithdrawalRequest {
        WithdrawalRequest(id: id, userId: "member-1", amount: Cents(value: 1_000), description: "Game pass", status: .pending,
                          createdAt: t0, reason: nil, transferId: nil, reversedByTransferId: nil)
    }
    private func done(_ id: String = "done-1", _ status: RequestStatus = .approved, transfer: String? = "t-1", reversedBy: String? = nil,
                      decidedBy: String? = "manager-1", decidedAt: TimeInterval? = 86_400) -> WithdrawalRequest {
        WithdrawalRequest(id: id, userId: "member-1", amount: Cents(value: 1_000), description: "Game pass", status: status,
                          createdAt: t0, reason: nil, transferId: transfer, reversedByTransferId: reversedBy,
                          decidedAt: decidedAt.map { t0.addingTimeInterval($0) }, updatedAt: t0.addingTimeInterval(86_400), decidedBy: decidedBy)
    }
    private var rate: RateChange {
        RateChange(id: "rc-1", status: .pending, currentPercent: Decimal(string: "2.00")!, proposedPercent: Decimal(string: "2.25")!,
                   benchmarkPercent: Decimal(string: "4.14")!, premiumPercent: Decimal(string: "-1.89")!, createdAt: t0)
    }
    private func row() -> LedgerRow {
        LedgerRow(id: "t-1_0", userId: "member-1", amount: Cents(value: 1_000), direction: .debit, type: .withdrawal, rawType: "withdrawal",
                  description: "Game pass", timestamp: t0, businessDate: "2023-11-14", transferId: "t-1", balanceAfter: Cents(value: 4_000),
                  requestId: "done-1", reverses: nil, reversedBy: nil)
    }

    private func make(pending: [WithdrawalRequest] = [], completed: [WithdrawalRequest] = [], rates: [RateChange] = [])
        async -> (RequestsModel, FakeBankReading, FakeBankCalling) {
        let reads = FakeBankReading()
        let calls = FakeBankCalling()
        reads.decidedPageResult = .success(RequestPage(requests: completed, next: nil))
        let m = RequestsModel(identity: pat, reads: reads, calls: calls, now: { Date(timeIntervalSince1970: 1_700_000_000 + 86_400 * 30) })
        m.start()
        reads.pendingRequestsListeners.push(.loaded(pending))
        reads.accountsListeners.push(.loaded([robin, patAccount]))
        reads.pendingRateChangesListeners.push(.loaded(rates))
        await m.waitForCompleted()
        return (m, reads, calls)
    }

    private func sheet(_ action: RequestActionSheetModel.Action, _ r: WithdrawalRequest, _ m: RequestsModel, _ reads: FakeBankReading,
                       owner: Account? = nil, useOwner: Bool = true) -> RequestActionSheetModel {
        RequestActionSheetModel(action: action, request: r, owner: useOwner ? (owner ?? robin) : nil, requests: m, reads: reads)
    }
    private func pairs(_ s: RequestActionSheetModel) -> [String] { s.lines.map { "\($0.label): \($0.value)" } }

    // MARK: lines

    func test_approve_lines_titleAndConsequence() async {
        let (m, reads, _) = await make(pending: [waiting()])
        let s = sheet(.approve, waiting(), m, reads)
        XCTAssertEqual(s.title, "Approve request")
        XCTAssertEqual(pairs(s), ["Member: Robin", "Amount: $10.00", "Description: Game pass", "Asked on: Nov 14, 2023", "Status: Waiting"])
        XCTAssertEqual(s.consequence, "Robin's balance goes from $50.00 to $40.00.")
    }

    func test_approve_withoutTheAccount_saysGoesDownBy() async {
        let r = WithdrawalRequest(id: "req-9", userId: "member-9", amount: Cents(value: 1_000), description: "Game pass", status: .pending,
                                  createdAt: t0, reason: nil, transferId: nil, reversedByTransferId: nil)
        let (m, reads, _) = await make(pending: [r])
        let s = sheet(.approve, r, m, reads, useOwner: false)
        XCTAssertEqual(s.consequence, "Unknown account's balance goes down by $10.00.")
    }

    func test_approve_liveBalanceBelowTheAmount_saysTheBankWillRefuse() async {
        let r = waiting()
        let (m, reads, _) = await make(pending: [r])
        reads.accountsListeners.push(.loaded([Account(id: "member-1", displayName: "Robin", email: "robin@example.com",
                                                      balance: Cents(value: 500), held: Cents(value: 1_000))]))
        let s = sheet(.approve, r, m, reads)     // opened with the old, larger balance
        XCTAssertEqual(s.consequence, "Robin's pending requests ($10.00) are more than the balance ($5.00), so the bank will refuse to approve this.")
        XCTAssertTrue(s.approvalWillBeRefused)
        XCTAssertTrue(s.canConfirm, "the server decides")
    }

    func test_reject_lines_andConsequence() async {
        let (m, reads, _) = await make(pending: [waiting()])
        let s = sheet(.reject, waiting(), m, reads)
        XCTAssertEqual(s.title, "Reject request")
        XCTAssertEqual(pairs(s), ["Member: Robin", "Amount: $10.00", "Description: Game pass", "Asked on: Nov 14, 2023", "Status: Waiting"])
        XCTAssertEqual(s.consequence, "The request is rejected and $10.00 is released.")
        XCTAssertEqual(s.reasonNote, "The note is saved with the request and sent to the person who asked.")
    }

    func test_undo_lines_withDecidedByAndWhen() async {
        let d = done()
        let (m, reads, _) = await make(completed: [d])
        let s = sheet(.undo, d, m, reads)
        XCTAssertEqual(s.title, "Undo request")
        XCTAssertEqual(pairs(s), ["Member: Robin", "Amount: $10.00", "Description: Game pass", "Asked on: Nov 14, 2023",
                                  "Status: Approved", "Decided by: Pat", "Decided on: Nov 15, 2023"])
    }

    func test_decidedBy_unknownAccount_fallsBackToTheBanker() async {
        let d = done(decidedBy: "someone-else")
        let (m, reads, _) = await make(completed: [d])
        XCTAssertTrue(pairs(sheet(.undo, d, m, reads)).contains("Decided by: The banker"))
    }

    func test_cancelledWithNoRecordedDecider_saysCancelledWithTheDate_andNamesNoOne() async {
        let d = done("c-1", .cancelled, transfer: nil, decidedBy: nil, decidedAt: nil)
        let (m, reads, _) = await make(completed: [d])
        let p = pairs(sheet(.undo, d, m, reads))
        XCTAssertTrue(p.contains("Cancelled: Nov 15, 2023"), "the row's date")
        XCTAssertFalse(p.contains { $0.contains("Cancelled by") || $0.hasPrefix("Decision") || $0.hasPrefix("Cancelled on") })
        XCTAssertFalse(p.contains { $0.hasPrefix("Decided on") || $0.hasPrefix("Decided by") })
    }

    func test_reasonNote_undoAndCancelSayRecordedAndSent_rejectKeepsItsWording() async {
        let d = done()
        let (m, reads, _) = await make(pending: [waiting()], completed: [d])
        XCTAssertEqual(sheet(.undo, d, m, reads).reasonNote, "Recorded and sent to the person who asked.")
        XCTAssertEqual(sheet(.cancel, d, m, reads).reasonNote, "Recorded and sent to the person who asked.")
        XCTAssertEqual(sheet(.reject, waiting(), m, reads).reasonNote, "The note is saved with the request and sent to the person who asked.")
        XCTAssertNil(sheet(.approve, waiting(), m, reads).reasonNote)
    }

    func test_definiteRefusal_onUndoAndCancel_keepsTheSheetOpen_andTheNextConfirmUsesANewKey() async {
        for action in [RequestActionSheetModel.Action.undo, .cancel] {
            let d = done()
            let (m, reads, calls) = await make(completed: [d])
            let method: FakeMethod = action == .undo ? .reopenWithdrawalRequest : .cancelDecidedWithdrawalRequest
            calls.enqueueError(method, BankError.refused("This request is still waiting."))
            let s = sheet(action, d, m, reads)
            s.reason = "Wrong"
            await s.confirm()
            XCTAssertFalse(s.isDone, "\(action)")
            XCTAssertEqual(s.error, .refused("This request is still waiting."))
            XCTAssertTrue(s.canConfirm)
            await s.confirm()
            let keys = calls.calls.compactMap { $0.key }
            XCTAssertEqual(keys.count, 2)
            XCTAssertNotEqual(keys[0], keys[1], "a definite refusal ends the attempt: a new key")
            XCTAssertTrue(s.isDone)
        }
    }

    func test_cancel_lines_andTitle() async {
        let d = done()
        let (m, reads, _) = await make(completed: [d])
        let s = sheet(.cancel, d, m, reads)
        XCTAssertEqual(s.title, "Cancel request")
        XCTAssertEqual(pairs(s), ["Member: Robin", "Amount: $10.00", "Description: Game pass", "Asked on: Nov 14, 2023",
                                  "Status: Approved", "Decided by: Pat", "Decided on: Nov 15, 2023"])
    }

    func test_rate_lines() async {
        let (m, reads, _) = await make(rates: [rate])
        let s = RequestActionSheetModel(action: .approveRate, change: rate, requests: m, reads: reads)
        XCTAssertEqual(s.title, "Approve rate change")
        XCTAssertEqual(pairs(s), ["Current rate: 2.00%", "Proposed rate: 2.25%", "Fed rate: 4.14%", "Fed funds premium: -1.89%"])
        XCTAssertEqual(RequestActionSheetModel(action: .rejectRate, change: rate, requests: m, reads: reads).title, "Reject rate change")
    }

    // MARK: consequences

    func test_consequences_undoAndCancel_byWhetherMoneyMoves() async {
        let approved = done("a", .approved, transfer: "t-1")
        let reversed = done("b", .approved, transfer: "t-1", reversedBy: "t-2")
        let rejected = done("c", .rejected, transfer: nil)
        let (m, reads, _) = await make(completed: [approved, reversed, rejected])
        XCTAssertEqual(sheet(.undo, approved, m, reads).consequence, "$10.00 goes back to Robin and the request waits for a decision again.")
        XCTAssertEqual(sheet(.undo, reversed, m, reads).consequence, "The request waits for a decision again and $10.00 is held.")
        XCTAssertEqual(sheet(.undo, rejected, m, reads).consequence, "The request waits for a decision again and $10.00 is held.")
        XCTAssertEqual(sheet(.cancel, approved, m, reads).consequence, "$10.00 goes back to Robin and the request is cancelled.")
        XCTAssertEqual(sheet(.cancel, reversed, m, reads).consequence, "The request is marked cancelled.")
        XCTAssertTrue(pairs(sheet(.undo, reversed, m, reads)).contains("Status: Approved, reversed"))
    }

    func test_consequences_rate() async {
        let (m, reads, _) = await make(rates: [rate])
        XCTAssertEqual(RequestActionSheetModel(action: .approveRate, change: rate, requests: m, reads: reads).consequence,
                       "The rate changes from 2.00% to 2.25%.")
        XCTAssertEqual(RequestActionSheetModel(action: .rejectRate, change: rate, requests: m, reads: reads).consequence,
                       "The rate stays at 2.00%.")
    }

    // MARK: the reason

    func test_needsReason_onlyForUndoAndCancel() async {
        let d = done()
        let (m, reads, _) = await make(pending: [waiting()], completed: [d], rates: [rate])
        XCTAssertFalse(sheet(.approve, waiting(), m, reads).needsReason)
        XCTAssertFalse(sheet(.reject, waiting(), m, reads).needsReason)
        XCTAssertTrue(sheet(.undo, d, m, reads).needsReason)
        XCTAssertTrue(sheet(.cancel, d, m, reads).needsReason)
        XCTAssertFalse(RequestActionSheetModel(action: .approveRate, change: rate, requests: m, reads: reads).needsReason)
        XCTAssertTrue(sheet(.reject, waiting(), m, reads).showsReason)
        XCTAssertFalse(sheet(.approve, waiting(), m, reads).showsReason)
    }

    func test_canConfirm_undo_emptyWhitespaceFilled_andTooLong() async {
        let d = done()
        let (m, reads, _) = await make(completed: [d])
        let s = sheet(.undo, d, m, reads)
        XCTAssertFalse(s.canConfirm)
        s.reason = "   \n "
        XCTAssertFalse(s.canConfirm)
        s.reason = "Wrong child"
        XCTAssertTrue(s.canConfirm)
        s.reason = String(repeating: "x", count: 501)
        XCTAssertFalse(s.canConfirm)
        XCTAssertEqual(s.reasonProblem, RequestsModel.reasonTooLongMessage)
    }

    func test_canConfirm_rejectAndApprove_withEmptyReason() async {
        let (m, reads, _) = await make(pending: [waiting()], rates: [rate])
        XCTAssertTrue(sheet(.reject, waiting(), m, reads).canConfirm)
        XCTAssertTrue(sheet(.approve, waiting(), m, reads).canConfirm)
        XCTAssertTrue(RequestActionSheetModel(action: .rejectRate, change: rate, requests: m, reads: reads).canConfirm)
        let s = sheet(.reject, waiting(), m, reads)
        s.reason = String(repeating: "x", count: 501)
        XCTAssertFalse(s.canConfirm)
    }

    // MARK: entries

    func test_entries_loadedForTheTransfer() async {
        let d = done()
        let (m, reads, _) = await make(completed: [d])
        reads.rowsResult = .success([row()])
        let s = sheet(.undo, d, m, reads)
        XCTAssertEqual(s.entries, .loading)
        await s.loadEntries()
        XCTAssertEqual(s.entries, .loaded([row()]))
        XCTAssertEqual(reads.rowsCalls.map { "\($0.uid)/\($0.transferId)" }, ["member-1/t-1"])
    }

    func test_entries_emptyWithoutATransfer_andNoRead() async {
        let (m, reads, _) = await make(pending: [waiting()])
        let s = sheet(.approve, waiting(), m, reads)
        XCTAssertEqual(s.entries, .loaded([]))
        await s.loadEntries()
        XCTAssertEqual(s.entries, .loaded([]))
        XCTAssertTrue(reads.rowsCalls.isEmpty)
    }

    func test_entries_failure_isShown_andNeverBlocksConfirm() async {
        let d = done()
        let (m, reads, _) = await make(completed: [d])
        reads.rowsResult = .failure(BankError.offline)
        let s = sheet(.undo, d, m, reads)
        s.reason = "Wrong"
        await s.loadEntries()
        XCTAssertEqual(s.entries, .failed(.offline))
        XCTAssertTrue(s.canConfirm)
    }

    // MARK: confirming

    func test_confirm_approve_callsModel_andFinishes() async {
        let (m, _, calls) = await make(pending: [waiting()])
        let reads = FakeBankReading()
        let s = sheet(.approve, waiting(), m, reads)
        await s.confirm()
        XCTAssertTrue(calls.calls.contains { if case .approveWithdrawalRequest = $0 { return true } else { return false } })
        XCTAssertTrue(s.isDone)
        XCTAssertNil(s.error)
    }

    func test_confirm_refused_staysOpenWithTheServersWords_andCanBeTriedAgain() async {
        let (m, reads, calls) = await make(pending: [waiting()])
        calls.enqueueError(.approveWithdrawalRequest, BankError.refused("Robin has only $5.00 available."))
        let s = sheet(.approve, waiting(), m, reads)
        await s.confirm()
        XCTAssertFalse(s.isDone)
        XCTAssertEqual(s.error, .refused("Robin has only $5.00 available."))
        XCTAssertTrue(s.canConfirm)
        XCTAssertTrue(s.canDismiss)
    }

    func test_confirm_inFlight_blocksConfirmAndDismissal() async {
        let d = done()
        let (m, reads, calls) = await make(completed: [d])
        let held = calls.enqueuePending(.reopenWithdrawalRequest)
        let s = sheet(.undo, d, m, reads)
        s.reason = "Wrong"
        let t = Task { @MainActor in await s.confirm() }
        for _ in 0..<200 where !s.isSending { await Task.yield() }
        XCTAssertTrue(s.isSending)
        XCTAssertFalse(s.canConfirm)
        XCTAssertFalse(s.canDismiss)
        s.reason = "Changed"
        XCTAssertEqual(s.reason, "Wrong", "the reason is locked while the call is out")
        held.succeed(())
        await t.value
        XCTAssertTrue(s.isDone)
    }

    func test_confirm_undo_sendsTheTrimmedReason() async {
        let d = done()
        let (m, reads, calls) = await make(completed: [d])
        let s = sheet(.undo, d, m, reads)
        s.reason = "  Wrong child  "
        await s.confirm()
        XCTAssertTrue(calls.calls.contains { if case .reopenWithdrawalRequest(_, "done-1", "Wrong child") = $0 { return true } else { return false } })
        XCTAssertTrue(s.isDone)
    }

    func test_unknownOutcome_keepsTheReasonLocked_andRetryReusesTheKey() async {
        let d = done()
        let (m, reads, calls) = await make(completed: [d])
        calls.enqueueError(.reopenWithdrawalRequest, BankError.offline)
        let s = sheet(.undo, d, m, reads)
        s.reason = "Wrong"
        await s.confirm()
        XCTAssertFalse(s.isDone)
        XCTAssertNotNil(s.error)
        XCTAssertTrue(s.reasonLocked)
        s.reason = "Something else"
        XCTAssertEqual(s.reason, "Wrong")
        XCTAssertTrue(s.canConfirm)
        await s.confirm()
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[0], keys[1])
        XCTAssertTrue(s.isDone)
    }

    func test_aSheetOpenedAfterAnUnknownOutcome_isPrefilledAndLocked() async {
        let d = done()
        let (m, reads, calls) = await make(completed: [d])
        calls.enqueueError(.cancelDecidedWithdrawalRequest, BankError.offline)
        await m.cancelDecided("done-1", reason: "Typo")
        let s = sheet(.cancel, d, m, reads)
        XCTAssertEqual(s.reason, "Typo")
        XCTAssertTrue(s.reasonLocked)
        XCTAssertTrue(s.canConfirm)
        XCTAssertFalse(sheet(.undo, d, m, reads).canConfirm, "the other action waits while a kept attempt exists")
    }

    // MARK: fix round 1

    private func lastCall(_ calls: FakeBankCalling) -> FakeCall? { calls.calls.last }

    func test_confirm_eachActionSendsItsOwnCall() async {
        let a = done("a"), b = done("b")
        let (m, reads, calls) = await make(pending: [waiting("w1"), waiting("w2")], completed: [a, b], rates: [rate])
        await sheet(.approve, waiting("w1"), m, reads).confirm()
        if case .approveWithdrawalRequest(_, "w1")? = lastCall(calls) {} else { XCTFail("approve: \(String(describing: lastCall(calls)))") }
        let rj = sheet(.reject, waiting("w2"), m, reads)
        rj.reason = " Not now "
        await rj.confirm()
        if case .rejectWithdrawalRequest(_, "w2", "Not now")? = lastCall(calls) {} else { XCTFail("reject") }
        let u = sheet(.undo, a, m, reads); u.reason = "Oops"
        await u.confirm()
        if case .reopenWithdrawalRequest(_, "a", "Oops")? = lastCall(calls) {} else { XCTFail("undo") }
        let c = sheet(.cancel, b, m, reads); c.reason = "Dup"
        await c.confirm()
        if case .cancelDecidedWithdrawalRequest(_, "b", "Dup")? = lastCall(calls) {} else { XCTFail("cancel") }
        XCTAssertTrue(u.isDone)
        XCTAssertTrue(c.isDone)
    }

    func test_confirm_rateActionsSendTheRightCalls() async {
        let (m, reads, calls) = await make(rates: [rate])
        let rj = RequestActionSheetModel(action: .rejectRate, change: rate, requests: m, reads: reads)
        await rj.confirm()
        if case .rejectRateChange(_, "rc-1")? = lastCall(calls) {} else { XCTFail("reject rate: \(String(describing: lastCall(calls)))") }
        XCTAssertTrue(rj.isDone)
        let (m2, reads2, calls2) = await make(rates: [rate])
        let ap = RequestActionSheetModel(action: .approveRate, change: rate, requests: m2, reads: reads2)
        await ap.confirm()
        if case .approveRateChange(_, "rc-1")? = lastCall(calls2) {} else { XCTFail("approve rate") }
        XCTAssertTrue(ap.isDone)
    }

    func test_reject_withEmptyReason_sendsNone() async {
        let (m, reads, calls) = await make(pending: [waiting()])
        let s = sheet(.reject, waiting(), m, reads)
        s.reason = "   "
        await s.confirm()
        if case .rejectWithdrawalRequest(_, "req-1", nil)? = lastCall(calls) {} else { XCTFail("\(String(describing: lastCall(calls)))") }
    }

    func test_reject_retryAfterUnknownOutcome_keepsTheReasonAndTheKey() async {
        let (m, reads, calls) = await make(pending: [waiting()])
        calls.enqueueError(.rejectWithdrawalRequest, BankError.offline)
        let s = sheet(.reject, waiting(), m, reads)
        s.reason = "Not now"
        await s.confirm()
        XCTAssertFalse(s.isDone)
        XCTAssertTrue(s.reasonLocked)
        s.reason = "Different"
        XCTAssertEqual(s.reason, "Not now")
        await s.confirm()
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[0], keys[1])
        XCTAssertTrue(s.isDone)
    }

    func test_staleRefusal_keepsTheSheetOpenWithTheMessage() async {
        let (m, reads, calls) = await make(pending: [waiting()])
        let held = calls.enqueuePending(.approveWithdrawalRequest)
        let s = sheet(.approve, waiting(), m, reads)
        let t = Task { @MainActor in await s.confirm() }
        for _ in 0..<200 where !s.isSending { await Task.yield() }
        reads.pendingRequestsListeners.push(.loaded([]))          // the listener removes it while the call is out
        held.fail(BankError.refused("Robin has only $5.00 available."))
        await t.value
        XCTAssertFalse(s.isDone)
        XCTAssertEqual(s.error, .refused("Robin has only $5.00 available."))
    }

    func test_itemRemovedWhileOpen_disablesConfirm_andSendsNothing() async {
        let (m, reads, calls) = await make(pending: [waiting()], rates: [rate])
        let s = sheet(.approve, waiting(), m, reads)
        let r = RequestActionSheetModel(action: .approveRate, change: rate, requests: m, reads: reads)
        XCTAssertTrue(s.canConfirm)
        XCTAssertNil(s.unavailableMessage)
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        XCTAssertFalse(s.canConfirm)
        XCTAssertEqual(s.unavailableMessage, "This request is no longer waiting.")
        XCTAssertEqual(r.unavailableMessage, "This rate change is no longer waiting.")
        await s.confirm()
        await r.confirm()
        XCTAssertTrue(calls.calls.isEmpty)
        XCTAssertFalse(s.isDone)
        XCTAssertFalse(r.isDone)
    }

    func test_undoAndCancel_requestGoneFromTheCompletedList_saysWhy() async {
        let d = done()
        let (m, reads, calls) = await make(completed: [d])
        let undo = sheet(.undo, d, m, reads)
        let cancel = sheet(.cancel, d, m, reads)
        let reject = sheet(.reject, waiting(), m, reads)
        XCTAssertNil(undo.unavailableMessage)
        XCTAssertNil(cancel.unavailableMessage)
        // An automatic refresh collapsed the pages: the request is no longer in the loaded list.
        reads.decidedPageResult = .success(RequestPage(requests: [], next: nil))
        await m.refreshCompleted()
        let said = "This request is no longer in the list above. Close this and find it again."
        undo.reason = "Counted wrong"
        XCTAssertFalse(undo.canConfirm)
        XCTAssertEqual(undo.unavailableMessage, said)
        XCTAssertEqual(cancel.unavailableMessage, said)
        XCTAssertEqual(reject.unavailableMessage, "This request is no longer waiting.", "waiting-list wording is unchanged")
        await undo.confirm()
        XCTAssertTrue(calls.calls.isEmpty)
    }

    func test_itemsNotLoaded_confirmIsDisabled() async {
        let reads = FakeBankReading()
        let calls = FakeBankCalling()
        let m = RequestsModel(identity: pat, reads: reads, calls: calls)
        m.start()
        let s = sheet(.approve, waiting(), m, reads)
        XCTAssertFalse(s.canConfirm)
        XCTAssertNil(s.unavailableMessage)
        await s.confirm()
        XCTAssertTrue(calls.calls.isEmpty)
        XCTAssertFalse(s.isDone)
    }

    func test_reversedEntryOnTheOwnersRow_usesTheNoMoneySentence() async {
        let d = done()
        let (m, reads, _) = await make(completed: [d])
        let reversedRow = LedgerRow(id: "t-1_0", userId: "member-1", amount: Cents(value: 1_000), direction: .debit, type: .withdrawal, rawType: "withdrawal",
                                    description: "Game pass", timestamp: t0, businessDate: "2023-11-14", transferId: "t-1", balanceAfter: nil,
                                    requestId: "done-1", reverses: nil, reversedBy: "t-2_0")
        reads.rowsResult = .success([reversedRow])
        let u = sheet(.undo, d, m, reads), c = sheet(.cancel, d, m, reads)
        XCTAssertEqual(u.consequence, "$10.00 goes back to Robin and the request waits for a decision again.", "before the entries load")
        await u.loadEntries(); await c.loadEntries()
        XCTAssertEqual(u.consequence, "The request waits for a decision again and $10.00 is held.")
        XCTAssertEqual(c.consequence, "The request is marked cancelled.")
    }
}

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
        let (m, reads, _) = await make(pending: [waiting()])
        let s = sheet(.approve, waiting(), m, reads, useOwner: false)
        XCTAssertEqual(s.consequence, "Unknown account's balance goes down by $10.00.")
    }

    func test_reject_lines_andConsequence() async {
        let (m, reads, _) = await make(pending: [waiting()])
        let s = sheet(.reject, waiting(), m, reads)
        XCTAssertEqual(s.title, "Reject request")
        XCTAssertEqual(pairs(s).first, "Member: Robin")
        XCTAssertEqual(s.consequence, "The request is rejected and $10.00 is released.")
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

    func test_cancelledByOwner_saysCancelledByOwnersName_andOmitsTheDate() async {
        let d = done("c-1", .cancelled, transfer: nil, decidedBy: nil, decidedAt: nil)
        let (m, reads, _) = await make(completed: [d])
        let p = pairs(sheet(.undo, d, m, reads))
        XCTAssertTrue(p.contains("Decision: Cancelled by Robin"))
        XCTAssertFalse(p.contains { $0.hasPrefix("Decided on") || $0.hasPrefix("Decided by") })
    }

    func test_cancel_lines_andTitle() async {
        let d = done()
        let (m, reads, _) = await make(completed: [d])
        let s = sheet(.cancel, d, m, reads)
        XCTAssertEqual(s.title, "Cancel request")
        XCTAssertTrue(pairs(s).contains("Status: Approved"))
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
}

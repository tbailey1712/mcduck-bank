import XCTest
@testable import BankCore

@MainActor
final class HomeModelTests: XCTestCase {
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")

    private func account(balance: Int = 100_000, held: Int = 2_000) -> Account {
        Account(id: "member-1", displayName: "Robin", email: "robin@example.com", balance: Cents(value: balance), held: Cents(value: held))
    }

    private func row(_ id: String, _ type: EntryType, _ cents: Int, _ direction: Direction,
                     reversedBy: String? = nil, reverses: String? = nil) -> LedgerRow {
        LedgerRow(id: id, userId: "member-1", amount: Cents(value: cents), direction: direction, type: type,
                  rawType: type.rawValue, description: id, timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                  businessDate: "2026-12-01", transferId: "t-\(id)", balanceAfter: nil, requestId: nil,
                  reverses: reverses, reversedBy: reversedBy)
    }

    private func request(_ id: String = "req-1") -> WithdrawalRequest {
        WithdrawalRequest(id: id, userId: "member-1", amount: Cents(value: 2_000), description: "Birthday gift",
                          status: .pending, createdAt: Date(timeIntervalSince1970: 1_700_000_000), reason: nil,
                          transferId: nil, reversedByTransferId: nil)
    }

    private func make(_ identity: Identity? = nil, uid: String = "member-1") -> (HomeModel, FakeBankReading, FakeBankCalling) {
        let reads = FakeBankReading()
        let calls = FakeBankCalling()
        return (HomeModel(identity: identity ?? robin, accountUid: uid, reads: reads, calls: calls), reads, calls)
    }

    // MARK: account

    func test_accountListenerError_showsErrorNotZero() {
        let (m, reads, _) = make()
        m.start()
        reads.accountListeners.push(.loaded(account()))
        XCTAssertEqual(m.balanceText, "$1,000.00")
        reads.accountListeners.push(.failed(.offline))
        XCTAssertEqual(m.account, .failed(.offline))
        XCTAssertNil(m.balanceText)
        XCTAssertNil(m.availableText)
    }

    func test_availableIsBalanceMinusHeld() {
        let (m, reads, _) = make()
        m.start()
        XCTAssertNil(m.balanceText)
        reads.accountListeners.push(.loaded(account(balance: 100_000, held: 2_000)))
        XCTAssertEqual(m.balanceText, "$1,000.00")
        XCTAssertEqual(m.availableText, "$980.00")
    }

    func test_listenersAskForTheViewedAccount() {
        let (m, reads, _) = make(pat, uid: "member-1")
        m.start()
        XCTAssertEqual(reads.accountListeners.arguments, ["member-1"])
        XCTAssertEqual(reads.requestsListeners.arguments, ["member-1/pending"])
        XCTAssertEqual(reads.recentRowsListeners.arguments, ["member-1/5"])
    }

    func test_retry_restartsListeners() {
        let (m, reads, _) = make()
        m.start()
        reads.accountListeners.push(.failed(.offline))
        m.retry()
        XCTAssertEqual(reads.accountListeners.startedCount, 2)
        XCTAssertEqual(reads.accountListeners.activeCount, 1)
        XCTAssertEqual(reads.requestsListeners.startedCount, 2)
        XCTAssertEqual(reads.requestsListeners.activeCount, 1)
        XCTAssertEqual(reads.recentRowsListeners.startedCount, 2)
        XCTAssertEqual(reads.recentRowsListeners.activeCount, 1)
        XCTAssertEqual(reads.bankListeners.startedCount, 2)
        XCTAssertEqual(reads.bankListeners.activeCount, 1)
        XCTAssertEqual(m.account, .loading)
    }

    func test_stop_stopsAllListeners() async {
        let (m, reads, _) = make()
        m.start()
        XCTAssertEqual(reads.accountListeners.activeCount, 1)
        m.stop()
        XCTAssertEqual(reads.accountListeners.activeCount, 0)
        XCTAssertEqual(reads.requestsListeners.activeCount, 0)
        XCTAssertEqual(reads.recentRowsListeners.activeCount, 0)
        XCTAssertEqual(reads.bankListeners.activeCount, 0)
        reads.accountListeners.push(.loaded(account()))   // nobody is listening
        XCTAssertEqual(m.account, .loading)
    }

    func test_startTwice_doesNotDoubleListen() {
        let (m, reads, _) = make()
        m.start()
        m.start()
        XCTAssertEqual(reads.accountListeners.activeCount, 1)
    }

    func test_rateText_comesFromTheBank() {
        let (m, reads, _) = make()
        m.start()
        XCTAssertNil(m.rateText)
        reads.bankListeners.push(.loaded(Bank(id: "bank-1", name: "Family", allowNewUsers: false, ratePercent: 2,
                                              premiumPercent: Decimal(string: "-2.14")!, benchmarkPercent: Decimal(string: "4.14")!)))
        XCTAssertEqual(m.rateText, "2.00% a year")
        reads.bankListeners.push(.failed(.offline))
        XCTAssertNil(m.rateText)
    }

    // MARK: cancel

    func test_cancel_usesOneKey_andDisablesWhileRunning() async {
        let (m, reads, calls) = make()
        m.start()
        reads.requestsListeners.push(.loaded([request()]))
        let held = calls.enqueuePending(.cancelWithdrawalRequest)
        let first = Task { @MainActor in await m.cancel(self.request()) }
        await held.waitUntilEntered()
        XCTAssertTrue(m.cancelling.contains("req-1"))
        await m.cancel(request())      // a second tap while the first runs
        held.succeed()
        await first.value
        XCTAssertEqual(calls.calls.count, 1)
        XCTAssertEqual(calls.calls.compactMap { $0.key }.count, 1)
        XCTAssertFalse(m.cancelling.contains("req-1"))
        XCTAssertNil(m.actionError)
    }

    func test_cancelRefused_showsServerMessage() async {
        let (m, reads, calls) = make()
        m.start()
        reads.requestsListeners.push(.loaded([request()]))
        calls.enqueueError(.cancelWithdrawalRequest, BankError.refused("This request was already approved."))
        await m.cancel(request())
        XCTAssertEqual(m.actionError, .refused("This request was already approved."))
        XCTAssertEqual(m.actionErrorRequestId, "req-1")
        XCTAssertFalse(m.cancelling.contains("req-1"))
        XCTAssertEqual(m.pending, .loaded([request()]))   // the row stays
    }

    func test_cancelFailureWithUnknownOutcome_reusesTheKey() async {
        let (m, _, calls) = make()
        m.start()
        calls.enqueueError(.cancelWithdrawalRequest, BankError.offline)
        await m.cancel(request())
        await m.cancel(request())
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[0], keys[1])
    }

    func test_cancel_doesNotRetryAutomatically() async {
        let (m, _, calls) = make()
        m.start()
        calls.enqueueError(.cancelWithdrawalRequest, BankError.retryable(code: "aborted", message: "The bank was busy."))
        await m.cancel(request())
        XCTAssertEqual(calls.calls.count, 1, "the person retries by hand")
        await m.cancel(request())
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[0], keys[1], "same operation key on the hand retry")
    }

    func test_managerViewingCustomer_cannotCancel() async {
        let (m, _, calls) = make(pat, uid: "member-1")
        XCTAssertFalse(m.canCancel)
        await m.cancel(request())
        XCTAssertEqual(calls.calls, [])
        XCTAssertTrue(make().0.canCancel)
    }

    // MARK: summary

    func test_summary_excludesReversedAndReversalRows() async {
        let (m, reads, _) = make()
        reads.rowsPageResult = .success((rows: [
            row("d1", .deposit, 80_000, .credit),
            row("d2", .deposit, 19_500, .credit),
            row("d3", .deposit, 5_000, .credit, reversedBy: "rev-1"),
            row("rev-1", .reversal, 5_000, .debit, reverses: "d3"),
            row("i1", .interest, 500, .credit),
            row("i2", .interest, 700, .credit, reversedBy: "rev-2"),
            row("rev-2", .reversal, 700, .debit, reverses: "i2"),
            row("w1", .withdrawal, 1_500, .debit),
            row("w2", .withdrawal, 3_000, .debit, reversedBy: "rev-3"),
            row("rev-3", .reversal, 3_000, .credit, reverses: "w2"),
            row("f1", .bankfee, 100, .debit),
        ], next: nil))
        m.start()
        reads.recentRowsListeners.push(.loaded([row("d1", .deposit, 80_000, .credit)]))
        await m.waitForHistory()
        XCTAssertEqual(m.summary, .loaded(HomeModel.Summary(
            deposits: Cents(value: 99_500), withdrawals: Cents(value: 1_500), interest: Cents(value: 500))))
    }

    func test_summary_loadsEveryPageOf100() async {
        let (m, reads, _) = make()
        reads.enqueueRowsPage(.success((rows: [row("a", .deposit, 100, .credit)], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("b", .deposit, 200, .credit)], next: FakeBankReading.fakeCursor(2))))
        reads.enqueueRowsPage(.success((rows: [row("c", .interest, 5, .credit)], next: nil)))
        m.start()
        reads.recentRowsListeners.push(.loaded([row("c", .interest, 5, .credit)]))
        await m.waitForHistory()
        XCTAssertEqual(reads.rowsPageCalls.map(\.after), [nil, 1, 2])
        XCTAssertEqual(reads.rowsPageCalls.map(\.limit), [100, 100, 100])
        XCTAssertEqual(reads.rowsPageCalls.map(\.uid), ["member-1", "member-1", "member-1"])
        XCTAssertEqual(m.summary, .loaded(HomeModel.Summary(
            deposits: Cents(value: 300), withdrawals: Cents(value: 0), interest: Cents(value: 5))))
    }

    func test_summary_historyFails_showsErrorNotZero() async {
        let (m, reads, _) = make()
        reads.enqueueRowsPage(.success((rows: [row("a", .deposit, 100, .credit)], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.failure(BankError.offline))
        m.start()
        reads.recentRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        XCTAssertEqual(m.summary, .failed(.offline))   // never the partial total of the first page
    }

    func test_pendingAmount_isHeld() {
        let (m, reads, _) = make()
        m.start()
        XCTAssertNil(m.pendingAmount)
        reads.accountListeners.push(.loaded(account(held: 2_000)))
        XCTAssertEqual(m.pendingAmount, Cents(value: 2_000))
        reads.accountListeners.push(.loaded(account(held: 0)))
        XCTAssertEqual(m.pendingAmount, Cents(value: 0))
    }

    func test_summary_recomputesWhenNewestRowChanges() async {
        let (m, reads, _) = make()
        reads.rowsPageResult = .success((rows: [row("a", .deposit, 100, .credit)], next: nil))
        m.start()
        reads.recentRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        XCTAssertEqual(reads.rowsPageCalls.count, 1)
        // same newest row: no reload
        reads.recentRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        XCTAssertEqual(reads.rowsPageCalls.count, 1)
        // a new entry
        reads.rowsPageResult = .success((rows: [row("b", .deposit, 50, .credit), row("a", .deposit, 100, .credit)], next: nil))
        reads.recentRowsListeners.push(.loaded([row("b", .deposit, 50, .credit), row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        XCTAssertEqual(reads.rowsPageCalls.count, 2)
        guard case .loaded(let s) = m.summary else { return XCTFail("\(m.summary)") }
        XCTAssertEqual(s.deposits, Cents(value: 150))
    }

    // MARK: recent

    func test_recent_isPassedThrough() {
        let (m, reads, _) = make()
        m.start()
        XCTAssertEqual(m.recent, .loading)
        reads.recentRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        XCTAssertEqual(m.recent, .loaded([row("a", .deposit, 100, .credit)]))
        reads.recentRowsListeners.push(.failed(.offline))
        XCTAssertEqual(m.recent, .failed(.offline))
    }

    // MARK: review round 1 (new behaviour; written against the previous code first)

    func test_historyLoad_startsAfterFirstRecentSnapshot() async {
        let (m, reads, _) = make()
        reads.rowsPageResult = .success((rows: [row("a", .deposit, 100, .credit)], next: nil))
        m.start()
        reads.accountListeners.push(.loaded(account()))
        await m.waitForHistory()
        XCTAssertEqual(reads.rowsPageCalls.count, 0, "no ledger read before the first recentRows snapshot")
        reads.recentRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        XCTAssertEqual(reads.rowsPageCalls.count, 1)
    }

    func test_recentFailsBeforeAnyLoad_summaryFailed_thenRecovers() async {
        let (m, reads, _) = make()
        reads.rowsPageResult = .success((rows: [row("a", .deposit, 100, .credit)], next: nil))
        m.start()
        reads.recentRowsListeners.push(.failed(.offline))
        await m.waitForHistory()
        XCTAssertEqual(m.summary, .failed(.offline))
        XCTAssertEqual(reads.rowsPageCalls.count, 0)
        reads.recentRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        guard case .loaded(let s) = m.summary else { return XCTFail("\(m.summary)") }
        XCTAssertEqual(s.deposits, Cents(value: 100))
    }

    func test_summary_doesNotDependOnTheAccount() async {
        let (m, reads, _) = make()
        reads.rowsPageResult = .success((rows: [row("a", .deposit, 100, .credit)], next: nil))
        m.start()
        reads.recentRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        guard case .loaded(let s) = m.summary else { return XCTFail("account still loading, history done: \(m.summary)") }
        XCTAssertEqual(s.deposits, Cents(value: 100))
        reads.accountListeners.push(.failed(.offline))
        guard case .loaded = m.summary else { return XCTFail("account failed: \(m.summary)") }
        XCTAssertNil(m.pendingAmount)
    }

    func test_historyFails_pendingStillShowsHeld() async {
        let (m, reads, _) = make()
        reads.rowsPageResult = .failure(BankError.offline)
        m.start()
        reads.accountListeners.push(.loaded(account(held: 2_000)))
        reads.recentRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        XCTAssertEqual(m.summary, .failed(.offline))
        XCTAssertEqual(m.pendingAmount, Cents(value: 2_000))
    }

    func test_summary_skippedRows_showsErrorNotPartialTotals() async {
        let (m, reads, _) = make()
        reads.enqueueRowsPage(.success((rows: [row("a", .deposit, 100, .credit)], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("b", .deposit, 200, .credit)], next: nil)), skipped: 1)
        m.start()
        reads.accountListeners.push(.loaded(account()))
        reads.recentRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        guard case .failed(let e) = m.summary else { return XCTFail("\(m.summary)") }
        XCTAssertTrue(e.isRetryable)
        XCTAssertEqual(e.message, "Some history could not be read.")
    }

    // MARK: mutation-pinned safeguards

    func test_summary_staleLoadAfterStopIsDropped_withTheLoadStillInFlight() async {
        let (m, reads, _) = make()
        reads.rowsPageResult = .success((rows: [row("a", .deposit, 100, .credit)], next: nil))
        let gate = reads.holdNextRowsPage()
        m.start()
        reads.recentRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await gate.waitUntilEntered()
        m.stop()
        gate.release()
        await m.waitForHistory()
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(m.summary, .loading, "a load that finishes after stop() must publish nothing")
    }

    func test_summary_olderLoadFinishingLateDoesNotOverwriteNewer() async {
        let (m, reads, _) = make()
        reads.enqueueRowsPage(.success((rows: [row("old", .deposit, 100, .credit)], next: nil)))
        reads.enqueueRowsPage(.success((rows: [row("new", .deposit, 700, .credit)], next: nil)))
        let oldGate = reads.holdNextRowsPage()
        m.start()
        reads.recentRowsListeners.push(.loaded([row("x", .deposit, 100, .credit)]))
        await oldGate.waitUntilEntered()
        reads.recentRowsListeners.push(.loaded([row("y", .deposit, 700, .credit)]))   // a newer entry: second load
        await m.waitForHistory()
        oldGate.release()
        for _ in 0..<100 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        guard case .loaded(let s) = m.summary else { return XCTFail("\(m.summary)") }
        XCTAssertEqual(s.deposits, Cents(value: 700))
    }

    func test_retry_clearsOldTotalsUntilTheNewLoadFinishes() async {
        let (m, reads, _) = make()
        reads.rowsPageResult = .success((rows: [row("a", .deposit, 100, .credit)], next: nil))
        m.start()
        reads.recentRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        guard case .loaded = m.summary else { return XCTFail("\(m.summary)") }
        m.retry()
        XCTAssertEqual(m.summary, .loading)
    }

    func test_cancelAfterRefusal_usesANewKey() async {
        let (m, _, calls) = make()
        m.start()
        calls.enqueueError(.cancelWithdrawalRequest, BankError.refused("No."))
        await m.cancel(request())
        await m.cancel(request())
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 2)
        XCTAssertNotEqual(keys[0], keys[1])
    }

    func test_cancelAfterSuccess_usesANewKey() async {
        let (m, _, calls) = make()
        m.start()
        await m.cancel(request())
        await m.cancel(request())
        let keys = calls.calls.compactMap { $0.key }
        XCTAssertEqual(keys.count, 2)
        XCTAssertNotEqual(keys[0], keys[1])
    }

    func test_nextCancel_clearsThePreviousError() async {
        let (m, _, calls) = make()
        m.start()
        calls.enqueueError(.cancelWithdrawalRequest, BankError.refused("No."))
        await m.cancel(request())
        XCTAssertNotNil(m.actionError)
        await m.cancel(request())
        XCTAssertNil(m.actionError)
        XCTAssertNil(m.actionErrorRequestId)
    }

    func test_summary_countsDepositsOnlyAsCreditsAndWithdrawalsOnlyAsDebits() async {
        let (m, reads, _) = make()
        reads.rowsPageResult = .success((rows: [
            row("d-ok", .deposit, 1_000, .credit),
            row("d-wrong-way", .deposit, 300, .debit),
            row("w-ok", .withdrawal, 200, .debit),
            row("w-wrong-way", .withdrawal, 50, .credit),
            row("i-wrong-way", .interest, 9, .debit),
        ], next: nil))
        m.start()
        reads.recentRowsListeners.push(.loaded([row("d-ok", .deposit, 1_000, .credit)]))
        await m.waitForHistory()
        guard case .loaded(let s) = m.summary else { return XCTFail("\(m.summary)") }
        XCTAssertEqual(s.deposits, Cents(value: 1_000))
        XCTAssertEqual(s.withdrawals, Cents(value: 200))
        XCTAssertEqual(s.interest, Cents(value: 0))
    }

    func test_makeRequestWithdrawalModel_seedsAvailableFromTheAccount_andOnlyWhenAllowed() {
        let (m, reads, _) = make()
        m.start()
        XCTAssertNil(m.makeRequestWithdrawalModel())
        reads.accountListeners.push(.loaded(account(balance: 100_000, held: 2_000)))
        XCTAssertEqual(m.makeRequestWithdrawalModel()?.available, Cents(value: 98_000))
        reads.accountListeners.push(.loaded(account(balance: 2_000, held: 2_000)))
        XCTAssertNil(m.makeRequestWithdrawalModel())
    }

    func test_canRequestWithdrawal_onlyForOwnerWithMoneyAvailable() {
        let (m, reads, _) = make()
        m.start()
        XCTAssertFalse(m.canRequestWithdrawal)                                    // not loaded
        reads.accountListeners.push(.loaded(account(balance: 100_000, held: 2_000)))
        XCTAssertTrue(m.canRequestWithdrawal)
        reads.accountListeners.push(.loaded(account(balance: 2_000, held: 2_000)))   // available 0
        XCTAssertFalse(m.canRequestWithdrawal)
        reads.accountListeners.push(.loaded(account(balance: 0, held: 0)))
        XCTAssertFalse(m.canRequestWithdrawal)
        reads.accountListeners.push(.loaded(account(balance: 1_000, held: 2_000)))   // below zero
        XCTAssertFalse(m.canRequestWithdrawal)
        let (mgr, mreads, _) = make(pat, uid: "member-1")
        mgr.start()
        mreads.accountListeners.push(.loaded(account()))
        XCTAssertFalse(mgr.canRequestWithdrawal)                                  // a banker viewing a customer
    }

    // MARK: a recent row's details

    func test_detail_forARecentRow_hasItsTitleAmountAndDescription() {
        let (m, reads, _) = make()
        m.start()
        let sweets = row("w1", .withdrawal, 1_250, .debit)
        reads.recentRowsListeners.push(.loaded([sweets]))
        let d = m.detail(for: sweets)
        XCTAssertEqual(d.title, "Withdrawal")
        XCTAssertEqual(d.amountText, "-$12.50")
        XCTAssertEqual(d.descriptionText, "w1")
    }

    func test_detail_forAReversal_namesTheOriginalWhenItIsAmongTheRecentRows() {
        let (m, reads, _) = make()
        m.start()
        let original = row("w1", .withdrawal, 1_200, .debit, reversedBy: "rev1")
        let reversal = row("rev1", .reversal, 1_200, .credit, reverses: "w1")
        reads.recentRowsListeners.push(.loaded([reversal, original]))
        XCTAssertEqual(m.detail(for: reversal), TransactionsModel.entryDetail(for: reversal, among: [reversal, original]))
        XCTAssertEqual(m.detail(for: reversal).descriptionText, "Reversal of w1")
    }

    func test_detail_forAReversal_fallsBackWhenItIsNot() {
        let (m, reads, _) = make()
        m.start()
        let reversal = row("rev1", .reversal, 1_200, .credit, reverses: "older")
        reads.recentRowsListeners.push(.loaded([reversal]))
        XCTAssertEqual(m.detail(for: reversal), TransactionsModel.entryDetail(for: reversal, among: [reversal]))
        XCTAssertEqual(m.detail(for: reversal).descriptionText, "Reversal of an earlier entry")
    }

    func test_detail_whileRecentIsNotLoaded_stillAnswers() {
        let (m, _, _) = make()
        let r = row("d1", .deposit, 500, .credit)
        XCTAssertEqual(m.detail(for: r), TransactionsModel.entryDetail(for: r, among: []))
        XCTAssertEqual(m.detail(for: r).descriptionText, "d1")
    }

    // MARK: "Reverse" in the details

    func test_canReverse_isTrueForAManagerAndAReversibleRow() {
        let (m, _, _) = make(pat, uid: "member-1")
        XCTAssertTrue(m.canReverse(row("d1", .deposit, 500, .credit)))
    }

    func test_canReverse_isFalseForAMember() {
        let (m, _, _) = make()
        XCTAssertFalse(m.canReverse(row("d1", .deposit, 500, .credit)))
    }

    func test_canReverse_isFalseForARowThatCannotBeReversed() {
        let (m, _, _) = make(pat, uid: "member-1")
        XCTAssertFalse(m.canReverse(row("rev1", .reversal, 500, .credit, reverses: "d0")), "a reversal")
        XCTAssertFalse(m.canReverse(row("d1", .deposit, 500, .credit, reversedBy: "rev1")), "a reversed row")
    }
}

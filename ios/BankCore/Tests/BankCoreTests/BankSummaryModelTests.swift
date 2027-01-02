import XCTest
@testable import BankCore

@MainActor
final class BankSummaryModelTests: XCTestCase {
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
    private let house = "manager-1"
    /// 2026-12-15 14:00 in Chicago (20:00 UTC).
    private let midDecember = Date(timeIntervalSince1970: 1_797_364_800)

    private func iso(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    private func account(_ id: String, _ name: String, _ balance: Int) -> Account {
        Account(id: id, displayName: name, email: "\(id)@example.com", balance: Cents(value: balance), held: Cents(value: 0))
    }
    private func settings(house: String = "manager-1") -> BankSettings {
        BankSettings(houseAccountUid: house, managerUids: [house], pendingRateChangeId: nil, latestBenchmarkPercent: nil, latestBenchmarkDate: nil)
    }
    private func row(_ id: String, _ type: EntryType, _ cents: Int, _ direction: Direction, uid: String = "member-1",
                     at: Date? = nil, reversedBy: String? = nil, reverses: String? = nil) -> LedgerRow {
        LedgerRow(id: id, userId: uid, amount: Cents(value: cents), direction: direction, type: type, rawType: type.rawValue,
                  description: id, timestamp: at ?? midDecember, businessDate: "2026-12-15", transferId: "t-\(id)", balanceAfter: nil,
                  requestId: nil, reverses: reverses, reversedBy: reversedBy)
    }
    private func request(_ id: String, _ cents: Int) -> WithdrawalRequest {
        WithdrawalRequest(id: id, userId: "member-1", amount: Cents(value: cents), description: "Gift", status: .pending,
                          createdAt: midDecember, reason: nil, transferId: nil, reversedByTransferId: nil)
    }
    private func rateChange(_ id: String) -> RateChange {
        RateChange(id: id, status: .pending, currentPercent: 2, proposedPercent: Decimal(string: "2.25")!, benchmarkPercent: 4,
                   premiumPercent: -2, createdAt: midDecember)
    }

    private var clock: Date!
    private func make(_ identity: Identity? = nil, now: Date? = nil, pageSize: Int = 100) -> (BankSummaryModel, FakeBankReading) {
        let reads = FakeBankReading()
        clock = now ?? midDecember
        let m = BankSummaryModel(identity: identity ?? pat, reads: reads, now: { [unowned self] in self.clock }, pageSize: pageSize)
        return (m, reads)
    }
    /// Starts, delivers the house uid and a first recent snapshot (what a load waits for), and waits for the ledger.
    private func settle(_ m: BankSummaryModel, _ reads: FakeBankReading, recent: [LedgerRow] = []) async {
        m.start()
        reads.settingsListeners.push(.loaded(settings()))
        reads.recentAllRowsListeners.push(.loaded(recent))
        await m.waitForHistory()
    }
    private func loadedTotals(_ m: BankSummaryModel, file: StaticString = #filePath, line: UInt = #line) -> BankSummaryModel.Totals? {
        guard case .loaded(let t) = m.totals else { XCTFail("\(m.totals)", file: file, line: line); return nil }
        return t
    }

    func test_heldForCustomers_excludesHouse() {
        let (m, reads) = make()
        m.start()
        reads.settingsListeners.push(.loaded(settings()))
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", 76_500), account("member-2", "Sam", 95_013), account("manager-1", "Pat", 311_061)]))
        guard case .loaded(let held) = m.held else { return XCTFail("\(m.held)") }
        XCTAssertEqual(held.total, Cents(value: 171_513))
        XCTAssertEqual(held.customers, 2)
    }

    func test_totals_excludeHouseRows() async {
        let (m, reads) = make()
        reads.allRowsPageResult = .success((rows: [
            row("w1", .withdrawal, 1_000, .debit, uid: "member-1"),
            row("w1h", .deposit, 1_000, .credit, uid: "manager-1"),      // the house's mirror leg, as the server posts it: a deposit
            row("i1", .interest, 500, .credit, uid: "manager-1"),        // interest paid to the house
            row("i2", .interest, 143, .credit, uid: "member-2"),
        ], next: nil))
        await settle(m, reads)
        guard let t = loadedTotals(m) else { return }
        XCTAssertEqual(t.allTime.withdrawals, Cents(value: 1_000))
        XCTAssertEqual(t.allTime.deposits, Cents(value: 0))
        XCTAssertEqual(t.allTime.interest, Cents(value: 143))
    }

    func test_totals_skipReversedAndReversalRows() async {
        let (m, reads) = make()
        reads.allRowsPageResult = .success((rows: [
            row("d1", .deposit, 80_000, .credit),
            row("d3", .deposit, 5_000, .credit, reversedBy: "rev-1"),
            row("rev-1", .reversal, 5_000, .debit, reverses: "d3"),
            row("i2", .interest, 700, .credit, reversedBy: "rev-2"),
            row("rev-2", .reversal, 700, .debit, reverses: "i2"),
            row("w2", .withdrawal, 3_000, .debit, reversedBy: "rev-3"),
            row("rev-3", .reversal, 3_000, .credit, reverses: "w2"),
            row("w1", .withdrawal, 1_500, .debit),
        ], next: nil))
        await settle(m, reads)
        guard let t = loadedTotals(m) else { return }
        XCTAssertEqual(t.allTime.deposits, Cents(value: 80_000))
        XCTAssertEqual(t.allTime.withdrawals, Cents(value: 1_500))
        XCTAssertEqual(t.allTime.interest, Cents(value: 0))
        XCTAssertEqual(t.allTime.fees, Cents(value: 0))
    }

    func test_thisMonth_usesChicagoMonth() async {
        // 2027-01-01T05:30Z is 11:30 pm on Dec 31 in Chicago: this month is December.
        let (m, reads) = make(now: iso("2027-01-01T05:30:00Z"))
        reads.allRowsPageResult = .success((rows: [
            row("a", .deposit, 100, .credit, at: iso("2027-01-01T05:10:00Z")),    // Dec 31 in Chicago: counts
            row("b", .deposit, 10, .credit, at: iso("2026-12-01T05:59:00Z")),     // Nov 30 in Chicago: does not
            row("c", .interest, 7, .credit, at: iso("2026-12-01T06:00:00Z")),     // Dec 1 00:00 in Chicago: counts
        ], next: nil))
        await settle(m, reads)
        guard let t = loadedTotals(m) else { return }
        XCTAssertEqual(t.month.deposits, Cents(value: 100))
        XCTAssertEqual(t.month.interest, Cents(value: 7))
        XCTAssertEqual(t.allTime.deposits, Cents(value: 110))
    }

    func test_fees_shownOnlyWhenPresent() async {
        let (m, reads) = make()
        reads.allRowsPageResult = .success((rows: [row("d", .deposit, 100, .credit)], next: nil))
        await settle(m, reads)
        XCTAssertFalse(m.showsFees)
        reads.allRowsPageResult = .success((rows: [
            row("f1", .serviceCharge, 300, .debit), row("f2", .bankfee, 50, .debit), row("d", .deposit, 100, .credit),
        ], next: nil))
        reads.recentAllRowsListeners.push(.loaded([row("f1", .serviceCharge, 300, .debit)]))
        await m.waitForHistory()
        XCTAssertTrue(m.showsFees)
        XCTAssertEqual(loadedTotals(m)?.allTime.fees, Cents(value: 350))
        XCTAssertEqual(loadedTotals(m)?.month.fees, Cents(value: 350))
    }

    func test_pagesUntilEnd() async {
        let (m, reads) = make(pageSize: 2)
        reads.enqueueAllRowsPage(.success((rows: [row("a", .deposit, 100, .credit), row("b", .deposit, 200, .credit)], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueAllRowsPage(.success((rows: [row("c", .interest, 5, .credit), row("d", .withdrawal, 9, .debit)], next: FakeBankReading.fakeCursor(2))))
        reads.enqueueAllRowsPage(.success((rows: [row("e", .deposit, 1, .credit)], next: nil)))
        await settle(m, reads)
        XCTAssertEqual(reads.allRowsPageCalls.map(\.after), [nil, 1, 2])
        XCTAssertEqual(reads.allRowsPageCalls.map(\.limit), [2, 2, 2])
        guard let t = loadedTotals(m) else { return }
        XCTAssertEqual(t.allTime.deposits, Cents(value: 301))
        XCTAssertEqual(t.allTime.interest, Cents(value: 5))
        XCTAssertEqual(t.allTime.withdrawals, Cents(value: 9))
    }

    func test_onePageFails_summaryFails() async {
        let (m, reads) = make(pageSize: 2)
        reads.enqueueAllRowsPage(.success((rows: [row("a", .deposit, 100, .credit)], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueAllRowsPage(.failure(BankError.offline))
        await settle(m, reads)
        XCTAssertEqual(m.totals, .failed(.offline), "never the partial sum of the first page")
        // Retry reloads from the loading state.
        reads.enqueueAllRowsPage(.success((rows: [row("a", .deposit, 100, .credit)], next: nil)))
        m.retry()
        XCTAssertEqual(m.totals, .loading)
        reads.settingsListeners.push(.loaded(settings()))
        reads.recentAllRowsListeners.push(.loaded([]))
        await m.waitForHistory()
        XCTAssertEqual(loadedTotals(m)?.allTime.deposits, Cents(value: 100))
    }

    func test_skippedRow_summaryFails() async {
        let (m, reads) = make(pageSize: 2)
        reads.enqueueAllRowsPage(.success((rows: [row("a", .deposit, 100, .credit)], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueAllRowsPage(.success((rows: [row("b", .deposit, 200, .credit)], next: nil)), skipped: 1)
        await settle(m, reads)
        guard case .failed(let e) = m.totals else { return XCTFail("\(m.totals)") }
        XCTAssertTrue(e.isRetryable)
        XCTAssertEqual(e.message, "Some history could not be read.")
        reads.enqueueAllRowsPage(.success((rows: [row("a", .deposit, 100, .credit), row("b", .deposit, 200, .credit)], next: nil)))
        m.retry()
        reads.settingsListeners.push(.loaded(settings()))
        reads.recentAllRowsListeners.push(.loaded([]))
        await m.waitForHistory()
        XCTAssertEqual(loadedTotals(m)?.allTime.deposits, Cents(value: 300))
    }

    func test_waiting_countsAndSum() {
        let (m, reads) = make()
        m.start()
        XCTAssertEqual(m.waiting.isLoadingState, true)
        reads.pendingRequestsListeners.push(.loaded([request("a", 1_000), request("b", 2_500)]))
        XCTAssertEqual(m.waiting.isLoadingState, true, "both lists are needed")
        reads.pendingRateChangesListeners.push(.loaded([rateChange("rc-1")]))
        guard case .loaded(let w) = m.waiting else { return XCTFail("\(m.waiting)") }
        XCTAssertEqual(w.requests, 2)
        XCTAssertEqual(w.requestsTotal, Cents(value: 3_500))
        XCTAssertEqual(w.rateProposals, 1)
    }

    func test_recent_fiveNewestCustomerRows_withNames() {
        let (m, reads) = make()
        m.start()
        reads.settingsListeners.push(.loaded(settings()))
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", 100), account("member-2", " Sam ", 100)]))
        reads.recentAllRowsListeners.push(.loaded([
            row("h1", .deposit, 1_000, .credit, uid: "manager-1"),        // the newest, but the house's
            row("r1", .withdrawal, 1_000, .debit, uid: "member-1"),
            row("r2", .interest, 143, .credit, uid: "member-2"),
            row("r3", .deposit, 1, .credit, uid: "member-1"),
            row("r4", .deposit, 2, .credit, uid: "member-1"),
            row("r5", .deposit, 3, .credit, uid: "member-2"),
            row("r6", .deposit, 4, .credit, uid: "member-9"),
            row("h2", .deposit, 4, .credit, uid: "manager-1"),
        ]))
        guard case .loaded(let items) = m.recent else { return XCTFail("\(m.recent)") }
        XCTAssertEqual(items.map(\.row.id), ["r1", "r2", "r3", "r4", "r5"])
        XCTAssertEqual(items.map(\.name), ["Robin", "Sam", "Robin", "Robin", "Sam"])
        reads.recentAllRowsListeners.push(.loaded([row("r6", .deposit, 4, .credit, uid: "member-9")]))
        guard case .loaded(let one) = m.recent else { return XCTFail("\(m.recent)") }
        XCTAssertEqual(one.map(\.name), [BankSummaryModel.unknownName], "an account that is not loaded does not hold the row back")
    }

    func test_houseUidUnknown_staysLoading() async {
        let (m, reads) = make()
        reads.allRowsPageResult = .success((rows: [row("a", .deposit, 100, .credit)], next: nil))
        m.start()
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", 100)]))
        reads.recentAllRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        XCTAssertEqual(m.totals, .loading)
        XCTAssertEqual(m.held.isLoadingState, true)
        XCTAssertEqual(m.recent.isLoadingState, true)
        XCTAssertEqual(reads.allRowsPageCalls.count, 0, "nothing is totalled before the settings say which account is the house")
        reads.settingsListeners.push(.loaded(settings()))
        await m.waitForHistory()
        XCTAssertEqual(reads.allRowsPageCalls.count, 1)
        XCTAssertEqual(loadedTotals(m)?.allTime.deposits, Cents(value: 100))
    }

    func test_newRowArrives_totalsRefresh() async {
        let (m, reads) = make()
        reads.allRowsPageResult = .success((rows: [row("a", .deposit, 100, .credit)], next: nil))
        await settle(m, reads, recent: [row("a", .deposit, 100, .credit)])
        XCTAssertEqual(reads.allRowsPageCalls.count, 1)
        reads.recentAllRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))   // same newest row
        await m.waitForHistory()
        XCTAssertEqual(reads.allRowsPageCalls.count, 1)
        reads.allRowsPageResult = .success((rows: [row("b", .deposit, 50, .credit), row("a", .deposit, 100, .credit)], next: nil))
        reads.recentAllRowsListeners.push(.loaded([row("b", .deposit, 50, .credit), row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        XCTAssertEqual(reads.allRowsPageCalls.count, 2)
        XCTAssertEqual(loadedTotals(m)?.allTime.deposits, Cents(value: 150))
    }

    // MARK: lifecycle

    func test_member_doesNotStart() {
        let (m, reads) = make(robin)
        m.start()
        XCTAssertEqual(reads.accountsListeners.startedCount, 0)
        XCTAssertEqual(reads.recentAllRowsListeners.startedCount, 0)
        XCTAssertEqual(reads.settingsListeners.startedCount, 0)
    }

    func testFirstListenerAsksForOneMoreThanItShows() {
        let (m, reads) = make()
        m.start()
        XCTAssertEqual(reads.recentAllRowsListeners.arguments, ["6"])
    }

    private func customerRows(_ count: Int, newest: Int = 0) -> [LedgerRow] {
        (0..<count).map { row("c\($0 + newest)", .deposit, 1, .credit) }
    }
    private func shownIds(_ m: BankSummaryModel) -> [String] {
        guard case .loaded(let items) = m.recent else { return [] }
        return items.map(\.row.id)
    }
    /// A model with the first listener delivered: six customer rows, so "Show more" is on offer.
    private func expandable() async -> (BankSummaryModel, FakeBankReading) {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([]))
        await settle(m, reads, recent: customerRows(6))
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", 1)]))
        return (m, reads)
    }

    func testShowMoreIsOfferedOnlyWhenThereIsMore() {
        let (m, reads) = make()
        m.start()
        reads.settingsListeners.push(.loaded(settings()))
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", 1)]))
        reads.recentAllRowsListeners.push(.loaded(customerRows(5) + (0..<3).map { row("h\($0)", .deposit, 1, .credit, uid: "manager-1") }))
        XCTAssertEqual(m.canShowMoreRecent, false)
        XCTAssertEqual(shownIds(m).count, 5)
        reads.recentAllRowsListeners.push(.loaded(customerRows(6)))
        XCTAssertEqual(m.canShowMoreRecent, true)
        XCTAssertEqual(shownIds(m).count, 5)
    }

    func testShowMoreAddsTenAndKeepsTheRowsMeanwhile() async {
        let (m, reads) = await expandable()
        m.showMoreRecent()
        XCTAssertEqual(reads.recentAllRowsListeners.arguments, ["6", "16"])
        XCTAssertEqual(shownIds(m).count, 5)
        XCTAssertTrue(m.isLoadingMoreRecent)
        reads.recentAllRowsListeners.pushToStarted(1, .loading)
        XCTAssertEqual(shownIds(m).count, 5, "a loading value from the larger listener does not blank the rows")
        XCTAssertTrue(m.isLoadingMoreRecent)
        reads.recentAllRowsListeners.pushToStarted(1, .loaded(customerRows(20)))
        XCTAssertEqual(shownIds(m).count, 15)
        XCTAssertFalse(m.isLoadingMoreRecent)
        XCTAssertTrue(m.canShowMoreRecent)
        XCTAssertEqual(reads.recentAllRowsListeners.activeCount, 1)
        reads.recentAllRowsListeners.pushToStarted(0, .loaded(customerRows(6, newest: 100)))
        XCTAssertEqual(shownIds(m).count, 15, "an answer from the replaced listener is ignored")
    }

    func testSecondTapWhileLoadingDoesNothing() async {
        let (m, reads) = await expandable()
        m.showMoreRecent()
        m.showMoreRecent()
        XCTAssertEqual(reads.recentAllRowsListeners.arguments, ["6", "16"])
    }

    func testAFailedShowMoreKeepsTheRows() async {
        let (m, reads) = await expandable()
        m.showMoreRecent()
        reads.recentAllRowsListeners.pushToStarted(1, .failed(.offline))
        XCTAssertEqual(shownIds(m).count, 5)
        XCTAssertTrue(m.canShowMoreRecent)
        XCTAssertFalse(m.isLoadingMoreRecent)
        XCTAssertEqual(reads.recentAllRowsListeners.activeCount, 1)
        reads.recentAllRowsListeners.pushToStarted(0, .loaded(customerRows(6, newest: 100)))
        XCTAssertEqual(shownIds(m).first, "c100", "the first listener still updates the rows")
        m.showMoreRecent()
        XCTAssertEqual(reads.recentAllRowsListeners.arguments, ["6", "16", "16"], "it can be tried again")
    }

    func testANewEntryKeepsTheListExpanded() async {
        let (m, reads) = await expandable()
        m.showMoreRecent()
        reads.recentAllRowsListeners.pushToStarted(1, .loaded(customerRows(20)))
        reads.recentAllRowsListeners.pushToStarted(1, .loaded(customerRows(20, newest: 50)))
        XCTAssertEqual(shownIds(m).count, 15)
        XCTAssertEqual(shownIds(m).first, "c50")
    }

    func testShowMoreDoesNotReadTheLedgerAgain() async {
        let (m, reads) = await expandable()
        let before = reads.allRowsPageCalls.count
        m.showMoreRecent()
        reads.recentAllRowsListeners.pushToStarted(1, .loaded(customerRows(20)))
        await m.waitForHistory()
        XCTAssertEqual(reads.allRowsPageCalls.count, before)
    }

    func testStopEndsBothListeners() async {
        let (m, reads) = await expandable()
        m.showMoreRecent()
        m.stop()
        XCTAssertEqual(reads.recentAllRowsListeners.activeCount, 0)
        reads.recentAllRowsListeners.pushToStarted(1, .loaded(customerRows(20)))
        XCTAssertFalse(m.isLoadingMoreRecent)
    }

    func testAnAnswerInsideTheStartCallLeavesOneActiveListenerAndNoneAfterStop() async {
        let (m, reads) = await expandable()
        reads.recentAllRowsListeners.remember(.loaded(customerRows(20)))
        reads.replayRecentAllRows = true
        m.showMoreRecent()
        XCTAssertEqual(shownIds(m).count, 15)
        XCTAssertFalse(m.isLoadingMoreRecent)
        XCTAssertEqual(reads.recentAllRowsListeners.activeCount, 1, "the first listener is stopped, the new one kept")
        reads.replayRecentAllRows = false
        m.showMoreRecent()
        reads.recentAllRowsListeners.pushToStarted(2, .loaded(customerRows(30)))
        XCTAssertEqual(shownIds(m).count, 25)
        XCTAssertEqual(reads.recentAllRowsListeners.activeCount, 1, "the listener that answered inside start is the one that gets replaced")
        m.stop()
        XCTAssertEqual(reads.recentAllRowsListeners.activeCount, 0)
    }

    func testAFailureInsideTheStartCallLeavesOnlyTheFirstListener() async {
        let (m, reads) = await expandable()
        reads.recentAllRowsListeners.remember(.failed(.offline))
        reads.replayRecentAllRows = true
        m.showMoreRecent()
        XCTAssertEqual(shownIds(m).count, 5)
        XCTAssertFalse(m.isLoadingMoreRecent)
        XCTAssertEqual(reads.recentAllRowsListeners.activeCount, 1)
        m.stop()
        XCTAssertEqual(reads.recentAllRowsListeners.activeCount, 0)
    }

    func testAFailedShowMoreIsReportedAsRecent() async {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        clock = midDecember
        let m = BankSummaryModel(identity: pat, reads: reads, now: { [unowned self] in self.clock }, reporter: rec)
        reads.accountsListeners.push(.loaded([]))
        await settle(m, reads, recent: customerRows(6))
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", 1)]))
        m.showMoreRecent()
        let fault = BankError.retryable(code: "internal", message: "Something went wrong.")
        reads.recentAllRowsListeners.pushToStarted(1, .failed(fault))
        XCTAssertEqual(rec.reports.map { "\($0.context.screen)/\($0.context.action ?? "-")" }, ["bank-summary/recent"])
    }

    func testAFailedShowMoreSaysSoUntilTheNextTryOrSuccess() async {
        let (m, reads) = await expandable()
        XCTAssertNil(m.moreRecentError)
        m.showMoreRecent()
        reads.recentAllRowsListeners.pushToStarted(1, .failed(.offline))
        XCTAssertEqual(m.moreRecentError, .offline)
        m.showMoreRecent()
        XCTAssertNil(m.moreRecentError, "a new try clears it")
        reads.recentAllRowsListeners.pushToStarted(2, .failed(.offline))
        XCTAssertEqual(m.moreRecentError, .offline)
        m.showMoreRecent()
        reads.recentAllRowsListeners.pushToStarted(3, .loaded(customerRows(20)))
        XCTAssertNil(m.moreRecentError, "success clears it")
        m.showMoreRecent()
        reads.recentAllRowsListeners.pushToStarted(4, .failed(.offline))
        XCTAssertNotNil(m.moreRecentError)
        m.start()   // no-op while started; retry restarts
        m.retry()
        XCTAssertNil(m.moreRecentError, "a restart clears it")
    }

    func testRetryAfterExpandingBeginsAgainAtFive() async {
        let (m, reads) = await expandable()
        m.showMoreRecent()
        reads.recentAllRowsListeners.pushToStarted(1, .loaded(customerRows(20)))
        m.retry()
        XCTAssertEqual(reads.recentAllRowsListeners.arguments, ["6", "16", "6"])
        XCTAssertEqual(reads.recentAllRowsListeners.activeCount, 1)
        XCTAssertFalse(m.canShowMoreRecent)
        reads.settingsListeners.push(.loaded(settings()))
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", 1)]))
        reads.recentAllRowsListeners.pushToStarted(2, .loaded(customerRows(6)))
        XCTAssertEqual(shownIds(m).count, 5)
    }

    func test_stop_stopsEveryListener_andDropsALoadInFlight() async {
        let (m, reads) = make()
        reads.allRowsPageResult = .success((rows: [row("a", .deposit, 100, .credit)], next: nil))
        let gate = reads.holdNextAllRowsPage()
        m.start()
        reads.settingsListeners.push(.loaded(settings()))
        reads.recentAllRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await gate.waitUntilEntered()
        m.stop()
        for c in [reads.accountsListeners.activeCount, reads.settingsListeners.activeCount, reads.bankListeners.activeCount,
                  reads.pendingRequestsListeners.activeCount, reads.pendingRateChangesListeners.activeCount,
                  reads.recentAllRowsListeners.activeCount] { XCTAssertEqual(c, 0) }
        gate.release()
        await m.waitForHistory()
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(m.totals, .loading, "a load that finishes after stop() publishes nothing")
    }

    func test_startTwice_doesNotDoubleListen() {
        let (m, reads) = make()
        m.start(); m.start()
        XCTAssertEqual(reads.recentAllRowsListeners.activeCount, 1)
        XCTAssertEqual(reads.accountsListeners.activeCount, 1)
    }

    func test_rateText_comesFromTheBank() {
        let (m, reads) = make()
        m.start()
        XCTAssertNil(m.rateText)
        reads.bankListeners.push(.loaded(Bank(id: "bank-1", name: "Family", allowNewUsers: false, ratePercent: 2,
                                              premiumPercent: Decimal(string: "-2.14")!, benchmarkPercent: Decimal(string: "4.14")!)))
        XCTAssertEqual(m.rateText, "2.00% a year")
        XCTAssertEqual(m.headerRateText, "Rate 2.00%")
        reads.bankListeners.push(.failed(.offline))
        XCTAssertNil(m.rateText)
    }

    func test_recentFailsBeforeAnyLoad_totalsFail_thenRecover() async {
        let (m, reads) = make()
        reads.allRowsPageResult = .success((rows: [row("a", .deposit, 100, .credit)], next: nil))
        m.start()
        reads.settingsListeners.push(.loaded(settings()))
        reads.recentAllRowsListeners.push(.failed(.offline))
        XCTAssertEqual(m.totals, .failed(.offline))
        XCTAssertEqual(m.recent, .failed(.offline))
        reads.recentAllRowsListeners.push(.loaded([row("a", .deposit, 100, .credit)]))
        await m.waitForHistory()
        XCTAssertEqual(loadedTotals(m)?.allTime.deposits, Cents(value: 100))
    }

    // MARK: fix round 1

    func test_monthBoundary_sceneActiveRetotals_onlyWhenTheMonthChanged() async {
        let (m, reads) = make(now: iso("2027-01-01T05:30:00Z"))   // Dec 31, 11:30 pm in Chicago
        reads.allRowsPageResult = .success((rows: [row("a", .deposit, 100, .credit, at: iso("2026-12-31T20:00:00Z"))], next: nil))
        await settle(m, reads, recent: [row("a", .deposit, 100, .credit)])
        XCTAssertEqual(loadedTotals(m)?.month.deposits, Cents(value: 100))
        XCTAssertEqual(reads.allRowsPageCalls.count, 1)
        m.sceneBecameActive()
        await m.waitForHistory()
        XCTAssertEqual(reads.allRowsPageCalls.count, 1, "same month: nothing to do")
        clock = iso("2027-01-02T18:00:00Z")
        m.sceneBecameActive()
        await m.waitForHistory()
        XCTAssertEqual(reads.allRowsPageCalls.count, 2)
        XCTAssertEqual(loadedTotals(m)?.month.deposits, Cents(value: 0), "December's row is no longer this month")
        XCTAssertEqual(loadedTotals(m)?.allTime.deposits, Cents(value: 100))
        m.sceneBecameActive()
        await m.waitForHistory()
        XCTAssertEqual(reads.allRowsPageCalls.count, 2, "the new month is the one the last pass used")
    }

    func test_sceneActive_isANoOpWhileStoppedOrBeforeTheHouseIsKnown() async {
        let (m, reads) = make()
        m.sceneBecameActive()
        XCTAssertEqual(reads.allRowsPageCalls.count, 0)
        await settle(m, reads)
        m.stop()
        clock = iso("2027-03-02T18:00:00Z")
        m.sceneBecameActive()
        await m.waitForHistory()
        XCTAssertEqual(reads.allRowsPageCalls.count, 1)
    }

    func test_overlappingPasses_theOlderResultIsNeverPublished() async {
        let (m, reads) = make()
        reads.enqueueAllRowsPage(.success((rows: [row("old", .deposit, 100, .credit)], next: nil)))
        reads.enqueueAllRowsPage(.success((rows: [row("new", .deposit, 700, .credit)], next: nil)))
        let gate = reads.holdNextAllRowsPage()
        m.start()
        reads.settingsListeners.push(.loaded(settings()))
        reads.recentAllRowsListeners.push(.loaded([row("x", .deposit, 100, .credit)]))
        await gate.waitUntilEntered()
        reads.recentAllRowsListeners.push(.loaded([row("y", .deposit, 700, .credit)]))   // a newer row: second pass
        await m.waitForHistory()
        XCTAssertEqual(loadedTotals(m)?.allTime.deposits, Cents(value: 700))
        gate.release()
        for _ in 0..<100 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(loadedTotals(m)?.allTime.deposits, Cents(value: 700), "pass 1 finished late and published nothing")
    }

    func test_rowThatReverses_isLeftOutWhateverItsType() async {
        let (m, reads) = make()
        reads.allRowsPageResult = .success((rows: [
            row("d", .deposit, 100, .credit),
            row("odd-credit", .deposit, 9_000, .credit, reverses: "w9"),
            row("odd-debit", .withdrawal, 8_000, .debit, reverses: "d9"),
        ], next: nil))
        await settle(m, reads)
        XCTAssertEqual(loadedTotals(m)?.allTime.deposits, Cents(value: 100))
        XCTAssertEqual(loadedTotals(m)?.allTime.withdrawals, Cents(value: 0))
    }

    func test_recent_waitsForAccounts_unlessTheyFail() {
        let (m, reads) = make()
        m.start()
        reads.settingsListeners.push(.loaded(settings()))
        reads.recentAllRowsListeners.push(.loaded([row("r1", .deposit, 1, .credit)]))
        XCTAssertEqual(m.recent.isLoadingState, true, "no 'Unknown account' while the accounts are still loading")
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", 1)]))
        guard case .loaded(let items) = m.recent else { return XCTFail("\(m.recent)") }
        XCTAssertEqual(items.map(\.name), ["Robin"])
        reads.accountsListeners.push(.failed(.offline))
        guard case .loaded(let again) = m.recent else { return XCTFail("\(m.recent)") }
        XCTAssertEqual(again.map(\.name), [BankSummaryModel.unknownName])
    }

    func test_unknownType_isNotCounted_andPriorYearSameMonthIsNotThisMonth() async {
        let (m, reads) = make()   // December 2026
        let odd = LedgerRow(id: "odd", userId: "member-1", amount: Cents(value: 5_000), direction: .credit, type: nil, rawType: "mystery",
                            description: "odd", timestamp: midDecember, businessDate: "2026-12-15", transferId: "t-odd", balanceAfter: nil,
                            requestId: nil, reverses: nil, reversedBy: nil)
        reads.allRowsPageResult = .success((rows: [
            odd,
            row("last-year", .deposit, 300, .credit, at: iso("2025-12-15T20:00:00Z")),
            row("now", .deposit, 40, .credit),
        ], next: nil))
        await settle(m, reads)
        guard let t = loadedTotals(m) else { return }
        XCTAssertEqual(t.allTime, { var c = BankSummaryModel.Column(); c.deposits = Cents(value: 340); return c }())
        XCTAssertEqual(t.month.deposits, Cents(value: 40))
        XCTAssertFalse(m.showsFees)
    }
}

private extension Loadable {
    var isLoadingState: Bool { if case .loading = self { return true } else { return false } }
}

import XCTest
@testable import BankCore

@MainActor
final class TransactionsModelTests: XCTestCase {
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    private func row(_ id: String, _ type: EntryType? = .deposit, _ cents: Int = 100, _ direction: Direction = .credit,
                     date: String = "2026-12-01", text: String? = nil, rawType: String? = nil, balanceAfter: Int? = nil,
                     reverses: String? = nil, reversedBy: String? = nil, at: TimeInterval = 0, legacyComment: String? = nil) -> LedgerRow {
        LedgerRow(id: id, userId: "member-1", amount: Cents(value: cents), direction: direction, type: type,
                  rawType: rawType ?? type?.rawValue ?? "unknown", description: text ?? id,
                  timestamp: base.addingTimeInterval(at), businessDate: date, transferId: "t-\(id)",
                  balanceAfter: balanceAfter.map { Cents(value: $0) }, requestId: nil, reverses: reverses, reversedBy: reversedBy, legacyComment: legacyComment)
    }

    private func make() -> (TransactionsModel, FakeBankReading) {
        let reads = FakeBankReading()
        return (TransactionsModel(identity: robin, accountUid: "member-1", reads: reads), reads)
    }

    private func ids(_ m: TransactionsModel) -> [String] {
        guard case .loaded(let s) = m.sections else { return [] }
        return s.flatMap { $0.rows.map(\.id) }
    }

    private func started(_ reads: FakeBankReading, first: [LedgerRow], next: LedgerCursor? = nil) async -> TransactionsModel {
        reads.enqueueRowsPage(.success((rows: first, next: next)))
        let m = TransactionsModel(identity: robin, accountUid: "member-1", reads: reads)
        m.start()
        await m.waitForLoad()
        return m
    }

    func test_firstPage_isReadOnStart_withPageSize30_forTheGivenAccount() async {
        let reads = FakeBankReading()
        let m = TransactionsModel(identity: robin, accountUid: "member-9", reads: reads)
        XCTAssertEqual(m.sections, .loading)
        m.start()
        await m.waitForLoad()
        XCTAssertEqual(reads.rowsPageCalls.map(\.uid), ["member-9"])
        XCTAssertEqual(reads.rowsPageCalls.map(\.limit), [30])
        XCTAssertEqual(reads.rowsPageCalls.map(\.after), [nil])
    }

    func test_groupsByMonthNewestFirst() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [
            row("a", date: "2026-12-01"), row("b", date: "2026-11-28"), row("c", date: "2026-11-20"), row("d", date: "2026-10-31"),
        ], next: nil)))
        m.start()
        await m.waitForLoad()
        guard case .loaded(let s) = m.sections else { return XCTFail("\(m.sections)") }
        XCTAssertEqual(s.map(\.title), ["December 2026", "November 2026", "October 2026"])
        XCTAssertEqual(s.map { $0.rows.map(\.id) }, [["a"], ["b", "c"], ["d"]])
    }

    func test_backdatedRow_doesNotMoveItsMonthAboveANewerMonth_andKeepsServerOrderInsideAMonth() async {
        let (m, reads) = make()
        // The server orders by posting time: the newest entry is back-dated into November.
        reads.enqueueRowsPage(.success((rows: [
            row("n1", date: "2026-11-02", at: 30), row("d1", date: "2026-12-01", at: 20),
            row("n2", date: "2026-11-30", at: 10), row("d2", date: "2026-12-01", at: 10),
        ], next: nil)))
        m.start()
        await m.waitForLoad()
        guard case .loaded(let s) = m.sections else { return XCTFail("\(m.sections)") }
        XCTAssertEqual(s.map(\.title), ["December 2026", "November 2026"])
        XCTAssertEqual(s.map { $0.rows.map(\.id) }, [["d1", "d2"], ["n1", "n2"]], "rows keep the server's order, even n2 after n1 despite the later date")
    }

    func test_loadMore_appendsWithoutDuplicates() async {
        let (m, reads) = make()
        // Rows of one transfer share a timestamp, so the boundary row can come back on the next page.
        reads.enqueueRowsPage(.success((rows: [row("a", at: 5), row("b", at: 5)], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("b", at: 5), row("c", at: 5), row("d", at: 1)], next: nil)))
        m.start()
        await m.waitForLoad()
        XCTAssertTrue(m.hasMore)
        await m.loadMore()
        XCTAssertEqual(ids(m), ["a", "b", "c", "d"])
        XCTAssertEqual(reads.rowsPageCalls.map(\.after), [nil, 1])
        XCTAssertFalse(m.hasMore)
    }

    func test_hasMore_followsTheCursor_andLoadMoreWithoutOneReadsNothing() async {
        let (m, reads) = make()
        XCTAssertFalse(m.hasMore)
        reads.enqueueRowsPage(.success((rows: [row("a")], next: nil)))
        m.start()
        await m.waitForLoad()
        XCTAssertFalse(m.hasMore)
        await m.loadMore()
        XCTAssertEqual(reads.rowsPageCalls.count, 1)
    }

    func test_firstPageFails_showsError() async {
        let (m, reads) = make()
        reads.rowsPageResult = .failure(BankError.retryable(code: "unavailable", message: "Try later."))
        m.start()
        await m.waitForLoad()
        XCTAssertEqual(m.sections, .failed(.retryable(code: "unavailable", message: "Try later.")))
        XCTAssertFalse(m.hasMore)
        // Retry runs the first page again.
        reads.rowsPageResult = .success((rows: [row("a")], next: nil))
        m.retry()
        XCTAssertEqual(m.sections, .loading)
        await m.waitForLoad()
        XCTAssertEqual(ids(m), ["a"])
    }

    func test_firstPageOffline_isAnErrorNeverTheEmptyState() async {
        let (m, reads) = make()
        reads.rowsPageResult = .failure(BankError.offline)
        m.start()
        await m.waitForLoad()
        XCTAssertEqual(m.sections, .failed(.offline))
        XCTAssertFalse(m.isEmpty)
    }

    func test_aServerPageThatIsReallyEmpty_isTheEmptyState() async {
        let (m, reads) = make()
        reads.rowsPageResult = .success((rows: [], next: nil))
        m.start()
        await m.waitForLoad()
        XCTAssertEqual(m.sections, .loaded([]))
        XCTAssertTrue(m.isEmpty)
    }

    func test_laterPageFails_keepsRows_andShowsRetry() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a"), row("b")], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.failure(BankError.offline))
        reads.enqueueRowsPage(.success((rows: [row("c")], next: nil)))
        m.start()
        await m.waitForLoad()
        await m.loadMore()
        XCTAssertEqual(ids(m), ["a", "b"], "rows stay")
        XCTAssertEqual(m.loadMoreError, .offline)
        XCTAssertTrue(m.hasMore, "the retry row needs the cursor")
        XCTAssertFalse(m.isEmpty)
        await m.loadMore()        // the retry row
        XCTAssertEqual(ids(m), ["a", "b", "c"])
        XCTAssertNil(m.loadMoreError)
        XCTAssertEqual(reads.rowsPageCalls.map(\.after), [nil, 1, 1], "the retry asks for the same page")
    }

    func test_secondLoadMore_whileOneIsInFlight_doesNothing() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a")], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("b")], next: nil)))
        m.start()
        await m.waitForLoad()
        let gate = reads.holdNextRowsPage()
        let first = Task { await m.loadMore() }
        await gate.waitUntilEntered()
        XCTAssertTrue(m.isLoadingMore)
        await m.loadMore()                       // returns at once
        XCTAssertEqual(reads.rowsPageCalls.count, 2, "one read for the first page, one for loadMore; the second loadMore added none")
        gate.release()
        await first.value
        XCTAssertEqual(ids(m), ["a", "b"])
        XCTAssertFalse(m.isLoadingMore)
    }

    func test_loadMore_resultAfterStop_isDropped() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a")], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("b")], next: nil)))
        m.start()
        await m.waitForLoad()
        let gate = reads.holdNextRowsPage()
        let task = Task { await m.loadMore() }
        await gate.waitUntilEntered()
        m.stop()
        gate.release()
        await task.value
        XCTAssertEqual(ids(m), ["a"], "a page that arrives after stop() is dropped")
        XCTAssertFalse(m.isLoadingMore)
    }

    func test_firstPage_resultAfterStop_isDropped() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a")], next: nil)))
        let gate = reads.holdNextRowsPage()
        m.start()
        await gate.waitUntilEntered()
        m.stop()
        gate.release()
        await m.waitForLoad()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(m.sections, .loading, "a first page that arrives after stop() is dropped")
    }

    func test_loadMore_resultAfterRefresh_isDropped() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a")], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("old-page-2")], next: nil)))
        reads.enqueueRowsPage(.success((rows: [row("new"), row("a")], next: nil)))
        m.start()
        await m.waitForLoad()
        let gate = reads.holdNextRowsPage()
        let task = Task { await m.loadMore() }
        await gate.waitUntilEntered()
        await m.refresh()
        XCTAssertEqual(ids(m), ["new", "a"])
        gate.release()
        await task.value
        XCTAssertEqual(ids(m), ["new", "a"], "the older load must not append to the reloaded list")
        XCTAssertFalse(m.hasMore)
    }

    func test_refresh_keepsOldRowsUntilTheNewFirstPageArrives_thenReplacesThem() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a")], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("b")], next: nil)))
        reads.enqueueRowsPage(.success((rows: [row("new"), row("a")], next: nil)))
        m.start()
        await m.waitForLoad()
        await m.loadMore()
        XCTAssertEqual(ids(m), ["a", "b"])
        let gate = reads.holdNextRowsPage()
        let task = Task { await m.refresh() }
        await gate.waitUntilEntered()
        XCTAssertEqual(ids(m), ["a", "b"], "old rows stay while the new first page is on its way")
        gate.release()
        await task.value
        XCTAssertEqual(ids(m), ["new", "a"])
        XCTAssertEqual(reads.rowsPageCalls.map(\.after), [nil, 1, nil])
    }

    func test_refreshFails_keepsRows_andReportsIt() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a")], next: nil)))
        reads.enqueueRowsPage(.failure(BankError.offline))
        m.start()
        await m.waitForLoad()
        await m.refresh()
        XCTAssertEqual(ids(m), ["a"])
        XCTAssertEqual(m.refreshError, .offline)
    }

    func test_skippedRows_keepWhatDecoded_andSayTheListIsIncomplete() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a")], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("b")], next: nil)), skipped: 2)
        m.start()
        await m.waitForLoad()
        XCTAssertFalse(m.hasSkippedRows)
        await m.loadMore()
        XCTAssertEqual(ids(m), ["a", "b"])
        XCTAssertTrue(m.hasSkippedRows)
        XCTAssertEqual(TransactionsModel.skippedNotice, "Some entries could not be shown.")
        XCTAssertFalse(m.isEmpty)
    }

    func test_onlySkippedRows_isNotTheEmptyState() async {
        let (m, reads) = make()
        reads.rowsPageResult = .success((rows: [], next: nil))
        reads.rowsPageSkipped = 1
        m.start()
        await m.waitForLoad()
        XCTAssertTrue(m.hasSkippedRows)
        XCTAssertFalse(m.isEmpty)
    }

    // MARK: - Entry rows and detail

    func test_unknownType_showsRawType() {
        let r = row("x", nil, rawType: "gift_card")
        XCTAssertEqual(r.displayTitle, "gift_card")
        XCTAssertEqual(row("x", .deposit).displayTitle, "Deposit")
        XCTAssertEqual(row("x", .serviceCharge, 100, .debit).displayTitle, "Service charge")
        XCTAssertEqual(row("x", .bankfee, 100, .debit).displayTitle, "Bank fee")
        XCTAssertEqual(row("x", .reversal).displayTitle, "Reversal")
        XCTAssertEqual(row("x", .interest).displayTitle, "Interest")
        XCTAssertEqual(row("x", .withdrawal, 100, .debit).displayTitle, "Withdrawal")
    }

    func test_reversedRowIsMarked_andReversalShowsReason() async {
        let original = row("w_0", .withdrawal, 1_200, .debit, date: "2026-11-18", text: "Movie tickets", balanceAfter: 97_654, reversedBy: "rev_0", at: 1)
        let reversal = row("rev_0", .reversal, 1_200, .credit, date: "2026-11-19", text: "Paid in cash by Pat", balanceAfter: 98_854, reverses: "w_0", at: 2)
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [reversal, original], next: nil)))
        m.start()
        await m.waitForLoad()
        XCTAssertTrue(original.isReversed)
        XCTAssertFalse(reversal.isReversed)

        let d1 = m.detail(for: original)
        XCTAssertTrue(d1.isReversed)
        XCTAssertEqual(d1.title, "Withdrawal")
        XCTAssertEqual(d1.amountText, "-$12.00")
        XCTAssertFalse(d1.isCredit)
        XCTAssertEqual(d1.dateText, "Nov 18, 2026")
        XCTAssertEqual(d1.descriptionText, "Movie tickets")
        XCTAssertEqual(d1.reasonText, "Paid in cash by Pat", "the reason is the reversal row's description")

        let d2 = m.detail(for: reversal)
        XCTAssertFalse(d2.isReversed)
        XCTAssertEqual(d2.title, "Reversal")
        XCTAssertEqual(d2.amountText, "+$12.00")
        XCTAssertTrue(d2.isCredit)
        XCTAssertEqual(d2.descriptionText, "Reversal of Movie tickets")
        XCTAssertEqual(d2.reasonText, "Paid in cash by Pat")
        XCTAssertEqual(d2.balanceAfterText, "$988.54")
    }

    func test_reversalWhoseOriginalIsNotLoaded_saysSoPlainly_andReversedRowWithoutItsReversalStillSaysReversed() async {
        let (m, _) = make()
        let reversal = row("rev_0", .reversal, 500, .credit, text: "Mistake", reverses: "gone_0")
        XCTAssertEqual(m.detail(for: reversal).descriptionText, "Reversal of an earlier entry")
        XCTAssertEqual(m.detail(for: reversal).reasonText, "Mistake")
        let original = row("o_0", .withdrawal, 500, .debit, text: "Toy", reversedBy: "unseen_0")
        let d = m.detail(for: original)
        XCTAssertTrue(d.isReversed)
        XCTAssertNil(d.reasonText)
    }

    func test_negativeBalanceAfter_formatsWithMinus() {
        let (m, _) = make()
        XCTAssertEqual(m.detail(for: row("r", .reversal, 5_000, .debit, balanceAfter: -1_250)).balanceAfterText, "-$12.50")
        XCTAssertNil(m.detail(for: row("r", balanceAfter: nil)).balanceAfterText)
    }

    func test_detail_blankDescriptionIsLeftOut() {
        let (m, _) = make()
        XCTAssertNil(m.detail(for: row("r", text: "  ")).descriptionText)
    }

    func test_detail_originalComment_shownOnlyWhenThereIsText() {
        let (m, _) = make()
        XCTAssertNil(m.detail(for: row("r")).originalCommentText, "nil")
        XCTAssertNil(m.detail(for: row("r", legacyComment: "")).originalCommentText, "empty")
        XCTAssertNil(m.detail(for: row("r", legacyComment: "  \n ")).originalCommentText, "blank")
        XCTAssertEqual(m.detail(for: row("r", legacyComment: " Pat: for Jo's trip ")).originalCommentText,
                       " Pat: for Jo's trip ", "verbatim")
    }

    func test_spokenSummary_saysTypeAmountDate_andReversed() {
        let plain = row("a", .deposit, 2_000, .credit, date: "2026-11-28", text: "Weekly allowance")
        XCTAssertEqual(plain.spokenSummary, "Deposit, Weekly allowance, plus 20 dollars, Nov 28")
        let reversed = row("b", .withdrawal, 1_200, .debit, date: "2026-11-18", text: "Movie tickets", reversedBy: "r")
        XCTAssertEqual(reversed.spokenSummary, "Withdrawal, Movie tickets, minus 12 dollars, Nov 18, reversed")
        XCTAssertEqual(row("c", .interest, 146, .credit, date: "2026-12-01", text: "").spokenSummary,
                       "Interest, plus 1 dollar and 46 cents, Dec 1")
    }

    func test_monthTitle_andLongDate() {
        XCTAssertEqual(DisplayText.monthTitle(businessDate: "2026-12-01"), "December 2026")
        XCTAssertNil(DisplayText.monthTitle(businessDate: "soon"))
        XCTAssertEqual(DisplayText.longDate(businessDate: "2026-11-19"), "Nov 19, 2026")
        XCTAssertNil(DisplayText.longDate(businessDate: "2026-13-19"))
    }

    // MARK: - Fix round 1

    func test_loadMore_whileARefreshIsInFlight_doesNothing_andPagingContinuesFromTheNewCursor() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a1"), row("a2")], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("new"), row("a1")], next: FakeBankReading.fakeCursor(5))))
        reads.enqueueRowsPage(.success((rows: [row("b1")], next: nil)))
        m.start()
        await m.waitForLoad()
        let gate = reads.holdNextRowsPage()
        let refresh = Task { await m.refresh() }
        await gate.waitUntilEntered()
        await m.loadMore()                                   // must not read from the old cursor
        XCTAssertEqual(reads.rowsPageCalls.count, 2, "no read while the reload is awaiting")
        gate.release()
        await refresh.value
        XCTAssertEqual(ids(m), ["new", "a1"])
        await m.loadMore()
        XCTAssertEqual(reads.rowsPageCalls.map(\.after), [nil, nil, 5], "paging continues from the refreshed first page's cursor")
        XCTAssertEqual(ids(m), ["new", "a1", "b1"])
    }

    func test_loadMore_whileARestartIsInFlight_doesNothing() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a1"), row("a2")], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("new")], next: nil)))
        m.start()
        await m.waitForLoad()
        m.stop()
        let gate = reads.holdNextRowsPage()
        m.start()
        await gate.waitUntilEntered()
        await m.loadMore()
        XCTAssertEqual(reads.rowsPageCalls.count, 2, "the old cursor is not used while the restart's first page is awaited")
        gate.release()
        await m.waitForLoad()
        XCTAssertEqual(ids(m), ["new"])
        XCTAssertFalse(m.hasMore)
    }

    func test_loadMore_startedBeforeARefresh_isDropped_andNextPageUsesTheRefreshedCursor() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a1")], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("stale")], next: FakeBankReading.fakeCursor(2))))
        reads.enqueueRowsPage(.success((rows: [row("new")], next: FakeBankReading.fakeCursor(9))))
        reads.enqueueRowsPage(.success((rows: [row("b1")], next: nil)))
        m.start()
        await m.waitForLoad()
        let gate = reads.holdNextRowsPage()
        let more = Task { await m.loadMore() }
        await gate.waitUntilEntered()
        await m.refresh()
        gate.release()
        await more.value
        XCTAssertEqual(ids(m), ["new"])
        await m.loadMore()
        XCTAssertEqual(reads.rowsPageCalls.map(\.after), [nil, 1, nil, 9])
        XCTAssertEqual(ids(m), ["new", "b1"])
    }

    func test_threePages_advanceTheCursorEachTime() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a")], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("b")], next: FakeBankReading.fakeCursor(2))))
        reads.enqueueRowsPage(.success((rows: [row("c")], next: nil)))
        m.start()
        await m.waitForLoad()
        await m.loadMore()
        await m.loadMore()
        XCTAssertEqual(reads.rowsPageCalls.map(\.after), [nil, 1, 2])
        XCTAssertEqual(ids(m), ["a", "b", "c"])
    }

    func test_everyRead_usesTheAccountUid_notTheSignedInPersons() async {
        let reads = FakeBankReading()
        let m = TransactionsModel(identity: robin, accountUid: "member-9", reads: reads)   // robin is member-1
        reads.enqueueRowsPage(.success((rows: [row("a")], next: FakeBankReading.fakeCursor(1))))
        reads.enqueueRowsPage(.success((rows: [row("b")], next: nil)))
        reads.enqueueRowsPage(.success((rows: [row("c")], next: nil)))
        m.start()
        await m.waitForLoad()
        await m.loadMore()
        await m.refresh()
        XCTAssertEqual(reads.rowsPageCalls.map(\.uid), ["member-9", "member-9", "member-9"])
    }

    func test_detail_signAndColourFollowDirection_notType() {
        let (m, _) = make()
        let debitReversal = m.detail(for: row("r", .reversal, 5_000, .debit))
        XCTAssertEqual(debitReversal.amountText, "-$50.00")
        XCTAssertFalse(debitReversal.isCredit)
        let creditWithdrawal = m.detail(for: row("w", .withdrawal, 5_000, .credit))
        XCTAssertEqual(creditWithdrawal.amountText, "+$50.00")
        XCTAssertTrue(creditWithdrawal.isCredit)
    }

    func test_refresh_resultAfterStop_isDropped() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a")], next: nil)))
        reads.enqueueRowsPage(.success((rows: [row("new")], next: nil)))
        m.start()
        await m.waitForLoad()
        let gate = reads.holdNextRowsPage()
        let task = Task { await m.refresh() }
        await gate.waitUntilEntered()
        m.stop()
        gate.release()
        await task.value
        XCTAssertEqual(ids(m), ["a"], "a refresh that finishes after stop() changes nothing")
    }

    func test_refresh_clearsTheSkippedFlag_whenTheNewPagesHaveNoSkips() async {
        let (m, reads) = make()
        reads.enqueueRowsPage(.success((rows: [row("a")], next: nil)), skipped: 1)
        reads.enqueueRowsPage(.success((rows: [row("a")], next: nil)), skipped: 0)
        m.start()
        await m.waitForLoad()
        XCTAssertTrue(m.hasSkippedRows)
        await m.refresh()
        XCTAssertFalse(m.hasSkippedRows)
    }

    func test_unparseableBusinessDate_groupsByTheCentralPostingMonth() async {
        let (m, reads) = make()
        // 2026-12-01 03:00 UTC is still November 30 in Chicago.
        let at = Date(timeIntervalSince1970: 1_796_094_000)
        XCTAssertEqual(CentralDate.string(from: at), "2026-11-30")
        reads.enqueueRowsPage(.success((rows: [
            LedgerRow(id: "x", userId: "member-1", amount: Cents(value: 1), direction: .credit, type: .deposit, rawType: "deposit",
                      description: "", timestamp: at, businessDate: "soon", transferId: "t", balanceAfter: nil,
                      requestId: nil, reverses: nil, reversedBy: nil)], next: nil)))
        m.start()
        await m.waitForLoad()
        guard case .loaded(let s) = m.sections else { return XCTFail("\(m.sections)") }
        XCTAssertEqual(s.map(\.id), ["2026-11"])
        XCTAssertEqual(s.map(\.title), ["November 2026"])
    }

    func test_descriptionThatRepeatsTheTitle_isShownOnce() {
        XCTAssertNil(row("a", .interest, text: "Interest").historyDescription)
        XCTAssertNil(row("a", .interest, text: " interest ").historyDescription)
        XCTAssertEqual(row("a", .interest, text: "Monthly interest").historyDescription, "Monthly interest")
        XCTAssertEqual(row("a", .interest, text: "Interest").spokenSummary, "Interest, plus 1 dollar, Dec 1")
    }
}

import XCTest
@testable import BankCore

@MainActor
final class ActivityModelTests: XCTestCase {
    /// 2026-12-20 12:00 in Chicago (18:00 UTC).
    private let now = Date(timeIntervalSince1970: 1_797_789_600)
    private let people = [
        Account(id: "manager-1", displayName: "Pat", email: "pat@example.com", balance: Cents(value: 0), held: Cents(value: 0)),
        Account(id: "member-1", displayName: "Robin", email: "robin@example.com", balance: Cents(value: 0), held: Cents(value: 0)),
    ]

    /// An entry `ago` seconds before `now`.
    private func entry(_ id: String, ago: TimeInterval = 60, action: String = "transaction.create", actor: String? = "manager-1",
                       target: String? = "member-1", details: AuditDetails = AuditDetails(amount: Cents(value: 500), entryType: "deposit")) -> AuditEntry {
        AuditEntry(id: id, at: now.addingTimeInterval(-ago), actorUid: actor, action: action, targetUid: target, summary: action, details: details)
    }
    private func page(_ entries: [AuditEntry], next: Int? = nil, skipped: Int = 0) -> Result<AuditPage, Error> {
        .success(AuditPage(entries: entries, next: next.map(FakeBankReading.fakeAuditCursor), skipped: skipped))
    }
    private func make() -> (ActivityModel, FakeBankReading) {
        let reads = FakeBankReading()
        let nowValue = now
        return (ActivityModel(reads: reads, now: { nowValue }), reads)
    }
    private func ids(_ m: ActivityModel) -> [String] {
        guard case .loaded(let d) = m.days else { return [] }
        return d.flatMap { $0.items.map(\.id) }
    }
    private func started(_ m: ActivityModel) async { m.start(); await m.waitForLoad() }
    private func calls(_ r: FakeBankReading) -> [String] {
        r.auditPageCalls.map { "\($0.archive ? "archive" : "new"):\($0.after.map(String.init) ?? "-"):\($0.limit)" }
    }

    func test_newEntriesThenArchive() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1", ago: 10), entry("n2", ago: 20)], next: 1))
        reads.enqueueAuditPage(page([entry("n3", ago: 30)], next: nil))
        reads.enqueueAuditPage(page([entry("a1", ago: 100_000), entry("a2", ago: 200_000)], next: 7))
        reads.enqueueAuditPage(page([entry("a3", ago: 300_000)], next: nil))
        await started(m)
        XCTAssertEqual(ids(m), ["n1", "n2"])
        XCTAssertTrue(m.hasMore)
        await m.loadMore()
        XCTAssertEqual(ids(m), ["n1", "n2", "n3"])
        XCTAssertTrue(m.hasMore, "the archive has not been asked yet")
        await m.loadMore()
        XCTAssertEqual(ids(m), ["n1", "n2", "n3", "a1", "a2"])
        XCTAssertTrue(m.hasMore)
        await m.loadMore()
        XCTAssertEqual(ids(m), ["n1", "n2", "n3", "a1", "a2", "a3"])
        XCTAssertFalse(m.hasMore, "false only when the archive is exhausted too")
        XCTAssertEqual(calls(reads), ["new:-:30", "new:1:30", "archive:-:30", "archive:7:30"])
    }

    func test_newSourceEmpty_firstPageComesFromTheArchive() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([]))
        reads.enqueueAuditPage(page([entry("a1", ago: 100_000)], next: nil))
        await started(m)
        XCTAssertEqual(ids(m), ["a1"])
        XCTAssertFalse(m.hasMore)
        XCTAssertEqual(calls(reads), ["new:-:30", "archive:-:30"])
        XCTAssertFalse(m.isEmpty)
    }

    func test_aNewPageThatAddsNothing_continuesIntoTheArchiveInTheSameCall() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")], next: 1))
        reads.enqueueAuditPage(page([], next: nil))
        reads.enqueueAuditPage(page([entry("a1", ago: 100_000)], next: nil))
        await started(m)
        await m.loadMore()
        XCTAssertEqual(ids(m), ["n1", "a1"])
        XCTAssertFalse(m.hasMore)
    }

    func test_bothSourcesEmpty_isTheEmptyState_only_then() async {
        let (m, _) = make()
        await started(m)
        XCTAssertEqual(m.days, .loaded([]))
        XCTAssertTrue(m.isEmpty)
        XCTAssertFalse(m.hasMore)
    }

    func test_firstPageOffline_isTheErrorState_neverEmpty() async {
        let (m, reads) = make()
        reads.auditPageResult = .failure(BankError.offline)
        await started(m)
        XCTAssertEqual(m.days, .failed(.offline))
        XCTAssertFalse(m.isEmpty)
        reads.auditPageResult = page([entry("n1")])
        m.retry()
        await m.waitForLoad()
        XCTAssertEqual(ids(m), ["n1"])
    }

    func test_newPageEmptyButArchiveOffline_isAnError_notEmpty() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([]))
        reads.enqueueAuditPage(.failure(BankError.offline))
        await started(m)
        XCTAssertEqual(m.days, .failed(.offline))
        XCTAssertFalse(m.isEmpty)
    }

    func test_pageFailure_keepsEntries() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1"), entry("n2", ago: 120)], next: 1))
        reads.enqueueAuditPage(.failure(BankError.offline))
        await started(m)
        await m.loadMore()
        XCTAssertEqual(ids(m), ["n1", "n2"])
        XCTAssertEqual(m.loadMoreError, .offline)
        XCTAssertTrue(m.hasMore)
        XCTAssertFalse(m.isLoadingMore)
        reads.enqueueAuditPage(page([entry("n3", ago: 130)], next: nil))
        reads.enqueueAuditPage(page([], next: nil))
        await m.loadMore()   // the retry
        XCTAssertNil(m.loadMoreError)
        XCTAssertEqual(ids(m), ["n1", "n2", "n3"])
    }

    func test_failureAtTheSwitch_keepsWhatIsShown_andRetryAsksTheArchiveAgain() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")], next: nil))
        reads.enqueueAuditPage(.failure(BankError.offline))
        await started(m)
        await m.loadMore()
        XCTAssertEqual(ids(m), ["n1"])
        XCTAssertEqual(m.loadMoreError, .offline)
        XCTAssertTrue(m.hasMore)
        reads.enqueueAuditPage(page([entry("a1", ago: 100_000)], next: nil))
        await m.loadMore()
        XCTAssertNil(m.loadMoreError)
        XCTAssertEqual(ids(m), ["n1", "a1"])
        XCTAssertFalse(m.hasMore)
        XCTAssertEqual(calls(reads), ["new:-:30", "archive:-:30", "archive:-:30"], "the new source is not asked again")
    }

    func test_anEntryInBothSources_isShownOnce() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1"), entry("dup", ago: 500)], next: nil))
        reads.enqueueAuditPage(page([entry("dup", ago: 500), entry("a1", ago: 100_000)], next: nil))
        await started(m)
        await m.loadMore()
        XCTAssertEqual(ids(m), ["n1", "dup", "a1"])
    }

    func test_unknownAction_showsRawAction() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1", action: "widget.frobnicate", details: AuditDetails())]))
        await started(m)
        guard case .loaded(let d) = m.days else { return XCTFail("\(m.days)") }
        XCTAssertEqual(d[0].items[0].sentence, "widget.frobnicate")
    }

    func test_itemsCarryTheRowParts() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1", action: "withdrawal_request.approve", details: AuditDetails(amount: Cents(value: 2000)))]))
        await started(m)
        reads.accountsListeners.push(.loaded(people))
        guard case .loaded(let d) = m.days, let item = d.first?.items.first else { return XCTFail("\(m.days)") }
        XCTAssertEqual(item.title, "Withdrawal approved")
        XCTAssertEqual(item.value, .money(Cents(value: 2000), .debit))
        XCTAssertNil(item.note)
        XCTAssertEqual(item.subtitle, "Robin · 11:59 AM")
        XCTAssertEqual(item.byLine, "By: Pat")
        XCTAssertEqual(item.tone, .moneyOut)
        XCTAssertEqual(item.spoken, item.sentence + " " + item.timeText)
    }

    func test_spokenReadsTheNoteWhenTheSentenceLacksIt() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1", action: "login_denied", actor: nil, target: nil, details: AuditDetails(email: "pat@example.com"))]))
        await started(m)
        guard case .loaded(let d) = m.days, let item = d.first?.items.first else { return XCTFail("\(m.days)") }
        XCTAssertEqual(item.note, "pat@example.com")
        XCTAssertTrue(item.spoken.contains("pat@example.com"))
        XCTAssertTrue(item.spoken.hasSuffix(item.timeText))
        XCTAssertEqual(item.spoken, item.sentence + " pat@example.com " + item.timeText)
    }

    func test_spokenIsUnchangedWhenTheSentenceAlreadyCarriesTheNote() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([
            entry("n1", action: "auth.sign_in_refused", actor: "x-1", target: "x-1", details: AuditDetails(email: "pat@example.com")),
            entry("n2", action: "withdrawal_request.create", actor: "member-1", target: "member-1", details: AuditDetails(amount: Cents(value: 2000), text: "Bike")),
        ]))
        await started(m)
        guard case .loaded(let d) = m.days else { return XCTFail("\(m.days)") }
        for (i, note) in ["pat@example.com", "Bike"].enumerated() {
            let item = d[0].items[i]
            XCTAssertEqual(item.note, note)
            XCTAssertEqual(item.spoken.components(separatedBy: note).count - 1, 1, item.spoken)
            XCTAssertEqual(item.spoken, item.sentence + " " + item.timeText)
        }
    }

    func test_namesFromTheAccountsListener_fillTheSentences_whenTheyArrive() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1", action: "withdrawal_request.approve", details: AuditDetails(amount: Cents(value: 2000)))]))
        await started(m)
        func sentence() -> String? { if case .loaded(let d) = m.days { return d.first?.items.first?.sentence }; return nil }
        XCTAssertEqual(sentence(), "Someone approved an account's withdrawal of $20.00.")
        reads.accountsListeners.push(.loaded(people))
        XCTAssertEqual(sentence(), "Pat approved Robin's withdrawal of $20.00.")
        XCTAssertFalse(m.namesUnavailable)
    }

    func test_accountsListenerFailure_doesNotBlankTheLog() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1", action: "withdrawal_request.approve", details: AuditDetails(amount: Cents(value: 2000))), entry("n2")]))
        await started(m)
        reads.accountsListeners.push(.failed(.offline))
        XCTAssertTrue(m.namesUnavailable)
        XCTAssertEqual(ids(m), ["n1", "n2"])
        guard case .loaded(let d) = m.days else { return XCTFail("\(m.days)") }
        XCTAssertEqual(d[0].items[0].sentence, "Someone approved an account's withdrawal of $20.00.")
        XCTAssertEqual(d[0].items[1].sentence, "Someone deposited $5.00 into an account.")
        reads.accountsListeners.push(.loaded(people))
        XCTAssertFalse(m.namesUnavailable)
    }

    func test_accountWithNoName_usesItsEmail_neverTheUid() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1", action: "login_success", actor: "member-9", target: nil, details: AuditDetails())]))
        await started(m)
        reads.accountsListeners.push(.loaded([Account(id: "member-9", displayName: "  ", email: "kit@example.com", balance: Cents(value: 0), held: Cents(value: 0))]))
        guard case .loaded(let d) = m.days else { return XCTFail("\(m.days)") }
        XCTAssertEqual(d[0].items[0].sentence, "kit@example.com signed in.")
    }

    func test_daysAreCentral_withTodayYesterdayAndADate() async {
        let (m, reads) = make()
        // now = Dec 20 12:00 Central. 05:30 UTC on the 20th is 23:30 on Dec 19 in Chicago: Yesterday (UTC says today).
        // 03:00 UTC on Dec 19 is 21:00 on Dec 18 in Chicago: "Dec 18, 2026" (UTC says Dec 19).
        func at(_ iso: String) -> TimeInterval { now.timeIntervalSince(ISO8601DateFormatter().date(from: iso)!) }
        reads.enqueueAuditPage(page([
            entry("today", ago: at("2026-12-20T15:42:00Z")), entry("late", ago: at("2026-12-20T05:30:00Z")),
            entry("dec18", ago: at("2026-12-19T03:00:00Z")), entry("old", ago: at("2026-11-02T20:00:00Z")),
        ]))
        await started(m)
        guard case .loaded(let d) = m.days else { return XCTFail("\(m.days)") }
        XCTAssertEqual(d.map(\.title), ["Today", "Yesterday", "Dec 18, 2026", "Nov 2, 2026"])
        XCTAssertEqual(d.map { $0.items.map(\.id) }, [["today"], ["late"], ["dec18"], ["old"]])
        XCTAssertEqual(d[0].items[0].timeText, "9:42 AM")
        XCTAssertEqual(d[0].items[0].subtitle, "An account · 9:42 AM")
        XCTAssertEqual(d[0].items[0].byLine, "By: Someone")
    }

    func test_oneDayCanHoldNewAndArchiveEntries_inTheOrderLoaded() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1", ago: 60)], next: nil))
        reads.enqueueAuditPage(page([entry("a1", ago: 120)], next: nil))
        await started(m)
        await m.loadMore()
        guard case .loaded(let d) = m.days else { return XCTFail("\(m.days)") }
        XCTAssertEqual(d.count, 1)
        XCTAssertEqual(d[0].items.map(\.id), ["n1", "a1"])
    }

    func test_secondLoadMore_whileOneIsInFlight_makesNoSecondRead() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")], next: 1))
        await started(m)
        let gate = reads.holdNextAuditPage()
        reads.enqueueAuditPage(page([entry("n2", ago: 120)], next: nil))
        let first = Task { await m.loadMore() }
        while !gate.hasEntered { await Task.yield() }
        XCTAssertTrue(m.isLoadingMore)
        await m.loadMore()
        XCTAssertEqual(reads.auditPageCalls.count, 2)
        gate.release()
        await first.value
        XCTAssertEqual(ids(m), ["n1", "n2"])
        XCTAssertFalse(m.isLoadingMore)
    }

    func test_resultAfterStop_isDropped() async {
        let (m, reads) = make()
        let gate = reads.holdNextAuditPage()
        reads.enqueueAuditPage(page([entry("n1")]))
        m.start()
        while !gate.hasEntered { await Task.yield() }
        m.stop()
        gate.release()
        await m.waitForLoad()
        XCTAssertEqual(m.days, .loading)
    }

    func test_loadMoreResultAfterRefresh_isDropped_andRefreshStartsOverFromTheNewSource() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")], next: 1))
        await started(m)
        let gate = reads.holdNextAuditPage()
        reads.enqueueAuditPage(page([entry("stale", ago: 500)], next: nil))
        let more = Task { await m.loadMore() }
        while !gate.hasEntered { await Task.yield() }
        reads.enqueueAuditPage(page([entry("fresh1", ago: 5), entry("n1")], next: nil))
        await m.refresh()
        gate.release()
        await more.value
        XCTAssertEqual(ids(m), ["fresh1", "n1"])
        XCTAssertEqual(calls(reads).last, "new:-:30")
    }

    func test_refreshFailure_keepsTheEntries_andSaysSo() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")]))
        reads.enqueueAuditPage(page([]))   // the archive's first page, read because the new source had run out
        await started(m)
        reads.enqueueAuditPage(.failure(BankError.offline))
        await m.refresh()
        XCTAssertEqual(ids(m), ["n1"])
        XCTAssertEqual(m.refreshError, .offline)
    }

    func test_skippedDocuments_setTheNotice_onAnyPage() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")], next: 1))
        reads.enqueueAuditPage(page([entry("a1", ago: 100_000)], next: nil, skipped: 2))
        await started(m)
        XCTAssertFalse(m.hasSkippedEntries)
        await m.loadMore()
        await m.loadMore()
        XCTAssertTrue(m.hasSkippedEntries)
        XCTAssertEqual(ActivityModel.skippedNotice, "Some entries could not be shown.")
    }

    func test_onlySkippedDocuments_isNotTheEmptyState() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([], skipped: 1))
        reads.enqueueAuditPage(page([], skipped: 0))
        await started(m)
        XCTAssertTrue(m.hasSkippedEntries)
        XCTAssertFalse(m.isEmpty)
    }

    func test_accountsListener_startsWithTheModel_andStopsWithIt() async {
        let (m, reads) = make()
        await started(m)
        XCTAssertEqual(reads.accountsListeners.activeCount, 1)
        m.stop()
        XCTAssertEqual(reads.accountsListeners.activeCount, 0)
    }

    // MARK: names after a refresh, a retry, a failure

    private func firstSentence(_ m: ActivityModel) -> String? {
        if case .loaded(let d) = m.days { return d.first?.items.first?.sentence }
        return nil
    }

    func test_namesStillArrive_afterARefresh_andAfterARetry() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1", action: "login_success", actor: "member-1", target: nil, details: AuditDetails())]))
        await started(m)
        reads.enqueueAuditPage(page([entry("n1", action: "login_success", actor: "member-1", target: nil, details: AuditDetails())]))
        await m.refresh()
        reads.accountsListeners.push(.loaded(people))
        XCTAssertEqual(firstSentence(m), "Robin signed in.", "the names listener survives a refresh")
        reads.enqueueAuditPage(page([entry("n2", action: "login_success", actor: "manager-1", target: nil, details: AuditDetails())]))
        m.retry()
        await m.waitForLoad()
        reads.accountsListeners.push(.loaded(people))
        XCTAssertEqual(firstSentence(m), "Pat signed in.", "and a retry")
    }

    func test_retry_afterTheAccountsListenerFailed_listensAgain() async {
        let (m, reads) = make()
        reads.auditPageResult = page([entry("n1", action: "login_success", actor: "member-1", target: nil, details: AuditDetails())])
        await started(m)
        reads.accountsListeners.push(.failed(.offline))
        XCTAssertTrue(m.namesUnavailable)
        XCTAssertEqual(reads.accountsListeners.startedCount, 1)
        m.retry()
        await m.waitForLoad()
        XCTAssertEqual(reads.accountsListeners.startedCount, 2)
        XCTAssertEqual(reads.accountsListeners.activeCount, 1, "the failed listener is stopped, not leaked")
        reads.accountsListeners.push(.loaded(people))
        XCTAssertFalse(m.namesUnavailable)
        XCTAssertEqual(firstSentence(m), "Robin signed in.")
    }

    func test_refresh_afterTheAccountsListenerFailed_listensAgain() async {
        let (m, reads) = make()
        reads.auditPageResult = page([entry("n1", action: "login_success", actor: "member-1", target: nil, details: AuditDetails())])
        await started(m)
        reads.accountsListeners.push(.failed(.offline))
        await m.refresh()
        XCTAssertEqual(reads.accountsListeners.startedCount, 2)
        XCTAssertEqual(reads.accountsListeners.activeCount, 1)
        reads.accountsListeners.push(.loaded(people))
        XCTAssertEqual(firstSentence(m), "Robin signed in.")
    }

    func test_aHealthyAccountsListener_isNotRestartedByRefreshOrRetry() async {
        let (m, reads) = make()
        await started(m)
        reads.accountsListeners.push(.loaded(people))
        await m.refresh()
        m.retry()
        await m.waitForLoad()
        XCTAssertEqual(reads.accountsListeners.startedCount, 1)
    }

    func test_stopThenStart_readsAgain_keepsTheOldListMeanwhile_andAFailureKeepsIt() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")]))
        await started(m)
        m.stop()
        XCTAssertEqual(reads.accountsListeners.activeCount, 0)
        let gate = reads.holdNextAuditPage()
        reads.enqueueAuditPage(page([entry("n2", ago: 5), entry("n1")]))
        m.start()
        while !gate.hasEntered { await Task.yield() }
        XCTAssertEqual(ids(m), ["n1"], "the old list stays until the new first page arrives")
        gate.release()
        await m.waitForLoad()
        XCTAssertEqual(ids(m), ["n2", "n1"])
        m.stop()
        reads.enqueueAuditPage(.failure(BankError.offline))
        m.start()
        await m.waitForLoad()
        XCTAssertEqual(ids(m), ["n2", "n1"], "a failed re-read does not blank a list that is on screen")
        XCTAssertEqual(m.refreshError, .offline)
    }

    // MARK: refresh and load more overlapping

    func test_loadMore_whileARefreshIsInFlight_makesNoRead_andTheRefreshedListStands() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")], next: 1))
        await started(m)
        let gate = reads.holdNextAuditPage()
        reads.enqueueAuditPage(page([entry("fresh", ago: 5), entry("n1")], next: 2))
        let refreshing = Task { await m.refresh() }
        while !gate.hasEntered { await Task.yield() }
        await m.loadMore()
        XCTAssertEqual(reads.auditPageCalls.count, 2, "no read from the old cursor while the first page is on its way")
        gate.release()
        await refreshing.value
        XCTAssertEqual(ids(m), ["fresh", "n1"])
        reads.enqueueAuditPage(page([entry("n3", ago: 900)], next: nil))
        await m.loadMore()
        XCTAssertEqual(reads.auditPageCalls.last?.after, 2, "paging continues from the refreshed cursor")
        XCTAssertEqual(ids(m), ["fresh", "n1", "n3"])
    }

    func test_twoRefreshes_theOlderResultArrivingLast_isDropped() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")]))
        await started(m)
        let slow = reads.holdNextAuditPage()
        reads.enqueueAuditPage(page([entry("old-result")], next: nil))
        let first = Task { await m.refresh() }
        while !slow.hasEntered { await Task.yield() }
        reads.enqueueAuditPage(page([entry("new-result")], next: nil))
        await m.refresh()
        XCTAssertEqual(ids(m), ["new-result"])
        slow.release()
        await first.value
        XCTAssertEqual(ids(m), ["new-result"], "the older refresh finished last and must not overwrite the newer list")
    }

    func test_aRefresh_whileLoadMoreIsInFlight_leavesLoadMoreUsable() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")], next: 1))
        await started(m)
        let gate = reads.holdNextAuditPage()
        reads.enqueueAuditPage(page([entry("stale", ago: 900)], next: nil))
        let more = Task { await m.loadMore() }
        while !gate.hasEntered { await Task.yield() }
        XCTAssertTrue(m.isLoadingMore)
        reads.enqueueAuditPage(page([entry("n1"), entry("n2", ago: 100)], next: 5))
        await m.refresh()
        XCTAssertFalse(m.isLoadingMore, "the refresh ends the load more it replaced")
        gate.release()
        await more.value
        XCTAssertEqual(ids(m), ["n1", "n2"])
        XCTAssertFalse(m.isLoadingMore)
        reads.enqueueAuditPage(page([entry("n3", ago: 200)], next: nil))
        await m.loadMore()
        XCTAssertEqual(ids(m), ["n1", "n2", "n3"])
    }

    func test_refresh_clearsAFailedLoadMore_andTheSkippedNotice() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")], next: 1, skipped: 1))
        reads.enqueueAuditPage(.failure(BankError.offline))
        await started(m)
        await m.loadMore()
        XCTAssertNotNil(m.loadMoreError)
        XCTAssertTrue(m.hasSkippedEntries)
        reads.enqueueAuditPage(page([entry("n1")], next: nil, skipped: 0))
        reads.enqueueAuditPage(page([]))
        await m.refresh()
        XCTAssertNil(m.loadMoreError)
        XCTAssertFalse(m.hasSkippedEntries)
    }

    func test_retry_startsOverFromNothing_notOnTopOfTheOldEntries() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")], next: nil))
        reads.enqueueAuditPage(page([]))
        await started(m)
        reads.enqueueAuditPage(page([entry("n2")], next: nil))
        reads.enqueueAuditPage(page([]))
        m.retry()
        await m.waitForLoad()
        XCTAssertEqual(ids(m), ["n2"])
        XCTAssertEqual(calls(reads).suffix(2).first, "new:-:30", "the new source is asked again from its start")
    }

    func test_retry_showsNothingOfTheOldList_whileTheFirstPageIsOnItsWay() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")], next: 1))
        await started(m)
        XCTAssertEqual(m.entryCount, 1)
        let gate = reads.holdNextAuditPage()
        reads.enqueueAuditPage(page([entry("n2")], next: nil))
        m.retry()
        while !gate.hasEntered { await Task.yield() }
        XCTAssertEqual(m.entryCount, 0)
        XCTAssertFalse(m.hasMore)
        XCTAssertEqual(m.days, .loading)
        gate.release()
        await m.waitForLoad()
        XCTAssertEqual(ids(m), ["n2"])
    }

    func test_daysAreNewestFirst_whateverOrderThePagesCameIn() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("old", ago: 5 * 86_400), entry("new", ago: 60)]))
        await started(m)
        guard case .loaded(let d) = m.days else { return XCTFail("\(m.days)") }
        XCTAssertEqual(d.map { $0.items.map(\.id) }, [["new"], ["old"]])
    }

    // MARK: fix round 2

    func test_aFailedLoadMore_isForgotten_whenTheTabIsLeftAndComesBack() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")], next: 1))
        reads.enqueueAuditPage(.failure(BankError.offline))
        await started(m)
        await m.loadMore()
        XCTAssertNotNil(m.loadMoreError)
        m.stop()
        reads.enqueueAuditPage(page([entry("n1")], next: 1))
        m.start()
        await m.waitForLoad()
        XCTAssertNil(m.loadMoreError, "the list was read afresh; the old failure no longer applies")
        reads.enqueueAuditPage(page([entry("n2", ago: 900)], next: nil))
        await m.loadMore()
        XCTAssertEqual(ids(m), ["n1", "n2"], "paging works again")
    }

    func test_start_clearsAnOldRefreshError() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1")]))
        await started(m)
        reads.enqueueAuditPage(.failure(BankError.offline))
        await m.refresh()
        XCTAssertEqual(m.refreshError, .offline)
        m.stop()
        let gate = reads.holdNextAuditPage()
        reads.enqueueAuditPage(page([entry("n1")]))
        m.start()
        while !gate.hasEntered { await Task.yield() }
        XCTAssertNil(m.refreshError, "cleared as soon as the new read begins")
        gate.release()
        await m.waitForLoad()
    }

    func test_aLateNamesCallback_afterStop_changesNothing() async {
        let (m, reads) = make()
        reads.enqueueAuditPage(page([entry("n1", action: "login_success", actor: "member-1", target: nil, details: AuditDetails())]))
        await started(m)
        XCTAssertEqual(firstSentence(m), "Someone signed in.")
        m.stop()
        reads.accountsListeners.pushToStopped(.loaded(people))
        XCTAssertEqual(firstSentence(m), "Someone signed in.")
        XCTAssertFalse(m.namesUnavailable)
    }

    func test_aLateNamesCallback_fromAReplacedListener_isIgnored() async {
        let (m, reads) = make()
        reads.auditPageResult = page([entry("n1", action: "login_success", actor: "member-1", target: nil, details: AuditDetails())])
        await started(m)
        reads.accountsListeners.push(.failed(.offline))
        m.retry()
        await m.waitForLoad()
        reads.accountsListeners.push(.loaded(people))
        XCTAssertEqual(firstSentence(m), "Robin signed in.")
        let other = [Account(id: "member-1", displayName: "Zed", email: "z@example.com", balance: Cents(value: 0), held: Cents(value: 0))]
        reads.accountsListeners.pushToFirstStarted(.loaded(other))
        XCTAssertEqual(firstSentence(m), "Robin signed in.", "the listener that was stopped no longer speaks for the names")
    }
}

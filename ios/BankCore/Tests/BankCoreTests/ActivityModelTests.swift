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
        XCTAssertEqual(d[0].items[0].subtitle, "9:42 AM · Pat".replacingOccurrences(of: "Pat", with: "Someone"))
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
}

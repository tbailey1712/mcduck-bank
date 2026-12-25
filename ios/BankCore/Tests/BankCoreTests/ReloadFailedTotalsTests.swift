import XCTest
@testable import BankCore

/// When the connection or the session comes back, the totals whose last load failed are read again, once, and nothing else is.
@MainActor
final class ReloadFailedTotalsTests: XCTestCase {
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")
    private let day = Date(timeIntervalSince1970: 1_797_364_800)

    private func row(_ id: String, _ cents: Int, uid: String = "member-1") -> LedgerRow {
        LedgerRow(id: id, userId: uid, amount: Cents(value: cents), direction: .credit, type: .deposit, rawType: "deposit",
                  description: id, timestamp: day, businessDate: "2026-12-15", transferId: "t-\(id)", balanceAfter: nil,
                  requestId: nil, reverses: nil, reversedBy: nil)
    }
    private func settings() -> BankSettings {
        BankSettings(houseAccountUid: "manager-1", managerUids: ["manager-1"], pendingRateChangeId: nil, latestBenchmarkPercent: nil, latestBenchmarkDate: nil)
    }

    // MARK: member Home

    private func home() -> (HomeModel, FakeBankReading) {
        let reads = FakeBankReading()
        return (HomeModel(identity: robin, accountUid: "member-1", reads: reads, calls: FakeBankCalling(), pause: { _ in }), reads)
    }

    func test_home_failedTotals_reloadWithoutATap() async {
        let (m, reads) = home()
        reads.rowsPageResult = .failure(BankError.offline)
        m.start()
        reads.recentRowsListeners.push(.loaded([row("a", 100)]))
        await m.waitForHistory()
        XCTAssertEqual(m.summary, .failed(.offline))
        reads.rowsPageResult = .success((rows: [row("a", 100)], next: nil))
        m.reloadFailedTotals()
        await m.waitForHistory()
        guard case .loaded(let s) = m.summary else { return XCTFail("\(m.summary)") }
        XCTAssertEqual(s.deposits, Cents(value: 100))
    }

    func test_home_loadedTotals_areNotReloaded() async {
        let (m, reads) = home()
        reads.rowsPageResult = .success((rows: [row("a", 100)], next: nil))
        m.start()
        reads.recentRowsListeners.push(.loaded([row("a", 100)]))
        await m.waitForHistory()
        m.reloadFailedTotals()
        await m.waitForHistory()
        XCTAssertEqual(reads.rowsPageCalls.count, 1)
    }

    func test_home_twoSignalsTogether_reloadOnce() async {
        let (m, reads) = home()
        reads.rowsPageResult = .failure(BankError.offline)
        m.start()
        reads.recentRowsListeners.push(.loaded([row("a", 100)]))
        await m.waitForHistory()
        reads.rowsPageResult = .success((rows: [row("a", 100)], next: nil))
        m.reloadFailedTotals()
        m.reloadFailedTotals()
        await m.waitForHistory()
        XCTAssertEqual(reads.rowsPageCalls.count, 2, "the first failed load and one reload")
    }

    func test_home_withNoSnapshotYet_reloadsNothing() async {
        let (m, reads) = home()
        m.start()
        reads.recentRowsListeners.push(.failed(.offline))
        XCTAssertEqual(m.summary, .failed(.offline))
        m.reloadFailedTotals()
        XCTAssertEqual(reads.rowsPageCalls.count, 0, "the listener's first snapshot starts the load, there is no baseline now")
    }

    func test_home_stopped_reloadsNothing() async {
        let (m, reads) = home()
        reads.rowsPageResult = .failure(BankError.offline)
        m.start()
        reads.recentRowsListeners.push(.loaded([row("a", 100)]))
        await m.waitForHistory()
        m.stop()
        m.reloadFailedTotals()
        XCTAssertEqual(reads.rowsPageCalls.count, 1)
    }

    // MARK: manager Home

    private func bank() -> (BankSummaryModel, FakeBankReading) {
        let reads = FakeBankReading()
        return (BankSummaryModel(identity: pat, reads: reads, now: { [day] in day }, pause: { _ in }), reads)
    }
    private func settle(_ m: BankSummaryModel, _ reads: FakeBankReading) async {
        m.start()
        reads.settingsListeners.push(.loaded(settings()))
        reads.recentAllRowsListeners.push(.loaded([row("a", 100)]))
        await m.waitForHistory()
    }

    func test_bank_failedTotals_reloadWithoutATap() async {
        let (m, reads) = bank()
        reads.allRowsPageResult = .failure(BankError.offline)
        await settle(m, reads)
        XCTAssertEqual(m.totals, .failed(.offline))
        reads.allRowsPageResult = .success((rows: [row("a", 100)], next: nil))
        m.reloadFailedTotals()
        await m.waitForHistory()
        guard case .loaded(let t) = m.totals else { return XCTFail("\(m.totals)") }
        XCTAssertEqual(t.allTime.deposits, Cents(value: 100))
    }

    func test_bank_loadedTotals_areNotReloaded() async {
        let (m, reads) = bank()
        reads.allRowsPageResult = .success((rows: [row("a", 100)], next: nil))
        await settle(m, reads)
        m.reloadFailedTotals()
        await m.waitForHistory()
        XCTAssertEqual(reads.allRowsPageCalls.count, 1)
    }

    func test_bank_twoSignalsTogether_reloadOnce() async {
        let (m, reads) = bank()
        reads.allRowsPageResult = .failure(BankError.offline)
        await settle(m, reads)
        reads.allRowsPageResult = .success((rows: [row("a", 100)], next: nil))
        m.reloadFailedTotals()
        m.reloadFailedTotals()
        await m.waitForHistory()
        XCTAssertEqual(reads.allRowsPageCalls.count, 2)
    }

    func test_bank_beforeTheHouseIsKnown_reloadsNothing() async {
        let (m, reads) = bank()
        m.start()
        reads.settingsListeners.push(.failed(.offline))
        reads.recentAllRowsListeners.push(.loaded([row("a", 100)]))
        m.reloadFailedTotals()
        XCTAssertEqual(reads.allRowsPageCalls.count, 0)
    }

    // MARK: one more try shortly after, when Firestore was not reachable yet

    func test_home_aFailedReload_triesOnceMoreShortlyAfter() async {
        let (m, reads) = home()
        reads.rowsPageResult = .failure(BankError.offline)
        m.start()
        reads.recentRowsListeners.push(.loaded([row("a", 100)]))
        await m.waitForHistory()
        m.reloadFailedTotals()
        await m.waitForReloads()
        XCTAssertEqual(reads.rowsPageCalls.count, 3, "first load, the reload, one more try")
        XCTAssertEqual(m.summary, .failed(.offline))
        reads.rowsPageResult = .success((rows: [row("a", 100)], next: nil))
        m.reloadFailedTotals()
        await m.waitForReloads()
        guard case .loaded = m.summary else { return XCTFail("\(m.summary)") }
    }

    func test_home_theSecondTryRecovers() async {
        let (m, reads) = home()
        reads.rowsPageResult = .failure(BankError.offline)
        m.start()
        reads.recentRowsListeners.push(.loaded([row("a", 100)]))
        await m.waitForHistory()
        reads.enqueueRowsPage(.failure(BankError.offline))
        reads.enqueueRowsPage(.success((rows: [row("a", 100)], next: nil)))
        m.reloadFailedTotals()
        await m.waitForReloads()
        guard case .loaded = m.summary else { return XCTFail("\(m.summary)") }
        XCTAssertEqual(reads.rowsPageCalls.count, 3)
    }

    /// The pause before the second try is held (it ends only by cancellation, like a sleep). The reload fails, then the model stops:
    /// the scheduled second try must be cancelled, so waiting for it ends and nothing more is read.
    func test_home_stoppedBeforeTheSecondTry_cancelsIt_andTriesNothing() async {
        let reads = FakeBankReading()
        let m = HomeModel(identity: robin, accountUid: "member-1", reads: reads, calls: FakeBankCalling(),
                          pause: { _ in try? await Task.sleep(for: .seconds(3600)) })
        reads.rowsPageResult = .failure(BankError.offline)
        m.start()
        reads.recentRowsListeners.push(.loaded([row("a", 100)]))
        await m.waitForHistory()
        m.reloadFailedTotals()
        await m.waitForHistory()   // the reload has failed; the second try now waits on the held pause
        XCTAssertEqual(reads.rowsPageCalls.count, 2, "first load and the reload")
        m.stop()
        let ended = EndedFlag()
        let waiting = Task { @MainActor in await m.waitForReloads(); ended.set() }
        for _ in 0..<200 { await Task.yield() }
        let cancelled = ended.value
        XCTAssertTrue(cancelled, "stopping cancels the scheduled second try")
        if cancelled { await waiting.value }
        XCTAssertEqual(reads.rowsPageCalls.count, 2, "no second try after stop")
    }

    private final class EndedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        var value: Bool { lock.withLock { done } }
        func set() { lock.withLock { done = true } }
    }

    func test_bank_aFailedReload_triesOnceMoreShortlyAfter() async {
        let (m, reads) = bank()
        reads.allRowsPageResult = .failure(BankError.offline)
        await settle(m, reads)
        m.reloadFailedTotals()
        await m.waitForReloads()
        XCTAssertEqual(reads.allRowsPageCalls.count, 3)
        XCTAssertEqual(m.totals, .failed(.offline))
    }

    func test_bank_theSecondTryRecovers() async {
        let (m, reads) = bank()
        reads.allRowsPageResult = .failure(BankError.offline)
        await settle(m, reads)
        reads.enqueueAllRowsPage(.failure(BankError.offline))
        reads.enqueueAllRowsPage(.success((rows: [row("a", 100)], next: nil)))
        m.reloadFailedTotals()
        await m.waitForReloads()
        guard case .loaded = m.totals else { return XCTFail("\(m.totals)") }
    }
}

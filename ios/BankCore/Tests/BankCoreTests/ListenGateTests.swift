import XCTest
@testable import BankCore

/// A clock the test moves by hand.
final class ManualGateScheduler: GateScheduling, @unchecked Sendable {
    private final class Timer: GateTimer, @unchecked Sendable {
        var cancelled = false
        let due: TimeInterval
        let work: @Sendable () -> Void
        init(due: TimeInterval, work: @escaping @Sendable () -> Void) { self.due = due; self.work = work }
        func cancel() { cancelled = true }
    }
    private var now: TimeInterval = 0
    private var timers: [Timer] = []
    private(set) var scheduledCount = 0
    func schedule(after seconds: TimeInterval, _ work: @escaping @Sendable () -> Void) -> GateTimer {
        let t = Timer(due: now + seconds, work: work)
        timers.append(t)
        scheduledCount += 1
        return t
    }
    func advance(_ seconds: TimeInterval) {
        now += seconds
        for t in timers.filter({ !$0.cancelled && $0.due <= now }).sorted(by: { $0.due < $1.due }) {
            t.cancelled = true
            t.work()
        }
    }
    /// Fires every timer whatever its due time or cancelled flag, as a queued callback that outran its cancel would.
    func fireEverythingIgnoringCancel() { timers.forEach { $0.work() } }
}

final class ListenGateTests: XCTestCase {
    typealias Rows = [String]
    private var clock: ManualGateScheduler!
    private var out: [Loadable<Rows>] = []

    override func setUp() {
        clock = ManualGateScheduler()
        out = []
    }

    private func list(grace: TimeInterval = 3) -> ListenGate<Rows> {
        ListenGate(whenAbsent: .loaded([]), grace: grace, scheduler: clock) { [unowned self] in out.append($0) }
    }
    private func doc() -> ListenGate<String> {
        ListenGate(whenAbsent: .failed(.refused("Bank not found.")), scheduler: clock) { [unowned self] v in
            out.append(v.map { [$0] })
        }
    }

    func test_defaultGraceIsThreeSeconds() { XCTAssertEqual(ListenGate<Rows>.defaultGrace, 3) }

    // MARK: lists

    func test_nothingIsDeliveredBeforeAFact() {
        _ = list()
        clock.advance(60)
        XCTAssertTrue(out.isEmpty)
    }

    func test_cacheEmptyThenServerEmpty_isLoadedEmptyWithNoOfflineFlash() {
        let g = list()
        g.receive(.absent(fromCache: true))
        XCTAssertTrue(out.isEmpty, "stays on the loading state")
        clock.advance(1)
        g.receive(.absent(fromCache: false))
        XCTAssertEqual(out, [.loaded([])])
        clock.advance(60)
        XCTAssertEqual(out, [.loaded([])], "the cancelled timer must not fire")
    }

    func test_cacheEmptyThenTimeout_isOffline() {
        let g = list()
        g.receive(.absent(fromCache: true))
        clock.advance(2.9)
        XCTAssertTrue(out.isEmpty)
        clock.advance(0.1)
        XCTAssertEqual(out, [.failed(.offline)])
        _ = g
    }

    func test_cacheEmptyThenTimeoutThenServerRows_recovers() {
        let g = list()
        g.receive(.absent(fromCache: true))
        clock.advance(3)
        g.receive(.present(["a"], fromCache: false))
        XCTAssertEqual(out, [.failed(.offline), .loaded(["a"])])
    }

    func test_cacheEmptyThenTimeoutThenServerEmpty_recoversToEmpty() {
        let g = list()
        g.receive(.absent(fromCache: true))
        clock.advance(3)
        g.receive(.absent(fromCache: false))
        XCTAssertEqual(out, [.failed(.offline), .loaded([])])
    }

    func test_cacheEmptyThenServerRowsBeforeTimeout() {
        let g = list()
        g.receive(.absent(fromCache: true))
        g.receive(.present(["a"], fromCache: false))
        clock.advance(10)
        XCTAssertEqual(out, [.loaded(["a"])])
    }

    func test_cacheRowsShownAtOnce_online_thenServerSameRowsNotRepeated() {
        let g = list()
        g.receive(.present(["a", "b"], fromCache: true))
        XCTAssertEqual(out, [.loaded(["a", "b"])])
        g.receive(.present(["a", "b"], fromCache: false))   // metadata-only change
        XCTAssertEqual(out, [.loaded(["a", "b"])])
        XCTAssertEqual(clock.scheduledCount, 0)
    }

    func test_cacheRowsThenServerDifferentRows() {
        let g = list()
        g.receive(.present(["a"], fromCache: true))
        g.receive(.present(["a", "b"], fromCache: false))
        XCTAssertEqual(out, [.loaded(["a"]), .loaded(["a", "b"])])
    }

    func test_cacheRowsOffline_neverReplacedByError() {
        let g = list()
        g.receive(.present(["a"], fromCache: true))
        clock.advance(60)
        XCTAssertEqual(out, [.loaded(["a"])])
    }

    func test_rowsThenEmptyFromCache_isIgnored() {
        let g = list()
        g.receive(.present(["a"], fromCache: false))
        g.receive(.absent(fromCache: true))
        clock.advance(60)
        XCTAssertEqual(out, [.loaded(["a"])], "no error replaces what is shown, and no timer starts")
        XCTAssertEqual(clock.scheduledCount, 0)
    }

    func test_serverEmptyThenFromCacheEmptyAgain_staysLoadedEmpty() {
        let g = list()
        g.receive(.absent(fromCache: false))
        g.receive(.absent(fromCache: true))   // connection dropped; still the last known truth
        clock.advance(60)
        XCTAssertEqual(out, [.loaded([])])
    }

    func test_serverEmptyFirst_isLoadedEmptyImmediately() {
        let g = list()
        g.receive(.absent(fromCache: false))
        XCTAssertEqual(out, [.loaded([])])
        XCTAssertEqual(clock.scheduledCount, 0)
    }

    func test_repeatedServerEmptyDeliversOnce() {
        let g = list()
        g.receive(.absent(fromCache: false))
        g.receive(.absent(fromCache: false))
        XCTAssertEqual(out, [.loaded([])])
    }

    func test_twoRapidCacheEmptyDeliveries_startOneTimer() {
        let g = list()
        g.receive(.absent(fromCache: true))
        g.receive(.absent(fromCache: true))
        XCTAssertEqual(clock.scheduledCount, 1)
        clock.advance(2)
        g.receive(.absent(fromCache: true))      // does not extend the deadline
        clock.advance(1)
        XCTAssertEqual(out, [.failed(.offline)])
    }

    func test_twoRapidDeliveries_cacheEmptyThenServerEmpty() {
        let g = list()
        g.receive(.absent(fromCache: true))
        g.receive(.absent(fromCache: false))
        clock.advance(60)
        XCTAssertEqual(out, [.loaded([])])
    }

    func test_afterTimeoutFurtherCacheEmptyDoesNotRepeatTheError() {
        let g = list()
        g.receive(.absent(fromCache: true))
        clock.advance(3)
        g.receive(.absent(fromCache: true))
        clock.advance(60)
        XCTAssertEqual(out, [.failed(.offline)])
        XCTAssertEqual(clock.scheduledCount, 1)
    }

    func test_offlineAgainAfterRecovery_keepsTheLoadedList() {
        let g = list()
        g.receive(.absent(fromCache: true))
        clock.advance(3)
        g.receive(.absent(fromCache: false))
        g.receive(.absent(fromCache: true))
        clock.advance(60)
        XCTAssertEqual(out, [.failed(.offline), .loaded([])])
    }

    // MARK: errors

    func test_listenerErrorBeforeAnything_isDeliveredAndCancelsTheTimer() {
        let g = list()
        g.receive(.absent(fromCache: true))
        g.receive(.failure(.refused("This could not be loaded.")))
        clock.advance(60)
        XCTAssertEqual(out, [.failed(.refused("This could not be loaded."))])
    }

    func test_errorThenServerRows_recovers() {
        let g = list()
        g.receive(.failure(.offline))
        g.receive(.present(["a"], fromCache: false))
        XCTAssertEqual(out, [.failed(.offline), .loaded(["a"])])
    }

    func test_sameErrorTwiceDeliversOnce() {
        let g = list()
        g.receive(.failure(.offline))
        g.receive(.failure(.offline))
        XCTAssertEqual(out, [.failed(.offline)])
    }

    func test_cacheEmptyAfterAnErrorIsIgnored() {
        let g = list()
        g.receive(.failure(.refused("x")))
        g.receive(.absent(fromCache: true))
        clock.advance(60)
        XCTAssertEqual(out, [.failed(.refused("x"))])
    }

    // MARK: stop and restart

    func test_stopCancelsTheTimer() {
        let g = list()
        g.receive(.absent(fromCache: true))
        g.stop()
        clock.advance(60)
        XCTAssertTrue(out.isEmpty)
    }

    func test_timerFiringAfterStopDoesNothing_evenIfCancelWasTooLate() {
        let g = list()
        g.receive(.absent(fromCache: true))
        g.stop()
        clock.fireEverythingIgnoringCancel()
        XCTAssertTrue(out.isEmpty)
    }

    func test_factsAfterStopAreIgnored() {
        let g = list()
        g.stop()
        g.receive(.present(["a"], fromCache: false))
        g.receive(.absent(fromCache: false))
        g.receive(.failure(.offline))
        g.receive(.absent(fromCache: true))
        XCTAssertTrue(out.isEmpty)
        XCTAssertEqual(clock.scheduledCount, 0)
    }

    func test_restart_isAFreshGate_andTheOldTimerCannotAffectIt() {
        let old = list()
        old.receive(.absent(fromCache: true))
        old.stop()
        var second: [Loadable<Rows>] = []
        let new = ListenGate<Rows>(whenAbsent: .loaded([]), scheduler: clock) { second.append($0) }
        new.receive(.absent(fromCache: true))
        clock.fireEverythingIgnoringCancel()    // the old gate's callback runs too, as a late one would
        XCTAssertTrue(out.isEmpty, "the stopped gate stays silent")
        XCTAssertEqual(second, [.failed(.offline)], "only the new gate, whose own timer was also swept, acts")
    }

    func test_restart_oldTimerDoesNotShortenTheNewGracePeriod() {
        let old = list()
        old.receive(.absent(fromCache: true))
        clock.advance(2)
        old.stop()
        var second: [Loadable<Rows>] = []
        let new = ListenGate<Rows>(whenAbsent: .loaded([]), scheduler: clock) { second.append($0) }
        new.receive(.absent(fromCache: true))
        clock.advance(1)                         // the old timer would have been due now
        XCTAssertTrue(out.isEmpty)
        XCTAssertTrue(second.isEmpty)
        clock.advance(2)
        XCTAssertEqual(second, [.failed(.offline)])
    }


    func test_restart_deliversTheFirstValueAgainEvenIfEqualToTheOldOne() {
        let old = list()
        old.receive(.absent(fromCache: false))
        old.stop()
        let new = list()
        new.receive(.absent(fromCache: false))
        XCTAssertEqual(out, [.loaded([]), .loaded([])])
    }

    func test_restart_doesNotInheritTheOldOfflineError() {
        let old = list()
        old.receive(.absent(fromCache: true))
        clock.advance(3)
        old.stop()
        out = []
        let new = list()
        new.receive(.absent(fromCache: true))
        XCTAssertTrue(out.isEmpty, "back to the loading state, a fresh grace period")
        clock.advance(3)
        XCTAssertEqual(out, [.failed(.offline)])
    }

    func test_customGrace() {
        let g = list(grace: 10)
        g.receive(.absent(fromCache: true))
        clock.advance(9.9)
        XCTAssertTrue(out.isEmpty)
        clock.advance(0.1)
        XCTAssertEqual(out, [.failed(.offline)])
    }

    // MARK: documents

    func test_docMissingFromCache_waitsThenOffline() {
        let g = doc()
        g.receive(.absent(fromCache: true))
        XCTAssertTrue(out.isEmpty)
        clock.advance(3)
        XCTAssertEqual(out, [.failed(.offline)])
    }

    func test_docMissingFromCacheThenServerMissing_isMissing() {
        let g = doc()
        g.receive(.absent(fromCache: true))
        g.receive(.absent(fromCache: false))
        clock.advance(60)
        XCTAssertEqual(out, [.failed(.refused("Bank not found."))])
    }

    func test_docMissingOnServerFirst_isMissing() {
        let g = doc()
        g.receive(.absent(fromCache: false))
        XCTAssertEqual(out, [.failed(.refused("Bank not found."))])
    }

    func test_docPresentFromCache_shownAtOnce() {
        let g = doc()
        g.receive(.present("bank", fromCache: true))
        g.receive(.present("bank", fromCache: false))
        XCTAssertEqual(out, [.loaded(["bank"])])
    }

    func test_docOfflineThenAppears() {
        let g = doc()
        g.receive(.absent(fromCache: true))
        clock.advance(3)
        g.receive(.present("bank", fromCache: false))
        XCTAssertEqual(out, [.failed(.offline), .loaded(["bank"])])
    }

    func test_docPresentThenMissingFromCacheIsIgnored() {
        let g = doc()
        g.receive(.present("bank", fromCache: false))
        g.receive(.absent(fromCache: true))
        clock.advance(60)
        XCTAssertEqual(out, [.loaded(["bank"])])
    }
}

private extension Loadable {
    func map<U>(_ f: (T) -> U) -> Loadable<U> {
        switch self {
        case .loading: return .loading
        case .loaded(let v): return .loaded(f(v))
        case .failed(let e): return .failed(e)
        }
    }
}

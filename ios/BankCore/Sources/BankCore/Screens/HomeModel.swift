import Foundation
import Observation

/// State of the member Home screen: the account, its pending requests, the five newest rows, and totals
/// computed on the device (the server stores none). A manager viewing a customer uses the same model
/// with `accountUid` set to the customer and cannot cancel.
@MainActor
@Observable
public final class HomeModel {
    public struct Summary: Equatable, Sendable {
        public let deposits: Cents
        public let withdrawals: Cents
        public let interest: Cents
        public init(deposits: Cents, withdrawals: Cents, interest: Cents) {
            self.deposits = deposits; self.withdrawals = withdrawals; self.interest = interest
        }
    }

    /// The totals that come from the ledger; `pending` joins them from the account's held amount.
    struct Totals: Equatable {
        var deposits = 0, withdrawals = 0, interest = 0
        mutating func add(_ row: LedgerRow) {
            guard row.reversedBy == nil else { return }       // a reversed entry no longer counts
            switch (row.type, row.direction) {                // reversal rows have type .reversal and never count
            case (.deposit?, .credit): deposits += row.amount.value
            case (.withdrawal?, .debit): withdrawals += row.amount.value
            case (.interest?, .credit): interest += row.amount.value
            default: break
            }
        }
    }

    public static let recentLimit = 5
    public static let pageSize = 100
    /// The wait before the one more try after a failed reload on reconnect.
    static let reloadRetryDelay: Duration = .seconds(5)

    public private(set) var account: Loadable<Account> = .loading
    public private(set) var pending: Loadable<[WithdrawalRequest]> = .loading
    public private(set) var recent: Loadable<[LedgerRow]> = .loading
    /// Only the rate is shown from it; if it cannot be read the rate is left out, nothing else depends on it.
    public private(set) var bank: Loadable<Bank> = .loading
    public private(set) var cancelling: Set<String> = []
    public private(set) var actionError: BankError?
    /// The request the `actionError` belongs to, so a view can show it beside that row.
    public private(set) var actionErrorRequestId: String?
    @ObservationIgnored private var history: Loadable<Totals> = .loading
    private var historyVersion = 0   // observed: bumping it re-renders `summary`

    /// True when the signed-in person is looking at their own account.
    public var isOwner: Bool { identity.uid == accountUid }
    public var canCancel: Bool { isOwner }
    /// Only the owner, and only with something available to withdraw.
    public var canRequestWithdrawal: Bool {
        guard isOwner, case .loaded(let a) = account else { return false }
        return a.available.value > 0
    }

    /// The entry screen's content for a recent row; a reversal's original is looked up among the recent rows that are loaded.
    public func detail(for row: LedgerRow) -> EntryDetail {
        var loaded: [LedgerRow] = []
        if case .loaded(let rows) = recent { loaded = rows }
        return TransactionsModel.entryDetail(for: row, among: loaded)
    }

    /// "Reverse" is offered in an entry's detail only to a manager, and only for an entry that could be reversed.
    public func canReverse(_ row: LedgerRow) -> Bool { identity.role == .manager && ReverseModel.isReversible(row) }

    /// A fresh request form for the owner, seeded with what is available now; nil when `canRequestWithdrawal` is false.
    public func makeRequestWithdrawalModel() -> RequestWithdrawalModel? {
        guard canRequestWithdrawal, case .loaded(let a) = account else { return nil }
        return RequestWithdrawalModel(available: a.available, calls: calls, reporter: reporter)
    }

    #if DEBUG
    /// Screenshots only: a form whose `available` is forced (so the server, not the form, refuses an amount) and/or whose
    /// calls are wrapped (for example to make the first call time out).
    public func makeRequestWithdrawalModel(forcingAvailable: Cents?, wrapCalls: (BankCalling) -> BankCalling) -> RequestWithdrawalModel? {
        guard canRequestWithdrawal, case .loaded(let a) = account else { return nil }
        return RequestWithdrawalModel(available: forcingAvailable ?? a.available, calls: wrapCalls(calls), reporter: reporter)
    }
    #endif

    /// Deposits, withdrawals and interest from the whole ledger, never from part of it (it is `.failed` if any
    /// page failed or any row could not be read). Pending is not here: it is `pendingAmount`, from the account.
    public var summary: Loadable<Summary> {
        _ = historyVersion
        switch history {
        case .loading: return .loading
        case .failed(let e): return .failed(e)
        case .loaded(let t):
            return .loaded(Summary(deposits: Cents(value: t.deposits), withdrawals: Cents(value: t.withdrawals),
                                   interest: Cents(value: t.interest)))
        }
    }

    /// What is held for pending requests; nil unless the account is loaded.
    public var pendingAmount: Cents? {
        if case .loaded(let a) = account { return a.held }
        return nil
    }

    /// Nil unless the account is loaded: an error must never read as `$0.00`.
    public var balanceText: String? {
        if case .loaded(let a) = account { return Money.format(a.balance) }
        return nil
    }
    /// "2.00% a year", or nil until the bank has loaded.
    public var rateText: String? {
        if case .loaded(let b) = bank { return Money.formatPercent(b.ratePercent) + " a year" }
        return nil
    }
    public var availableText: String? {
        if case .loaded(let a) = account { return Money.format(a.available) }
        return nil
    }

    public let identity: Identity
    public let accountUid: String
    @ObservationIgnored private let reads: BankReading
    @ObservationIgnored private let calls: BankCalling
    @ObservationIgnored private let failures: FailureReporter
    @ObservationIgnored private let reporter: ErrorReporting
    @ObservationIgnored private var listeners: [Listening] = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private let pause: @Sendable (Duration) async -> Void
    @ObservationIgnored private var newestRowId: String??       // nil = nothing seen yet; .some(nil) = seen, no rows
    @ObservationIgnored private var operations: [String: BankOperation<Void>] = [:]
    /// Requests a server-confirmed delivery lacked while something of ours was kept for them (a key, an error, a busy flag)
    /// and none has brought back yet. A request that returns after that is a new appearance (see `startNewAppearance`); an
    /// absence in the device's saved copy is not a leave, so a lost reply is still retried with its key. Nor can a confirmed
    /// delivery that skipped a document prove a leave (the request may be the unreadable one). Survives `stop` and `start`,
    /// as the kept keys do.
    @ObservationIgnored private var departedIds: Set<String> = []
    /// Counts the appearances of each request; a call that started under an older count writes nothing when it ends.
    @ObservationIgnored private var appearances: [String: Int] = [:]

    public init(identity: Identity, accountUid: String, reads: BankReading, calls: BankCalling, reporter: ErrorReporting = NoOpReporter(),
                pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.pause = pause
        self.reporter = reporter
        self.failures = FailureReporter(screen: "home", reporter: reporter)
        self.identity = identity
        self.accountUid = accountUid
        self.reads = reads
        self.calls = calls
    }

    public func start() {
        guard !started else { return }
        started = true
        generation += 1
        let gen = generation
        let uid = accountUid
        newestRowId = nil
        listeners = [
            reads.account(uid: uid) { [weak self] value in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.failures.failed(value, action: "account"); self.account = value }
            },
            reads.bank { [weak self] value in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.failures.failed(value, action: "bank"); self.bank = value }
            },
            reads.requestsListed(uid: uid, status: .pending) { [weak self] value in
                MainActor.assumeIsolated {
                    guard let self, self.live(gen) else { return }
                    self.failures.failed(value, action: "pending")
                    self.pending = value.mapLoaded(\.items)
                    if case .loaded(let l) = value { self.pendingChanged(l) }
                }
            },
            reads.recentRows(uid: uid, limit: Self.recentLimit) { [weak self] value in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.recentChanged(value, gen) }
            },
        ]
        // The ledger is read only after a recentRows snapshot (see recentChanged), so a load always starts after the
        // snapshot whose newest row it must include.
    }

    public func stop() {
        guard started else { return }
        started = false
        generation += 1
        listeners.forEach { $0.stop() }
        listeners = []
        historyTask?.cancel()
        retryTask?.cancel()
    }

    /// Starts everything again from the loading state (after an error).
    public func retry() {
        stop()
        account = .loading
        pending = .loading
        recent = .loading
        bank = .loading
        setHistory(.loading)
        start()
    }

    /// The connection or the session came back: read the totals again if their last load failed, and only then. A second call
    /// while that load runs does nothing (the state is `.loading` again). Without a first snapshot there is no baseline to read
    /// against; that snapshot starts the load by itself.
    /// If that reload fails too (Firestore is often not reachable the moment the path returns), it is tried once more shortly after.
    public func reloadFailedTotals() { reload(retryOnce: true) }

    private func reload(retryOnce: Bool) {
        guard started, case .failed = history, newestRowId != nil else { return }
        retryTask?.cancel()
        setHistory(.loading)
        loadHistory(generation, retryOnce: retryOnce)
    }

    private func scheduleOneMoreTry(_ gen: Int) {
        retryTask?.cancel()
        retryTask = Task { [weak self, pause] in
            await pause(Self.reloadRetryDelay)
            guard !Task.isCancelled, let self, self.live(gen) else { return }
            self.reload(retryOnce: false)
        }
    }

    private func pendingChanged(_ list: Listed<WithdrawalRequest>) {
        let now = Set(list.items.map(\.id))
        if list.confirmed, list.skipped == 0 {
            let kept = Set(operations.keys).union(cancelling)
                .union(actionErrorRequestId.map { [$0] } ?? [])
            departedIds.formUnion(kept.subtracting(now))
        }
        for id in departedIds.intersection(now) { departedIds.remove(id); startNewAppearance(id) }
    }

    /// The request is waiting again after leaving: the kept key, the error and the busy state of the earlier appearance are
    /// dropped, and its call, if still out, no longer writes anything.
    private func startNewAppearance(_ id: String) {
        appearances[id, default: 0] += 1
        operations[id] = nil
        cancelling.remove(id)
        if actionErrorRequestId == id { actionError = nil; actionErrorRequestId = nil }
    }

    public func cancel(_ request: WithdrawalRequest) async {
        guard canCancel, !cancelling.contains(request.id) else { return }
        let id = request.id
        let appearance = appearances[id, default: 0]
        let op = operations[id] ?? BankOperation<Void>(delays: []) { [calls] key in
            try await calls.cancelWithdrawalRequest(key: key, requestId: id)
        }
        operations[id] = op
        cancelling.insert(id)
        actionError = nil
        actionErrorRequestId = nil
        do {
            try await op.send()
            guard appearances[id, default: 0] == appearance else { return }
            operations[id] = nil
        } catch {
            failures.failed(error, action: "cancel")
            guard appearances[id, default: 0] == appearance else { return }
            let e = (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again.")
            // A refusal is final: the next attempt is a new action. If the outcome is unknown the next tap reuses the key.
            if case .refused = e { operations[id] = nil }
            actionError = e
            actionErrorRequestId = id
        }
        cancelling.remove(id)
    }

    /// Lets a test wait for a reload and the one more try after a failed one.
    func waitForReloads() async {
        await waitForHistory()
        if let t = retryTask { await t.value; await waitForHistory() }
    }

    /// Lets a test wait for the ledger load that is running.
    func waitForHistory() async {
        while let t = historyTask {
            await t.value
            if historyTask == t { break }
        }
    }

    // MARK: - Private

    private func live(_ gen: Int) -> Bool { gen == generation && started }

    private func setHistory(_ value: Loadable<Totals>) {
        history = value
        historyVersion += 1
    }

    private func recentChanged(_ value: Loadable<[LedgerRow]>, _ gen: Int) {
        recent = value
        failures.failed(value, action: "recent")
        guard case .loaded(let rows) = value else {
            // Without a snapshot there is no baseline to read the ledger against.
            if case .failed(let e) = value, newestRowId == nil { historyTask?.cancel(); setHistory(.failed(e)) }
            return
        }
        let newest = rows.first?.id
        defer { newestRowId = .some(newest) }
        // Load on the first snapshot and whenever the newest row changes (an entry or a reversal was added).
        if let seen = newestRowId, seen == newest { return }
        loadHistory(gen)
    }

    /// Reads every page of the ledger. Nothing is published until the last page has arrived.
    private func loadHistory(_ gen: Int, retryOnce: Bool = false) {
        historyTask?.cancel()
        let uid = accountUid
        let reads = self.reads
        historyTask = Task { [weak self] in
            var totals = Totals()
            var skipped = 0
            var result: Loadable<Totals>
            do {
                var cursor: LedgerCursor?
                repeat {
                    let page = try await reads.rowsPage(uid: uid, after: cursor, limit: Self.pageSize)
                    try Task.checkCancellation()
                    page.rows.forEach { totals.add($0) }
                    skipped += page.skipped
                    self?.failures.skipped(count: page.skipped, details: page.skippedFailures, action: "history", fallbackCollection: "transactions")
                    cursor = page.next
                } while cursor != nil
                result = skipped == 0 ? .loaded(totals)
                    : .failed(.retryable(code: "incomplete-history", message: "Some history could not be read."))
            } catch is CancellationError {
                return
            } catch {
                self?.failures.failed(error, action: "history")
                result = .failed((error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again."))
            }
            guard !Task.isCancelled, let self, self.live(gen) else { return }
            self.setHistory(result)
            if retryOnce, case .failed = result { self.scheduleOneMoreTry(gen) }
        }
    }
}

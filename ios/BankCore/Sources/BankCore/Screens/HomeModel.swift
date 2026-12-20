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
        public let pending: Cents
        public init(deposits: Cents, withdrawals: Cents, interest: Cents, pending: Cents) {
            self.deposits = deposits; self.withdrawals = withdrawals
            self.interest = interest; self.pending = pending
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

    /// Totals from the whole ledger, never from part of it. Failed if the history or the account failed.
    public var summary: Loadable<Summary> {
        _ = historyVersion
        switch (history, account) {
        case (.failed(let e), _): return .failed(e)
        case (_, .failed(let e)): return .failed(e)
        case (.loaded(let t), .loaded(let a)):
            return .loaded(Summary(deposits: Cents(value: t.deposits), withdrawals: Cents(value: t.withdrawals),
                                   interest: Cents(value: t.interest), pending: a.held))
        default: return .loading
        }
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
    @ObservationIgnored private var listeners: [Listening] = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var newestRowId: String??       // nil = nothing seen yet; .some(nil) = seen, no rows
    @ObservationIgnored private var operations: [String: BankOperation<Void>] = [:]

    public init(identity: Identity, accountUid: String, reads: BankReading, calls: BankCalling) {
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
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.account = value }
            },
            reads.bank { [weak self] value in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.bank = value }
            },
            reads.requests(uid: uid, status: .pending) { [weak self] value in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.pending = value }
            },
            reads.recentRows(uid: uid, limit: Self.recentLimit) { [weak self] value in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.recentChanged(value, gen) }
            },
        ]
        loadHistory(gen)
    }

    public func stop() {
        guard started else { return }
        started = false
        generation += 1
        listeners.forEach { $0.stop() }
        listeners = []
        historyTask?.cancel()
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

    public func cancel(_ request: WithdrawalRequest) async {
        guard canCancel, !cancelling.contains(request.id) else { return }
        let id = request.id
        let op = operations[id] ?? BankOperation<Void> { [calls] key in
            try await calls.cancelWithdrawalRequest(key: key, requestId: id)
        }
        operations[id] = op
        cancelling.insert(id)
        actionError = nil
        actionErrorRequestId = nil
        do {
            try await op.send()
            operations[id] = nil
        } catch {
            let e = (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again.")
            // A refusal is final: the next attempt is a new action. If the outcome is unknown the next tap reuses the key.
            if case .refused = e { operations[id] = nil }
            actionError = e
            actionErrorRequestId = id
        }
        cancelling.remove(id)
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
        guard case .loaded(let rows) = value else { return }
        let newest = rows.first?.id
        defer { newestRowId = .some(newest) }
        // The first delivery only sets the baseline; a later change in the newest row means a new entry.
        guard let seen = newestRowId, seen != newest else { return }
        loadHistory(gen)
    }

    /// Reads every page of the ledger. Nothing is published until the last page has arrived.
    private func loadHistory(_ gen: Int) {
        historyTask?.cancel()
        let uid = accountUid
        let reads = self.reads
        if case .loaded = history {} else { setHistory(.loading) }
        historyTask = Task { [weak self] in
            var totals = Totals()
            var result: Loadable<Totals>
            do {
                var cursor: LedgerCursor?
                repeat {
                    let page = try await reads.rowsPage(uid: uid, after: cursor, limit: Self.pageSize)
                    try Task.checkCancellation()
                    page.rows.forEach { totals.add($0) }
                    cursor = page.next
                } while cursor != nil
                result = .loaded(totals)
            } catch is CancellationError {
                return
            } catch {
                result = .failed((error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again."))
            }
            guard !Task.isCancelled, let self, self.live(gen) else { return }
            self.setHistory(result)
        }
    }
}

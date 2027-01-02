import Foundation
import Observation

/// The manager's Home: a summary of the whole bank, for customers only. The house account (the bank's own money) is left
/// out of every figure, so nothing is totalled until the settings have said which account that is.
/// - held: the balances of the customers' accounts, and how many customers there are;
/// - totals: deposits, withdrawals, interest (and fees when there are any) for this month and all time, computed on the
///   device from every page of the ledger; a failed page or an unreadable row makes it `.failed`, never a partial sum;
/// - waiting: pending requests (count and amount) and pending rate proposals;
/// - recent: the newest customer rows of the bank, five at first and ten more each time "Show more" is used.
/// Manager only: `start()` does nothing for a member.
@MainActor
@Observable
public final class BankSummaryModel {
    public struct Column: Equatable, Sendable {
        public var deposits = Cents(value: 0)
        public var withdrawals = Cents(value: 0)
        public var interest = Cents(value: 0)
        public var fees = Cents(value: 0)
        public init() {}
    }

    public struct Totals: Equatable, Sendable {
        public var month = Column()
        public var allTime = Column()
        public init() {}
    }

    public struct RecentItem: Equatable, Sendable {
        public let row: LedgerRow
        public let name: String
    }

    public static let recentLimit = 5
    /// How many more rows each "Show more" adds.
    public static let recentStep = 10
    /// The wait before the one more try after a failed reload on reconnect.
    static let reloadRetryDelay: Duration = .seconds(5)
    public static let defaultPageSize = 100
    /// A person's name when their account is not loaded (the same words Settings uses).
    public static let unknownName = SettingsModel.unknownAccountName

    public private(set) var held: Loadable<(total: Cents, customers: Int)> = .loading
    public private(set) var totals: Loadable<Totals> = .loading
    public private(set) var waiting: Loadable<(requests: Int, requestsTotal: Cents, rateProposals: Int)> = .loading
    public private(set) var recent: Loadable<[RecentItem]> = .loading
    /// True when more customer rows have arrived than are shown (the recent listener asks for one more than it shows).
    public private(set) var canShowMoreRecent = false
    /// True from "Show more" until the larger listener has delivered its first rows; the rows shown stay meanwhile.
    public private(set) var isLoadingMoreRecent = false
    /// Why the last "Show more" failed; cleared by the next try, by its success and by `start()`.
    public private(set) var moreRecentError: BankError?
    /// True when any counted entry in the ledger is a fee.
    public private(set) var showsFees = false
    private var bank: Loadable<Bank> = .loading
    /// The lines under "Waiting on you" for pending requests / rate proposals the listeners skipped (nil when none, or not loaded).
    /// Never "Nothing waiting." while one is shown.
    public var unreadableWaitingTexts: (requests: String?, rateProposals: String?) {
        var r: String?, c: String?
        if case .loaded = requestsState { r = DisplayText.couldNotBeRead(requestsSkipped, one: "request", many: "requests") }
        if case .loaded = ratesState { c = DisplayText.couldNotBeRead(ratesSkipped, one: "rate proposal", many: "rate proposals") }
        return (r, c)
    }

    /// "2.00% a year" (the sidebar's words), or nil until the bank has loaded.
    public var rateText: String? {
        if case .loaded(let b) = bank { return Money.formatPercent(b.ratePercent) + " a year" }
        return nil
    }
    /// "Rate 2.00%" for the summary's header, or nil until the bank has loaded.
    public var headerRateText: String? {
        if case .loaded(let b) = bank { return "Rate " + Money.formatPercent(b.ratePercent) }
        return nil
    }

    public let identity: Identity
    @ObservationIgnored private let reads: BankReading
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private let pageSize: Int
    @ObservationIgnored private let failures: FailureReporter
    @ObservationIgnored private var listeners: [Listening] = []
    /// The recent listener, and the larger one that replaces it once it has delivered. Each has a token; a delivery whose token
    /// is neither of the current two (a listener stopped or replaced) is ignored.
    @ObservationIgnored private var recentListener: Listening?
    @ObservationIgnored private var moreListener: Listening?
    @ObservationIgnored private var recentToken = 0
    @ObservationIgnored private var activeRecentToken = 0
    @ObservationIgnored private var moreToken = 0
    @ObservationIgnored private var shownRecent = BankSummaryModel.recentLimit
    @ObservationIgnored private var moreShown = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private let pause: @Sendable (Duration) async -> Void
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var accountsState: Loadable<[Account]> = .loading
    /// How many accounts the accounts listener could not read; any makes the held total and customer count unknown.
    @ObservationIgnored private var accountsSkipped = 0
    private var requestsSkipped = 0   // observed: `unreadableWaitingTexts` reads them
    private var ratesSkipped = 0
    @ObservationIgnored private var settingsState: Loadable<BankSettings> = .loading
    @ObservationIgnored private var requestsState: Loadable<[WithdrawalRequest]> = .loading
    @ObservationIgnored private var ratesState: Loadable<[RateChange]> = .loading
    @ObservationIgnored private var rawRecent: Loadable<[LedgerRow]> = .loading
    @ObservationIgnored private var houseUid: String?
    @ObservationIgnored private var lastPassMonth: DateComponents?   // the Chicago year and month the latest pass used for "this month"
    @ObservationIgnored private var loadedNewest: String??     // nil = no load yet; .some(nil) = loaded with no rows seen

    public init(identity: Identity, reads: BankReading, now: @escaping () -> Date = { Date() },
                timeZone: TimeZone = TimeZone(identifier: "America/Chicago")!, pageSize: Int = BankSummaryModel.defaultPageSize,
                reporter: ErrorReporting = NoOpReporter(),
                pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.identity = identity
        self.reads = reads
        self.now = now
        self.timeZone = timeZone
        self.pause = pause
        self.pageSize = max(pageSize, 1)
        self.failures = FailureReporter(screen: "bank-summary", reporter: reporter)
    }

    public func start() {
        guard identity.role == .manager, !started else { return }
        started = true
        generation += 1
        let gen = generation
        loadedNewest = nil
        lastPassMonth = nil
        shownRecent = Self.recentLimit
        isLoadingMoreRecent = false
        moreRecentError = nil
        canShowMoreRecent = false
        listeners = [
            reads.accountsListed { [weak self] value in
                MainActor.assumeIsolated {
                    guard let self, self.live(gen) else { return }
                    self.failures.failed(value, action: "accounts")
                    self.accountsState = value.mapLoaded(\.items)
                    if case .loaded(let l) = value { self.accountsSkipped = l.skipped } else { self.accountsSkipped = 0 }
                    self.rebuild()
                }
            },
            reads.settings { [weak self] value in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.settingsChanged(value, gen) }
            },
            reads.bank { [weak self] value in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.failures.failed(value, action: "bank"); self.bank = value }
            },
            reads.pendingRequestsListed { [weak self] value in
                MainActor.assumeIsolated {
                    guard let self, self.live(gen) else { return }
                    self.failures.failed(value, action: "pending")
                    self.requestsState = value.mapLoaded(\.items)
                    if case .loaded(let l) = value { self.requestsSkipped = l.skipped } else { self.requestsSkipped = 0 }
                    self.rebuild()
                }
            },
            reads.pendingRateChangesListed { [weak self] value in
                MainActor.assumeIsolated {
                    guard let self, self.live(gen) else { return }
                    self.failures.failed(value, action: "rates")
                    self.ratesState = value.mapLoaded(\.items)
                    if case .loaded(let l) = value { self.ratesSkipped = l.skipped } else { self.ratesSkipped = 0 }
                    self.rebuild()
                }
            },
        ]
        recentToken += 1
        activeRecentToken = recentToken
        startRecentListener(limit: shownRecent + 1, gen: gen, token: recentToken)
        // The ledger is read only after a recent snapshot and the house uid are both known (see `triggerHistory`).
    }

    public func stop() {
        guard started else { return }
        started = false
        generation += 1
        listeners.forEach { $0.stop() }
        listeners = []
        recentListener?.stop(); recentListener = nil
        moreListener?.stop(); moreListener = nil
        activeRecentToken = 0; moreToken = 0
        isLoadingMoreRecent = false
        historyTask?.cancel()
        retryTask?.cancel()
    }

    /// Adds `recentStep` rows to the list. A listener with the larger limit starts; the rows shown stay until it delivers, and
    /// then the old listener is stopped. Does nothing while a "Show more" is loading.
    public func showMoreRecent() {
        guard started, canShowMoreRecent, !isLoadingMoreRecent else { return }
        let gen = generation
        recentToken += 1
        moreToken = recentToken
        moreShown = shownRecent + Self.recentStep
        isLoadingMoreRecent = true
        moreRecentError = nil
        startRecentListener(limit: moreShown + 1, gen: gen, token: recentToken)
    }

    /// Starts a recent listener and keeps its handle where its token says it belongs. A listener may answer inside this call,
    /// before the handle exists; by the time it returns, its token tells whether it is the current one, the one loading, or
    /// neither (then it is stopped).
    private func startRecentListener(limit: Int, gen: Int, token: Int) {
        let handle = reads.recentAllRows(limit: limit) { [weak self] value in
            MainActor.assumeIsolated {
                guard let self, self.live(gen) else { return }
                if token == self.activeRecentToken { self.recentChanged(value, gen) }
                else if token == self.moreToken { self.moreRecentChanged(value, gen) }
            }
        }
        if token == moreToken { moreListener = handle }
        else if token == activeRecentToken { recentListener = handle }
        else { handle.stop() }
    }

    /// The larger listener's answers: loaded replaces the old listener; a failure drops it and leaves the rows as they were;
    /// loading changes nothing (the rows shown are never blanked).
    private func moreRecentChanged(_ value: Loadable<[LedgerRow]>, _ gen: Int) {
        switch value {
        case .loading: return
        case .failed:
            failures.failed(value, action: "recent")
            if case .failed(let e) = value { moreRecentError = e }
            moreListener?.stop(); moreListener = nil
            moreToken = 0
            isLoadingMoreRecent = false
        case .loaded:
            recentListener?.stop()
            recentListener = moreListener; moreListener = nil
            activeRecentToken = moreToken; moreToken = 0
            shownRecent = moreShown
            isLoadingMoreRecent = false
            moreRecentError = nil
            recentChanged(value, gen)
        }
    }

    /// Starts everything again from the loading state (after an error).
    public func retry() {
        stop()
        accountsState = .loading
        accountsSkipped = 0
        requestsSkipped = 0
        ratesSkipped = 0
        settingsState = .loading
        requestsState = .loading
        ratesState = .loading
        rawRecent = .loading
        canShowMoreRecent = false
        houseUid = nil
        bank = .loading
        showsFees = false
        setTotals(.loading)
        rebuild()
        start()
    }

    /// Lets a test wait for a reload and the one more try after a failed one.
    func waitForReloads() async {
        await waitForHistory()
        if let t = retryTask { await t.value; await waitForHistory() }
    }

    /// The connection or the session came back: total the ledger again if the last load failed, and only then. A second call while
    /// that load runs does nothing (the totals are `.loading` again).
    /// If that reload fails too (Firestore is often not reachable the moment the path returns), it is tried once more shortly after.
    public func reloadFailedTotals() { reload(retryOnce: true) }

    private func reload(retryOnce: Bool) {
        guard started, case .failed = totals, let house = houseUid, case .loaded = rawRecent else { return }
        retryTask?.cancel()
        setTotals(.loading)
        loadHistory(generation, house: house, retryOnce: retryOnce)
    }

    private func scheduleOneMoreTry(_ gen: Int) {
        retryTask?.cancel()
        retryTask = Task { [weak self, pause] in
            await pause(Self.reloadRetryDelay)
            guard !Task.isCancelled, let self, self.live(gen) else { return }
            self.reload(retryOnce: false)
        }
    }

    /// The app became active. "This month" moves on at the Chicago month boundary without any new row, so when the month
    /// is no longer the one the latest pass used, the ledger is totalled again. Listeners are not restarted; nothing
    /// happens while stopped, before the house is known, or in the same month.
    public func sceneBecameActive() {
        guard started, let house = houseUid, case .loaded = rawRecent else { return }
        if let last = lastPassMonth, last == currentMonth(now()) { return }
        loadHistory(generation, house: house)
    }

    private func currentMonth(_ date: Date) -> DateComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.dateComponents([.year, .month], from: date)
    }

    /// The entry screen's content for a row of the recent list.
    public func detail(for row: LedgerRow) -> EntryDetail {
        var rows: [LedgerRow] = []
        if case .loaded(let all) = rawRecent { rows = all }
        return TransactionsModel.entryDetail(for: row, among: rows)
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

    private func setTotals(_ value: Loadable<Totals>) { totals = value }

    private func settingsChanged(_ value: Loadable<BankSettings>, _ gen: Int) {
        failures.failed(value, action: "settings")
        settingsState = value
        if case .loaded(let s) = value { houseUid = s.houseAccountUid }
        if houseUid == nil, case .failed(let e) = value { historyTask?.cancel(); setTotals(.failed(e)) }
        rebuild()
        triggerHistory(gen)
    }

    private func recentChanged(_ value: Loadable<[LedgerRow]>, _ gen: Int) {
        failures.failed(value, action: "recent")
        if case .loading = value, case .loaded = rawRecent { return }   // never blank the rows shown (they feed the entry screen and the history trigger)
        rawRecent = value
        rebuild()
        if case .failed(let e) = value, loadedNewest == nil { historyTask?.cancel(); setTotals(.failed(e)); return }
        triggerHistory(gen)
    }

    /// Reads the ledger once the house is known and a first recent snapshot is in, then again whenever the newest row
    /// changes (an entry or a reversal was added): a load always starts after the snapshot whose newest row it must include.
    private func triggerHistory(_ gen: Int) {
        guard let house = houseUid, case .loaded(let rows) = rawRecent else { return }
        let newest = rows.first?.id
        if let seen = loadedNewest, seen == newest { return }
        loadedNewest = .some(newest)
        loadHistory(gen, house: house)
    }

    private func rebuild() {
        // held
        switch (accountsState, houseUid, settingsState) {
        case (.failed(let e), _, _): held = .failed(e)
        case (.loaded, _?, _) where accountsSkipped > 0:
            // Never a total or a count that looks complete when an account could not be read (the next good delivery fixes it).
            held = .failed(.retryable(code: "incomplete-accounts", message: "Some accounts could not be read."))
        case (.loaded(let all), let house?, _):
            let customers = all.filter { $0.id != house }
            held = .loaded((total: Cents(value: customers.reduce(0) { $0 + $1.balance.value }), customers: customers.count))
        case (_, nil, .failed(let e)): held = .failed(e)
        default: held = .loading
        }
        // waiting
        switch (requestsState, ratesState) {
        case (.failed(let e), _), (_, .failed(let e)): waiting = .failed(e)
        case (.loaded(let r), .loaded(let c)):
            waiting = .loaded((requests: r.count, requestsTotal: Cents(value: r.reduce(0) { $0 + $1.amount.value }), rateProposals: c.count))
        default: waiting = .loading
        }
        // recent
        switch (rawRecent, houseUid, settingsState) {
        case (.failed(let e), _, _): recent = .failed(e); canShowMoreRecent = false
        case (_, nil, .failed(let e)): recent = .failed(e); canShowMoreRecent = false
        case (.loaded(let rows), let house?, _):
            // Names come from the accounts: wait for them once, unless they cannot be read (then the rows show without names).
            if case .loading = accountsState { recent = .loading; canShowMoreRecent = false; return }
            var names: [String: String] = [:]
            if case .loaded(let all) = accountsState {
                for a in all {
                    let n = a.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                    names[a.id] = n.isEmpty ? a.email : n
                }
            }
            let customerRows = rows.filter { $0.userId != house }
            canShowMoreRecent = customerRows.count > shownRecent
            recent = .loaded(customerRows.prefix(shownRecent)
                .map { RecentItem(row: $0, name: names[$0.userId] ?? Self.unknownName) })
        default: recent = .loading; canShowMoreRecent = false
        }
    }

    private struct Tally { var totals = Totals(); var hasFees = false }

    private func add(_ row: LedgerRow, to result: inout Tally, inMonth: Bool) {
        guard row.reversedBy == nil, row.reverses == nil else { return }   // a reversed entry no longer counts, nor does a reversal row, whatever its type
        func apply(_ column: inout Column) {
            switch (row.type, row.direction) {                // reversal rows have type .reversal and never count
            case (.deposit?, .credit): column.deposits = Cents(value: column.deposits.value + row.amount.value)
            case (.withdrawal?, .debit): column.withdrawals = Cents(value: column.withdrawals.value + row.amount.value)
            case (.interest?, .credit): column.interest = Cents(value: column.interest.value + row.amount.value)
            case (.serviceCharge?, .debit), (.bankfee?, .debit):
                column.fees = Cents(value: column.fees.value + row.amount.value)
            default: break
            }
        }
        switch (row.type, row.direction) {
        case (.serviceCharge?, .debit), (.bankfee?, .debit): result.hasFees = true
        default: break
        }
        apply(&result.totals.allTime)
        if inMonth { apply(&result.totals.month) }
    }

    /// Reads every page of the ledger. Nothing is published until the last page has arrived.
    private func loadHistory(_ gen: Int, house: String, retryOnce: Bool = false) {
        historyTask?.cancel()
        let reads = self.reads
        let limit = pageSize
        let zone = timeZone
        let current = now()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let thisMonth = calendar.dateComponents([.year, .month], from: current)
        lastPassMonth = thisMonth
        historyTask = Task { [weak self] in
            var result = Tally()
            var skipped = 0
            var outcome: Loadable<Totals>
            do {
                var cursor: LedgerCursor?
                repeat {
                    let page = try await reads.allRowsPage(after: cursor, limit: limit)
                    try Task.checkCancellation()
                    for row in page.rows where row.userId != house {
                        let inMonth = calendar.dateComponents([.year, .month], from: row.timestamp) == thisMonth
                        self?.add(row, to: &result, inMonth: inMonth)
                    }
                    skipped += page.skipped
                    self?.failures.skipped(count: page.skipped, details: page.skippedFailures, action: "history", fallbackCollection: "transactions")
                    cursor = page.next
                } while cursor != nil
                outcome = skipped == 0 ? .loaded(result.totals)
                    : .failed(.retryable(code: "incomplete-history", message: "Some history could not be read."))
            } catch is CancellationError {
                return
            } catch {
                self?.failures.failed(error, action: "history")
                outcome = .failed((error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again."))
            }
            guard !Task.isCancelled, let self, self.live(gen) else { return }
            self.showsFees = result.hasFees && skipped == 0
            self.setTotals(outcome)
            if retryOnce, case .failed = outcome { self.scheduleOneMoreTry(gen) }
        }
    }
}

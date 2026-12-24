import Foundation
import Observation

/// One month of the history, by the Central-time `businessDate` of its rows.
public struct MonthSection: Equatable, Identifiable, Sendable {
    /// "2026-12"
    public let id: String
    /// "December 2026"
    public let title: String
    /// In the order the server gave them (newest posted first).
    public let rows: [LedgerRow]
}

/// What the entry screen shows. Only fields the ledger row has: who entered it is not shown (the row carries a
/// manager's uid, not a name).
public struct EntryDetail: Equatable, Sendable {
    public let row: LedgerRow
    public let title: String
    /// "+$12.00" / "-$12.00"
    public let amountText: String
    public let isCredit: Bool
    public let isReversed: Bool
    /// "Nov 19, 2026"
    public let dateText: String
    public let descriptionText: String?
    /// The old bank's original comment, verbatim; nil (row hidden) when there is none or it is only whitespace.
    public let originalCommentText: String?
    /// A reversal's reason; for a reversed entry, the reason given when it was reversed (if that row is loaded).
    public let reasonText: String?
    /// "$988.54" or "-$12.50"; nil when the server gave none.
    public let balanceAfterText: String?
}

/// The full history of one account, newest first, read a page at a time (30 rows). The member's Transactions tab
/// uses it with their own uid; a manager's customer screen reuses it with the customer's.
@MainActor
@Observable
public final class TransactionsModel {
    public static let pageSize = 30
    public static let skippedNotice = "Some entries could not be shown."

    public private(set) var sections: Loadable<[MonthSection]> = .loading
    /// More pages exist (the last page had a cursor). Stays true after a failed `loadMore()` so the retry row can show.
    public private(set) var hasMore = false
    public private(set) var isLoadingMore = false
    /// The failure of the latest `loadMore()`; rows stay.
    public private(set) var loadMoreError: BankError?
    /// The failure of the latest pull to refresh; the old rows stay.
    public private(set) var refreshError: BankError?
    /// A page had rows that could not be read: the list is not the whole history.
    public private(set) var hasSkippedRows = false

    /// True only when a server page really came back empty (no rows, none unreadable).
    public var isEmpty: Bool {
        if case .loaded(let s) = sections { return s.isEmpty && !hasSkippedRows }
        return false
    }

    public let identity: Identity
    public let accountUid: String
    @ObservationIgnored private let reads: BankReading
    @ObservationIgnored private let failures: FailureReporter
    @ObservationIgnored private var rows: [LedgerRow] = []
    @ObservationIgnored private var seen: Set<String> = []
    @ObservationIgnored private var cursor: LedgerCursor?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// A first page (start, retry, refresh) is awaited: the old cursor must not be used until it has arrived.
    @ObservationIgnored private var isReloading = false

    /// How many rows are loaded.
    public var rowCount: Int { if case .loaded(let s) = sections { return s.reduce(0) { $0 + $1.rows.count } }; return 0 }

    public init(identity: Identity, accountUid: String, reads: BankReading, reporter: ErrorReporting = NoOpReporter()) {
        self.failures = FailureReporter(screen: "transactions", reporter: reporter)
        self.identity = identity
        self.accountUid = accountUid
        self.reads = reads
    }

    /// Reads the first page (once; later calls do nothing until `stop()`).
    public func start() {
        guard !started else { return }
        started = true
        generation += 1
        let gen = generation
        isReloading = true
        loadTask = Task { [weak self] in await self?.loadFirstPage(gen) }
    }

    /// Drops whatever is in flight; a page that arrives later is ignored.
    public func stop() {
        guard started else { return }
        started = false
        generation += 1
        isLoadingMore = false
        isReloading = false
        loadTask?.cancel()
    }

    /// After a first-page error: back to loading, then the first page again.
    public func retry() {
        guard started else { start(); return }
        generation += 1
        let gen = generation
        isLoadingMore = false
        isReloading = true
        loadTask?.cancel()
        rows = []; seen = []; cursor = nil; hasMore = false; hasSkippedRows = false
        loadMoreError = nil; refreshError = nil
        sections = .loading
        loadTask = Task { [weak self] in await self?.loadFirstPage(gen) }
    }

    /// Pull to refresh: the first page again; the old rows stay on screen until it arrives. After a failed first page
    /// this is the same as `retry()`.
    public func refresh() async {
        guard started else { return }
        if case .loaded = sections {} else { retry(); await waitForLoad(); return }
        generation += 1
        let gen = generation
        isLoadingMore = false
        isReloading = true
        loadTask?.cancel()
        refreshError = nil
        do {
            let page = try await reads.rowsPage(uid: accountUid, after: nil, limit: Self.pageSize)
            guard live(gen) else { return }
            rows = []; seen = []
            append(page)
            loadMoreError = nil
            hasSkippedRows = page.skipped > 0
            isReloading = false
        } catch {
            guard live(gen) else { return }
            isReloading = false
            failures.failed(error, action: "refresh")
            refreshError = Self.bankError(error)
        }
    }

    /// The next page, when the last row appears or "Load more" is pressed (also the retry after a failure).
    /// Does nothing while another load is running or when there is no next page.
    public func loadMore() async {
        guard started, hasMore, !isLoadingMore, !isReloading, let after = cursor, case .loaded = sections else { return }
        isLoadingMore = true
        loadMoreError = nil
        let gen = generation
        do {
            let page = try await reads.rowsPage(uid: accountUid, after: after, limit: Self.pageSize)
            guard live(gen) else { return }
            append(page)
            if page.skipped > 0 { hasSkippedRows = true }
        } catch is CancellationError {
            guard live(gen) else { return }
        } catch {
            guard live(gen) else { return }
            failures.failed(error, action: "loadMore")
            loadMoreError = Self.bankError(error)
        }
        isLoadingMore = false
    }

    /// The entry screen's content for a row of this list.
    public func detail(for row: LedgerRow) -> EntryDetail { Self.entryDetail(for: row, among: rows) }

    /// The entry screen's content for a row, with `rows` the other rows that are loaded (a reversal's original is looked up there).
    public static func entryDetail(for row: LedgerRow, among rows: [LedgerRow]) -> EntryDetail {
        var description = row.descriptionText
        var reason: String?
        if row.type == .reversal {
            reason = row.descriptionText
            if let id = row.reverses, let original = rows.first(where: { $0.id == id }) {
                description = "Reversal of " + (original.descriptionText ?? original.displayTitle)
            } else {
                description = "Reversal of an earlier entry"
            }
        } else if let id = row.reversedBy {
            reason = rows.first(where: { $0.id == id })?.descriptionText
        }
        return EntryDetail(
            row: row, title: row.displayTitle,
            amountText: Money.formatSigned(row.amount, direction: row.direction),
            isCredit: row.direction == .credit, isReversed: row.isReversed,
            dateText: DisplayText.longDate(businessDate: row.businessDate) ?? row.businessDate,
            descriptionText: description,
            originalCommentText: row.legacyComment.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 },
            reasonText: reason,
            balanceAfterText: row.balanceAfter.map { Money.format($0) })
    }

    /// Lets a test wait for the first-page load that is running.
    func waitForLoad() async {
        while let t = loadTask {
            await t.value
            if loadTask == t { break }
        }
    }

    // MARK: - Private

    private func live(_ gen: Int) -> Bool { gen == generation && started }

    private static func bankError(_ error: Error) -> BankError {
        (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again.")
    }

    private func loadFirstPage(_ gen: Int) async {
        do {
            let page = try await reads.rowsPage(uid: accountUid, after: nil, limit: Self.pageSize)
            guard !Task.isCancelled, live(gen) else { return }
            rows = []; seen = []
            hasSkippedRows = page.skipped > 0
            append(page)
            isReloading = false
        } catch {
            guard !Task.isCancelled, live(gen) else { return }
            isReloading = false
            failures.failed(error, action: "firstPage")
            sections = .failed(Self.bankError(error))
        }
    }

    /// Adds a page, skipping rows already shown (rows of one transfer share a timestamp, so a page boundary can repeat one).
    private func append(_ page: LedgerPage) {
        failures.skipped(count: page.skipped, details: page.skippedFailures, action: "skipped", fallbackCollection: "transactions")
        for r in page.rows where seen.insert(r.id).inserted { rows.append(r) }
        cursor = page.next
        hasMore = page.next != nil
        sections = .loaded(Self.group(rows))
    }

    /// Months newest first; rows keep the server's order inside a month (a back-dated entry posted today sits near the
    /// top of its own month's list, never above a newer month).
    static func group(_ rows: [LedgerRow]) -> [MonthSection] {
        var order: [String] = []
        var byMonth: [String: [LedgerRow]] = [:]
        for r in rows {
            let key = monthKey(r)
            if byMonth[key] == nil { order.append(key) }
            byMonth[key, default: []].append(r)
        }
        return order.sorted(by: >).map { key in
            let first = byMonth[key]![0]
            let title = DisplayText.monthTitle(businessDate: first.businessDate)
                ?? DisplayText.monthTitle(businessDate: CentralDate.string(from: first.timestamp)) ?? key
            return MonthSection(id: key, title: title, rows: byMonth[key]!)
        }
    }

    private static func monthKey(_ r: LedgerRow) -> String {
        if DisplayText.monthTitle(businessDate: r.businessDate) != nil { return String(r.businessDate.prefix(7)) }
        return String(CentralDate.string(from: r.timestamp).prefix(7))   // not a date: the posting day in Central time
    }
}

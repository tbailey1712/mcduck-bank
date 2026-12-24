import Foundation

public enum Loadable<T> {
    case loading, loaded(T), failed(BankError)
}
extension Loadable: Equatable where T: Equatable {}
extension Loadable: Sendable where T: Sendable {}

public protocol Listening: Sendable { func stop() }

/// Opaque paging cursors. The adapter wraps a document snapshot; fakes wrap an index.
public struct LedgerCursor: @unchecked Sendable {
    public let token: Any
    public init(_ token: Any) { self.token = token }
}
public struct AuditCursor: @unchecked Sendable {
    public let token: Any
    public init(_ token: Any) { self.token = token }
}

/// One page of ledger rows. `skipped` counts documents of the page that could not be read; a caller that
/// needs the whole ledger (totals) must treat any skipped row as an incomplete history.
public struct LedgerPage: Sendable {
    public let rows: [LedgerRow]
    public let next: LedgerCursor?
    public let skipped: Int
    /// Which collection and field each skipped document failed on (for error reports only; never values).
    public let skippedFailures: [DecodeFailure]
    public init(rows: [LedgerRow], next: LedgerCursor?, skipped: Int = 0, skippedFailures: [DecodeFailure] = []) {
        self.rows = rows; self.next = next; self.skipped = skipped; self.skippedFailures = skippedFailures
    }
}

/// One page of audit entries. `skipped` counts documents of the page that could not be read.
public struct AuditPage: Sendable {
    public let entries: [AuditEntry]
    public let next: AuditCursor?
    public let skipped: Int
    public let skippedFailures: [DecodeFailure]
    public init(entries: [AuditEntry], next: AuditCursor?, skipped: Int = 0, skippedFailures: [DecodeFailure] = []) {
        self.entries = entries; self.next = next; self.skipped = skipped; self.skippedFailures = skippedFailures
    }
}

public struct RequestCursor: @unchecked Sendable {
    public let token: Any
    public init(_ token: Any) { self.token = token }
}

/// One page of decided requests (approved, rejected, cancelled). `skipped` counts documents that could not be read.
public struct RequestPage: Sendable {
    public let requests: [WithdrawalRequest]
    public let next: RequestCursor?
    public let skipped: Int
    public let skippedFailures: [DecodeFailure]
    public init(requests: [WithdrawalRequest], next: RequestCursor?, skipped: Int = 0, skippedFailures: [DecodeFailure] = []) {
        self.requests = requests; self.next = next; self.skipped = skipped; self.skippedFailures = skippedFailures
    }
}

/// Every `onChange` is called on the main thread; adapters must guarantee it.
public protocol BankReading: Sendable {
    func account(uid: String, onChange: @escaping (Loadable<Account>) -> Void) -> Listening
    /// managers
    func accounts(onChange: @escaping (Loadable<[Account]>) -> Void) -> Listening
    func bank(onChange: @escaping (Loadable<Bank>) -> Void) -> Listening
    /// managers
    func settings(onChange: @escaping (Loadable<BankSettings>) -> Void) -> Listening
    func requests(uid: String, status: RequestStatus, onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening
    /// managers
    func pendingRequests(onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening
    func pendingRateChanges(onChange: @escaping (Loadable<[RateChange]>) -> Void) -> Listening
    func recentRows(uid: String, limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening
    func rowsPage(uid: String, after: LedgerCursor?, limit: Int) async throws -> LedgerPage
    /// managers: every account's rows, newest first (the newest `limit` times 4, so that a caller that drops some rows
    /// still has `limit` left).
    func recentAllRows(limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening
    /// managers: every account's rows, newest first, a page at a time from the server (like `rowsPage`).
    func allRowsPage(after: LedgerCursor?, limit: Int) async throws -> LedgerPage
    /// equality only
    func rows(uid: String, transferId: String) async throws -> [LedgerRow]
    /// managers: requests that were decided (approved, rejected or cancelled), the most recently changed first, a page at a
    /// time from the server.
    func decidedRequestsPage(after: RequestCursor?, limit: Int) async throws -> RequestPage
    func auditPage(archive: Bool, after: AuditCursor?, limit: Int) async throws -> AuditPage
}

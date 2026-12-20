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
    func rowsPage(uid: String, after: LedgerCursor?, limit: Int) async throws -> (rows: [LedgerRow], next: LedgerCursor?)
    /// equality only
    func rows(uid: String, transferId: String) async throws -> [LedgerRow]
    func auditPage(archive: Bool, after: AuditCursor?, limit: Int) async throws -> (entries: [AuditEntry], next: AuditCursor?)
}

#if DEBUG
import Foundation
import BankCore

/// Screenshots only (Debug build, emulator environment): `-readsMode loading|fail|empty` makes the account, ledger, request and audit
/// reads answer that way, so the real screens show their loading, error and empty states. `-readsOnly a,b` limits it to some of
/// `account, accounts, requests, rateChanges, recent, pages, audit` (default: all). The bank and settings reads stay real.
/// The screens, their models and their wording are the real ones; only the data source is held, failed or emptied.
struct DebugReads: BankReading {
    enum Mode: String { case loading, fail, empty }
    let inner: BankReading
    let mode: Mode
    let only: Set<String>?

    static func wrap(_ reads: BankReading) -> BankReading {
        let args = DebugLaunch.arguments
        guard let i = args.firstIndex(of: "-readsMode"), i + 1 < args.count, let mode = Mode(rawValue: args[i + 1]) else { return reads }
        var only: Set<String>?
        if let j = args.firstIndex(of: "-readsOnly"), j + 1 < args.count { only = Set(args[j + 1].split(separator: ",").map(String.init)) }
        return DebugReads(inner: reads, mode: mode, only: only)
    }

    private func applies(_ what: String) -> Bool { only?.contains(what) ?? true }
    private struct Idle: Listening { func stop() {} }
    /// Answers a moment after the screen is up, as a real read would, so the screen sees the change.
    private static func later(_ work: @escaping @Sendable () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work) }
    private static let failure = BankError.retryable(code: "unavailable", message: "The server could not be reached.")

    private func listen<T>(_ what: String, empty: T, real: () -> Listening, _ onChange: @escaping (Loadable<T>) -> Void) -> Listening {
        guard applies(what) else { return real() }
        switch mode {
        case .loading: return Idle()
        case .fail: Self.later { onChange(.failed(Self.failure)) }; return Idle()
        case .empty: Self.later { onChange(.loaded(empty)) }; return Idle()
        }
    }

    func account(uid: String, onChange: @escaping (Loadable<Account>) -> Void) -> Listening {
        guard applies("account"), mode != .empty else { return inner.account(uid: uid, onChange: onChange) }
        if mode == .fail { Self.later { onChange(.failed(Self.failure)) } }
        return Idle()
    }
    func accounts(onChange: @escaping (Loadable<[Account]>) -> Void) -> Listening {
        listen("accounts", empty: [], real: { inner.accounts(onChange: onChange) }, onChange)
    }
    func accountsListed(onChange: @escaping (Loadable<Listed<Account>>) -> Void) -> Listening {
        listen("accounts", empty: Listed([]), real: { inner.accountsListed(onChange: onChange) }, onChange)
    }
    func requestsListed(uid: String, status: RequestStatus, onChange: @escaping (Loadable<Listed<WithdrawalRequest>>) -> Void) -> Listening {
        listen("requests", empty: Listed([]), real: { inner.requestsListed(uid: uid, status: status, onChange: onChange) }, onChange)
    }
    func pendingRequestsListed(onChange: @escaping (Loadable<Listed<WithdrawalRequest>>) -> Void) -> Listening {
        listen("requests", empty: Listed([]), real: { inner.pendingRequestsListed(onChange: onChange) }, onChange)
    }
    func pendingRateChangesListed(onChange: @escaping (Loadable<Listed<RateChange>>) -> Void) -> Listening {
        listen("rateChanges", empty: Listed([]), real: { inner.pendingRateChangesListed(onChange: onChange) }, onChange)
    }
    func bank(onChange: @escaping (Loadable<Bank>) -> Void) -> Listening { inner.bank(onChange: onChange) }
    func settings(onChange: @escaping (Loadable<BankSettings>) -> Void) -> Listening { inner.settings(onChange: onChange) }
    func requests(uid: String, status: RequestStatus, onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening {
        listen("requests", empty: [], real: { inner.requests(uid: uid, status: status, onChange: onChange) }, onChange)
    }
    func pendingRequests(onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening {
        listen("requests", empty: [], real: { inner.pendingRequests(onChange: onChange) }, onChange)
    }
    func pendingRateChanges(onChange: @escaping (Loadable<[RateChange]>) -> Void) -> Listening {
        listen("rateChanges", empty: [], real: { inner.pendingRateChanges(onChange: onChange) }, onChange)
    }
    func recentRows(uid: String, limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening {
        listen("recent", empty: [], real: { inner.recentRows(uid: uid, limit: limit, onChange: onChange) }, onChange)
    }
    func rowsPage(uid: String, after: LedgerCursor?, limit: Int) async throws -> LedgerPage {
        guard applies("pages") else { return try await inner.rowsPage(uid: uid, after: after, limit: limit) }
        switch mode {
        case .loading: try await Task.sleep(nanoseconds: 3_600_000_000_000); return LedgerPage(rows: [], next: nil)
        case .fail: throw Self.failure
        case .empty: return LedgerPage(rows: [], next: nil)
        }
    }
    func recentAllRows(limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening {
        listen("recent", empty: [], real: { inner.recentAllRows(limit: limit, onChange: onChange) }, onChange)
    }
    func allRowsPage(after: LedgerCursor?, limit: Int) async throws -> LedgerPage {
        guard applies("pages") else { return try await inner.allRowsPage(after: after, limit: limit) }
        switch mode {
        case .loading: try await Task.sleep(nanoseconds: 3_600_000_000_000); return LedgerPage(rows: [], next: nil)
        case .fail: throw Self.failure
        case .empty: return LedgerPage(rows: [], next: nil)
        }
    }
    func rows(uid: String, transferId: String) async throws -> [LedgerRow] { try await inner.rows(uid: uid, transferId: transferId) }
    func decidedRequestsPage(after: RequestCursor?, limit: Int) async throws -> RequestPage {
        guard applies("requests") else { return try await inner.decidedRequestsPage(after: after, limit: limit) }
        switch mode {
        case .loading: try await Task.sleep(nanoseconds: 3_600_000_000_000); return RequestPage(requests: [], next: nil)
        case .fail: throw Self.failure
        case .empty: return RequestPage(requests: [], next: nil)
        }
    }
    func auditPage(archive: Bool, after: AuditCursor?, limit: Int) async throws -> AuditPage {
        guard applies("audit") else { return try await inner.auditPage(archive: archive, after: after, limit: limit) }
        switch mode {
        case .loading: try await Task.sleep(nanoseconds: 3_600_000_000_000); return AuditPage(entries: [], next: nil)
        case .fail: throw Self.failure
        case .empty: return AuditPage(entries: [], next: nil)
        }
    }
}

/// Screenshots only: `-callsHold` makes a withdrawal request and an add-transaction send wait for good (nothing reaches the
/// server), so the real "sending" state of those sheets can be photographed. Everything else is forwarded.
final class HoldingCalls: BankCalling, @unchecked Sendable {
    static func wrap(_ calls: BankCalling) -> BankCalling { DebugLaunch.arguments.contains("-callsHold") ? HoldingCalls(calls) : calls }
    private let inner: BankCalling
    init(_ inner: BankCalling) { self.inner = inner }
    private func hold() async throws { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
    func createAccount(signIn: Bool) async throws -> (bankId: String, created: Bool) { try await inner.createAccount(signIn: signIn) }
    func createWithdrawalRequest(key: OperationKey, amount: Cents, description: String) async throws -> String { try await hold(); return "" }
    func cancelWithdrawalRequest(key: OperationKey, requestId: String) async throws { try await inner.cancelWithdrawalRequest(key: key, requestId: requestId) }
    func reopenWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws { try await inner.reopenWithdrawalRequest(key: key, requestId: requestId, reason: reason) }
    func cancelDecidedWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws { try await inner.cancelDecidedWithdrawalRequest(key: key, requestId: requestId, reason: reason) }
    func approveWithdrawalRequest(key: OperationKey, requestId: String) async throws -> String { try await inner.approveWithdrawalRequest(key: key, requestId: requestId) }
    func rejectWithdrawalRequest(key: OperationKey, requestId: String, reason: String?) async throws { try await inner.rejectWithdrawalRequest(key: key, requestId: requestId, reason: reason) }
    func adminCreateTransaction(key: OperationKey, uid: String, type: EntryType, amount: Cents, description: String?, businessDate: String?) async throws -> Cents {
        try await hold(); return Cents(value: 0)
    }
    func reverseTransaction(key: OperationKey, transferId: String, reason: String) async throws -> [String] { try await inner.reverseTransaction(key: key, transferId: transferId, reason: reason) }
    func approveRateChange(key: OperationKey, rateChangeId: String) async throws { try await inner.approveRateChange(key: key, rateChangeId: rateChangeId) }
    func rejectRateChange(key: OperationKey, rateChangeId: String) async throws { try await inner.rejectRateChange(key: key, rateChangeId: rateChangeId) }
    func setInterestBearing(key: OperationKey, uid: String, interestBearing: Bool) async throws { try await inner.setInterestBearing(key: key, uid: uid, interestBearing: interestBearing) }
    func updateBankSettings(key: OperationKey, premiumPercent: Decimal?, allowNewUsers: Bool?) async throws -> String? {
        try await inner.updateBankSettings(key: key, premiumPercent: premiumPercent, allowNewUsers: allowNewUsers)
    }
    func sendStatements(key: OperationKey, uid: String?, year: Int?, month: Int?) async throws -> StatementsResult {
        try await inner.sendStatements(key: key, uid: uid, year: year, month: month)
    }
    func setupAdmin(key: OperationKey, uid: String) async throws { try await inner.setupAdmin(key: key, uid: uid) }
}
#endif

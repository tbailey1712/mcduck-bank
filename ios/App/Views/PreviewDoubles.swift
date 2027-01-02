#if DEBUG
import Foundation
import BankCore

/// Small in-app stand-ins for `BankReading` and `BankCalling` for SwiftUI previews and screenshots. Made-up data only
/// (Robin, Sam, Pat). Listeners answer at once on the calling thread, which previews run on the main thread.
/// Modes: `.normal` (Robin with activity), `.empty` (Sam, new account), `.loading` (nothing ever arrives),
/// `.failing` (every read fails offline), `.history` (like `.normal`, and `rowsPage` gives the Transactions design's
/// entries, two pages).
final class PreviewBank: BankReading, BankCalling, @unchecked Sendable {
    enum Mode { case normal, empty, loading, failing, history }
    let mode: Mode
    init(_ mode: Mode = .normal) { self.mode = mode }

    static let robin = Identity.preview(uid: "member-1", role: .member, displayName: "Robin", email: "robin@example.com")
    static let sam = Identity.preview(uid: "member-2", role: .member, displayName: "Sam", email: "sam@example.com")
    static let pat = Identity.preview(uid: "manager-1", role: .manager, displayName: "Pat", email: "pat@example.com")

    private final class Quiet: Listening { func stop() {} }

    private func deliver<T>(_ value: T, _ onChange: (Loadable<T>) -> Void) -> Listening {
        switch mode {
        case .loading: break
        case .failing: onChange(.failed(.offline))
        case .normal, .empty, .history: onChange(.loaded(value))
        }
        return Quiet()
    }

    private func row(_ id: String, _ type: EntryType, _ cents: Int, _ direction: Direction, _ text: String, _ date: String) -> LedgerRow {
        LedgerRow(id: id, userId: "member-1", amount: Cents(value: cents), direction: direction, type: type, rawType: type.rawValue,
                  description: text, timestamp: Date(), businessDate: date, transferId: "t-\(id)", balanceAfter: nil,
                  requestId: nil, reverses: nil, reversedBy: nil)
    }

    private var recent: [LedgerRow] {
        mode == .empty ? [] : [
            row("r5", .interest, 146, .credit, "Interest", "2026-12-01"),
            row("r4", .deposit, 2_500, .credit, "Deposit", "2026-11-28"),
            row("r3", .withdrawal, 1_500, .debit, "Withdrawal", "2026-11-20"),
            row("r2", .deposit, 5_000, .credit, "Deposit", "2026-11-12"),
            row("r1", .interest, 141, .credit, "Interest", "2026-11-01"),
        ]
    }

    func account(uid: String, onChange: @escaping (Loadable<Account>) -> Void) -> Listening {
        deliver(mode == .empty
                ? Account(id: "member-2", displayName: "Sam", email: "sam@example.com", balance: Cents(value: 0), held: Cents(value: 0), interestBearing: true)
                : Account(id: "member-1", displayName: "Robin", email: "robin@example.com", balance: Cents(value: 100_000), held: Cents(value: 2_000), interestBearing: true),
                onChange)
    }
    func accounts(onChange: @escaping (Loadable<[Account]>) -> Void) -> Listening {
        deliver(mode == .empty ? [] : [
            Account(id: "member-1", displayName: "Robin", email: "robin@example.com", balance: Cents(value: 100_000), held: Cents(value: 2_000), interestBearing: true),
            Account(id: "member-2", displayName: "Sam", email: "sam@example.com", balance: Cents(value: 5_000), held: Cents(value: 0), interestBearing: true),
            Account(id: "manager-1", displayName: "Pat", email: "pat@example.com", balance: Cents(value: 0), held: Cents(value: 0), interestBearing: false),
        ], onChange)
    }
    func accountsListed(onChange: @escaping (Loadable<Listed<Account>>) -> Void) -> Listening { accounts { onChange($0.mapLoaded { Listed($0) }) } }
    func requestsListed(uid: String, status: RequestStatus, onChange: @escaping (Loadable<Listed<WithdrawalRequest>>) -> Void) -> Listening {
        requests(uid: uid, status: status) { onChange($0.mapLoaded { Listed($0) }) }
    }
    func pendingRequestsListed(onChange: @escaping (Loadable<Listed<WithdrawalRequest>>) -> Void) -> Listening { pendingRequests { onChange($0.mapLoaded { Listed($0) }) } }
    func pendingRateChangesListed(onChange: @escaping (Loadable<Listed<RateChange>>) -> Void) -> Listening { pendingRateChanges { onChange($0.mapLoaded { Listed($0) }) } }
    func bank(onChange: @escaping (Loadable<Bank>) -> Void) -> Listening {
        deliver(Bank(id: "bank-1", name: "Family Bank", allowNewUsers: false, ratePercent: 2, premiumPercent: Decimal(string: "-2.14")!,
                     benchmarkPercent: Decimal(string: "4.14")!), onChange)
    }
    func settings(onChange: @escaping (Loadable<BankSettings>) -> Void) -> Listening {
        deliver(BankSettings(houseAccountUid: "manager-1", managerUids: ["manager-1"], pendingRateChangeId: nil,
                             latestBenchmarkPercent: nil, latestBenchmarkDate: nil), onChange)
    }
    func requests(uid: String, status: RequestStatus, onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening {
        deliver(mode == .empty ? [] : [WithdrawalRequest(id: "req-1", userId: uid, amount: Cents(value: 2_000), description: "Birthday gift",
                                                         status: .pending, createdAt: Date(), reason: nil, transferId: nil, reversedByTransferId: nil)],
                onChange)
    }
    func pendingRequests(onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening {
        deliver(mode == .empty ? [] : [WithdrawalRequest(id: "req-1", userId: "member-1", amount: Cents(value: 2_000), description: "Birthday gift",
                                                         status: .pending, createdAt: Date(), reason: nil, transferId: nil, reversedByTransferId: nil)],
                onChange)
    }
    func pendingRateChanges(onChange: @escaping (Loadable<[RateChange]>) -> Void) -> Listening {
        deliver(mode == .empty ? [] : [RateChange(id: "rc-1", status: .pending, currentPercent: Decimal(string: "2.00")!,
                                                  proposedPercent: Decimal(string: "2.25")!, benchmarkPercent: Decimal(string: "4.14")!,
                                                  premiumPercent: Decimal(string: "-1.89")!, createdAt: Date())], onChange)
    }
    func recentRows(uid: String, limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening {
        deliver(Array(recent.prefix(limit)), onChange)
    }
    func rowsPage(uid: String, after: LedgerCursor?, limit: Int) async throws -> LedgerPage {
        switch mode {
        case .failing: throw BankError.offline
        case .loading: try await Task.sleep(nanoseconds: 3_600_000_000_000); return LedgerPage(rows: [], next: nil)
        case .empty: return LedgerPage(rows: [], next: nil)
        case .history:
            func entry(_ id: String, _ type: EntryType, _ cents: Int, _ dir: Direction, _ text: String, _ date: String, after: Int,
                       reverses: String? = nil, reversedBy: String? = nil, original: String? = nil) -> LedgerRow {
                LedgerRow(id: id, userId: "member-1", amount: Cents(value: cents), direction: dir, type: type, rawType: type.rawValue,
                          description: text, timestamp: Date(), businessDate: date, transferId: "t-\(id)", balanceAfter: Cents(value: after),
                          requestId: nil, reverses: reverses, reversedBy: reversedBy, legacyComment: original)
            }
            if after != nil {
                return LedgerPage(rows: [entry("e6", .deposit, 1_000, .credit, "Birthday money", "2026-10-02", after: 96_000),
                                         entry("e7", .interest, 141, .credit, "Interest", "2026-10-01", after: 95_000)], next: nil, skipped: 1)
            }
            return LedgerPage(rows: [
                entry("e1", .interest, 146, .credit, "Interest", "2026-12-01", after: 100_000),
                entry("e2", .deposit, 2_500, .credit, "Weekly allowance", "2026-11-28", after: 99_854,
                      original: "Sam: allowance for the week, plus a little extra because Robin helped Jo with the garden and the dishes"),
                entry("e3", .withdrawal, 1_500, .debit, "Books from the fair", "2026-11-20", after: 97_354),
                entry("e4", .reversal, 1_200, .credit, "Paid in cash by Pat", "2026-11-19", after: 98_854, reverses: "e5"),
                entry("e5", .withdrawal, 1_200, .debit, "Movie tickets", "2026-11-18", after: 97_654, reversedBy: "e4"),
            ], next: LedgerCursor(1))
        case .normal:
            return LedgerPage(rows: [row("h1", .deposit, 105_000, .credit, "Deposits", "2026-10-01"),
                                     row("h2", .withdrawal, 6_500, .debit, "Withdrawals", "2026-10-02"),
                                     row("h3", .interest, 1_500, .credit, "Interest", "2026-10-03")], next: nil)
        }
    }
    /// The bank's rows for the manager's summary: Robin's and Sam's, with the house's mirror of Robin's withdrawal.
    private var bankRows: [LedgerRow] {
        func entry(_ id: String, _ uid: String, _ type: EntryType, _ cents: Int, _ dir: Direction, _ text: String) -> LedgerRow {
            LedgerRow(id: id, userId: uid, amount: Cents(value: cents), direction: dir, type: type, rawType: type.rawValue,
                      description: text, timestamp: Date(), businessDate: "2026-12-01", transferId: "t-\(id)", balanceAfter: nil,
                      requestId: nil, reverses: nil, reversedBy: nil)
        }
        return mode == .empty ? [] : [
            entry("b6", "member-2", .interest, 143, .credit, "Interest"),
            entry("b5", "manager-1", .deposit, 1_000, .credit, "Withdrawal"),
            entry("b4", "member-1", .withdrawal, 1_000, .debit, "Withdrawal"),
            entry("b3", "member-2", .deposit, 2_500, .credit, "Deposit"),
            entry("b2", "member-1", .interest, 146, .credit, "Interest"),
            entry("b1", "member-1", .deposit, 5_000, .credit, "Deposit"),
        ] + (1...12).map { n in   // older made-up rows, so "Show more" has something to add
            entry("a\(n)", n.isMultiple(of: 2) ? "member-1" : "member-2", n.isMultiple(of: 3) ? .interest : .deposit, 100 * n, .credit,
                  n.isMultiple(of: 3) ? "Interest" : "Deposit")
        }
    }
    func recentAllRows(limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening {
        deliver(Array(bankRows.prefix(limit * 4)), onChange)
    }
    func allRowsPage(after: LedgerCursor?, limit: Int) async throws -> LedgerPage {
        switch mode {
        case .failing: throw BankError.offline
        case .loading: try await Task.sleep(nanoseconds: 3_600_000_000_000); return LedgerPage(rows: [], next: nil)
        case .empty, .normal, .history: return LedgerPage(rows: bankRows, next: nil)
        }
    }
    func rows(uid: String, transferId: String) async throws -> [LedgerRow] { [] }
    func decidedRequestsPage(after: RequestCursor?, limit: Int) async throws -> RequestPage {
        switch mode {
        case .failing: throw BankError.offline
        case .loading: try await Task.sleep(nanoseconds: 3_600_000_000_000); return RequestPage(requests: [], next: nil)
        case .empty: return RequestPage(requests: [], next: nil)
        case .normal, .history:
            func at(_ hoursAgo: Double) -> Date { Date().addingTimeInterval(-hoursAgo * 3_600) }
            func done(_ id: String, _ status: RequestStatus, _ transfer: String?, _ hoursAgo: Double) -> WithdrawalRequest {
                WithdrawalRequest(id: id, userId: "member-1", amount: Cents(value: 2_000), description: "Birthday gift", status: status,
                                  createdAt: at(hoursAgo + 1), reason: nil, transferId: transfer, reversedByTransferId: nil,
                                  decidedAt: status == .cancelled ? nil : at(hoursAgo), updatedAt: at(hoursAgo), decidedBy: "manager-1")
            }
            return RequestPage(requests: [done("done-1", .approved, "t-1", 2), done("done-2", .rejected, nil, 30), done("done-3", .cancelled, nil, 60)],
                               next: nil)
        }
    }
    func auditPage(archive: Bool, after: AuditCursor?, limit: Int) async throws -> AuditPage {
        switch mode {
        case .failing: throw BankError.offline
        case .loading: try await Task.sleep(nanoseconds: 3_600_000_000_000); return AuditPage(entries: [], next: nil)
        case .empty: return AuditPage(entries: [], next: nil)
        case .normal, .history:
            func at(_ hoursAgo: Double) -> Date { Date().addingTimeInterval(-hoursAgo * 3_600) }
            if archive {
                return AuditPage(entries: [
                    AuditEntry(id: "a1", at: at(500), actorUid: "member-1", action: "login_success", targetUid: nil, summary: "login_success"),
                ], next: nil)
            }
            return AuditPage(entries: [
                AuditEntry(id: "n8", at: at(0.1), actorUid: "member-2", action: "withdrawal_request.create", targetUid: "member-2", summary: "",
                           details: AuditDetails(amount: Cents(value: 1_500),
                                                 text: "Allowance for the week, plus a little extra because Robin helped Jo with the garden, the dishes and the whole of the Saturday clean-up")),
                AuditEntry(id: "n1", at: at(0.5), actorUid: "manager-1", action: "withdrawal_request.approve", targetUid: "member-1", summary: "",
                           details: AuditDetails(amount: Cents(value: 2_000), entryType: "withdrawal")),
                AuditEntry(id: "n2", at: at(1), actorUid: "member-1", action: "withdrawal_request.create", targetUid: "member-1", summary: "",
                           details: AuditDetails(amount: Cents(value: 2_000), text: "Birthday gift")),
                AuditEntry(id: "n3", at: at(40), actorUid: "system:interest", action: "transaction.create", targetUid: "member-1", summary: "",
                           details: AuditDetails(amount: Cents(value: 146), entryType: "interest")),
                AuditEntry(id: "n4", at: at(41), actorUid: "manager-1", action: "transaction.reverse", targetUid: "member-2", summary: "",
                           details: AuditDetails(amount: Cents(value: 2_500), reason: "Entered twice by mistake")),
                AuditEntry(id: "n5", at: at(42), actorUid: "manager-1", action: "account.interest_bearing", targetUid: "member-1", summary: "",
                           details: AuditDetails(interestBearing: false)),
                AuditEntry(id: "n6", at: at(3), actorUid: "manager-1", action: "rate_change.approve", targetUid: nil, summary: "",
                           details: AuditDetails(rate: 4.25, previousRate: 4.0)),
                AuditEntry(id: "n7", at: at(44), actorUid: "member-2", action: "auth.sign_in", targetUid: "member-2", summary: ""),
                AuditEntry(id: "n9", at: at(45), actorUid: "manager-1", action: "withdrawal_request.reopen", targetUid: "member-2", summary: "",
                           details: AuditDetails(amount: Cents(value: 1_000), reason: "Sam asked to change the amount")),
                AuditEntry(id: "n10", at: at(46), actorUid: "manager-1", action: "withdrawal_request.reject", targetUid: "member-2", summary: "",
                           details: AuditDetails(amount: Cents(value: 3_000), reason: "Not this week, Sam")),
                AuditEntry(id: "n11", at: at(47), actorUid: "manager-1", action: "rate_change.propose", targetUid: nil, summary: "",
                           details: AuditDetails(rate: 4.5, previousRate: 4.25)),
                AuditEntry(id: "n12", at: at(48), actorUid: "manager-1", action: "transaction.create", targetUid: "member-1", summary: "",
                           details: AuditDetails(amount: Cents(value: 500), entryType: "service_charge")),
            ], next: nil)
        }
    }

    // Every call succeeds, after a moment so progress states can be seen.
    private func ok() async throws { try await Task.sleep(nanoseconds: 600_000_000) }
    func createAccount(signIn: Bool) async throws -> (bankId: String, created: Bool) { ("bank-1", false) }
    func createWithdrawalRequest(key: OperationKey, amount: Cents, description: String) async throws -> String { try await ok(); return key.value }
    func cancelWithdrawalRequest(key: OperationKey, requestId: String) async throws { try await ok() }
    func reopenWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws { try await ok() }
    func cancelDecidedWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws { try await ok() }
    func approveWithdrawalRequest(key: OperationKey, requestId: String) async throws -> String { try await ok(); return "t-1" }
    func rejectWithdrawalRequest(key: OperationKey, requestId: String, reason: String?) async throws { try await ok() }
    func adminCreateTransaction(key: OperationKey, uid: String, type: EntryType, amount: Cents, description: String?, businessDate: String?) async throws -> Cents { try await ok(); return amount }
    func reverseTransaction(key: OperationKey, transferId: String, reason: String) async throws -> [String] { try await ok(); return [] }
    func approveRateChange(key: OperationKey, rateChangeId: String) async throws { try await ok() }
    func rejectRateChange(key: OperationKey, rateChangeId: String) async throws { try await ok() }
    func setInterestBearing(key: OperationKey, uid: String, interestBearing: Bool) async throws { try await ok() }
    func updateBankSettings(key: OperationKey, premiumPercent: Decimal?, allowNewUsers: Bool?) async throws -> String? { try await ok(); return nil }
    func sendStatements(key: OperationKey, uid: String?, year: Int?, month: Int?) async throws -> StatementsResult {
        try await ok(); return StatementsResult(year: 2026, month: 11, sent: 0, skipped: 0)
    }
    func setupAdmin(key: OperationKey, uid: String) async throws { try await ok() }
}

/// Screenshots only: forwards everything, but the first `createWithdrawalRequest` or
/// `adminCreateTransaction` throws a timeout (nothing reaches the server).
final class FirstCreateTimesOut: BankCalling, @unchecked Sendable {
    private let inner: BankCalling
    private let lock = NSLock()
    private var failed = false
    init(_ inner: BankCalling) { self.inner = inner }
    private func failFirst() throws {
        let first = lock.withLock { () -> Bool in defer { failed = true }; return !failed }
        if first { throw BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again.") }
    }
    func createAccount(signIn: Bool) async throws -> (bankId: String, created: Bool) { try await inner.createAccount(signIn: signIn) }
    func createWithdrawalRequest(key: OperationKey, amount: Cents, description: String) async throws -> String {
        try failFirst()
        return try await inner.createWithdrawalRequest(key: key, amount: amount, description: description)
    }
    func reopenWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws { try await inner.reopenWithdrawalRequest(key: key, requestId: requestId, reason: reason) }
    func cancelDecidedWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws { try await inner.cancelDecidedWithdrawalRequest(key: key, requestId: requestId, reason: reason) }
    func cancelWithdrawalRequest(key: OperationKey, requestId: String) async throws { try await inner.cancelWithdrawalRequest(key: key, requestId: requestId) }
    func approveWithdrawalRequest(key: OperationKey, requestId: String) async throws -> String { try await inner.approveWithdrawalRequest(key: key, requestId: requestId) }
    func rejectWithdrawalRequest(key: OperationKey, requestId: String, reason: String?) async throws { try await inner.rejectWithdrawalRequest(key: key, requestId: requestId, reason: reason) }
    func adminCreateTransaction(key: OperationKey, uid: String, type: EntryType, amount: Cents, description: String?, businessDate: String?) async throws -> Cents {
        try failFirst()
        return try await inner.adminCreateTransaction(key: key, uid: uid, type: type, amount: amount, description: description, businessDate: businessDate)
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

/// Screenshots only: every `approveWithdrawalRequest` answers `internal` without reaching the server.
final class ApproveFailsInternally: BankCalling, @unchecked Sendable {
    private let inner: BankCalling
    init(_ inner: BankCalling) { self.inner = inner }
    func createAccount(signIn: Bool) async throws -> (bankId: String, created: Bool) { try await inner.createAccount(signIn: signIn) }
    func createWithdrawalRequest(key: OperationKey, amount: Cents, description: String) async throws -> String { try await inner.createWithdrawalRequest(key: key, amount: amount, description: description) }
    func reopenWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws { try await inner.reopenWithdrawalRequest(key: key, requestId: requestId, reason: reason) }
    func cancelDecidedWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws { try await inner.cancelDecidedWithdrawalRequest(key: key, requestId: requestId, reason: reason) }
    func cancelWithdrawalRequest(key: OperationKey, requestId: String) async throws { try await inner.cancelWithdrawalRequest(key: key, requestId: requestId) }
    func approveWithdrawalRequest(key: OperationKey, requestId: String) async throws -> String {
        throw BankError.retryable(code: "internal", message: "The server could not complete this request.")
    }
    func rejectWithdrawalRequest(key: OperationKey, requestId: String, reason: String?) async throws { try await inner.rejectWithdrawalRequest(key: key, requestId: requestId, reason: reason) }
    func adminCreateTransaction(key: OperationKey, uid: String, type: EntryType, amount: Cents, description: String?, businessDate: String?) async throws -> Cents {
        try await inner.adminCreateTransaction(key: key, uid: uid, type: type, amount: amount, description: description, businessDate: businessDate)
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

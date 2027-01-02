import Foundation
import XCTest
@testable import BankCore

// Test fakes for the two protocols every screen is written against.
//
// FakeBankReading
//   let reading = FakeBankReading()
//   let l = reading.account(uid: "member-1") { value in ... }   // code under test starts a listener
//   reading.accountListeners.push(.loaded(account))             // test pushes to every active listener of that kind
//   reading.accountListeners.activeCount / .startedCount / .stoppedCount / .arguments (what each start was given)
//   Channels: accountListeners, accountsListeners, bankListeners, settingsListeners, requestsListeners,
//   pendingRequestsListeners, pendingRateChangesListeners, recentRowsListeners.
//   A stopped listener no longer receives pushes. A push before any listener has started is lost: a new listener
//   gets nothing until pushed (as with a real first snapshot). Pushes go to every active listener of the kind.
//   Async pages: set `rowsPageResult`, `rowsResult`, `auditPageResult` (Result values); the last arguments seen are in
//   `rowsPageCalls`, `rowsCalls`, `auditPageCalls`. Cursors made by `fakeCursor(_:)` hold an Int.
//   Audit pages: `enqueueAuditPage(_)` (one per call, either source), `holdNextAuditPage()`; `auditPageCalls` records (archive, after, limit).
//   Pages: `enqueueRowsPage(_, skipped:)` (one per call), `rowsPageSkipped`, `holdNextRowsPage()` (a Gate: the call waits).
//
// FakeBankCalling
//   let calling = FakeBankCalling()
//   calling.enqueue(.createWithdrawalRequest, "req-1")          // next call returns this
//   calling.enqueueError(.approveWithdrawalRequest, BankError.refused("..."))   // next call throws this
//   calling.calls                                               // [FakeCall], in order, each with its arguments
//   calling.calls.compactMap { $0.key }                         // keys sent
//   With nothing queued a call succeeds with an empty default ("" / Cents 0 / [] / nil / Void).
//   Results are consumed one per call, per method.
//   let held = calling.enqueuePending(.approveWithdrawalRequest)   // the next such call stays in flight
//   await held.waitUntilEntered()                               // the call has been made and is waiting
//   held.succeed("t-1")  /  held.fail(BankError.refused("..."))  // test releases it (succeed() for Void methods)
//   Several pending calls queue in order, so overlapping calls on one fake can be resolved separately.

final class FakeListener: Listening, @unchecked Sendable {
    private let lock = NSLock()
    private var _stopped = false
    private let onStop: () -> Void
    init(onStop: @escaping () -> Void) { self.onStop = onStop }
    var isStopped: Bool { lock.withLock { _stopped } }
    func stop() {
        let first = lock.withLock { () -> Bool in
            if _stopped { return false }
            _stopped = true
            return true
        }
        if first { onStop() }
    }
}

/// All listeners of one kind (for example every `account(uid:)` listener).
final class FakeChannel<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(id: Int, handler: (Loadable<T>) -> Void, listener: FakeListener)] = []
    private var nextId = 0
    private var _started = 0
    private var _stopped = 0
    private var _arguments: [String] = []
    private var last: Loadable<T>?
    private var everStarted: [(Loadable<T>) -> Void] = []

    var startedCount: Int { lock.withLock { _started } }
    var stoppedCount: Int { lock.withLock { _stopped } }
    var activeCount: Int { lock.withLock { entries.count } }
    var arguments: [String] { lock.withLock { _arguments } }

    func start(_ argument: String = "", replay: Bool = false, _ handler: @escaping (Loadable<T>) -> Void) -> Listening {
        let id: Int = lock.withLock { nextId += 1; return nextId }
        let listener = FakeListener { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                self.entries.removeAll { $0.id == id }
                self._stopped += 1
            }
        }
        let replayValue: Loadable<T>? = lock.withLock {
            entries.append((id, handler, listener))
            everStarted.append(handler)
            _started += 1
            _arguments.append(argument)
            return replay ? last : nil
        }
        if let v = replayValue { handler(v) }
        return listener
    }

    /// A late callback: delivers to every handler ever started, also those whose listener was stopped (a real listener can still
    /// have a delivery in flight when `stop()` returns).
    func pushToStopped(_ value: Loadable<T>) {
        let handlers = lock.withLock { everStarted }
        handlers.forEach { $0(value) }
    }

    /// A late callback from the first listener only (a later one, started after it, does not receive it).
    func pushToFirstStarted(_ value: Loadable<T>) {
        let handler = lock.withLock { everStarted.first }
        handler?(value)
    }

    /// The value a listener started with `replay: true` is answered with, inside the start call (as if delivered at once).
    func remember(_ value: Loadable<T>) { lock.withLock { last = value } }

    /// A delivery from the listener that was started `index`th (from 0), stopped or not.
    func pushToStarted(_ index: Int, _ value: Loadable<T>) {
        let handler = lock.withLock { everStarted.indices.contains(index) ? everStarted[index] : nil }
        handler?(value)
    }

    /// Delivers to every active listener of this kind.
    func push(_ value: Loadable<T>) {
        let handlers: [(Loadable<T>) -> Void] = lock.withLock {
            last = value
            return entries.map { $0.handler }
        }
        handlers.forEach { $0(value) }
    }
}

struct FakeFailure: Error {}

final class FakeBankReading: BankReading, @unchecked Sendable {
    let accountListeners = FakeChannel<Account>()
    let accountsListeners = FakeChannel<[Account]>()
    let bankListeners = FakeChannel<Bank>()
    let settingsListeners = FakeChannel<BankSettings>()
    let requestsListeners = FakeChannel<[WithdrawalRequest]>()
    let pendingRequestsListeners = FakeChannel<[WithdrawalRequest]>()
    let pendingRateChangesListeners = FakeChannel<[RateChange]>()
    let recentRowsListeners = FakeChannel<[LedgerRow]>()
    let recentAllRowsListeners = FakeChannel<[LedgerRow]>()
    /// When true, a new recent-rows listener is answered with the remembered value before `start` returns.
    var replayRecentAllRows = false

    private let lock = NSLock()
    private var _rowsPageResult: Result<(rows: [LedgerRow], next: LedgerCursor?), Error> = .success((rows: [], next: nil))
    private var _rowsPageQueue: [(result: Result<(rows: [LedgerRow], next: LedgerCursor?), Error>, skipped: Int)] = []
    private var _rowsPageGates: [Gate] = []
    private var _rowsPageSkipped = 0
    private var _rowsPageSkippedFailures: [DecodeFailure] = []
    private var _allPageResult: Result<(rows: [LedgerRow], next: LedgerCursor?), Error> = .success((rows: [], next: nil))
    private var _allPageQueue: [(result: Result<(rows: [LedgerRow], next: LedgerCursor?), Error>, skipped: Int)] = []
    private var _allPageGates: [Gate] = []
    private var _allPageCalls: [(after: Int?, limit: Int)] = []
    private var _rowsResult: Result<[LedgerRow], Error> = .success([])
    private var _auditPageResult: Result<AuditPage, Error> = .success(AuditPage(entries: [], next: nil))
    private var _auditPageQueue: [Result<AuditPage, Error>] = []
    private var _auditPageGates: [Gate] = []
    private var _decidedPageResult: Result<RequestPage, Error> = .success(RequestPage(requests: [], next: nil))
    private var _decidedPageQueue: [Result<RequestPage, Error>] = []
    private var _decidedPageGates: [Gate] = []
    private var _decidedPageCalls: [(after: Int?, limit: Int)] = []
    private var _rowsPageCalls: [(uid: String, after: Int?, limit: Int)] = []
    private var _rowsCalls: [(uid: String, transferId: String)] = []
    private var _auditPageCalls: [(archive: Bool, after: Int?, limit: Int)] = []

    var rowsPageResult: Result<(rows: [LedgerRow], next: LedgerCursor?), Error> {
        get { lock.withLock { _rowsPageResult } } set { lock.withLock { _rowsPageResult = newValue } }
    }
    /// Pages handed out first, one per `rowsPage` call; `rowsPageResult` answers once the queue is empty.
    func enqueueRowsPage(_ result: Result<(rows: [LedgerRow], next: LedgerCursor?), Error>, skipped: Int = 0) {
        lock.withLock { _rowsPageQueue.append((result, skipped)) }
    }
    /// How many rows `rowsPageResult` reports as skipped (undecodable).
    var rowsPageSkipped: Int {
        get { lock.withLock { _rowsPageSkipped } } set { lock.withLock { _rowsPageSkipped = newValue } }
    }
    /// What each skipped row failed on (collection and field), handed out with every page that has skipped rows.
    var rowsPageSkippedFailures: [DecodeFailure] {
        get { lock.withLock { _rowsPageSkippedFailures } } set { lock.withLock { _rowsPageSkippedFailures = newValue } }
    }
    /// The next `rowsPage` call (in call order) stays in flight until the gate is released; its answer is still the one
    /// that was current when the call was made.
    func holdNextRowsPage() -> Gate {
        let g = Gate()
        lock.withLock { _rowsPageGates.append(g) }
        return g
    }
    /// Pages for `allRowsPage` (managers' whole-bank ledger): same shape as `rowsPageResult` / `enqueueRowsPage` / `holdNextRowsPage`.
    var allRowsPageResult: Result<(rows: [LedgerRow], next: LedgerCursor?), Error> {
        get { lock.withLock { _allPageResult } } set { lock.withLock { _allPageResult = newValue } }
    }
    func enqueueAllRowsPage(_ result: Result<(rows: [LedgerRow], next: LedgerCursor?), Error>, skipped: Int = 0) {
        lock.withLock { _allPageQueue.append((result, skipped)) }
    }
    func holdNextAllRowsPage() -> Gate {
        let g = Gate()
        lock.withLock { _allPageGates.append(g) }
        return g
    }
    var allRowsPageCalls: [(after: Int?, limit: Int)] { lock.withLock { _allPageCalls } }
    var rowsResult: Result<[LedgerRow], Error> {
        get { lock.withLock { _rowsResult } } set { lock.withLock { _rowsResult = newValue } }
    }
    var auditPageResult: Result<AuditPage, Error> {
        get { lock.withLock { _auditPageResult } } set { lock.withLock { _auditPageResult = newValue } }
    }
    /// Audit pages handed out first, one per `auditPage` call (either source); `auditPageResult` answers once the queue is empty.
    func enqueueAuditPage(_ result: Result<AuditPage, Error>) { lock.withLock { _auditPageQueue.append(result) } }
    /// The next `auditPage` call stays in flight until the gate is released; its answer was chosen when the call was made.
    func holdNextAuditPage() -> Gate {
        let g = Gate()
        lock.withLock { _auditPageGates.append(g) }
        return g
    }
    /// Completed (decided) requests: same shape as the audit pages. `decidedPageResult` answers once the queue is empty.
    var decidedPageResult: Result<RequestPage, Error> {
        get { lock.withLock { _decidedPageResult } } set { lock.withLock { _decidedPageResult = newValue } }
    }
    func enqueueDecidedPage(_ result: Result<RequestPage, Error>) { lock.withLock { _decidedPageQueue.append(result) } }
    func holdNextDecidedPage() -> Gate {
        let g = Gate()
        lock.withLock { _decidedPageGates.append(g) }
        return g
    }
    var decidedPageCalls: [(after: Int?, limit: Int)] { lock.withLock { _decidedPageCalls } }
    static func fakeRequestCursor(_ index: Int) -> RequestCursor { RequestCursor(index) }
    var rowsPageCalls: [(uid: String, after: Int?, limit: Int)] { lock.withLock { _rowsPageCalls } }
    var rowsCalls: [(uid: String, transferId: String)] { lock.withLock { _rowsCalls } }
    var auditPageCalls: [(archive: Bool, after: Int?, limit: Int)] { lock.withLock { _auditPageCalls } }

    static func fakeCursor(_ index: Int) -> LedgerCursor { LedgerCursor(index) }
    static func fakeAuditCursor(_ index: Int) -> AuditCursor { AuditCursor(index) }

    func account(uid: String, onChange: @escaping (Loadable<Account>) -> Void) -> Listening {
        accountListeners.start(uid, onChange)
    }
    func accounts(onChange: @escaping (Loadable<[Account]>) -> Void) -> Listening { accountsListeners.start(onChange) }

    // What the listed lists say besides their items. Read when a push is delivered, so set them before pushing.
    private var _skipped: [String: Int] = [:]
    private var _unconfirmed = false
    /// How many accounts / pending requests (also a member's) / rate changes of the next pushes could not be read.
    var accountsSkipped: Int { get { lock.withLock { _skipped["accounts", default: 0] } } set { lock.withLock { _skipped["accounts"] = newValue } } }
    var requestsSkipped: Int { get { lock.withLock { _skipped["requests", default: 0] } } set { lock.withLock { _skipped["requests"] = newValue } } }
    var rateChangesSkipped: Int { get { lock.withLock { _skipped["rates", default: 0] } } set { lock.withLock { _skipped["rates"] = newValue } } }
    /// True makes the next pushes read as coming from the device's saved copy, not confirmed by the server.
    var pushesFromCache: Bool { get { lock.withLock { _unconfirmed } } set { lock.withLock { _unconfirmed = newValue } } }
    private func listed<T: Equatable & Sendable>(_ kind: String, _ onChange: @escaping (Loadable<Listed<T>>) -> Void) -> (Loadable<[T]>) -> Void {
        { [weak self] v in
            let (skipped, unconfirmed) = self?.lock.withLock { (self?._skipped[kind, default: 0] ?? 0, self?._unconfirmed ?? false) } ?? (0, false)
            onChange(v.mapLoaded { Listed($0, skipped: skipped, confirmed: !unconfirmed) })
        }
    }
    func accountsListed(onChange: @escaping (Loadable<Listed<Account>>) -> Void) -> Listening {
        accountsListeners.start(listed("accounts", onChange))
    }
    func requestsListed(uid: String, status: RequestStatus, onChange: @escaping (Loadable<Listed<WithdrawalRequest>>) -> Void) -> Listening {
        requestsListeners.start("\(uid)/\(status.rawValue)", listed("requests", onChange))
    }
    func pendingRequestsListed(onChange: @escaping (Loadable<Listed<WithdrawalRequest>>) -> Void) -> Listening {
        pendingRequestsListeners.start(listed("requests", onChange))
    }
    func pendingRateChangesListed(onChange: @escaping (Loadable<Listed<RateChange>>) -> Void) -> Listening {
        pendingRateChangesListeners.start(listed("rates", onChange))
    }
    func bank(onChange: @escaping (Loadable<Bank>) -> Void) -> Listening { bankListeners.start(onChange) }
    func settings(onChange: @escaping (Loadable<BankSettings>) -> Void) -> Listening { settingsListeners.start(onChange) }
    func requests(uid: String, status: RequestStatus, onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening {
        requestsListeners.start("\(uid)/\(status.rawValue)", onChange)
    }
    func pendingRequests(onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening {
        pendingRequestsListeners.start(onChange)
    }
    func pendingRateChanges(onChange: @escaping (Loadable<[RateChange]>) -> Void) -> Listening {
        pendingRateChangesListeners.start(onChange)
    }
    func recentRows(uid: String, limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening {
        recentRowsListeners.start("\(uid)/\(limit)", onChange)
    }
    func rowsPage(uid: String, after: LedgerCursor?, limit: Int) async throws -> LedgerPage {
        let (r, skipped, gate): (Result<(rows: [LedgerRow], next: LedgerCursor?), Error>, Int, Gate?) = lock.withLock {
            _rowsPageCalls.append((uid, after?.token as? Int, limit))
            let gate = _rowsPageGates.isEmpty ? nil : _rowsPageGates.removeFirst()
            if _rowsPageQueue.isEmpty { return (_rowsPageResult, _rowsPageSkipped, gate) }
            let q = _rowsPageQueue.removeFirst()
            return (q.result, q.skipped, gate)
        }
        await gate?.wait()   // the answer was chosen when the call was made; the gate only delays it
        let page = try r.get()
        return LedgerPage(rows: page.rows, next: page.next, skipped: skipped,
                          skippedFailures: skipped > 0 ? rowsPageSkippedFailures : [])
    }
    func recentAllRows(limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening {
        recentAllRowsListeners.start("\(limit)", replay: replayRecentAllRows, onChange)
    }
    func allRowsPage(after: LedgerCursor?, limit: Int) async throws -> LedgerPage {
        let (r, skipped, gate): (Result<(rows: [LedgerRow], next: LedgerCursor?), Error>, Int, Gate?) = lock.withLock {
            _allPageCalls.append((after?.token as? Int, limit))
            let gate = _allPageGates.isEmpty ? nil : _allPageGates.removeFirst()
            if _allPageQueue.isEmpty { return (_allPageResult, 0, gate) }
            let q = _allPageQueue.removeFirst()
            return (q.result, q.skipped, gate)
        }
        await gate?.wait()
        let page = try r.get()
        return LedgerPage(rows: page.rows, next: page.next, skipped: skipped)
    }
    func rows(uid: String, transferId: String) async throws -> [LedgerRow] {
        let r: Result<[LedgerRow], Error> = lock.withLock {
            _rowsCalls.append((uid, transferId))
            return _rowsResult
        }
        return try r.get()
    }
    func decidedRequestsPage(after: RequestCursor?, limit: Int) async throws -> RequestPage {
        let (r, gate): (Result<RequestPage, Error>, Gate?) = lock.withLock {
            _decidedPageCalls.append((after?.token as? Int, limit))
            let gate = _decidedPageGates.isEmpty ? nil : _decidedPageGates.removeFirst()
            return (_decidedPageQueue.isEmpty ? _decidedPageResult : _decidedPageQueue.removeFirst(), gate)
        }
        await gate?.wait()
        return try r.get()
    }
    func auditPage(archive: Bool, after: AuditCursor?, limit: Int) async throws -> AuditPage {
        let (r, gate): (Result<AuditPage, Error>, Gate?) = lock.withLock {
            _auditPageCalls.append((archive, after?.token as? Int, limit))
            let gate = _auditPageGates.isEmpty ? nil : _auditPageGates.removeFirst()
            return (_auditPageQueue.isEmpty ? _auditPageResult : _auditPageQueue.removeFirst(), gate)
        }
        await gate?.wait()
        return try r.get()
    }
}

extension FakeChannel {
    func start(_ handler: @escaping (Loadable<T>) -> Void) -> Listening { start("", handler) }
}

enum FakeMethod: String {
    case createAccount, createWithdrawalRequest, cancelWithdrawalRequest, approveWithdrawalRequest
    case rejectWithdrawalRequest, adminCreateTransaction, reverseTransaction, approveRateChange
    case rejectRateChange, updateBankSettings, sendStatements, setupAdmin
    case reopenWithdrawalRequest, cancelDecidedWithdrawalRequest, setInterestBearing
}

enum FakeCall: Equatable {
    case createAccount(signIn: Bool)
    case createWithdrawalRequest(key: OperationKey, amount: Cents, description: String)
    case cancelWithdrawalRequest(key: OperationKey, requestId: String)
    case approveWithdrawalRequest(key: OperationKey, requestId: String)
    case rejectWithdrawalRequest(key: OperationKey, requestId: String, reason: String?)
    case adminCreateTransaction(key: OperationKey, uid: String, type: EntryType, amount: Cents, description: String?, businessDate: String?)
    case reverseTransaction(key: OperationKey, transferId: String, reason: String)
    case approveRateChange(key: OperationKey, rateChangeId: String)
    case rejectRateChange(key: OperationKey, rateChangeId: String)
    case updateBankSettings(key: OperationKey, premiumPercent: Decimal?, allowNewUsers: Bool?)
    case sendStatements(key: OperationKey, uid: String?, year: Int?, month: Int?)
    case setupAdmin(key: OperationKey, uid: String)
    case reopenWithdrawalRequest(key: OperationKey, requestId: String, reason: String)
    case cancelDecidedWithdrawalRequest(key: OperationKey, requestId: String, reason: String)
    case setInterestBearing(key: OperationKey, uid: String, interestBearing: Bool)

    /// The idempotency key, for every call except createAccount.
    var key: OperationKey? {
        switch self {
        case .createAccount: return nil
        case .createWithdrawalRequest(let k, _, _), .cancelWithdrawalRequest(let k, _),
             .approveWithdrawalRequest(let k, _), .rejectWithdrawalRequest(let k, _, _),
             .adminCreateTransaction(let k, _, _, _, _, _), .reverseTransaction(let k, _, _),
             .approveRateChange(let k, _), .rejectRateChange(let k, _), .updateBankSettings(let k, _, _),
             .sendStatements(let k, _, _, _), .setupAdmin(let k, _),
             .reopenWithdrawalRequest(let k, _, _), .cancelDecidedWithdrawalRequest(let k, _, _),
             .setInterestBearing(let k, _, _):
            return k
        }
    }
}

final class FakeBankCalling: BankCalling, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [FakeCall] = []
    private var queues: [FakeMethod: [Queued]] = [:]
    private enum Queued { case ready(Result<Any, Error>), pending(PendingCall) }

    var calls: [FakeCall] { lock.withLock { _calls } }

    func enqueue(_ method: FakeMethod, _ value: Any) {
        lock.withLock { queues[method, default: []].append(.ready(.success(value))) }
    }
    func enqueueError(_ method: FakeMethod, _ error: Error) {
        lock.withLock { queues[method, default: []].append(.ready(.failure(error))) }
    }

    /// The next call of `method` stays in flight until the test calls `succeed(_:)` or `fail(_:)` on the result.
    func enqueuePending(_ method: FakeMethod) -> PendingCall {
        let p = PendingCall()
        lock.withLock { queues[method, default: []].append(.pending(p)) }
        return p
    }

    private func record(_ call: FakeCall, _ method: FakeMethod) -> Queued? {
        lock.withLock {
            _calls.append(call)
            guard var q = queues[method], !q.isEmpty else { return nil }
            let first = q.removeFirst()
            queues[method] = q
            return first
        }
    }
    private func result<T>(_ call: FakeCall, _ method: FakeMethod, default fallback: T) async throws -> T {
        guard let q = record(call, method) else { return fallback }
        let r: Result<Any, Error>
        switch q {
        case .ready(let x): r = x
        case .pending(let p): r = await p.wait()
        }
        switch r {
        case .failure(let e): throw e
        case .success(let v):
            guard let typed = v as? T else { preconditionFailure("queued \(v) for \(method), expected \(T.self)") }
            return typed
        }
    }

    func createAccount(signIn: Bool) async throws -> (bankId: String, created: Bool) {
        try await result(.createAccount(signIn: signIn), .createAccount, default: (bankId: "bank-1", created: false))
    }
    /// How many times the launch check-in (the one with the short limit) was asked for. It is also recorded as `.createAccount(signIn: false)`.
    var launchCheckIns: Int { lock.withLock { _launchCheckIns } }
    private var _launchCheckIns = 0
    func launchCheckIn() async throws -> (bankId: String, created: Bool) {
        lock.withLock { _launchCheckIns += 1 }
        return try await createAccount(signIn: false)
    }
    func createWithdrawalRequest(key: OperationKey, amount: Cents, description: String) async throws -> String {
        try await result(.createWithdrawalRequest(key: key, amount: amount, description: description), .createWithdrawalRequest, default: key.value)
    }
    func cancelWithdrawalRequest(key: OperationKey, requestId: String) async throws {
        try await result(.cancelWithdrawalRequest(key: key, requestId: requestId), .cancelWithdrawalRequest, default: ())
    }
    func approveWithdrawalRequest(key: OperationKey, requestId: String) async throws -> String {
        try await result(.approveWithdrawalRequest(key: key, requestId: requestId), .approveWithdrawalRequest, default: key.value)
    }
    func rejectWithdrawalRequest(key: OperationKey, requestId: String, reason: String?) async throws {
        try await result(.rejectWithdrawalRequest(key: key, requestId: requestId, reason: reason), .rejectWithdrawalRequest, default: ())
    }
    func adminCreateTransaction(key: OperationKey, uid: String, type: EntryType, amount: Cents, description: String?, businessDate: String?) async throws -> Cents {
        try await result(.adminCreateTransaction(key: key, uid: uid, type: type, amount: amount, description: description, businessDate: businessDate), .adminCreateTransaction, default: Cents(value: 0))
    }
    func reverseTransaction(key: OperationKey, transferId: String, reason: String) async throws -> [String] {
        try await result(.reverseTransaction(key: key, transferId: transferId, reason: reason), .reverseTransaction, default: [String]())
    }
    func approveRateChange(key: OperationKey, rateChangeId: String) async throws {
        try await result(.approveRateChange(key: key, rateChangeId: rateChangeId), .approveRateChange, default: ())
    }
    func rejectRateChange(key: OperationKey, rateChangeId: String) async throws {
        try await result(.rejectRateChange(key: key, rateChangeId: rateChangeId), .rejectRateChange, default: ())
    }
    func updateBankSettings(key: OperationKey, premiumPercent: Decimal?, allowNewUsers: Bool?) async throws -> String? {
        try await result(.updateBankSettings(key: key, premiumPercent: premiumPercent, allowNewUsers: allowNewUsers), .updateBankSettings, default: String?.none)
    }
    func sendStatements(key: OperationKey, uid: String?, year: Int?, month: Int?) async throws -> StatementsResult {
        try await result(.sendStatements(key: key, uid: uid, year: year, month: month), .sendStatements,
                   default: StatementsResult(year: year ?? 2026, month: month ?? 12, sent: 0, skipped: 0))
    }
    func setupAdmin(key: OperationKey, uid: String) async throws {
        try await result(.setupAdmin(key: key, uid: uid), .setupAdmin, default: ())
    }
    func reopenWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws {
        try await result(.reopenWithdrawalRequest(key: key, requestId: requestId, reason: reason), .reopenWithdrawalRequest, default: ())
    }
    func cancelDecidedWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws {
        try await result(.cancelDecidedWithdrawalRequest(key: key, requestId: requestId, reason: reason), .cancelDecidedWithdrawalRequest, default: ())
    }
    func setInterestBearing(key: OperationKey, uid: String, interestBearing: Bool) async throws {
        try await result(.setInterestBearing(key: key, uid: uid, interestBearing: interestBearing), .setInterestBearing, default: ())
    }
}

/// One held call. The call records itself, then waits here.
final class PendingCall: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var outcome: Result<Any, Error>?
    private var cont: CheckedContinuation<Result<Any, Error>, Never>?
    func wait() async -> Result<Any, Error> {
        await withCheckedContinuation { (c: CheckedContinuation<Result<Any, Error>, Never>) in
            let now: Result<Any, Error>? = lock.withLock {
                entered = true
                if let o = outcome { return o }
                cont = c
                return nil
            }
            if let now { c.resume(returning: now) }
        }
    }
    private func resolve(_ r: Result<Any, Error>) {
        let c = lock.withLock { () -> CheckedContinuation<Result<Any, Error>, Never>? in
            outcome = r
            defer { cont = nil }
            return cont
        }
        c?.resume(returning: r)
    }
    func succeed(_ value: Any) { resolve(.success(value)) }
    func succeed() { resolve(.success(())) }
    func fail(_ error: Error) { resolve(.failure(error)) }
    var hasEntered: Bool { lock.withLock { entered } }
    func waitUntilEntered() async { while !hasEntered { await Task.yield() } }
}

// Gate: holds a call open until the test releases it.
//   let g = Gate(); ... in the fake: await g.wait() ... in the test: await g.waitUntilEntered(); g.release()
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var cont: CheckedContinuation<Void, Never>?
    var hasEntered: Bool { lock.withLock { entered } }
    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                entered = true
                if released { return true }
                cont = c
                return false
            }
            if resumeNow { c.resume() }
        }
    }
    func release() {
        let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { cont = nil }
            return cont
        }
        c?.resume()
    }
    /// Gives up after five seconds, so a gate that is never reached fails its test instead of hanging the run.
    func waitUntilEntered(file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(5)
        while !hasEntered {
            guard Date() < end else { return XCTFail("the gate was never reached", file: file, line: line) }
            await Task.yield()
        }
    }
}

// FakeAuth: an AuthClient for Session tests.
//   let auth = FakeAuth(uid: nil)              // uid is what `currentUid` reports
//   auth.claims = .success((bankId: "bank-1", role: "member", displayName: "Robin", email: "robin@example.com"))
//   auth.signInResult = .failure(SignInCancelled())
//   auth.signInUid = "member-2"                // the uid a successful sign-in produces
//   auth.signOutFailures = 1                   // the next n signOut() calls throw and leave the user signed in
//   auth.refreshHook = { ... }                 // runs inside refreshClaims, before it returns
//   auth.holdRefresh() -> Gate                 // the next refreshClaims waits on the gate (one shot); same for holdSignIn()
//   auth.events                                // "signIn", "refresh", "signOut" in order
final class FakeAuth: AuthClient, @unchecked Sendable {
    typealias Claims = (bankId: String?, role: String?, displayName: String, email: String)
    private let lock = NSLock()
    private var _uid: String?
    private var _events: [String] = []
    private var _claims: Result<Claims, Error> = .success((bankId: "bank-1", role: "member", displayName: "Robin", email: "robin@example.com"))
    private var _signInResult: Result<Void, Error> = .success(())
    private var _signInUid = "member-1"
    private var _signOutFailures = 0
    private var _refreshHook: (() -> Void)?
    private var refreshGate: Gate?
    private var signInGate: Gate?

    init(uid: String? = nil) { _uid = uid }

    var currentUid: String? { lock.withLock { _uid } }
    var events: [String] { lock.withLock { _events } }
    var claims: Result<Claims, Error> {
        get { lock.withLock { _claims } } set { lock.withLock { _claims = newValue } }
    }
    var signInResult: Result<Void, Error> {
        get { lock.withLock { _signInResult } } set { lock.withLock { _signInResult = newValue } }
    }
    var signInUid: String {
        get { lock.withLock { _signInUid } } set { lock.withLock { _signInUid = newValue } }
    }
    var signOutFailures: Int {
        get { lock.withLock { _signOutFailures } } set { lock.withLock { _signOutFailures = newValue } }
    }
    var refreshHook: (() -> Void)? {
        get { lock.withLock { _refreshHook } } set { lock.withLock { _refreshHook = newValue } }
    }
    /// Changes who the fake reports as signed in, without a signOut call (as if another sign-in replaced it).
    func setUid(_ uid: String?) { lock.withLock { _uid = uid } }
    func holdRefresh() -> Gate { let g = Gate(); lock.withLock { refreshGate = g }; return g }
    func holdSignIn() -> Gate { let g = Gate(); lock.withLock { signInGate = g }; return g }

    func signInWithGoogle() async throws {
        let gate = lock.withLock { () -> Gate? in
            _events.append("signIn")
            defer { signInGate = nil }
            return signInGate
        }
        await gate?.wait()
        try signInResult.get()
        lock.withLock { _uid = _signInUid }
    }
    func refreshClaims() async throws -> (bankId: String?, role: String?, displayName: String, email: String) {
        let gate = lock.withLock { () -> Gate? in
            _events.append("refresh")
            defer { refreshGate = nil }
            return refreshGate
        }
        refreshHook?()
        await gate?.wait()
        return try claims.get()
    }
    func signOut() throws {
        try lock.withLock {
            _events.append("signOut")
            if _signOutFailures > 0 {
                _signOutFailures -= 1
                throw FakeFailure()
            }
            _uid = nil
        }
    }
}

// GatedBankCalling: forwards to a FakeBankCalling, but createAccount can be held open.
final class GatedBankCalling: BankCalling, @unchecked Sendable {
    let inner = FakeBankCalling()
    private let lock = NSLock()
    private var gate: Gate?
    func holdCreateAccount() -> Gate { let g = Gate(); lock.withLock { gate = g }; return g }
    var calls: [FakeCall] { inner.calls }

    func createAccount(signIn: Bool) async throws -> (bankId: String, created: Bool) {
        let g = lock.withLock { () -> Gate? in defer { gate = nil }; return gate }
        await g?.wait()
        return try await inner.createAccount(signIn: signIn)
    }
    func createWithdrawalRequest(key: OperationKey, amount: Cents, description: String) async throws -> String {
        try await inner.createWithdrawalRequest(key: key, amount: amount, description: description)
    }
    func cancelWithdrawalRequest(key: OperationKey, requestId: String) async throws {
        try await inner.cancelWithdrawalRequest(key: key, requestId: requestId)
    }
    func approveWithdrawalRequest(key: OperationKey, requestId: String) async throws -> String {
        try await inner.approveWithdrawalRequest(key: key, requestId: requestId)
    }
    func rejectWithdrawalRequest(key: OperationKey, requestId: String, reason: String?) async throws {
        try await inner.rejectWithdrawalRequest(key: key, requestId: requestId, reason: reason)
    }
    func adminCreateTransaction(key: OperationKey, uid: String, type: EntryType, amount: Cents, description: String?, businessDate: String?) async throws -> Cents {
        try await inner.adminCreateTransaction(key: key, uid: uid, type: type, amount: amount, description: description, businessDate: businessDate)
    }
    func reverseTransaction(key: OperationKey, transferId: String, reason: String) async throws -> [String] {
        try await inner.reverseTransaction(key: key, transferId: transferId, reason: reason)
    }
    func approveRateChange(key: OperationKey, rateChangeId: String) async throws {
        try await inner.approveRateChange(key: key, rateChangeId: rateChangeId)
    }
    func rejectRateChange(key: OperationKey, rateChangeId: String) async throws {
        try await inner.rejectRateChange(key: key, rateChangeId: rateChangeId)
    }
    func updateBankSettings(key: OperationKey, premiumPercent: Decimal?, allowNewUsers: Bool?) async throws -> String? {
        try await inner.updateBankSettings(key: key, premiumPercent: premiumPercent, allowNewUsers: allowNewUsers)
    }
    func sendStatements(key: OperationKey, uid: String?, year: Int?, month: Int?) async throws -> StatementsResult {
        try await inner.sendStatements(key: key, uid: uid, year: year, month: month)
    }
    func reopenWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws {
        try await inner.reopenWithdrawalRequest(key: key, requestId: requestId, reason: reason)
    }
    func cancelDecidedWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws {
        try await inner.cancelDecidedWithdrawalRequest(key: key, requestId: requestId, reason: reason)
    }
    func setupAdmin(key: OperationKey, uid: String) async throws {
        try await inner.setupAdmin(key: key, uid: uid)
    }
    func setInterestBearing(key: OperationKey, uid: String, interestBearing: Bool) async throws {
        try await inner.setInterestBearing(key: key, uid: uid, interestBearing: interestBearing)
    }
}

// MARK: - Notifications (Task 15)
//
// FakeDeviceStore: `documents` is [deviceId: DeviceFields] for the one account; `writes` and `deletes` count calls.
//   `failDelete` / `failSet` make the next calls throw. `lastPath` is the (bankId, uid) of the last call.
// FakeDeviceRegistering: `events` is "register:<token>" / "unregister" in order; `signedInAtUnregister` is what
//   `auth.currentUid != nil` said at the moment unregister ran (so a test can prove "while still signed in").
// FakeNotificationSystem: `permission` is what the system says; `request()` answers `grants` and moves `permission`.
// FakePromptMemory: in-memory "was the pre-prompt offered".

final class FakeDeviceStore: DeviceStore, @unchecked Sendable {
    private let lock = NSLock()
    private var _documents: [String: DeviceFields] = [:]
    private var _writes = 0, _deletes = 0
    private var _failDelete = false, _failSet = false
    private var _lastPath: (bankId: String, uid: String)?
    var documents: [String: DeviceFields] { lock.withLock { _documents } }
    var writes: Int { lock.withLock { _writes } }
    var deletes: Int { lock.withLock { _deletes } }
    var lastPath: (bankId: String, uid: String)? { lock.withLock { _lastPath } }
    var failDelete: Bool { get { lock.withLock { _failDelete } } set { lock.withLock { _failDelete = newValue } } }
    var failSet: Bool { get { lock.withLock { _failSet } } set { lock.withLock { _failSet = newValue } } }
    func set(bankId: String, uid: String, deviceId: String, fields: DeviceFields) async throws {
        try lock.withLock {
            _writes += 1; _lastPath = (bankId, uid)
            if _failSet { throw BankError.offline }
            _documents[deviceId] = fields
        }
    }
    func delete(bankId: String, uid: String, deviceId: String) async throws {
        try lock.withLock {
            _deletes += 1; _lastPath = (bankId, uid)
            if _failDelete { throw BankError.offline }
            _documents[deviceId] = nil
        }
    }
}

final class FakeDeviceRegistering: DeviceRegistering, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    private var _signedInAtUnregister: Bool?
    private var _failUnregister = false, _failRegister = false
    private var _gate: Gate?
    weak var auth: FakeAuth?
    var events: [String] { lock.withLock { _events } }
    var signedInAtUnregister: Bool? { lock.withLock { _signedInAtUnregister } }
    var failUnregister: Bool { get { lock.withLock { _failUnregister } } set { lock.withLock { _failUnregister = newValue } } }
    var failRegister: Bool { get { lock.withLock { _failRegister } } set { lock.withLock { _failRegister = newValue } } }
    /// When set, `register` throws this instead of `.offline`.
    var registerError: Error? { get { lock.withLock { _registerError } } set { lock.withLock { _registerError = newValue } } }
    private var _registerError: Error?
    private var _unregisters = 0
    /// Every unregister but the first one started fails.
    var failUnregisterAfterFirst = false
    func holdUnregister() -> Gate { let g = Gate(); lock.withLock { _gate = g }; return g }
    func register(token: String) async throws {
        try lock.withLock {
            if let e = _registerError { throw e }
            if _failRegister { throw BankError.offline }
            _events.append("register:\(token)")
        }
    }
    func unregister() async throws {
        let gate = lock.withLock { () -> Gate? in
            _events.append("unregister")
            _signedInAtUnregister = auth?.currentUid != nil
            defer { _gate = nil }   // one shot: a gate holds one waiter
            return _gate
        }
        let mine = lock.withLock { () -> Int in _unregisters += 1; return _unregisters }
        await gate?.wait()
        if failUnregister || (failUnregisterAfterFirst && mine > 1) { throw BankError.offline }
    }
}

final class FakeNotificationSystem: NotificationSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var _permission: NotificationPermission
    private var _requests = 0, _remoteRegistrations = 0
    private var _grants = true
    private var _currentGate: Gate?
    init(_ permission: NotificationPermission = .notAsked) { _permission = permission }
    var permission: NotificationPermission { get { lock.withLock { _permission } } set { lock.withLock { _permission = newValue } } }
    var grants: Bool { get { lock.withLock { _grants } } set { lock.withLock { _grants = newValue } } }
    var requests: Int { lock.withLock { _requests } }
    var remoteRegistrations: Int { lock.withLock { _remoteRegistrations } }
    func holdCurrent() -> Gate { let g = Gate(); lock.withLock { _currentGate = g }; return g }
    func current() async -> NotificationPermission {
        let (value, gate) = lock.withLock { () -> (NotificationPermission, Gate?) in
            defer { _currentGate = nil }
            return (_permission, _currentGate)
        }
        await gate?.wait()
        return value
    }
    func requestAuthorization() async -> Bool {
        lock.withLock {
            _requests += 1
            _permission = _grants ? .allowed : .denied
            return _grants
        }
    }
    func registerForRemoteNotifications() async { lock.withLock { _remoteRegistrations += 1 } }
    private var _clears = 0
    var clears: Int { lock.withLock { _clears } }
    func clearDelivered() { lock.withLock { _clears += 1 } }
}

final class FakePromptMemory: PromptMemory, @unchecked Sendable {
    private let lock = NSLock()
    private var _offered = false
    private var _unconfirmed = false
    var wasOffered: Bool { lock.withLock { _offered } }
    func markOffered() { lock.withLock { _offered = true } }
    var deleteUnconfirmed: Bool { lock.withLock { _unconfirmed } }
    func setDeleteUnconfirmed(_ value: Bool) { lock.withLock { _unconfirmed = value } }
}

/// FakePushTokens: `events` is "deleteToken" / "fetch" in order. `fetched` is what the push service hands out next
/// (nil = no token, the unsigned-build state). `failDelete` makes deleteToken throw.
final class FakePushTokens: PushTokenControl, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    private var _fetched: String?
    private var _failDelete = false
    var events: [String] { lock.withLock { _events } }
    var fetched: String? { get { lock.withLock { _fetched } } set { lock.withLock { _fetched = newValue } } }
    var failDelete: Bool { get { lock.withLock { _failDelete } } set { lock.withLock { _failDelete = newValue } } }
    private var _deleteGate: Gate?
    /// Set: only calls up to this number fail, and `failDelete` is not looked at.
    var failFirstDeletes: Int?
    /// The next deleteToken waits on the gate (one shot) before it answers.
    func holdDelete() -> Gate { let g = Gate(); lock.withLock { _deleteGate = g }; return g }
    func deleteToken() async throws {
        let gate = lock.withLock { () -> Gate? in
            _events.append("deleteToken")
            defer { _deleteGate = nil }
            return _deleteGate
        }
        let mine = events.count
        await gate?.wait()
        if let first = failFirstDeletes { if mine <= first { throw BankError.offline } } else if failDelete { throw BankError.offline }
    }
    func currentToken() async throws -> String? { lock.withLock { _events.append("fetch"); return _fetched } }
}

/// FakeSavedData: the saved copy on the device. `clears` counts attempts; `fail` makes them throw; `hold()` keeps the next one open.
final class FakeSavedData: SavedDataClearing, @unchecked Sendable {
    private let lock = NSLock()
    private var _clears = 0, _fail = false
    private var _gate: Gate?
    var clears: Int { lock.withLock { _clears } }
    var fail: Bool { get { lock.withLock { _fail } } set { lock.withLock { _fail = newValue } } }
    var onClear: (@Sendable () -> Void)?
    func hold() -> Gate { let g = Gate(); lock.withLock { _gate = g }; return g }
    func clearSavedData() async throws {
        onClear?()
        let gate = lock.withLock { () -> Gate? in _clears += 1; defer { _gate = nil }; return _gate }
        await gate?.wait()
        if fail { throw FakeFailure() }
    }
}

final class MemoryOwnerStore: SavedDataOwnerStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: SavedDataOwner
    init(_ value: SavedDataOwner = .nobody) { self.value = value }
    func load() -> SavedDataOwner { lock.withLock { value } }
    func save(_ owner: SavedDataOwner) { lock.withLock { value = owner } }
}

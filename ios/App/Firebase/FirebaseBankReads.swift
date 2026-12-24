import Foundation
import FirebaseCore
import FirebaseFirestore
import BankCore
import os

/// Firestore reads for one bank. Only the queries of contract section 4.1 (and the no-index ones it lists).
/// Every `onChange` runs on the main thread. A listener error becomes `.failed(BankError)`.
/// A document that does not decode is skipped and logged by id only, so one bad document cannot blank a list.
final class FirebaseBankReads: BankReading, @unchecked Sendable {
    private let bankId: String
    private let log = Logger(subsystem: "com.mcducklabs.mcduckbank", category: "reads")

    private let faults: FaultReporter

    init(bankId: String, reporter: ErrorReporting = NoOpReporter()) {
        self.bankId = bankId
        faults = FaultReporter(screen: "reads", reporter: reporter)
    }

    /// The BankError for a Firestore error. The raw error is reported here (domain and code), not by the model: a missing
    /// index or an internal error is mapped to something the person sees as "could not be loaded" and the policy
    /// would never see it otherwise.
    func failed(_ error: Error, action: String) -> BankError {
        let ns = error as NSError
        return faults.raw(domain: ns.domain, code: ns.code, source: .read, action: action, thrown: Self.map(error))
    }

    private func reportDecode(_ e: DecodeError, action: String) { faults.decode(e, action: action) }

    private var db: Firestore { Firestore.firestore() }
    private var bank: DocumentReference { db.collection("banks").document(bankId) }
    private func col(_ name: String) -> CollectionReference { bank.collection(name) }

    // MARK: plumbing

    private final class Registration: Listening, @unchecked Sendable {
        private let lock = NSLock()
        private var registration: ListenerRegistration?
        private var stopped = false
        func set(_ r: ListenerRegistration) {
            lock.lock(); defer { lock.unlock() }
            if stopped { r.remove() } else { registration = r }
        }
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
        func stop() {
            lock.lock(); defer { lock.unlock() }
            stopped = true
            registration?.remove()
            registration = nil
        }
    }

    /// Timestamps become Dates, so BankCore's decoders (which know `TimestampLike`, not Firebase) can read them.
    static func plain(_ data: [String: Any]) -> [String: Any] {
        data.mapValues(plainValue)
    }
    private static func plainValue(_ v: Any) -> Any {
        if let t = v as? Timestamp { return t.dateValue() }
        if let d = v as? [String: Any] { return plain(d) }
        if let a = v as? [Any] { return a.map(plainValue) }
        return v
    }

    enum DocumentState: Equatable { case present, missing, offline }

    /// A document that is not there but was answered from the cache means "no connection", not "does not exist".
    static func documentState(exists: Bool, fromCache: Bool) -> DocumentState {
        exists ? .present : (fromCache ? .offline : .missing)
    }

    /// Pure mapping of a Firestore error code (raw value) to what the person sees.
    static func bankError(domain: String, code: Int) -> BankError {
        if domain == FirestoreErrorDomain, let code = FirestoreErrorCode.Code(rawValue: code) {
            switch code {
            case .permissionDenied: return .refused("You do not have access to this.")
            case .unauthenticated: return .notSignedIn
            case .unavailable: return .offline
            case .deadlineExceeded, .aborted, .internal, .resourceExhausted:
                return .retryable(code: "unavailable", message: "The bank could not be reached. Try again.")
            default: return .refused("This could not be loaded.")
            }
        }
        return .retryable(code: "unknown", message: "This could not be loaded.")
    }

    static func map(_ error: Error) -> BankError {
        let ns = error as NSError
        Logger(subsystem: "com.mcducklabs.mcduckbank", category: "reads")
            .error("firestore error domain=\(ns.domain, privacy: .public) code=\(ns.code)")
        return bankError(domain: ns.domain, code: ns.code)
    }

    /// Runs on the main thread, and not at all once the listener was stopped.
    private static func deliver(_ handle: Registration, _ work: @escaping () -> Void) {
        let run = { if !handle.isStopped { work() } }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
    }

    private func decodeAll<T>(_ snap: QuerySnapshot, _ one: (String, [String: Any]) throws -> T) -> [T] {
        decodeDocs(snap.documents, one)
    }

    private func decodeDocs<T>(_ docs: [QueryDocumentSnapshot], _ one: (String, [String: Any]) throws -> T) -> [T] {
        let result = Decode.list(docs.map { (id: $0.documentID, data: Self.plain($0.data())) }, one)
        for s in result.skipped {
            log.error("skipped a document that did not decode: \(s.path, privacy: .private) field \(s.field, privacy: .public)")
            reportDecode(s, action: "listener")
        }
        return result.items
    }

    private func watchDoc<T>(_ ref: DocumentReference, missing: String, onChange: @escaping (Loadable<T>) -> Void,
                             decode: @escaping (String, [String: Any]) throws -> T) -> Listening {
        let handle = Registration()
        let log = self.log
        handle.set(ref.addSnapshotListener { [weak self] snap, error in
            let value: Loadable<T>
            if let error { value = .failed(self?.failed(error, action: "document") ?? Self.map(error)) }
            else if let snap {
                switch Self.documentState(exists: snap.exists, fromCache: snap.metadata.isFromCache) {
                case .offline: value = .failed(.offline)
                case .missing: value = .failed(.refused(missing))
                case .present:
                    do { value = .loaded(try decode(snap.documentID, Self.plain(snap.data() ?? [:]))) }
                    catch let e as DecodeError {
                        log.error("a document did not decode: \(e.path, privacy: .private) field \(e.field, privacy: .public)")
                        self?.reportDecode(e, action: "document")
                        value = .failed(.refused("This could not be read."))
                    } catch { value = .failed(.refused("This could not be read.")) }
                }
            } else { return }
            Self.deliver(handle) { onChange(value) }
        })
        return handle
    }

    private func watchQuery<T>(_ query: Query, onChange: @escaping (Loadable<[T]>) -> Void,
                               decode: @escaping (String, [String: Any]) throws -> T) -> Listening {
        let handle = Registration()
        handle.set(query.addSnapshotListener { snap, error in
            let value: Loadable<[T]>
            if let error { value = .failed(self.failed(error, action: "listener")) }
            // An empty from-cache snapshot is deliberately NOT treated as offline (unlike a missing document): with the
            // persistent cache a genuinely empty list gets an empty from-cache snapshot on every listen after the first, and
            // the server's confirmation is a metadata-only change this listener never receives, so the error would never clear.
            else if let snap { value = .loaded(self.decodeAll(snap, decode)) }
            else { return }
            Self.deliver(handle) { onChange(value) }
        })
        return handle
    }

    private func fetch<T>(_ query: Query, decode: (String, [String: Any]) throws -> T) async throws -> (items: [T], last: QueryDocumentSnapshot?, rawCount: Int, skipped: Int, skippedFailures: [DecodeFailure]) {
        let snap: QuerySnapshot
        do { snap = try await query.getDocuments(source: .server) } catch { throw failed(error, action: "page") }
        let result = Decode.list(snap.documents.map { (id: $0.documentID, data: Self.plain($0.data())) }, decode)
        for s in result.skipped {
            log.error("skipped a document that did not decode: \(s.path, privacy: .private) field \(s.field, privacy: .public)")
        }
        return (result.items, snap.documents.last, snap.documents.count, result.skipped.count, result.skipped.map(DecodeFailure.init))
    }

    // MARK: BankReading

    func account(uid: String, onChange: @escaping (Loadable<Account>) -> Void) -> Listening {
        watchDoc(col("accounts").document(uid), missing: "Account not found.", onChange: onChange) { try Decode.account(id: $0, $1) }
    }

    func accounts(onChange: @escaping (Loadable<[Account]>) -> Void) -> Listening {
        watchQuery(col("accounts"), onChange: onChange) { try Decode.account(id: $0, $1) }
    }

    func bank(onChange: @escaping (Loadable<Bank>) -> Void) -> Listening {
        watchDoc(bank, missing: "Bank not found.", onChange: onChange) { try Decode.bank(id: $0, $1) }
    }

    func settings(onChange: @escaping (Loadable<BankSettings>) -> Void) -> Listening {
        watchDoc(col("private").document("settings"), missing: "Bank settings not found.", onChange: onChange) { try Decode.settings($1) }
    }

    func requests(uid: String, status: RequestStatus, onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening {
        // index 4: user_id ASC, status ASC, created_at DESC
        let q = col("withdrawal_tasks").whereField("user_id", isEqualTo: uid).whereField("status", isEqualTo: status.rawValue)
            .order(by: "created_at", descending: true)
        return watchQuery(q, onChange: onChange) { try Decode.request(id: $0, $1) }
    }

    func pendingRequests(onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening {
        // index 2: status ASC, created_at DESC (managers)
        let q = col("withdrawal_tasks").whereField("status", isEqualTo: RequestStatus.pending.rawValue)
            .order(by: "created_at", descending: true)
        return watchQuery(q, onChange: onChange) { try Decode.request(id: $0, $1) }
    }

    /// Approved, rejected and cancelled requests, most recently changed first. One-shot, from the server, a page at a time.
    /// Index: status ASC, updated_at DESC. A document without `updated_at` is skipped (counted), never fatal.
    func decidedRequestsPage(after: RequestCursor?, limit: Int) async throws -> RequestPage {
        guard limit > 0 else { return RequestPage(requests: [], next: nil) }
        let decided = [RequestStatus.approved, .rejected, .cancelled].map(\.rawValue)
        var q = col("withdrawal_tasks").whereField("status", in: decided).order(by: "updated_at", descending: true)
        if let after {
            guard let doc = after.token as? DocumentSnapshot else { throw BankError.refused("This page could not be loaded.") }
            q = q.start(afterDocument: doc)
        }
        // The cursor is the last document read, even one that was skipped, so paging never stalls on a bad request.
        let page = try await fetch(q.limit(to: limit)) { try Decode.decidedRequest(id: $0, $1) }
        return RequestPage(requests: page.items, next: page.rawCount == limit ? page.last.map { RequestCursor($0) } : nil,
                           skipped: page.skipped, skippedFailures: page.skippedFailures)
    }

    func pendingRateChanges(onChange: @escaping (Loadable<[RateChange]>) -> Void) -> Listening {
        // index 5: status ASC, created_at DESC
        let q = col("rate_changes").whereField("status", isEqualTo: RateChangeStatus.pending.rawValue)
            .order(by: "created_at", descending: true)
        return watchQuery(q, onChange: onChange) { try Decode.rateChange(id: $0, $1) }
    }

    private func ledger(uid: String) -> Query {
        // index 1: user_id ASC, timestamp DESC
        col("transactions").whereField("user_id", isEqualTo: uid).order(by: "timestamp", descending: true)
    }

    func recentRows(uid: String, limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening {
        watchQuery(ledger(uid: uid).limit(to: max(limit, 1)), onChange: onChange) { try Decode.ledgerRow(id: $0, $1) }
    }

    func rowsPage(uid: String, after: LedgerCursor?, limit: Int) async throws -> LedgerPage {
        guard limit > 0 else { return LedgerPage(rows: [], next: nil) }
        var q = ledger(uid: uid)
        if let after {
            guard let doc = after.token as? DocumentSnapshot else { throw BankError.refused("This page could not be loaded.") }
            q = q.start(afterDocument: doc)
        }
        let page = try await fetch(q.limit(to: limit)) { try Decode.ledgerRow(id: $0, $1) }
        // The cursor is the last document read, even one that was skipped, so paging never stalls on a bad row.
        let next = page.rawCount == limit ? page.last.map { LedgerCursor($0) } : nil
        return LedgerPage(rows: page.items, next: next, skipped: page.skipped, skippedFailures: page.skippedFailures)
    }

    /// Every account's rows: one field, so the automatic single-field index serves it.
    private func allLedger() -> Query { col("transactions").order(by: "timestamp", descending: true) }

    /// Fetches `limit` times 4 so that a caller that drops the house account's rows still has `limit` left.
    func recentAllRows(limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening {
        watchQuery(allLedger().limit(to: max(limit, 1) * 4), onChange: onChange) { try Decode.ledgerRow(id: $0, $1) }
    }

    func allRowsPage(after: LedgerCursor?, limit: Int) async throws -> LedgerPage {
        guard limit > 0 else { return LedgerPage(rows: [], next: nil) }
        var q = allLedger()
        if let after {
            guard let doc = after.token as? DocumentSnapshot else { throw BankError.refused("This page could not be loaded.") }
            q = q.start(afterDocument: doc)
        }
        let page = try await fetch(q.limit(to: limit)) { try Decode.ledgerRow(id: $0, $1) }
        let next = page.rawCount == limit ? page.last.map { LedgerCursor($0) } : nil
        return LedgerPage(rows: page.items, next: next, skipped: page.skipped, skippedFailures: page.skippedFailures)
    }

    /// Equality only: no ordering, so no index.
    func rows(uid: String, transferId: String) async throws -> [LedgerRow] {
        let q = col("transactions").whereField("user_id", isEqualTo: uid).whereField("transfer_id", isEqualTo: transferId)
        let rows = try await fetch(q) { try Decode.ledgerRow(id: $0, $1) }.items
        return rows.sorted { $0.id < $1.id }
    }

    func auditPage(archive: Bool, after: AuditCursor?, limit: Int) async throws -> AuditPage {
        // No filter, so no composite index: native entries have created_at, migrated ones have timestamp.
        guard limit > 0 else { return AuditPage(entries: [], next: nil) }
        var q = col("audit_logs").order(by: archive ? "timestamp" : "created_at", descending: true)
        if let after {
            guard let doc = after.token as? DocumentSnapshot else { throw BankError.refused("This page could not be loaded.") }
            q = q.start(afterDocument: doc)
        }
        // The cursor is the last document read, even one that was skipped, so paging never stalls on a bad entry.
        let page = try await fetch(q.limit(to: limit)) { try Decode.audit(id: $0, $1) }
        return AuditPage(entries: page.items, next: page.rawCount == limit ? page.last.map { AuditCursor($0) } : nil, skipped: page.skipped, skippedFailures: page.skippedFailures)
    }
}

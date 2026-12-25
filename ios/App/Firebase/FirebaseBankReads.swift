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

    /// These reads belong to the Firestore instance that was open when they were made (at sign-in).
    private let store: FirestoreStore.Lease

    init(bankId: String, reporter: ErrorReporting = NoOpReporter(), store: FirestoreStore.Lease = FirestoreStore.shared.lease()) {
        self.bankId = bankId
        self.store = store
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

    private var db: Firestore { store.firestore }
    private var bank: DocumentReference { db.collection("banks").document(bankId) }
    private func col(_ name: String) -> CollectionReference { bank.collection(name) }

    // MARK: plumbing

    private final class Registration: Listening, @unchecked Sendable {
        private let lock = NSLock()
        private var registration: ListenerRegistration?
        private var stopped = false
        /// Runs once, when the listener is stopped (cancels the gate's pending wait).
        var onStop: (() -> Void)?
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
            let hook = onStop
            onStop = nil
            hook?()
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

    /// The last plain list delivered to one listener (main thread only).
    private final class LastDelivered<V: Equatable>: @unchecked Sendable {
        private var value: Loadable<V>?
        func same(as new: Loadable<V>) -> Bool {
            if let value, value == new { return true }
            value = new
            return false
        }
    }

    /// Which skipped documents were already logged and reported on this listener, so the repeat delivery that follows a
    /// cache-to-server change (same documents) does not report them again. Used on the main thread only.
    private final class SeenSkips: @unchecked Sendable { var keys = Set<String>() }

    private func decodeDocs<T>(_ docs: [QueryDocumentSnapshot], seen: SeenSkips,
                               _ one: (String, [String: Any]) throws -> T) -> (items: [T], skipped: Int) {
        let result = Decode.list(docs.map { (id: $0.documentID, data: Self.plain($0.data())) }, one)
        for s in result.skipped where seen.keys.insert("\(s.path)|\(s.field)").inserted {
            log.error("skipped a document that did not decode: \(s.path, privacy: .private) field \(s.field, privacy: .public)")
            reportDecode(s, action: "listener")
        }
        return (result.items, result.skipped.count)
    }

    /// Every listener goes through a `ListenGate` (BankCore), which decides what the screen sees from the snapshot facts:
    /// an empty or missing answer from the cache is "not known yet" (see `ListenGate`). Listeners are added with
    /// `includeMetadataChanges: true` so the later server confirmation of an empty list or missing document is delivered.
    private func gated<V: Equatable>(whenAbsent: Loadable<V>, handle: Registration,
                                     onChange: @escaping (Loadable<V>) -> Void) -> ListenGate<V> {
        let gate = ListenGate<V>(whenAbsent: whenAbsent, scheduler: DispatchGateScheduler()) { value in
            Self.deliver(handle) { onChange(value) }
        }
        handle.onStop = { gate.stop() }
        return gate
    }

    /// Adds the listener, or says "offline" when these reads outlived their Firestore instance (their person has signed out).
    private func listen<V: Equatable>(_ handle: Registration, _ gate: ListenGate<V>, _ add: () -> ListenerRegistration) {
        if let registration = store.start(add) { handle.set(registration) } else {
            DispatchQueue.main.async { gate.receive(.failure(.offline)) }
        }
    }

    /// `missing` is what a document that the server says is absent means; every call site below passes a message, so each
    /// of them treats an absent document as an error (none is optional; see the table in the F2 report).
    private func watchDoc<T: Equatable>(_ ref: DocumentReference, missing: String, onChange: @escaping (Loadable<T>) -> Void,
                                        decode: @escaping (String, [String: Any]) throws -> T) -> Listening {
        let handle = Registration()
        let log = self.log
        let gate = gated(whenAbsent: .failed(.refused(missing)), handle: handle, onChange: onChange)
        listen(handle, gate) { ref.addSnapshotListener(includeMetadataChanges: true) { [weak self] snap, error in
            if let error { gate.receive(.failure(self?.failed(error, action: "document") ?? Self.map(error))); return }
            guard let snap else { return }
            let fromCache = snap.metadata.isFromCache
            guard snap.exists else { gate.receive(.absent(fromCache: fromCache)); return }
            do { gate.receive(.present(try decode(snap.documentID, Self.plain(snap.data() ?? [:])), fromCache: fromCache)) }
            catch let e as DecodeError {
                log.error("a document did not decode: \(e.path, privacy: .private) field \(e.field, privacy: .public)")
                self?.reportDecode(e, action: "document")
                gate.receive(.failure(.refused("This could not be read.")))
            } catch { gate.receive(.failure(.refused("This could not be read."))) }
        } }
        return handle
    }

    private func watchQuery<T: Equatable & Sendable>(_ query: Query, onChange: @escaping (Loadable<[T]>) -> Void,
                                                     decode: @escaping (String, [String: Any]) throws -> T) -> Listening {
        // The plain lists do not know about confirmation, so a delivery that only confirms is not delivered again.
        let last = LastDelivered<[T]>()
        return watchListed(query, onChange: { value in
            let plain = value.mapLoaded(\.items)
            if last.same(as: plain) { return }
            onChange(plain)
        }, decode: decode)
    }

    /// A list with the number of documents that could not be read. An empty answer is `confirmed` only when the server said it;
    /// a list of documents is confirmed when the snapshot did not come from the device's saved copy.
    private func watchListed<T: Equatable & Sendable>(_ query: Query, onChange: @escaping (Loadable<Listed<T>>) -> Void,
                                                      decode: @escaping (String, [String: Any]) throws -> T) -> Listening {
        let handle = Registration()
        let gate = gated(whenAbsent: .loaded(Listed([])), handle: handle, onChange: onChange)
        let seen = SeenSkips()
        listen(handle, gate) { query.addSnapshotListener(includeMetadataChanges: true) { [weak self] snap, error in
            guard let self else { return }
            if let error { gate.receive(.failure(self.failed(error, action: "listener"))); return }
            guard let snap else { return }
            let fromCache = snap.metadata.isFromCache
            // Judged on the documents the server sent, not on how many decoded: a list of only unreadable rows is not empty.
            if snap.documents.isEmpty { gate.receive(.absent(fromCache: fromCache)); return }
            let decoded = self.decodeDocs(snap.documents, seen: seen, decode)
            gate.receive(.present(Listed(decoded.items, skipped: decoded.skipped, confirmed: !fromCache), fromCache: fromCache))
        } }
        return handle
    }

    private func fetch<T>(_ query: Query, decode: (String, [String: Any]) throws -> T) async throws -> (items: [T], last: QueryDocumentSnapshot?, rawCount: Int, skipped: Int, skippedFailures: [DecodeFailure]) {
        let snap: QuerySnapshot
        do { snap = try await store.once { query.getDocuments(source: .server, completion: $0) } } catch { throw failed(error, action: "page") }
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

    func accountsListed(onChange: @escaping (Loadable<Listed<Account>>) -> Void) -> Listening {
        watchListed(col("accounts"), onChange: onChange) { try Decode.account(id: $0, $1) }
    }

    func bank(onChange: @escaping (Loadable<Bank>) -> Void) -> Listening {
        watchDoc(bank, missing: "Bank not found.", onChange: onChange) { try Decode.bank(id: $0, $1) }
    }

    func settings(onChange: @escaping (Loadable<BankSettings>) -> Void) -> Listening {
        watchDoc(col("private").document("settings"), missing: "Bank settings not found.", onChange: onChange) { try Decode.settings($1) }
    }

    /// index 4: user_id ASC, status ASC, created_at DESC
    private func requestsQuery(uid: String, status: RequestStatus) -> Query {
        col("withdrawal_tasks").whereField("user_id", isEqualTo: uid).whereField("status", isEqualTo: status.rawValue)
            .order(by: "created_at", descending: true)
    }
    /// index 2: status ASC, created_at DESC (managers)
    private var pendingRequestsQuery: Query {
        col("withdrawal_tasks").whereField("status", isEqualTo: RequestStatus.pending.rawValue).order(by: "created_at", descending: true)
    }
    /// index 5: status ASC, created_at DESC
    private var pendingRateChangesQuery: Query {
        col("rate_changes").whereField("status", isEqualTo: RateChangeStatus.pending.rawValue).order(by: "created_at", descending: true)
    }

    func requests(uid: String, status: RequestStatus, onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening {
        watchQuery(requestsQuery(uid: uid, status: status), onChange: onChange) { try Decode.request(id: $0, $1) }
    }

    func requestsListed(uid: String, status: RequestStatus, onChange: @escaping (Loadable<Listed<WithdrawalRequest>>) -> Void) -> Listening {
        watchListed(requestsQuery(uid: uid, status: status), onChange: onChange) { try Decode.request(id: $0, $1) }
    }

    func pendingRequests(onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening {
        watchQuery(pendingRequestsQuery, onChange: onChange) { try Decode.request(id: $0, $1) }
    }

    func pendingRequestsListed(onChange: @escaping (Loadable<Listed<WithdrawalRequest>>) -> Void) -> Listening {
        watchListed(pendingRequestsQuery, onChange: onChange) { try Decode.request(id: $0, $1) }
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
        watchQuery(pendingRateChangesQuery, onChange: onChange) { try Decode.rateChange(id: $0, $1) }
    }

    func pendingRateChangesListed(onChange: @escaping (Loadable<Listed<RateChange>>) -> Void) -> Listening {
        watchListed(pendingRateChangesQuery, onChange: onChange) { try Decode.rateChange(id: $0, $1) }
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

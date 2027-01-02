import Foundation
import Observation

/// The manager's Requests tab: pending withdrawal requests and the pending rate change, with approve and reject.
/// Three listeners feed it (pending requests, accounts for the owner's name and amounts, pending rate changes); the list is
/// `.loaded` only when all three have delivered, and any one failing makes the whole list `.failed` (never a partial
/// list that looks complete). Approving moves money, so every decision is one `BankOperation` per item that keeps its
/// key until the call finishes, an item only leaves the list when a listener says so, and Approve and Reject on one item
/// can never both be sent.
///
/// Managers also get the completed (decided) requests: a paged one-shot read from the server, never a listener and
/// never part of `items`, so a failure of either list leaves the other alone. It is read again from the first page after
/// every approve, reject, undo and cancel that the server ACCEPTED (started, never awaited by the action), on `retry()`,
/// whenever the model is started again, when the Requests screen appears or the app comes back (`refreshCompletedIfStale()`),
/// and when a waiting request leaves the list without a decision made here (decided on another device). A refusal or an
/// unknown outcome reloads nothing: the row, its error and its kept key stay. Undo (back to waiting) and
/// Cancel (reverses the entry) each need a reason and follow the kept-key rules of approve and reject. A kept undo or
/// cancel ends when its own action succeeds or is definitely refused, when a loaded list shows it landed, when the request
/// shows up in the waiting listener, or on `stop()`.
@MainActor
@Observable
public final class RequestsModel {
    public enum Item: Equatable, Sendable {
        case withdrawal(WithdrawalRequest, owner: Account?)
        case rateChange(RateChange)

        /// The document id (a request id or a rate change id).
        public var id: String {
            switch self {
            case .withdrawal(let r, _): return r.id
            case .rateChange(let c): return c.id
            }
        }
    }

    public enum Decision: Equatable, Sendable {
        case approved, rejected
        /// "Approved" / "Rejected": what a card says while it waits to leave the list.
        public var text: String { self == .approved ? "Approved" : "Rejected" }
    }

    /// The four figures of a rate change card, each to two decimals ("-2.14%" keeps its sign).
    public struct RateFigures: Equatable, Sendable {
        public let fedRate: String
        public let fedFundsPremium: String
        public let currentRate: String
        public let proposedRate: String
        public init(fedRate: String, fedFundsPremium: String, currentRate: String, proposedRate: String) {
            self.fedRate = fedRate; self.fedFundsPremium = fedFundsPremium
            self.currentRate = currentRate; self.proposedRate = proposedRate
        }
    }

    /// What can be done to a completed request.
    public enum CompletedAction: Equatable, Sendable { case undo, cancel }

    /// One row of the completed list.
    public struct CompletedItem: Equatable, Identifiable, Sendable {
        public let request: WithdrawalRequest
        public let owner: Account?
        public var id: String { request.id }
        public var ownerName: String { RequestsModel.ownerName(owner) }
        /// "Approved", "Approved, reversed", "Rejected" or "Cancelled".
        public let statusText: String
        /// When it was decided (when it was last changed, for one its owner cancelled): "Today" or "Dec 14".
        public let dateText: String
        /// Undo puts it back to waiting; offered for every completed request that has an entry to reverse or none to need.
        public let canUndo: Bool
        /// Cancel is for an approved request.
        public let canCancel: Bool
        /// Why an approved request has no actions: its entry cannot be found. Nil for every other row.
        public let unavailableReason: String?
    }

    public static let entryNotFoundText = "This request's entry cannot be found. Correct it with an ordinary entry."

    public static let completedPageSize = 20
    public static let skippedNotice = "Some entries could not be shown."

    /// The server counts UTF-16 code units of the trimmed note (contract 2.1).
    public static let reasonLimit = 500
    public static let reasonTooLongMessage = "Text must be at most 500 characters."
    public static let unknownOwnerName = "Unknown account"

    public private(set) var working: Set<String> = []
    /// "1 request could not be read." for the waiting requests the listener skipped; nil when none (or not loaded).
    public var unreadableRequestsText: String? {
        guard case .loaded = requests else { return nil }
        return DisplayText.couldNotBeRead(requestsSkipped, one: "request", many: "requests")
    }
    private var requestsSkipped = 0
    /// "1 rate proposal could not be read." for the pending rate changes the listener skipped; nil when none (or not loaded).
    public var unreadableRateChangesText: String? {
        guard case .loaded = rateChanges else { return nil }
        return DisplayText.couldNotBeRead(ratesSkipped, one: "rate proposal", many: "rate proposals")
    }
    private var ratesSkipped = 0
    public private(set) var errors: [String: BankError] = [:]
    /// Decisions the server accepted whose item the listener has not removed yet: shown as "Approved" / "Rejected", disabled.
    public private(set) var decided: [String: Decision] = [:]
    private var requests: Loadable<[WithdrawalRequest]> = .loading
    private var accounts: Loadable<[Account]> = .loading
    private var rateChanges: Loadable<[RateChange]> = .loading
    /// Items the listener removed while a decision for them was in flight; they stay so the server's answer can be shown.
    private var retained: [String: Item] = [:]
    /// Items a server-confirmed delivery lacked while something of ours was kept for them (a key, an error, a decision, a
    /// busy flag) and no delivery has brought back yet. When one returns it is a new appearance (undone, or proposed
    /// again): see `startNewAppearance`. It survives `stop`, `start` and `retry`, as the kept things do. An absence in the
    /// device's saved copy never counts, nor does a confirmed delivery that skipped a document (the item may be the
    /// unreadable one).
    @ObservationIgnored private var departed: Set<String> = []
    /// Which list each item we acted on belongs to (true: a rate change).
    @ObservationIgnored private var isRate: [String: Bool] = [:]
    /// Counts the appearances of each item. A call remembers the count it started under; an answer that arrives after the
    /// count moved on belongs to an earlier appearance and is not written onto this one.
    @ObservationIgnored private var appearances: [String: Int] = [:]

    // The completed list: separate from the waiting list in every way (own state, errors, busy set and keys).
    private var completedRequests: Loadable<[WithdrawalRequest]> = .loading
    /// More completed requests may exist.
    private var completedNext: RequestCursor?
    /// A completed page had documents that could not be read.
    public private(set) var hasSkippedEntries = false
    public private(set) var isLoadingMoreCompleted = false
    /// The failure of the latest `loadMoreCompleted()`; the list stays.
    public private(set) var completedLoadMoreError: BankError?
    /// The latest read of the first page failed while a list was already loaded: the list stays, this says why it may be
    /// out of date. Cleared by the next successful read.
    public private(set) var completedRefreshError: BankError?
    /// A read of the first page of completed requests is running (the first load or a refresh); the list stays meanwhile.
    public private(set) var isRefreshingCompleted = false
    /// What the server (or the model) said about the latest undo or cancel of a request: shown on its row.
    public private(set) var completedErrors: [String: BankError] = [:]
    private var completedWorking: Set<String> = []
    /// Whether the Completed list is open. Folded in a new model; `stop()`, `start()` and `retry()` leave it alone, and so
    /// does folding (the list stays loaded, with its errors and kept actions).
    public var showsCompleted = false

    public let identity: Identity
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var completedTask: Task<Void, Never>?
    @ObservationIgnored private var completedGeneration = 0
    @ObservationIgnored private let reads: BankReading
    @ObservationIgnored private let failures: FailureReporter
    @ObservationIgnored private let calls: BankCalling
    @ObservationIgnored private var listeners: [Listening] = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var started = false

    private struct Attempt {
        let decision: Decision
        let reason: String?
        let operation: BankOperation<Void>
    }
    /// One per item id, kept from the first send until the call finishes with a known outcome.
    @ObservationIgnored private var attempts: [String: Attempt] = [:]

    private struct CompletedAttempt {
        let action: CompletedAction
        let reason: String
        let operation: BankOperation<Void>
    }
    /// One per request id, kept after an unknown outcome; only the same action with the same reason retries with it.
    @ObservationIgnored private var completedAttempts: [String: CompletedAttempt] = [:]

    public init(identity: Identity, reads: BankReading, calls: BankCalling, reporter: ErrorReporting = NoOpReporter(),
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        self.failures = FailureReporter(screen: "requests", reporter: reporter)
        self.identity = identity
        self.reads = reads
        self.calls = calls
    }

    // MARK: - Listening

    public func start() {
        guard !started else { return }
        started = true
        generation += 1
        // Whatever an earlier run left is not a complete list any more.
        requests = .loading
        accounts = .loading
        rateChanges = .loading
        lastShown = [:]
        requestsSkipped = 0
        ratesSkipped = 0
        reloadCompleted(showLoading: true)
        let gen = generation
        listeners = [
            reads.pendingRequestsListed { [weak self] v in
                MainActor.assumeIsolated {
                    guard let self, self.live(gen) else { return }
                    self.failures.failed(v, action: "requests")
                    self.requests = v.mapLoaded(\.items)
                    if case .loaded(let l) = v { self.requestsSkipped = l.skipped; self.markDeparted(rate: false, ids: l.items.map(\.id), l) } else { self.requestsSkipped = 0 }
                    self.listsChanged()
                }
            },
            reads.accounts { [weak self] v in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.failures.failed(v, action: "accounts"); self.accounts = v; self.listsChanged() }
            },
            reads.pendingRateChangesListed { [weak self] v in
                MainActor.assumeIsolated {
                    guard let self, self.live(gen) else { return }
                    self.failures.failed(v, action: "rateChanges")
                    self.rateChanges = v.mapLoaded(\.items)
                    if case .loaded(let l) = v { self.ratesSkipped = l.skipped; self.markDeparted(rate: true, ids: l.items.map(\.id), l) } else { self.ratesSkipped = 0 }
                    self.listsChanged()
                }
            },
        ]
    }

    public func stop() {
        guard started else { return }
        started = false
        generation += 1
        completedGeneration += 1
        completedTask?.cancel()
        isLoadingMoreCompleted = false
        isRefreshingCompleted = false
        // Leaving the screen ends every kept undo or cancel; a call still in flight is told apart by `generation`.
        completedAttempts = [:]
        completedErrors = [:]
        completedRefreshError = nil
        listeners.forEach { $0.stop() }
        listeners = []
    }

    /// Starts everything again from the loading state (after an error).
    public func retry() {
        stop()
        requests = .loading
        accounts = .loading
        rateChanges = .loading
        requestsSkipped = 0
        ratesSkipped = 0
        start()
    }

    private func live(_ gen: Int) -> Bool { gen == generation && started }

    // MARK: - The list

    /// Rate changes first, then withdrawals, each oldest first. `.loaded` only when all three listeners have delivered.
    public var items: Loadable<[Item]> {
        if case .failed(let e) = requests { return .failed(e) }
        if case .failed(let e) = accounts { return .failed(e) }
        if case .failed(let e) = rateChanges { return .failed(e) }
        guard case .loaded = requests, case .loaded = accounts, case .loaded = rateChanges else { return .loading }
        var all = currentItems
        for item in retained.values where !all.contains(where: { $0.id == item.id }) { all.append(item) }
        return .loaded(Self.sorted(all))
    }

    /// The items the listeners hold now (no retained ones); empty until all three are loaded.
    private var currentItems: [Item] {
        guard case .loaded(let reqs) = requests, case .loaded(let accts) = accounts, case .loaded(let rates) = rateChanges else { return [] }
        let byId = Dictionary(accts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return rates.map { .rateChange($0) } + reqs.map { .withdrawal($0, owner: byId[$0.userId]) }
    }

    private static func sorted(_ items: [Item]) -> [Item] {
        func key(_ i: Item) -> (Int, Date, String) {
            switch i {
            case .rateChange(let c): return (0, c.createdAt, c.id)
            case .withdrawal(let r, _): return (1, r.createdAt, r.id)
            }
        }
        return items.sorted { key($0) < key($1) }
    }

    /// Items awaiting a decision: not "Approved"/"Rejected", not stale. Zero until the list has loaded.
    public var badgeCount: Int {
        guard case .loaded(let all) = items else { return 0 }
        return all.filter { decided[$0.id] == nil && retained[$0.id] == nil }.count
    }

    /// Called after every listener delivery: remember items that left while their decision was in flight, and forget
    /// decisions whose item has left.
    private func listsChanged() {
        guard case .loaded = requests, case .loaded = accounts, case .loaded = rateChanges else { return }
        let now = currentItems
        let ids = Set(now.map(\.id))
        for id in working where !ids.contains(id) && retained[id] == nil {
            if let item = lastShown[id] { retained[id] = item }
        }
        // A waiting request that left while no decision of ours was in flight or just accepted was decided or cancelled
        // elsewhere: the completed list is stale. (Ours reloads once, when the call returns.)
        let leftElsewhere = lastShown.contains { id, item in
            if case .withdrawal = item { return !ids.contains(id) && !working.contains(id) && decided[id] == nil }
            return false
        }
        // Gone for sure is decided when a delivery arrives (`markDeparted`): an absence in the saved copy may only be old, and
        // such an item keeps its key, so a lost reply is still retried with it and nothing is paid twice.
        // Back after leaving: a new appearance, with nothing of the old one.
        for id in departed.intersection(ids) {
            departed.remove(id)
            startNewAppearance(id)
        }
        for id in decided.keys where !ids.contains(id) { decided[id] = nil }
        for id in retained.keys where ids.contains(id) { retained[id] = nil }   // it came back
        // Nothing to keep for an item that is gone (and not being decided, not shown as stale).
        for id in Set(errors.keys).union(attempts.keys) where !ids.contains(id) && departed.contains(id) && retained[id] == nil && !working.contains(id) {
            errors[id] = nil
            attempts[id] = nil
        }
        endKeptAttemptsShownWaiting()
        lastShown = Dictionary(now.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if leftElsewhere { reloadCompleted(showLoading: false) }
    }
    @ObservationIgnored private var lastShown: [String: Item] = [:]

    /// A server-confirmed delivery without a skipped document proves that every item of its list that is not in it has
    /// left: those we kept anything for are marked, whether or not an earlier (cached) delivery showed them.
    private func markDeparted<T: Equatable & Sendable>(rate: Bool, ids: [String], _ list: Listed<T>) {
        guard list.confirmed, list.skipped == 0 else { return }
        let present = Set(ids)
        for (id, kindIsRate) in isRate where kindIsRate == rate && !present.contains(id) {
            if attempts[id] != nil || errors[id] != nil || decided[id] != nil || retained[id] != nil || working.contains(id) {
                departed.insert(id)
            }
        }
    }

    /// The item is on the waiting list again after leaving it: its kept key, error, decision and busy state belong to the
    /// earlier appearance and are dropped, and the call of that appearance (if still out) can no longer write anything.
    private func startNewAppearance(_ id: String) {
        appearances[id, default: 0] += 1
        attempts[id] = nil
        errors[id] = nil
        decided[id] = nil
        retained[id] = nil
        working.remove(id)
    }

    // MARK: - Words

    /// The owner's name, or "Unknown account" when the accounts listener has no such account.
    nonisolated public static func ownerName(_ owner: Account?) -> String {
        guard let owner, !owner.displayName.isEmpty else { return unknownOwnerName }
        return owner.displayName
    }

    /// The display name of an account the accounts listener holds (for example the manager who decided a request), or nil.
    public func accountName(for uid: String) -> String? {
        guard case .loaded(let accts) = accounts, let a = accts.first(where: { $0.id == uid }) else { return nil }
        let n = a.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? nil : n
    }

    /// "Available $980.00 · Balance $1,000.00", or nil when the owner's account is not known.
    nonisolated public static func ownerAmountsText(_ owner: Account?) -> String? {
        guard let owner else { return nil }
        return "Available \(Money.format(owner.available)) · Balance \(Money.format(owner.balance))"
    }

    /// True when the amount is more than the owner's balance (the server will refuse). False when the owner is unknown.
    nonisolated public static func exceedsBalance(_ request: WithdrawalRequest, owner: Account?) -> Bool {
        guard let owner else { return false }
        // The server refuses when the owner's holds are more than the balance (ledger.js); the request is part of the holds.
        return request.amount.value > owner.balance.value || owner.held.value > owner.balance.value
    }

    /// "Robin's pending requests ($30.00) are more than the balance ($20.00), so the bank will refuse to approve this."
    nonisolated public static func exceedsBalanceText(owner: Account) -> String {
        "\(ownerName(owner))'s pending requests (\(Money.format(owner.held))) are more than the balance (\(Money.format(owner.balance))), so the bank will refuse to approve this."
    }

    /// Spoken, for the buttons: "Approve $20.00 for Robin" (VoiceOver reads the money from the label).
    nonisolated public static func approveLabel(_ request: WithdrawalRequest, owner: Account?) -> String {
        "Approve \(DisplayText.spoken(request.amount)) for \(ownerName(owner))"
    }
    nonisolated public static func rejectLabel(_ request: WithdrawalRequest, owner: Account?) -> String {
        "Reject \(DisplayText.spoken(request.amount)) for \(ownerName(owner))"
    }

    nonisolated public static func figures(_ change: RateChange) -> RateFigures {
        RateFigures(fedRate: Money.formatPercent(change.benchmarkPercent),
                    fedFundsPremium: Money.formatPercent(change.premiumPercent),
                    currentRate: Money.formatPercent(change.currentPercent),
                    proposedRate: Money.formatPercent(change.proposedPercent))
    }

    /// Contract 2.10 (the rate in force is set at once) and 7.2 (interest is paid by the monthly run).
    public static let rateTakesEffectText = "If approved, the rate changes now. Interest is next paid at the monthly run."

    /// "Proposed today" or "Proposed Dec 14", by the bank's Central-time calendar day.
    nonisolated public static func proposedText(createdAt: Date, now: Date) -> String {
        let day = CentralDate.string(from: createdAt)
        if day == CentralDate.today(now: now) { return "Proposed today" }
        return "Proposed " + (DisplayText.shortDate(businessDate: day) ?? day)
    }

    /// Nil when the note may be sent; otherwise the server's own wording for a note that is too long.
    nonisolated public static func reasonProblem(_ reason: String) -> String? {
        reason.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count > reasonLimit ? reasonTooLongMessage : nil
    }

    // MARK: - Decisions

    public func isWorking(_ id: String) -> Bool { working.contains(id) || completedWorking.contains(id) }

    /// The decision a card must show instead of buttons ("Approved"/"Rejected"), if one was accepted.
    public func decision(for id: String) -> Decision? { decided[id] }

    /// True for an item the listener removed while its decision was in flight and whose answer was a refusal.
    public func isStale(_ id: String) -> Bool { retained[id] != nil && attempts[id] == nil && !working.contains(id) }

    /// The one decision that may still be sent for this item: after an unknown outcome only the same decision can be
    /// retried (the first call may have landed), so the other button is disabled.
    public func lockedDecision(for id: String) -> Decision? { attempts[id]?.decision }

    /// Both buttons share this: nothing is sent while a call is out, after an accepted decision, or on a stale card.
    public func canDecide(_ id: String) -> Bool {
        identity.role == .manager && !working.contains(id) && decided[id] == nil && !isStale(id)
            && !completedWorking.contains(id) && completedAttempts[id] == nil
    }

    public func canApprove(_ id: String) -> Bool { canDecide(id) && (lockedDecision(for: id) ?? .approved) == .approved }
    public func canReject(_ id: String) -> Bool { canDecide(id) && (lockedDecision(for: id) ?? .rejected) == .rejected }

    /// True after a failed attempt whose key is kept and nothing is in flight: the card then offers "Try again" and
    /// "Decide differently". (After `internal` on an approve the other decision may be the only way forward; contract 2.6, 2.10.)
    public func canRelease(_ id: String) -> Bool { attempts[id] != nil && !working.contains(id) && errors[id] != nil }

    /// Drops the kept decision so both buttons work again; the next decision uses a new key. The earlier decision may already
    /// have gone through: then the server refuses the new one ("already been decided") and nothing changes.
    public func releaseDecision(_ id: String) {
        guard canRelease(id) else { return }
        attempts[id] = nil
        errors[id] = nil
    }

    /// What the release confirmation says.
    public static let releaseWarning = "The earlier decision may already have gone through. If it did, the bank will refuse the new one and nothing changes."

    /// The note of the decision whose key is kept, so "Try again" resends exactly what the first try sent.
    public func keptReason(for id: String) -> String? { attempts[id]?.reason }

    /// Removes a stale card (its error has been read).
    public func dismissStale(_ id: String) {
        guard isStale(id) else { return }
        retained[id] = nil
        errors[id] = nil
    }

    /// The six actions the detail sheet calls return true only when the server call was sent and answered with success
    /// (a retry that the server answers with its stored success counts); after that the completed reload is started, not awaited.
    @discardableResult
    public func approve(_ request: WithdrawalRequest) async -> Bool {
        let id = request.id
        let succeeded = await decide(id: id, decision: .approved, reason: nil) { calls, key in
            _ = try await calls.approveWithdrawalRequest(key: key, requestId: id)
        }
        if succeeded { reloadCompleted(showLoading: false) }
        return succeeded
    }

    /// `reason` is optional: trimmed, and blank sends no reason at all.
    @discardableResult
    public func reject(_ request: WithdrawalRequest, reason: String?) async -> Bool {
        let id = request.id
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = (trimmed?.isEmpty ?? true) ? nil : trimmed
        if let note, let problem = Self.reasonProblem(note), canReject(id), itemExists(id) {
            isRate[id] = false
            errors[id] = .refused(problem)
            return false
        }
        let succeeded = await decide(id: id, decision: .rejected, reason: note) { calls, key in
            try await calls.rejectWithdrawalRequest(key: key, requestId: id, reason: note)
        }
        if succeeded { reloadCompleted(showLoading: false) }
        return succeeded
    }

    @discardableResult
    public func approveRate(_ change: RateChange) async -> Bool {
        let id = change.id
        return await decide(id: id, rate: true, decision: .approved, reason: nil) { calls, key in
            try await calls.approveRateChange(key: key, rateChangeId: id)
        }
    }

    @discardableResult
    public func rejectRate(_ change: RateChange) async -> Bool {
        let id = change.id
        return await decide(id: id, rate: true, decision: .rejected, reason: nil) { calls, key in
            try await calls.rejectRateChange(key: key, rateChangeId: id)
        }
    }

    private func itemExists(_ id: String) -> Bool {
        if case .loaded(let all) = items { return all.contains { $0.id == id } }
        return false
    }

    /// True only when the server accepted the decision; false when it was refused locally, refused, or its outcome is unknown.
    @discardableResult
    private func decide(id: String, rate: Bool = false, decision: Decision, reason: String?,
                        run: @escaping @Sendable (BankCalling, OperationKey) async throws -> Void) async -> Bool {
        guard canDecide(id), itemExists(id), (lockedDecision(for: id) ?? decision) == decision else { return false }
        // The same decision with the same note retries with the same key; anything else is a new action.
        let attempt: Attempt
        var retrying = false
        if let kept = attempts[id], kept.decision == decision, kept.reason == reason {
            attempt = kept
            retrying = true
        } else {
            // No automatic resend: after an unknown outcome the manager decides, with "Try again" (same key).
            let calls = self.calls
            attempt = Attempt(decision: decision, reason: reason, operation: BankOperation<Void>(delays: []) { key in try await run(calls, key) })
        }
        attempts[id] = attempt
        working.insert(id)
        errors[id] = nil
        let appearance = appearances[id, default: 0]
        isRate[id] = rate
        do {
            try await attempt.operation.send()
            // The item left and came back while this call was out: it was decided then (or was not); this appearance is new.
            guard appearances[id, default: 0] == appearance else { return true }
            attempts[id] = nil
            if retained[id] != nil {
                retained[id] = nil          // the listener had already removed it: nothing left to show
            } else if currentItems.contains(where: { $0.id == id }) {
                decided[id] = decision      // wait for the listener to remove it; no second decision meanwhile
            }
        } catch {
            failures.failed(error, action: "decide")
            guard appearances[id, default: 0] == appearance else { return false }
            let e = (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again.")
            // Only an unknown outcome keeps the key; a definite answer ends the action.
            switch e {
            case .retryable, .offline: break
            default:
                // A sign-in or role refusal of a retry proves nothing about the earlier, unknown attempt: keep its key.
                if !(retrying && e.saysNothingAboutEarlierAttempt) { attempts[id] = nil }
            }
            errors[id] = e
            working.remove(id)
            return false
        }
        working.remove(id)
        return true
    }

    // MARK: - Completed requests

    /// The completed requests, the most recently changed first, with the owner's name from the accounts listener (an
    /// account the listener does not have, or has not delivered yet, gives "Unknown account"). Always `.loaded([])` for a member.
    public var completed: Loadable<[CompletedItem]> {
        guard identity.role == .manager else { return .loaded([]) }
        switch completedRequests {
        case .loading: return .loading
        case .failed(let e): return .failed(e)
        case .loaded(let all):
            var byId: [String: Account] = [:]
            if case .loaded(let accts) = accounts { byId = Dictionary(accts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
            let today = now()
            return .loaded(all.map { r in
                let hasEntry = r.status == .approved && (r.transferId != nil || r.reversedByTransferId != nil)
                return CompletedItem(request: r, owner: byId[r.userId], statusText: Self.statusText(r),
                                     dateText: Self.completedDateText(r, now: today), canUndo: r.status != .pending && (r.status != .approved || hasEntry),
                                     canCancel: hasEntry,
                                     unavailableReason: r.status == .approved && !hasEntry ? Self.entryNotFoundText : nil)
            })
        }
    }

    /// "Approved", "Approved, reversed", "Rejected" or "Cancelled".
    nonisolated public static func statusText(_ r: WithdrawalRequest) -> String {
        switch r.status {
        case .approved: return r.reversedByTransferId != nil ? "Approved, reversed" : "Approved"
        case .rejected: return "Rejected"
        case .cancelled: return "Cancelled"
        case .pending: return "Waiting"
        }
    }

    /// "Today" or "Dec 14" (the bank's Central-time day) of `decidedAt`, else `updatedAt`; the same day logic as "Sent today".
    nonisolated public static func completedDateText(_ r: WithdrawalRequest, now: Date) -> String {
        let day = CentralDate.string(from: r.decidedAt ?? r.updatedAt)
        if day == CentralDate.today(now: now) { return "Today" }
        return DisplayText.shortDate(businessDate: day) ?? day
    }

    /// More completed requests can be read.
    public var canLoadMoreCompleted: Bool {
        guard identity.role == .manager, started, completedNext != nil, !isLoadingMoreCompleted else { return false }
        if case .loaded = completedRequests { return true }
        return false
    }

    /// Reads the next page; a failure keeps the list and is in `completedLoadMoreError`.
    public func loadMoreCompleted() async {
        guard canLoadMoreCompleted, let cursor = completedNext, case .loaded(let have) = completedRequests else { return }
        let gen = completedGeneration
        isLoadingMoreCompleted = true
        completedLoadMoreError = nil
        do {
            let page = try await reads.decidedRequestsPage(after: cursor, limit: Self.completedPageSize)
            guard gen == completedGeneration else { return }
            var seen = Set(have.map(\.id))
            var all = have
            for r in page.requests where seen.insert(r.id).inserted { all.append(r) }
            completedRequests = .loaded(all)
            completedNext = page.next
            if page.skipped > 0 { hasSkippedEntries = true }
            failures.skipped(count: page.skipped, details: page.skippedFailures, action: "skipped", fallbackCollection: "withdrawal_tasks")
            if page.next == nil { settleAttempts(list: all, complete: true, dropRefusals: false) }
        } catch {
            guard gen == completedGeneration else { return }
            failures.failed(error, action: "completed")
            completedLoadMoreError = Self.bankError(error)
        }
        isLoadingMoreCompleted = false
    }

    /// Pull to refresh: the first page again (the list stays until it arrives).
    public func refreshCompleted() async {
        reloadCompleted(showLoading: false)
        await waitForCompleted()
    }

    /// The Requests screen appeared or the app came back: read the first page again unless a read is already running (the
    /// first load included). No loading skeleton; the list stays on failure. Nothing for a member or a stopped model.
    public func refreshCompletedIfStale() {
        guard identity.role == .manager, started, !isRefreshingCompleted else { return }
        reloadCompleted(showLoading: false)
    }

    nonisolated private static func bankError(_ error: Error) -> BankError {
        (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again.")
    }

    /// Waits for the completed read that is running, if any.
    func waitForCompleted() async { await completedTask?.value }

    /// Starts reading the first page; whatever was in flight is dropped.
    private func reloadCompleted(showLoading: Bool) {
        completedGeneration += 1
        completedTask?.cancel()
        isLoadingMoreCompleted = false
        completedLoadMoreError = nil
        guard identity.role == .manager, started else { isRefreshingCompleted = false; return }
        isRefreshingCompleted = true
        if showLoading { completedRefreshError = nil; completedRequests = .loading; completedNext = nil; hasSkippedEntries = false }
        let gen = completedGeneration
        completedTask = Task { [weak self] in await self?.readFirstCompletedPage(gen) }
    }

    private func readFirstCompletedPage(_ gen: Int) async {
        defer { if gen == completedGeneration { isRefreshingCompleted = false } }
        do {
            let page = try await reads.decidedRequestsPage(after: nil, limit: Self.completedPageSize)
            guard gen == completedGeneration else { return }
            var seen = Set<String>()
            let list = page.requests.filter { seen.insert($0.id).inserted }
            completedRequests = .loaded(list)
            completedNext = page.next
            completedRefreshError = nil
            hasSkippedEntries = page.skipped > 0
            failures.skipped(count: page.skipped, details: page.skippedFailures, action: "skipped", fallbackCollection: "withdrawal_tasks")
            settleAttempts(list: list, complete: page.next == nil, dropRefusals: true)
        } catch {
            guard gen == completedGeneration else { return }
            failures.failed(error, action: "completed")
            if case .loaded = completedRequests {
                completedRefreshError = Self.bankError(error)     // the list, its rows, errors and keys stay
            } else {
                completedRequests = .failed(Self.bankError(error))
                completedNext = nil
            }
        }
    }

    /// A request the live listener shows as waiting is proof that a kept undo landed: the kept key has nothing left to do.
    /// Runs on every listener delivery and again when a call's outcome has been recorded (the listener may have answered
    /// while the call was still in flight).
    private func endKeptAttemptsShownWaiting() {
        let waiting = Set(currentItems.map(\.id))
        for id in completedAttempts.keys where waiting.contains(id) && !completedWorking.contains(id) {
            completedAttempts[id] = nil
            completedErrors[id] = nil
        }
    }

    /// After a list was read: a kept key (unknown outcome) is dropped only when the list shows its action landed (a cancel: the
    /// request reads cancelled; an undo: the whole list is read and the request is not in it); otherwise it stays until its own
    /// action succeeds or is definitely refused. Plain refusal messages are dropped after a first page (they describe a list
    /// that is gone), never after load-more.
    private func settleAttempts(list: [WithdrawalRequest], complete: Bool, dropRefusals: Bool) {
        let byId = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, attempt) in completedAttempts where !completedWorking.contains(id) {
            let landed: Bool
            switch attempt.action {
            case .cancel: landed = byId[id]?.status == .cancelled
            case .undo: landed = complete && byId[id] == nil
            }
            if landed { completedAttempts[id] = nil; completedErrors[id] = nil }
        }
        // A fresh first page makes an old refusal message stale, listed row or not.
        guard dropRefusals else { return }
        for id in completedErrors.keys where completedAttempts[id] == nil && !completedWorking.contains(id) {
            completedErrors[id] = nil
        }
    }

    // MARK: Undo and cancel

    /// The action that holds this request's key: one still in flight, or an earlier undo or cancel whose outcome is unknown.
    public func keptCompletedAction(for id: String) -> CompletedAction? { completedAttempts[id]?.action }
    /// The reason of that action, so "Try again" resends exactly what the first try sent.
    public func keptCompletedReason(for id: String) -> String? { completedAttempts[id]?.reason }

    private func canStartCompleted(_ id: String, _ action: CompletedAction) -> Bool {
        guard identity.role == .manager, started, !working.contains(id), !completedWorking.contains(id),
              attempts[id] == nil, decided[id] == nil else { return false }
        guard (completedAttempts[id]?.action ?? action) == action else { return false }
        if case .loaded(let all) = completedRequests { return all.contains { $0.id == id } }
        return false
    }

    /// Nothing is sent while a call is out, after an unknown outcome of the other action, or when the request is not listed.
    public func canUndo(_ id: String) -> Bool { canStartCompleted(id, .undo) }
    public func canCancelDecided(_ id: String) -> Bool { canStartCompleted(id, .cancel) }

    /// What the swipe and the menu of a completed row offer now, Undo first. Nothing while a call for it is out, and nothing
    /// while an action is kept: the row's visible "Try again" is then the only way on.
    public func completedActions(for item: CompletedItem) -> [CompletedAction] {
        let id = item.id
        guard !isWorking(id), keptCompletedAction(for: id) == nil else { return [] }
        var actions: [CompletedAction] = []
        if item.canUndo && canUndo(id) { actions.append(.undo) }
        if item.canCancel && canCancelDecided(id) { actions.append(.cancel) }
        return actions
    }

    /// Puts a decided request back to waiting. The reason is trimmed and required: a blank one sends nothing.
    @discardableResult
    public func undo(_ id: String, reason: String) async -> Bool {
        await completedAction(id, .undo, reason) { calls, key, note in
            try await calls.reopenWithdrawalRequest(key: key, requestId: id, reason: note)
        }
    }

    /// Cancels a decided request (the entry of an approved one is reversed). The reason is trimmed and required.
    @discardableResult
    public func cancelDecided(_ id: String, reason: String) async -> Bool {
        await completedAction(id, .cancel, reason) { calls, key, note in
            try await calls.cancelDecidedWithdrawalRequest(key: key, requestId: id, reason: note)
        }
    }

    private func completedAction(_ id: String, _ action: CompletedAction, _ reason: String,
                                 run: @escaping @Sendable (BankCalling, OperationKey, String) async throws -> Void) async -> Bool {
        guard canStartCompleted(id, action) else { return false }
        let note = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return false }
        if let problem = Self.reasonProblem(note) {
            if completedAttempts[id] == nil { completedErrors[id] = .refused(problem) }   // never hide a kept attempt's error
            return false
        }
        // The same action with the same reason retries with the same key; anything else is a new action.
        let attempt: CompletedAttempt
        var retrying = false
        if let kept = completedAttempts[id], kept.action == action, kept.reason == note {
            attempt = kept
            retrying = true
        } else {
            let calls = self.calls
            attempt = CompletedAttempt(action: action, reason: note,
                                       operation: BankOperation<Void>(delays: []) { key in try await run(calls, key, note) })
        }
        completedAttempts[id] = attempt
        completedWorking.insert(id)
        completedErrors[id] = nil
        let session = generation
        var succeeded = false
        do {
            try await attempt.operation.send()
            completedAttempts[id] = nil
            succeeded = true
        } catch {
            failures.failed(error, action: "decided")
            let e = Self.bankError(error)
            switch e {
            case .retryable, .offline: break      // unknown outcome: the key stays
            default:
                // A sign-in or role refusal of a retry proves nothing about the earlier, unknown attempt: keep its key.
                if !(retrying && e.saysNothingAboutEarlierAttempt) { completedAttempts[id] = nil }
            }
            completedErrors[id] = e
        }
        completedWorking.remove(id)
        // The screen was left (or restarted) meanwhile: stop() ended this attempt, so its late answer writes nothing.
        guard session == generation else { completedAttempts[id] = nil; completedErrors[id] = nil; return succeeded }
        endKeptAttemptsShownWaiting()
        // Only a success changes the list; after a refusal or an unknown outcome the row and its error stay as they are.
        if succeeded { reloadCompleted(showLoading: false) }
        return succeeded
    }
}

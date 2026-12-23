import Foundation
import Observation

/// The manager's Requests tab: pending withdrawal requests and the pending rate change, with approve and reject.
/// Three listeners feed it (pending requests, accounts for the owner's name and amounts, pending rate changes); the list is
/// `.loaded` once requests and accounts have delivered, and either failing makes the whole list `.failed` (never a
/// partial list that looks complete). The rate-change list is not fatal: while it loads or after it fails the withdrawal
/// requests show, and a failure adds the notice `ratesNotice`. Approving moves money, so every decision is one `BankOperation` per item that keeps its
/// key until the call finishes, an item only leaves the list when a listener says so, and Approve and Reject on one item
/// can never both be sent.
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

    /// The server counts UTF-16 code units of the trimmed note (contract 2.1).
    public static let reasonLimit = 500
    public static let reasonTooLongMessage = "Text must be at most 500 characters."
    public static let unknownOwnerName = "Unknown account"
    public static let ratesNoticeText = "Rate proposals could not be loaded."

    /// A small notice under the list when the pending-rate-change listener failed; nil otherwise (also while it loads).
    public var ratesNotice: String? {
        if case .failed = requests { return nil }
        if case .failed = accounts { return nil }
        if case .failed = rateChanges { return Self.ratesNoticeText }
        return nil
    }

    public private(set) var working: Set<String> = []
    public private(set) var errors: [String: BankError] = [:]
    /// Decisions the server accepted whose item the listener has not removed yet: shown as "Approved" / "Rejected", disabled.
    public private(set) var decided: [String: Decision] = [:]
    private var requests: Loadable<[WithdrawalRequest]> = .loading
    private var accounts: Loadable<[Account]> = .loading
    private var rateChanges: Loadable<[RateChange]> = .loading
    /// Items the listener removed while a decision for them was in flight; they stay so the server's answer can be shown.
    private var retained: [String: Item] = [:]

    public let identity: Identity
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

    public init(identity: Identity, reads: BankReading, calls: BankCalling, reporter: ErrorReporting = NoOpReporter()) {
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
        let gen = generation
        listeners = [
            reads.pendingRequests { [weak self] v in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.failures.failed(v, action: "requests"); self.requests = v; self.listsChanged() }
            },
            reads.accounts { [weak self] v in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.failures.failed(v, action: "accounts"); self.accounts = v; self.listsChanged() }
            },
            reads.pendingRateChanges { [weak self] v in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.failures.failed(v, action: "rateChanges"); self.rateChanges = v; self.listsChanged() }
            },
        ]
    }

    public func stop() {
        guard started else { return }
        started = false
        generation += 1
        listeners.forEach { $0.stop() }
        listeners = []
    }

    /// Starts everything again from the loading state (after an error).
    public func retry() {
        stop()
        requests = .loading
        accounts = .loading
        rateChanges = .loading
        start()
    }

    private func live(_ gen: Int) -> Bool { gen == generation && started }

    // MARK: - The list

    /// Rate changes first, then withdrawals, each oldest first. `.loaded` only when all three listeners have delivered.
    public var items: Loadable<[Item]> {
        if case .failed(let e) = requests { return .failed(e) }
        if case .failed(let e) = accounts { return .failed(e) }
        guard case .loaded = requests, case .loaded = accounts else { return .loading }
        var all = currentItems
        for item in retained.values where !all.contains(where: { $0.id == item.id }) { all.append(item) }
        return .loaded(Self.sorted(all))
    }

    /// The items the listeners hold now (no retained ones); empty until requests and accounts are loaded. Rate changes
    /// are included only while their listener is loaded: a failed or still-loading one is not fatal (see `ratesNotice`).
    private var currentItems: [Item] {
        guard case .loaded(let reqs) = requests, case .loaded(let accts) = accounts else { return [] }
        var rates: [RateChange] = []
        if case .loaded(let r) = rateChanges { rates = r }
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
        guard case .loaded = requests, case .loaded = accounts else { return }
        let now = currentItems
        let ids = Set(now.map(\.id))
        for id in working where !ids.contains(id) && retained[id] == nil {
            if let item = lastShown[id] { retained[id] = item }
        }
        for id in decided.keys where !ids.contains(id) { decided[id] = nil }
        for id in retained.keys where ids.contains(id) { retained[id] = nil }   // it came back
        // Nothing to keep for an item that is gone (and not being decided, not shown as stale).
        for id in Set(errors.keys).union(attempts.keys) where !ids.contains(id) && retained[id] == nil && !working.contains(id) {
            errors[id] = nil
            attempts[id] = nil
        }
        lastShown = Dictionary(now.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
    @ObservationIgnored private var lastShown: [String: Item] = [:]

    // MARK: - Words

    /// The owner's name, or "Unknown account" when the accounts listener has no such account.
    nonisolated public static func ownerName(_ owner: Account?) -> String {
        guard let owner, !owner.displayName.isEmpty else { return unknownOwnerName }
        return owner.displayName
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

    /// "Approve $20.00 for Robin?"
    nonisolated public static func approveQuestion(_ request: WithdrawalRequest, owner: Account?) -> String {
        "Approve \(Money.format(request.amount)) for \(ownerName(owner))?"
    }
    /// "Approve a rate of 2.25% a year?"
    nonisolated public static func approveRateQuestion(_ change: RateChange) -> String {
        "Approve a rate of \(Money.formatPercent(change.proposedPercent)) a year?"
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

    public func isWorking(_ id: String) -> Bool { working.contains(id) }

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

    public func approve(_ request: WithdrawalRequest) async {
        let id = request.id
        await decide(id: id, decision: .approved, reason: nil) { calls, key in
            _ = try await calls.approveWithdrawalRequest(key: key, requestId: id)
        }
    }

    /// `reason` is optional: trimmed, and blank sends no reason at all.
    public func reject(_ request: WithdrawalRequest, reason: String?) async {
        let id = request.id
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = (trimmed?.isEmpty ?? true) ? nil : trimmed
        if let note, let problem = Self.reasonProblem(note), canReject(id), itemExists(id) {
            errors[id] = .refused(problem)
            return
        }
        await decide(id: id, decision: .rejected, reason: note) { calls, key in
            try await calls.rejectWithdrawalRequest(key: key, requestId: id, reason: note)
        }
    }

    public func approveRate(_ change: RateChange) async {
        let id = change.id
        await decide(id: id, decision: .approved, reason: nil) { calls, key in
            try await calls.approveRateChange(key: key, rateChangeId: id)
        }
    }

    public func rejectRate(_ change: RateChange) async {
        let id = change.id
        await decide(id: id, decision: .rejected, reason: nil) { calls, key in
            try await calls.rejectRateChange(key: key, rateChangeId: id)
        }
    }

    private func itemExists(_ id: String) -> Bool {
        if case .loaded(let all) = items { return all.contains { $0.id == id } }
        return false
    }

    private func decide(id: String, decision: Decision, reason: String?,
                        run: @escaping @Sendable (BankCalling, OperationKey) async throws -> Void) async {
        guard canDecide(id), itemExists(id), (lockedDecision(for: id) ?? decision) == decision else { return }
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
        do {
            try await attempt.operation.send()
            attempts[id] = nil
            if retained[id] != nil {
                retained[id] = nil          // the listener had already removed it: nothing left to show
            } else if currentItems.contains(where: { $0.id == id }) {
                decided[id] = decision      // wait for the listener to remove it; no second decision meanwhile
            }
        } catch {
            failures.failed(error, action: "decide")
            let e = (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again.")
            // Only an unknown outcome keeps the key; a definite answer ends the action.
            switch e {
            case .retryable, .offline: break
            default:
                // A sign-in or role refusal of a retry proves nothing about the earlier, unknown attempt: keep its key.
                if !(retrying && e.saysNothingAboutEarlierAttempt) { attempts[id] = nil }
            }
            errors[id] = e
        }
        working.remove(id)
    }
}

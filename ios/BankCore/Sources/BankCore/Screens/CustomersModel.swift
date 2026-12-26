import Foundation
import Observation

/// The manager's Customers tab: every account of the bank, sorted by name, each with its balance, what is available when
/// that differs, and a marker when the person has requests waiting. Three listeners feed it:
/// - accounts: the list itself; `.failed` if it cannot be read;
/// - pending requests: only the markers. If it fails the list is still true, so it is shown without markers and with a
///   plain notice, never as an error;
/// - settings: only the house account's uid, which the Add transaction and Reverse sheets need to word a withdrawal.
@MainActor
@Observable
public final class CustomersModel {
    public struct Row: Equatable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public let balance: Cents
        public let available: Cents
        public let pendingCount: Int
        public let isMine: Bool
        public let photoURL: URL?
        public let lastLoginAt: Date?
        /// False only for the house account's row (the bank's own money is not a customer balance).
        public let showsBalance: Bool
        let timeZone: TimeZone

        public var balanceText: String { Money.format(balance) }
        /// Only when it differs from the balance (something is held).
        public var availableText: String? { available == balance ? nil : "Available " + Money.format(available) }
        /// "Last Login: 12/23/2026" in the device's zone, or "Last Login: never".
        public var lastLoginText: String { DisplayText.lastLogin(lastLoginAt, in: timeZone) }
        public var markerText: String? { pendingCount > 0 ? "\(pendingCount) waiting" : nil }
        /// The manager's own account, labelled as theirs.
        public var ownerLabel: String? { isMine ? "Your account" : nil }

        public var spokenSummary: String {
            var parts = [name]
            if showsBalance {
                parts.append("balance " + DisplayText.spoken(balance))
                if availableText != nil { parts.append("available " + DisplayText.spoken(available)) }
            }
            parts.append(lastLoginText)
            if let markerText { parts.append(markerText) }
            if isMine { parts.append("your account") }
            return parts.joined(separator: ", ")
        }
    }

    public static let markersNoticeText = "Waiting requests could not be shown. The list itself is up to date."

    public private(set) var rows: Loadable<[Row]> = .loading
    /// The accounts as listed (same order as `rows`); empty until they have loaded.
    public private(set) var accounts: [Account] = []
    public private(set) var houseUid: String?
    /// "1 account could not be read." under the list when the accounts listener skipped some; nil when none (or not loaded).
    public private(set) var unreadableAccountsText: String?
    private var pendingState: Loadable<[WithdrawalRequest]> = .loading
    private var accountsState: Loadable<[Account]> = .loading

    /// Plain words under the list when the markers could not be read; nil otherwise.
    public var markersNotice: String? {
        if case .failed = pendingState { return Self.markersNoticeText }
        return nil
    }

    @ObservationIgnored private var accountObservers: [@MainActor () -> Bool] = []
    /// Calls `change` after every delivery that rebuilds `accounts`, so a model that keeps state about an account
    /// can see each value the account shows, not only the last one before it looks. `change` returns false once its
    /// owner is gone; it is then dropped and never called again.
    public func observeAccounts(_ change: @escaping @MainActor () -> Bool) { accountObservers.append(change) }
    var accountObserverCount: Int { accountObservers.count }

    public let identity: Identity
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private let reads: BankReading
    @ObservationIgnored private let failures: FailureReporter
    @ObservationIgnored private var listeners: [Listening] = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var started = false

    public init(identity: Identity, reads: BankReading, reporter: ErrorReporting = NoOpReporter(),
                timeZone: TimeZone = .autoupdatingCurrent) {
        self.timeZone = timeZone
        self.failures = FailureReporter(screen: "customers", reporter: reporter)
        self.identity = identity
        self.reads = reads
    }

    public func start() {
        guard !started else { return }
        started = true
        generation += 1
        let gen = generation
        listeners = [
            reads.accountsListed { [weak self] value in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.failures.failed(value, action: "accounts"); self.accountsListed(value); self.rebuild() }
            },
            reads.pendingRequestsListed { [weak self] value in
                MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.failures.failed(value, action: "pending"); self.pendingState = value.mapLoaded(\.items); self.rebuild() }
            },
            reads.settings { [weak self] value in
                MainActor.assumeIsolated {
                    guard let self, self.live(gen) else { return }
                    self.failures.failed(value, action: "settings")
                    if case .loaded(let s) = value { self.houseUid = s.houseAccountUid; self.rebuild() }
                }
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

    /// After an error: listen again from the start.
    public func retry() {
        stop()
        accountsState = .loading
        pendingState = .loading
        unreadableAccountsText = nil
        rebuild()
        start()
    }

    private func live(_ gen: Int) -> Bool { gen == generation && started }

    private func accountsListed(_ value: Loadable<Listed<Account>>) {
        accountsState = value.mapLoaded(\.items)
        if case .loaded(let l) = value {
            unreadableAccountsText = DisplayText.couldNotBeRead(l.skipped, one: "account", many: "accounts")
        } else {
            unreadableAccountsText = nil
        }
    }

    private func rebuild() {
        switch accountsState {
        case .loading: rows = .loading; accounts = []
        case .failed(let e): rows = .failed(e); accounts = []
        case .loaded(let all):
            var waiting: [String: Int] = [:]
            if case .loaded(let requests) = pendingState { for r in requests { waiting[r.userId, default: 0] += 1 } }
            func name(_ a: Account) -> String {
                let n = a.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                return n.isEmpty ? a.email : n
            }
            // Case-insensitive; accounts with equal names keep the order they were delivered in.
            let ordered = all.enumerated().sorted { l, r in
                let a = name(l.element).lowercased(), b = name(r.element).lowercased()
                return a == b ? l.offset < r.offset : a < b
            }.map(\.element)
            accounts = ordered
            let house = houseUid
            rows = .loaded(ordered.map {
                Row(id: $0.id, name: name($0), balance: $0.balance, available: $0.available,
                    pendingCount: waiting[$0.id] ?? 0, isMine: $0.id == identity.uid, photoURL: $0.photoURL,
                    lastLoginAt: $0.lastLoginAt, showsBalance: $0.id != house, timeZone: timeZone)
            })
        }
        accountObservers = accountObservers.filter { $0() }
    }
}

/// The customer's account view: the same Home and history models a member has, but pointed at the customer's uid. The
/// signed-in manager's identity only decides what may be done (a manager cannot cancel or request for someone else).
public enum CustomerAccount {
    @MainActor
    public static func models(identity: Identity, uid: String, reads: BankReading, calls: BankCalling,
                              reporter: ErrorReporting = NoOpReporter())
        -> (home: HomeModel, transactions: TransactionsModel) {
        (HomeModel(identity: identity, accountUid: uid, reads: reads, calls: calls, reporter: reporter),
         TransactionsModel(identity: identity, accountUid: uid, reads: reads, reporter: reporter))
    }
}

extension TransactionsModel {
    /// "Reverse" is offered in an entry's detail only to a manager, and only for an entry that could be reversed.
    public func canReverse(_ row: LedgerRow) -> Bool { identity.role == .manager && ReverseModel.isReversible(row) }
}

import Foundation

/// Where a tapped notification leads, decided from its `data` map and the signed-in person's role (contract 5.2).
public enum PushRoute: Equatable, Sendable {
    case requests
    case request(id: String)
    case rateChange(id: String)
    /// The recipient's own ledger row, found by transfer id.
    case entry(transferId: String)
    case customer(uid: String)
    /// A screen that shows the bank's rate.
    case bankRate
    /// A server job (rate check, interest, reconcile) failed or found a problem. Managers only.
    case jobProblem
    /// A new build is ready in TestFlight. For members and managers alike. The id is only ASCII digits, or nil.
    case appUpdate(appStoreId: String?)
    case none

    /// A type the server only sends to managers gives a member `.none`; an unknown or missing type gives `.none`.
    public static func from(data: [String: String], role: Role) -> PushRoute {
        func value(_ key: String) -> String? { data[key].flatMap { $0.isEmpty ? nil : $0 } }
        let manager = role == .manager
        switch data["type"] {
        case "withdrawal_request":
            guard manager else { return .none }
            return value("request_id").map { .request(id: $0) } ?? .requests
        case "withdrawal_approved", "withdrawal_rejected", "request_reopened", "request_cancelled":
            return value("request_id").map { .request(id: $0) } ?? .requests
        case "transaction_posted", "transaction_reversed":
            return value("transfer_id").map { .entry(transferId: $0) } ?? .none
        case "account_negative":
            guard manager else { return .none }
            return value("uid").map { .customer(uid: $0) } ?? .none
        case "rate_change_proposed":
            guard manager else { return .none }
            return value("rate_change_id").map { .rateChange(id: $0) } ?? .requests
        case "rate_changed":
            return .bankRate
        case "rate_check_failed", "interest_failed", "reconcile_mismatch", "reconcile_failed":
            return manager ? .jobProblem : .none
        case "app_update":
            // The data is not trusted: only an id of 1 to 20 ASCII digits is kept, and no address from it is ever opened.
            let id = value("app_store_id").flatMap { $0.count <= 20 && $0.utf8.allSatisfy { (48...57).contains($0) } ? $0 : nil }
            return .appUpdate(appStoreId: id)
        default:
            return .none
        }
    }
}

/// What the app shows for a route. Tabs are always ones the role has.
public enum PushDestination: Equatable {
    case tab(AppSection)
    case entry(LedgerRow)
    case customer(uid: String)
    /// The entry could not be read: open `fallback` and say why. Never "not found".
    case entryUnavailable(fallback: AppSection, error: BankError)
    /// The TestFlight app, at this app's page when the id is known. The address is built here, never taken from the data.
    case testFlight(URL)

    /// Where an entry of the signed-in person's own account is shown: a member's Transactions tab; a manager has none, and
    /// their own (house) account's entries are under Customers.
    public static func entrySection(for role: Role) -> AppSection { role == .manager ? .customers : .transactions }

    /// `nil` for `.none`. A request, rate change or customer that no longer exists is not an error: the containing list shows.
    public static func resolve(_ route: PushRoute, identity: Identity, reads: BankReading) async -> PushDestination? {
        let manager = identity.role == .manager
        switch route {
        case .none:
            return nil
        case .requests, .request, .rateChange:
            return .tab(manager ? .requests : .home)
        case .appUpdate(let appStoreId):
            // Reads nothing from the bank.
            return .testFlight(URL(string: "itms-beta://" + (appStoreId.map { "beta.itunes.apple.com/v1/app/\($0)" } ?? ""))!)
        case .bankRate:
            return .tab(manager ? .settings : .profile)
        case .jobProblem:
            return .tab(manager ? .settings : .home)
        case .customer(let uid):
            return manager ? .customer(uid: uid) : nil
        case .entry(let transferId):
            let list = entrySection(for: identity.role)
            do {
                let rows = try await reads.rows(uid: identity.uid, transferId: transferId)
                if let first = rows.first { return .entry(first) }
                return .tab(list)
            } catch {
                return .entryUnavailable(fallback: list, error: (error as? BankError)
                    ?? .retryable(code: "unknown", message: "Something went wrong. Try again."))
            }
        }
    }
}

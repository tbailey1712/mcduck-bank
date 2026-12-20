import Foundation

/// The destinations of the app shell, in tab (and later sidebar) order.
public enum AppSection: String, CaseIterable, Hashable, Sendable {
    case home, transactions, profile, requests, customers, activity, settings

    public static func sections(for role: Role) -> [AppSection] {
        switch role {
        case .member: return [.home, .transactions, .profile]
        case .manager: return [.home, .requests, .customers, .activity, .settings]
        }
    }

    public var title: String {
        switch self {
        case .home: return "Home"
        case .transactions: return "Transactions"
        case .profile: return "Profile"
        case .requests: return "Requests"
        case .customers: return "Customers"
        case .activity: return "Activity"
        case .settings: return "Settings"
        }
    }
}

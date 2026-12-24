import Foundation

/// The destinations of the app shell, in tab order, which is also the sidebar order.
public enum AppSection: String, CaseIterable, Hashable, Sendable {
    case home, transactions, profile, requests, customers, activity, settings

    public static func sections(for role: Role) -> [AppSection] {
        switch role {
        case .member: return [.home, .transactions, .profile]
        case .manager: return [.home, .requests, .customers, .activity, .settings]
        }
    }

    /// The line under the app name in the sidebar: "Pat · Banker" for a manager; a member shows the name alone.
    public static func sidebarSubtitle(name: String, role: Role) -> String {
        switch role {
        case .manager: return name + " · Banker"
        case .member: return name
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

import XCTest
@testable import BankCore

final class AppSectionTests: XCTestCase {
    func test_member_hasThreeSectionsInOrder() {
        XCTAssertEqual(AppSection.sections(for: .member), [.home, .transactions, .profile])
        XCTAssertEqual(AppSection.sections(for: .member).map(\.title), ["Home", "Transactions", "Profile"])
    }

    func test_manager_hasFiveSectionsInOrder() {
        XCTAssertEqual(AppSection.sections(for: .manager), [.home, .requests, .customers, .activity, .settings])
        XCTAssertEqual(AppSection.sections(for: .manager).map(\.title), ["Home", "Requests", "Customers", "Activity", "Settings"])
    }

    /// Both layouts (tabs and sidebar) take their list from this one function.
    func test_sectionsForRole() {
        XCTAssertEqual(AppSection.sections(for: .member), [.home, .transactions, .profile])
        XCTAssertEqual(AppSection.sections(for: .manager), [.home, .requests, .customers, .activity, .settings])
        XCTAssertEqual(AppSection.sections(for: .member).count, 3)
        XCTAssertEqual(AppSection.sections(for: .manager).count, 5)
    }

    func test_sidebarSubtitle_managerNamesTheRole_memberShowsTheNameAlone() {
        XCTAssertEqual(AppSection.sidebarSubtitle(name: "Pat", role: .manager), "Pat · Banker")
        XCTAssertEqual(AppSection.sidebarSubtitle(name: "Robin", role: .member), "Robin")
    }
}

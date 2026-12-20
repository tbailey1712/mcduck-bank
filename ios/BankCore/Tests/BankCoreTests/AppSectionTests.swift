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
}

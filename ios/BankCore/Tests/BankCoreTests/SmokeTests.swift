import XCTest
@testable import BankCore

final class SmokeTests: XCTestCase {
    func test_packageBuilds() {
        XCTAssertEqual(BankCore.version, "0.1.0")
    }
}

import XCTest
@testable import McDuckBank

final class EnvironmentTests: XCTestCase {
    func test_displayNames() {
        XCTAssertEqual(AppEnvironment.emulator.displayName, "Emulator")
        XCTAssertEqual(AppEnvironment.stage.displayName, "Stage")
        XCTAssertEqual(AppEnvironment.production.displayName, "Production")
    }
}

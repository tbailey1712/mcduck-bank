import XCTest
@testable import McDuckBank

final class GoogleURLSchemeTests: XCTestCase {
    private let clientID = "111-example.apps.googleusercontent.com"
    private let scheme = "com.googleusercontent.apps.111-example"

    func test_reversesTheClientID() {
        XCTAssertEqual(GoogleURLScheme.reversed(clientID: clientID), scheme)
    }

    func test_registeredWhenTheSchemeIsListed() {
        let types: [[String: Any]] = [["CFBundleURLSchemes": ["other", scheme]]]
        XCTAssertTrue(GoogleURLScheme.isRegistered(clientID: clientID, urlTypes: types))
    }

    func test_notRegisteredWhenMissingEmptyOrDifferent() {
        XCTAssertFalse(GoogleURLScheme.isRegistered(clientID: clientID, urlTypes: nil))
        XCTAssertFalse(GoogleURLScheme.isRegistered(clientID: clientID, urlTypes: [["CFBundleURLSchemes": [""]]]))
        XCTAssertFalse(GoogleURLScheme.isRegistered(clientID: clientID, urlTypes: [["CFBundleURLSchemes": ["com.googleusercontent.apps.222-other"]]]))
        XCTAssertFalse(GoogleURLScheme.isRegistered(clientID: "", urlTypes: [["CFBundleURLSchemes": [""]]]))
    }
}

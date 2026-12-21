import XCTest
import BankCore
@testable import McDuckBank

/// The decisions inside the push adapters that need no Firebase service. Not covered here: the real Installations and
/// Messaging calls themselves (they need a signed build on a device; Task 18).
final class PushAdapterTests: XCTestCase {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.withLock { n } }
        func bump() { lock.withLock { n += 1 } }
    }

    func test_deviceId_notLive_isTheStandInAndNeverAsksTheSDK() async throws {
        let calls = Calls()
        let id = try await DeviceIdentity.deviceId(live: false) { calls.bump(); return "real-installation-id" }
        XCTAssertEqual(id, DeviceIdentity.emulatorDeviceId)
        XCTAssertEqual(calls.count, 0)
    }

    func test_deviceId_live_isTheInstallationId_andAFailurePropagates() async throws {
        let id = try await DeviceIdentity.deviceId(live: true) { "real-installation-id" }
        XCTAssertEqual(id, "real-installation-id")
        struct Boom: Error {}
        do { _ = try await DeviceIdentity.deviceId(live: true) { throw Boom() }; XCTFail("expected a throw") } catch is Boom {}
    }

    /// The test host runs in the emulator environment: the real entry point must not reach the Installations SDK.
    func test_installationId_inTheEmulatorEnvironment_isTheStandIn() async throws {
        try XCTSkipUnless(AppEnvironment.current == .emulator)
        let id = try await DeviceIdentity.installationId()
        XCTAssertEqual(id, DeviceIdentity.emulatorDeviceId)
    }

    func test_pushTokens_notLive_areQuietNoOps() async throws {
        let calls = Calls()
        let tokens = FirebasePushTokens(live: false, delete: { calls.bump() }, fetch: { calls.bump(); return "t" })
        try await tokens.deleteToken()
        let current = try await tokens.currentToken()
        XCTAssertNil(current)
        XCTAssertEqual(calls.count, 0, "the emulator environment never reaches the Messaging SDK")
    }

    func test_pushTokens_live_callThrough() async throws {
        let calls = Calls()
        let tokens = FirebasePushTokens(live: true, delete: { calls.bump() }, fetch: { "fresh" })
        try await tokens.deleteToken()
        let current = try await tokens.currentToken()
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(current, "fresh")
    }

    func test_skipNotificationPrompt_onlyInTheEmulatorEnvironment() {
        let args = ["McDuckBank", "-skipNotificationPrompt"]
        XCTAssertTrue(UserDefaultsPromptMemory.skipsPrompt(arguments: args, environment: .emulator))
        XCTAssertFalse(UserDefaultsPromptMemory.skipsPrompt(arguments: args, environment: .stage))
        XCTAssertFalse(UserDefaultsPromptMemory.skipsPrompt(arguments: args, environment: .production))
        XCTAssertFalse(UserDefaultsPromptMemory.skipsPrompt(arguments: ["McDuckBank"], environment: .emulator))
    }

    func test_tapData_keepsOnlyStringPairs() {
        let data = PushBridge.stringData(["type": "withdrawal_request", "request_id": "r1", "aps": ["alert": "x"], "n": 5, "gcm.message_id": "m"])
        XCTAssertEqual(data["type"], "withdrawal_request")
        XCTAssertEqual(data["request_id"], "r1")
        XCTAssertNil(data["aps"])
        XCTAssertNil(data["n"])
    }

    func test_platform() {
        #if os(macOS)
        XCTAssertEqual(DeviceIdentity.platform, "macos")
        #else
        XCTAssertEqual(DeviceIdentity.platform, "ios")
        #endif
    }
}

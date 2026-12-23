import XCTest
@testable import BankCore

final class DeviceRegistrarTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func make(_ store: FakeDeviceStore, platform: String = "ios", deviceId: String = "install-1") -> DeviceRegistrar {
        DeviceRegistrar(bankId: "bank-1", uid: "member-1", platform: platform, deviceId: { deviceId }, store: store, now: { self.now })
    }

    func test_register_writesOnlyAllowedKeys() async throws {
        let store = FakeDeviceStore()
        try await make(store).register(token: "fcm-token-1")
        XCTAssertEqual(store.documents.count, 1)
        let fields = try XCTUnwrap(store.documents["install-1"])
        XCTAssertEqual(Set(fields.keys), ["token", "platform", "updated_at"])
        XCTAssertTrue(Set(fields.keys).isSubset(of: DeviceRegistrar.allowedKeys))
        XCTAssertEqual(fields["token"], .string("fcm-token-1"))
        XCTAssertEqual(fields["platform"], .string("ios"))
        XCTAssertEqual(fields["updated_at"], .timestamp(now))
        XCTAssertEqual(store.lastPath?.bankId, "bank-1")
        XCTAssertEqual(store.lastPath?.uid, "member-1")
    }

    func test_register_macPlatform() async throws {
        let store = FakeDeviceStore()
        try await make(store, platform: "macos").register(token: "t")
        XCTAssertEqual(store.documents["install-1"]?["platform"], .string("macos"))
    }

    func test_tokenRefresh_overwritesSameDocument() async throws {
        let store = FakeDeviceStore()
        let registrar = make(store)
        try await registrar.register(token: "old")
        try await registrar.register(token: "new")
        XCTAssertEqual(store.writes, 2)
        XCTAssertEqual(store.documents.count, 1, "the same device document, not a second one")
        XCTAssertEqual(store.documents["install-1"]?["token"], .string("new"))
    }

    func test_unregister_deletesTheDeviceDocument() async throws {
        let store = FakeDeviceStore()
        let registrar = make(store)
        try await registrar.register(token: "t")
        try await registrar.unregister()
        XCTAssertTrue(store.documents.isEmpty)
        XCTAssertEqual(store.deletes, 1)
    }

    func test_register_emptyToken_writesNothing() async {
        let store = FakeDeviceStore()
        do { try await make(store).register(token: ""); XCTFail("expected a throw") } catch {}
        XCTAssertEqual(store.writes, 0)
    }

    func test_register_tooLongToken_writesNothing() async {
        let store = FakeDeviceStore()
        do { try await make(store).register(token: String(repeating: "a", count: 4097)); XCTFail("expected a throw") } catch {}
        XCTAssertEqual(store.writes, 0)
    }

    func test_storeFailure_propagates() async {
        let store = FakeDeviceStore()
        store.failSet = true
        do { try await make(store).register(token: "t"); XCTFail("expected a throw") } catch {}
    }

    func test_tokenLength_boundary() async throws {
        let store = FakeDeviceStore()
        try await make(store).register(token: String(repeating: "a", count: 4096))
        XCTAssertEqual(store.writes, 1, "4096 is the longest the rules accept")
        do { try await make(store).register(token: String(repeating: "a", count: 4097)); XCTFail("expected a throw") } catch {}
        XCTAssertEqual(store.writes, 1)
    }

    func test_deviceId_isResolvedOnce() async throws {
        let store = FakeDeviceStore()
        let calls = CallCounter()
        let registrar = DeviceRegistrar(bankId: "bank-1", uid: "member-1", platform: "ios",
                                        deviceId: { calls.bump(); return "install-1" }, store: store)
        try await registrar.register(token: "a")
        try await registrar.unregister()
        XCTAssertEqual(calls.count, 1, "register and delete cannot end up on different ids")
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.withLock { n } }
    func bump() { lock.withLock { n += 1 } }
}

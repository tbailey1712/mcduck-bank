import XCTest
@testable import BankCore

@MainActor
final class SheetGateTests: XCTestCase {
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")

    private func rig() async -> (PushCoordinator, SheetGate) {
        let push = PushCoordinator(system: FakeNotificationSystem(.allowed), memory: FakePromptMemory(), tokens: FakePushTokens(),
                                   makeRegistrar: { _ in FakeDeviceRegistering() })
        await push.signedIn(pat)
        return (push, SheetGate())
    }

    func test_noSheet_everythingAllowed() {
        let gate = SheetGate()
        XCTAssertTrue(gate.mayFollowRoute)
        XCTAssertTrue(gate.mayOfferSignOut)
        XCTAssertFalse(gate.isSheetOpen)
    }

    func test_openSheet_blocksRoutesAndSignOut_untilTheLastOneCloses() {
        let gate = SheetGate()
        let a = UUID(), b = UUID()
        gate.opened(a); gate.opened(b)
        XCTAssertFalse(gate.mayFollowRoute)
        XCTAssertFalse(gate.mayOfferSignOut)
        gate.closed(a)
        XCTAssertFalse(gate.mayFollowRoute, "one sheet is still open")
        gate.closed(b)
        XCTAssertTrue(gate.mayFollowRoute)
        XCTAssertTrue(gate.mayOfferSignOut)
    }

    func test_closingTwice_orAnUnknownSheet_changesNothing() {
        let gate = SheetGate()
        let a = UUID()
        gate.opened(a)
        gate.closed(UUID())
        XCTAssertFalse(gate.mayFollowRoute)
        gate.closed(a); gate.closed(a)
        XCTAssertTrue(gate.mayFollowRoute)
    }

    func test_routeDuringSheet_isHeld_thenFollowedOnce_afterClose() async {
        let (push, gate) = await rig()
        let sheet = UUID()
        gate.opened(sheet)
        push.received(tap: ["type": "withdrawal_request", "request_id": "r1"])
        XCTAssertEqual(push.pendingRoute, .request(id: "r1"), "the tap is kept")
        XCTAssertNil(push.routeToFollow(gate: gate), "but not followed while the sheet is open")
        XCTAssertEqual(push.pendingRoute, .request(id: "r1"), "and not lost")
        gate.closed(sheet)
        XCTAssertEqual(push.routeToFollow(gate: gate), .request(id: "r1"))
        XCTAssertEqual(push.pendingRoute, .request(id: "r1"), "asking does not consume: the screen consumes once it has followed")
        push.consumeRoute()
        XCTAssertNil(push.routeToFollow(gate: gate), "followed once")
    }

    func test_signOut_dropsAHeldRoute() async {
        let (push, gate) = await rig()
        gate.opened(UUID())
        push.received(tap: ["type": "withdrawal_request", "request_id": "r1"])
        push.signedOut()
        XCTAssertNil(push.pendingRoute)
        gate.closed(gate.openSheets.first!)
        XCTAssertNil(push.routeToFollow(gate: gate))
    }

    func test_routeWithNoSheet_isFollowedAtOnce() async {
        let (push, gate) = await rig()
        push.received(tap: ["type": "withdrawal_request", "request_id": "r1"])
        XCTAssertEqual(push.routeToFollow(gate: gate), .request(id: "r1"))
    }

    func test_manyOpenCloseCycles_neverLeaveTheGateStuck_andEachOpenHoldsAgain() async {
        let (push, gate) = await rig()
        let note = UUID(), request = UUID()
        for _ in 0..<50 {
            gate.opened(note)                       // the reject-note sheet, then the request sheet on top of nothing else
            push.received(tap: ["type": "withdrawal_request", "request_id": "r1"])
            XCTAssertNil(push.routeToFollow(gate: gate), "a typed reject note must not be replaced by a route")
            gate.closed(note)
            gate.opened(request); gate.closed(request)
            XCTAssertEqual(push.routeToFollow(gate: gate), .request(id: "r1"))
            push.consumeRoute()
        }
        XCTAssertTrue(gate.mayFollowRoute)
        XCTAssertTrue(gate.openSheets.isEmpty)
    }

    // MARK: layout

    func test_layoutRule_phoneAlwaysTabs_padAndMacSidebar() {
        XCTAssertFalse(LayoutRule.usesSidebar(.phone), "also a Pro Max in landscape: the device decides, not the width")
        XCTAssertTrue(LayoutRule.usesSidebar(.pad))
        XCTAssertTrue(LayoutRule.usesSidebar(.mac))
    }

    func test_updateRoute_duringSheet_isHeld_thenFollowedAfterClose() async {
        let (push, gate) = await rig()
        let sheet = UUID()
        gate.opened(sheet)
        push.received(tap: ["type": "app_update", "app_store_id": "123456"])
        XCTAssertEqual(push.pendingRoute, .appUpdate(appStoreId: "123456"))
        XCTAssertNil(push.routeToFollow(gate: gate))
        gate.closed(sheet)
        XCTAssertEqual(push.routeToFollow(gate: gate), .appUpdate(appStoreId: "123456"))
    }
}

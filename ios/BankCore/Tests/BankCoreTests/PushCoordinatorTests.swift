import XCTest
@testable import BankCore

@MainActor
final class PushCoordinatorTests: XCTestCase {
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")

    private struct Rig {
        let push: PushCoordinator
        let system: FakeNotificationSystem
        let memory: FakePromptMemory
        let device: FakeDeviceRegistering
    }

    private func rig(_ permission: NotificationPermission = .notAsked, memory: FakePromptMemory = FakePromptMemory()) -> Rig {
        let system = FakeNotificationSystem(permission)
        let device = FakeDeviceRegistering()
        let push = PushCoordinator(system: system, memory: memory, makeRegistrar: { _ in device })
        return Rig(push: push, system: system, memory: memory, device: device)
    }

    // MARK: asked once

    func test_permissionAskedOnceAfterSignIn() async {
        let memory = FakePromptMemory()
        let first = rig(memory: memory)
        XCTAssertFalse(first.push.showsPrePrompt, "nothing before sign-in")
        await first.push.signedIn(robin)
        XCTAssertTrue(first.push.showsPrePrompt)
        XCTAssertEqual(first.system.requests, 0, "the system prompt waits for the person to say yes")
        await first.push.allow()
        XCTAssertFalse(first.push.showsPrePrompt)
        XCTAssertEqual(first.system.requests, 1)
        XCTAssertEqual(first.system.remoteRegistrations, 1)
        // Sign out and in again, then a new launch (same memory): never again.
        await first.push.cleanup(); first.push.signedOut()
        await first.push.signedIn(robin)
        XCTAssertFalse(first.push.showsPrePrompt)
        let later = rig(.notAsked, memory: memory)   // the system still says "not determined", memory says it was offered
        await later.push.signedIn(robin)
        XCTAssertFalse(later.push.showsPrePrompt)
        XCTAssertEqual(later.system.requests, 0)
    }

    func test_notNow_doesNotAskAgainButProfileCan() async {
        let r = rig()
        await r.push.signedIn(robin)
        r.push.notNow()
        XCTAssertFalse(r.push.showsPrePrompt)
        XCTAssertEqual(r.system.requests, 0)
        await r.push.signedIn(robin)
        XCTAssertFalse(r.push.showsPrePrompt)
        await r.push.turnOn()   // Profile's "Turn on"
        XCTAssertEqual(r.system.requests, 1)
    }

    func test_alreadyAllowed_registersForRemoteWithoutAPrompt() async {
        let r = rig(.allowed)
        await r.push.signedIn(robin)
        XCTAssertFalse(r.push.showsPrePrompt)
        XCTAssertEqual(r.system.requests, 0)
        XCTAssertEqual(r.system.remoteRegistrations, 1)
    }

    func test_alreadyDenied_neverPrompts() async {
        let r = rig(.denied)
        await r.push.signedIn(robin)
        XCTAssertFalse(r.push.showsPrePrompt)
        XCTAssertEqual(r.system.requests, 0)
        XCTAssertEqual(r.system.remoteRegistrations, 0)
    }

    func test_refusedAtTheSystemPrompt_registersNothing() async {
        let r = rig()
        r.system.grants = false
        await r.push.signedIn(robin)
        await r.push.allow()
        XCTAssertEqual(r.system.requests, 1)
        XCTAssertEqual(r.system.remoteRegistrations, 0)
        XCTAssertTrue(r.device.events.isEmpty)
    }

    // MARK: token

    func test_tokenBeforeSignIn_isKeptAndWrittenAtSignIn() async {
        let r = rig(.allowed)
        await r.push.tokenReceived("t1")
        XCTAssertTrue(r.device.events.isEmpty, "nobody signed in: nothing to write")
        await r.push.signedIn(robin)
        XCTAssertEqual(r.device.events, ["register:t1"])
    }

    func test_noToken_isAQuietState() async {
        let r = rig(.allowed)
        await r.push.signedIn(robin)
        XCTAssertTrue(r.device.events.isEmpty)
        XCTAssertNil(r.push.registrationProblem)
    }

    func test_tokenRefreshWhileSignedIn_registersAgain() async {
        let r = rig(.allowed)
        await r.push.signedIn(robin)
        await r.push.tokenReceived("a")
        await r.push.tokenReceived("b")
        XCTAssertEqual(r.device.events, ["register:a", "register:b"])
    }

    func test_registerFailure_isQuietAndRetriedLater() async {
        let r = rig(.allowed)
        await r.push.signedIn(robin)
        r.device.failRegister = true
        await r.push.tokenReceived("a")
        XCTAssertTrue(r.device.events.isEmpty)
        r.device.failRegister = false
        await r.push.retryRegistration()
        XCTAssertEqual(r.device.events, ["register:a"])
        await r.push.retryRegistration()
        XCTAssertEqual(r.device.events, ["register:a"], "already written: no second write")
    }

    func test_tokenAfterSignOut_isNotWritten() async {
        let r = rig(.allowed)
        await r.push.signedIn(robin)
        await r.push.cleanup(); r.push.signedOut()
        await r.push.tokenReceived("late")
        XCTAssertEqual(r.device.events, ["unregister"])
    }

    // MARK: sign-out

    func test_signOut_deletesDeviceFirst() async {
        let auth = FakeAuth(uid: "member-1")
        let session = Session(auth: auth, calls: FakeBankCalling())
        await session.start()
        let r = rig(.allowed)
        r.device.auth = auth
        await r.push.signedIn(robin)
        await r.push.tokenReceived("t")
        await session.signOut(before: { await r.push.cleanup() })
        XCTAssertEqual(r.device.events, ["register:t", "unregister"])
        XCTAssertEqual(r.device.signedInAtUnregister, true, "the delete ran while still signed in")
        XCTAssertEqual(auth.events.last, "signOut")
        XCTAssertEqual(session.state, .signedOut)
    }

    func test_signOut_completesWhenDeleteFails() async {
        let auth = FakeAuth(uid: "member-1")
        let session = Session(auth: auth, calls: FakeBankCalling())
        await session.start()
        let r = rig(.allowed)
        r.device.auth = auth
        r.device.failUnregister = true
        await r.push.signedIn(robin)
        await session.signOut(before: { await r.push.cleanup() })
        XCTAssertEqual(r.device.events, ["unregister"])
        XCTAssertEqual(session.state, .signedOut)
        XCTAssertNil(auth.currentUid)
    }

    func test_signOut_completesWhenDeleteHangs() async {
        let auth = FakeAuth(uid: "member-1")
        let session = Session(auth: auth, calls: FakeBankCalling(), cleanupLimit: .milliseconds(100))
        await session.start()
        let r = rig(.allowed)
        r.device.auth = auth
        let gate = r.device.holdUnregister()
        await r.push.signedIn(robin)
        await session.signOut(before: { await r.push.cleanup() })
        XCTAssertEqual(session.state, .signedOut)
        gate.release()
    }

    func test_cleanupWithoutSignIn_doesNothing() async {
        let r = rig(.allowed)
        await r.push.cleanup()
        XCTAssertTrue(r.device.events.isEmpty)
    }

    // MARK: taps

    func test_tap_whileSignedOut_routesNowhere() async {
        let r = rig(.allowed)
        r.push.received(tap: ["type": "withdrawal_request", "request_id": "r1"])
        XCTAssertNil(r.push.pendingRoute)
        await r.push.signedIn(pat)
        XCTAssertEqual(r.push.pendingRoute, .request(id: "r1"), "a tap that opened the app waits for the sign-in")
    }

    func test_tap_signedIn_routesByRole() async {
        let r = rig(.allowed)
        await r.push.signedIn(robin)
        r.push.received(tap: ["type": "withdrawal_request", "request_id": "r1"])
        XCTAssertNil(r.push.pendingRoute, "a member gets nothing for a manager-only type")
        r.push.received(tap: ["type": "rate_changed"])
        XCTAssertEqual(r.push.pendingRoute, .bankRate)
        r.push.consumeRoute()
        XCTAssertNil(r.push.pendingRoute)
    }

    func test_tap_afterSignOut_routesNowhere() async {
        let r = rig(.allowed)
        await r.push.signedIn(pat)
        await r.push.cleanup(); r.push.signedOut()
        r.push.received(tap: ["type": "rate_changed"])
        XCTAssertNil(r.push.pendingRoute)
        await r.push.signedIn(pat)
        XCTAssertNil(r.push.pendingRoute, "a tap while signed out is not kept for a later sign-in")
    }

    func test_queuedTap_isDroppedWhenLaunchEndsSignedOut() async {
        let r = rig(.allowed)
        r.push.received(tap: ["type": "rate_changed"])
        r.push.launchEndedSignedOut()
        await r.push.signedIn(robin)
        XCTAssertNil(r.push.pendingRoute)
    }

    func test_tap_ofAnotherPersonsRole_isDroppedAtSignIn() async {
        let r = rig(.allowed)
        r.push.received(tap: ["type": "interest_failed"])   // a manager-only notification
        await r.push.signedIn(robin)
        XCTAssertNil(r.push.pendingRoute)
    }
}

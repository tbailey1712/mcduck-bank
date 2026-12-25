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
        let tokens: FakePushTokens
    }

    private func rig(_ permission: NotificationPermission = .notAsked, memory: FakePromptMemory = FakePromptMemory()) -> Rig {
        let system = FakeNotificationSystem(permission)
        let device = FakeDeviceRegistering()
        let tokens = FakePushTokens()
        let push = PushCoordinator(system: system, memory: memory, tokens: tokens, makeRegistrar: { _ in device })
        return Rig(push: push, system: system, memory: memory, device: device, tokens: tokens)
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

    func test_cleanupWithoutSignIn_invalidatesTheToken() async {
        let r = rig(.allowed)
        await r.push.cleanup()
        XCTAssertTrue(r.device.events.isEmpty, "no bank id, so no device document to delete")
        XCTAssertEqual(r.tokens.events, ["deleteToken"], "the token of the person who was signed in is invalidated")
        XCTAssertFalse(r.memory.deleteUnconfirmed, "confirmed, so nothing to remember")
    }

    func test_cleanupWithoutSignIn_remembersAFailedTokenDelete() async {
        let r = rig(.allowed)
        r.tokens.failDelete = true
        await r.push.cleanup()
        XCTAssertTrue(r.memory.deleteUnconfirmed, "settled before the next registration")
        r.tokens.failDelete = false
        await r.push.signedIn(pat)
        XCTAssertFalse(r.memory.deleteUnconfirmed)
        XCTAssertEqual(Array(r.tokens.events.prefix(2)), ["deleteToken", "deleteToken"])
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

    // MARK: fix round 1, I1: a device whose delete did not confirm must not keep a live token

    func test_signOut_invalidatesTheFCMToken_evenWhenTheDeleteFails() async {
        let r = rig(.allowed)
        r.device.failUnregister = true
        await r.push.signedIn(robin)
        await r.push.cleanup()
        XCTAssertTrue(r.tokens.events.contains("deleteToken"))
    }

    func test_signOut_forgetsTheOldTokenSoItIsNeverWrittenForTheNextPerson() async {
        let r = rig(.allowed)
        await r.push.signedIn(robin)
        await r.push.tokenReceived("old")
        await r.push.cleanup(); r.push.signedOut()
        await r.push.signedIn(pat)
        XCTAssertEqual(r.device.events, ["register:old", "unregister"], "nothing written for Pat from Robin's token")
    }

    func test_unconfirmedDelete_isRemembered_confirmedDelete_clearsIt() async {
        let memory = FakePromptMemory()
        let bad = rig(.allowed, memory: memory)
        bad.device.failUnregister = true
        await bad.push.signedIn(robin)
        await bad.push.cleanup()
        XCTAssertTrue(memory.deleteUnconfirmed)
        let good = rig(.allowed, memory: FakePromptMemory())
        await good.push.signedIn(robin)
        await good.push.cleanup()
        XCTAssertFalse(good.memory.deleteUnconfirmed)
    }

    func test_unconfirmedDelete_hangingDeleteIsRemembered() async {
        let r = rig(.allowed)
        let gate = r.device.holdUnregister()
        await r.push.signedIn(robin)
        let t = Task { @MainActor in await r.push.cleanup() }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(r.memory.deleteUnconfirmed, "set before the delete, cleared only when it confirms")
        gate.release()
        await t.value
        XCTAssertFalse(r.memory.deleteUnconfirmed)
    }

    func test_afterAnUnconfirmedDelete_aFreshTokenIsObtainedBeforeRegistering() async {
        let memory = FakePromptMemory()
        let first = rig(.allowed, memory: memory)
        first.device.failUnregister = true
        await first.push.signedIn(robin)
        await first.push.tokenReceived("old")
        await first.push.cleanup(); first.push.signedOut()
        // Next launch, another person on the same device. The push service would still hand out the old token if asked.
        let next = rig(.allowed, memory: memory)
        next.tokens.fetched = "fresh"
        await next.push.signedIn(pat)
        XCTAssertEqual(next.tokens.events, ["deleteToken", "fetch"], "the old token is deleted first, then a new one asked for")
        XCTAssertEqual(next.device.events, ["register:fresh"])
        XCTAssertFalse(memory.deleteUnconfirmed)
    }

    func test_afterAnUnconfirmedDelete_ifTheTokenCannotBeDeleted_nothingIsRegistered() async {
        let memory = FakePromptMemory()
        memory.setDeleteUnconfirmed(true)
        let r = rig(.allowed, memory: memory)
        r.tokens.failDelete = true
        await r.push.signedIn(pat)
        await r.push.tokenReceived("maybe-old")
        XCTAssertTrue(r.device.events.isEmpty)
        XCTAssertTrue(memory.deleteUnconfirmed)
        r.tokens.failDelete = false
        r.tokens.fetched = "fresh"
        await r.push.retryRegistration()
        XCTAssertEqual(r.device.events, ["register:fresh"])
        XCTAssertFalse(memory.deleteUnconfirmed)
    }

    func test_afterAConfirmedDelete_noExtraTokenDeleteAtSignIn() async {
        let r = rig(.allowed)
        await r.push.signedIn(robin)
        XCTAssertFalse(r.tokens.events.contains("deleteToken"))
    }

    func test_signedIn_allowed_asksForTheTokenAndWritesIt() async {
        let r = rig(.allowed)
        r.tokens.fetched = "t9"
        await r.push.signedIn(robin)
        XCTAssertEqual(r.device.events, ["register:t9"])
    }

    // MARK: I2: turned on in the system's Settings while the app was away

    func test_returningToForeground_afterTurningOnInSettings_registersTheDevice() async {
        let r = rig(.denied)
        await r.push.signedIn(robin)
        XCTAssertEqual(r.system.remoteRegistrations, 0)
        r.system.permission = .allowed
        r.tokens.fetched = "t1"
        await r.push.retryRegistration()
        XCTAssertEqual(r.system.remoteRegistrations, 1)
        XCTAssertEqual(r.device.events, ["register:t1"])
    }

    func test_returningToForeground_whileStillDenied_orSignedOut_doesNothing() async {
        let r = rig(.denied)
        await r.push.signedIn(robin)
        await r.push.retryRegistration()
        XCTAssertEqual(r.system.remoteRegistrations, 0)
        let out = rig(.allowed)
        await out.push.retryRegistration()
        XCTAssertEqual(out.system.remoteRegistrations, 0)
    }

    // MARK: I3: guards that were untested

    func test_lateToken_betweenCleanupAndSignedOut_isNotWritten() async {
        let r = rig(.allowed)
        await r.push.signedIn(robin)
        await r.push.cleanup()
        await r.push.tokenReceived("late")
        XCTAssertEqual(r.device.events, ["unregister"])
    }

    func test_tap_betweenCleanupAndSignedOut_routesNowhere() async {
        let r = rig(.allowed)
        await r.push.signedIn(robin)
        await r.push.cleanup()
        r.push.received(tap: ["type": "rate_changed"])
        XCTAssertNil(r.push.pendingRoute)
    }

    func test_signedOut_clearsAWaitingRoute() async {
        let r = rig(.allowed)
        await r.push.signedIn(robin)
        r.push.received(tap: ["type": "rate_changed"])
        XCTAssertNotNil(r.push.pendingRoute)
        await r.push.cleanup(); r.push.signedOut()
        XCTAssertNil(r.push.pendingRoute)
    }

    func test_slowStatusAnswer_afterSignOut_doesNothing() async {
        let r = rig(.allowed)
        let gate = r.system.holdCurrent()
        let t = Task { @MainActor in await r.push.signedIn(robin) }
        await gate.waitUntilEntered()
        await r.push.cleanup(); r.push.signedOut()
        gate.release()
        await t.value
        XCTAssertEqual(r.system.remoteRegistrations, 0)
        XCTAssertEqual(r.device.events, ["unregister"], "nothing registered after the sign-out")
    }

    func test_slowStatusAnswer_afterSignOut_doesNotShowOrUseUpThePrompt() async {
        let r = rig(.notAsked)
        let gate = r.system.holdCurrent()
        let t = Task { @MainActor in await r.push.signedIn(robin) }
        await gate.waitUntilEntered()
        await r.push.cleanup(); r.push.signedOut()
        gate.release()
        await t.value
        XCTAssertFalse(r.push.showsPrePrompt)
        XCTAssertFalse(r.memory.wasOffered, "the one-time prompt is not spent on a sign-in that ended")
    }

    func test_turnOn_whenDenied_doesNotPromptAgain() async {
        let r = rig(.denied)
        await r.push.signedIn(robin)
        await r.push.turnOn()
        XCTAssertEqual(r.system.requests, 0)
    }

    func test_oldTokenHeldFromLaunch_isNotWrittenAfterAnUnconfirmedDelete() async {
        let memory = FakePromptMemory()
        memory.setDeleteUnconfirmed(true)
        let r = rig(.allowed, memory: memory)
        await r.push.tokenReceived("old-from-launch")   // the push service hands out the cached token at launch
        await r.push.signedIn(pat)                       // no new token is available yet
        XCTAssertTrue(r.device.events.isEmpty)
        XCTAssertFalse(memory.deleteUnconfirmed)
    }

    func test_slowStatusAnswer_duringCleanup_doesNotShowThePrompt() async {
        let r = rig(.notAsked)
        let gate = r.system.holdCurrent()
        let t = Task { @MainActor in await r.push.signedIn(robin) }
        await gate.waitUntilEntered()
        await r.push.cleanup()   // sign-out under way, signedOut() not yet called
        gate.release()
        await t.value
        XCTAssertFalse(r.push.showsPrePrompt)
        XCTAssertFalse(r.memory.wasOffered)
    }

    // MARK: an unconfirmed delete is retried with nobody signed in

    private func leftUnconfirmed(_ permission: NotificationPermission = .allowed) -> Rig {
        let memory = FakePromptMemory()
        memory.setDeleteUnconfirmed(true)
        return rig(permission, memory: memory)
    }

    func test_signedOut_foreground_retriesTheDeleteUntilItSucceeds_andRegistersNothing() async {
        let r = leftUnconfirmed()
        r.tokens.failDelete = true
        r.tokens.fetched = "fresh"
        await r.push.retryRegistration()
        await r.push.retryRegistration()
        XCTAssertEqual(r.tokens.events, ["deleteToken", "deleteToken"])
        XCTAssertTrue(r.memory.deleteUnconfirmed)
        r.tokens.failDelete = false
        await r.push.retryRegistration()
        XCTAssertFalse(r.memory.deleteUnconfirmed)
        await r.push.retryRegistration()
        XCTAssertEqual(r.tokens.events, ["deleteToken", "deleteToken", "deleteToken"], "settled: not again")
        XCTAssertEqual(r.system.remoteRegistrations, 0)
        XCTAssertTrue(r.device.events.isEmpty)
    }

    func test_signedOut_connectionReturned_retriesTheDelete() async {
        let r = leftUnconfirmed()
        await r.push.connectionReturned()
        XCTAssertEqual(r.tokens.events, ["deleteToken"])
        XCTAssertFalse(r.memory.deleteUnconfirmed)
    }

    func test_connectionReturned_withNothingUnconfirmed_doesNothing() async {
        let r = rig(.allowed)
        await r.push.connectionReturned()
        await r.push.signedIn(robin)
        let before = r.tokens.events
        await r.push.connectionReturned()
        XCTAssertEqual(r.tokens.events, before)
        XCTAssertEqual(r.system.remoteRegistrations, 1)
    }

    func test_connectionReturned_signedInWithAnUnsettledDelete_settlesAndRegisters() async {
        let r = leftUnconfirmed()
        r.tokens.failDelete = true
        await r.push.signedIn(pat)
        r.tokens.failDelete = false
        r.tokens.fetched = "fresh"
        await r.push.connectionReturned()
        XCTAssertEqual(r.device.events, ["register:fresh"])
    }

    func test_severalWindowsRetryingAtOnce_deleteOnce() async {
        let r = leftUnconfirmed()
        let gate = r.tokens.holdDelete()
        let first = Task { @MainActor in await r.push.retryRegistration() }
        await gate.waitUntilEntered()
        let second = Task { @MainActor in await r.push.connectionReturned() }
        for _ in 0..<50 { await Task.yield() }
        r.push.signedOut()   // the other window reports the same sign-out
        gate.release()
        await first.value; await second.value
        XCTAssertEqual(r.tokens.events, ["deleteToken"])
        XCTAssertFalse(r.memory.deleteUnconfirmed)
    }

    /// The same or another person signs in while the retry is still running: their token is asked for only after that delete
    /// has ended, so it can never be the one that is deleted.
    func test_signInDuringARetry_waitsForIt_thenRegistersAFreshToken() async {
        for person in [robin, pat] {
            let r = leftUnconfirmed()
            r.tokens.fetched = "fresh"
            let gate = r.tokens.holdDelete()
            let retry = Task { @MainActor in await r.push.retryRegistration() }
            await gate.waitUntilEntered()
            let signIn = Task { @MainActor in await r.push.signedIn(person) }
            for _ in 0..<50 { await Task.yield() }
            XCTAssertTrue(r.device.events.isEmpty)
            gate.release()
            await retry.value; await signIn.value
            XCTAssertEqual(r.tokens.events, ["deleteToken", "fetch"], "one delete, then the new token")
            XCTAssertEqual(r.device.events, ["register:fresh"])
            XCTAssertFalse(r.memory.deleteUnconfirmed)
        }
    }

    /// The device row went, but the token delete of the sign-out is still running when the next person signs in.
    func test_signInDuringTheSignOutsOwnTokenDelete_waitsForIt() async {
        let r = rig(.allowed)
        await r.push.signedIn(robin)
        let gate = r.tokens.holdDelete()
        let cleanup = Task { @MainActor in await r.push.cleanup() }
        await gate.waitUntilEntered()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertFalse(r.memory.deleteUnconfirmed, "the device row was removed")
        r.push.signedOut()
        r.tokens.fetched = "fresh"
        let signIn = Task { @MainActor in await r.push.signedIn(pat) }
        for _ in 0..<50 { await Task.yield() }
        await r.push.tokenReceived("maybe-old")
        XCTAssertEqual(r.device.events, ["unregister"], "nothing is registered while the delete runs")
        gate.release()
        await cleanup.value; await signIn.value
        XCTAssertEqual(r.device.events, ["unregister", "register:fresh"])
    }

    /// Robin's abandoned cleanup answers after Pat has signed in and out again without a connection: Pat's own mark stays.
    func test_aLateConfirmation_doesNotClearALaterSignOutsMark() async {
        let r = rig(.allowed)
        let gate = r.device.holdUnregister()
        await r.push.signedIn(robin)
        let late = Task { @MainActor in await r.push.cleanup() }
        await gate.waitUntilEntered()
        r.push.signedOut()
        await r.push.signedIn(pat)
        r.tokens.failDelete = true
        r.device.failUnregisterAfterFirst = true
        let pats = Task { @MainActor in await r.push.cleanup() }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(r.memory.deleteUnconfirmed)
        gate.release()
        await late.value; await pats.value
        XCTAssertTrue(r.memory.deleteUnconfirmed)
    }

    /// The app signed Robin out itself (registration closed, removed): no cleanup ran, but the token is still deleted before Pat registers.
    func test_signedOutByTheApp_marksTheDelete_andItIsAttemptedBeforeTheNextRegistration() async {
        let r = rig(.allowed)
        r.tokens.fetched = "robins"
        await r.push.signedIn(robin)
        r.push.signedOut()   // no `cleanup()` first
        XCTAssertTrue(r.memory.deleteUnconfirmed, "marked at once")
        r.tokens.fetched = "pats"
        await r.push.signedIn(pat)
        XCTAssertEqual(r.tokens.events, ["fetch", "deleteToken", "fetch"], "Robin's token is deleted before Pat's is fetched")
        XCTAssertEqual(r.device.events.filter { $0.hasPrefix("register") }, ["register:robins", "register:pats"])
        XCTAssertFalse(r.memory.deleteUnconfirmed)
    }

    /// The delete that is running was started without a connection and is about to fail: the network's return is not used up by it.
    func test_connectionReturned_duringAFailingDelete_triesOnceMore() async {
        for succeeds in [true, false] {
            let r = leftUnconfirmed()
            r.tokens.failDelete = true
            let gate = r.tokens.holdDelete()
            let first = Task { @MainActor in await r.push.retryRegistration() }
            await gate.waitUntilEntered()
            let back = Task { @MainActor in await r.push.connectionReturned() }
            for _ in 0..<50 { await Task.yield() }
            r.tokens.failFirstDeletes = succeeds ? 1 : nil
            gate.release()
            await first.value; await back.value
            XCTAssertEqual(r.tokens.events, ["deleteToken", "deleteToken"])
            XCTAssertEqual(r.memory.deleteUnconfirmed, !succeeds)
        }
    }

    func test_signedOutRetryThatSucceeds_removesWhatArrivedMeanwhile() async {
        let r = leftUnconfirmed()
        r.tokens.failDelete = true
        await r.push.retryRegistration()
        XCTAssertEqual(r.system.clears, 0)
        r.tokens.failDelete = false
        await r.push.retryRegistration()
        XCTAssertEqual(r.system.clears, 1)
    }
}

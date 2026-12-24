import XCTest
@testable import BankCore

@MainActor
final class SessionTests: XCTestCase {
    private func make(uid: String? = nil, limit: Duration = .seconds(5)) -> (Session, FakeAuth, FakeBankCalling) {
        let auth = FakeAuth(uid: uid)
        let calls = FakeBankCalling()
        return (Session(auth: auth, calls: calls, cleanupLimit: limit), auth, calls)
    }

    func test_signIn_callsCreateAccountThenRefresh() async {
        let (s, auth, calls) = make()
        var callsSeenAtRefresh: [FakeCall] = []
        auth.refreshHook = { callsSeenAtRefresh = calls.calls }
        await s.signIn()
        XCTAssertEqual(auth.events, ["signIn", "refresh"])
        XCTAssertEqual(callsSeenAtRefresh, [.createAccount(signIn: true)])
        guard case .signedIn(let id) = s.state else { return XCTFail("\(s.state)") }
        XCTAssertEqual(id, Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com"))
    }

    func test_listenersStartOnlyAfterClaims() async {
        let auth = FakeAuth()
        let calls = GatedBankCalling()
        let s = Session(auth: auth, calls: calls)
        let createGate = calls.holdCreateAccount()
        let refreshGate = auth.holdRefresh()
        let t = Task { @MainActor in await s.signIn() }
        await createGate.waitUntilEntered()
        XCTAssertEqual(s.state, .working)
        createGate.release()
        await refreshGate.waitUntilEntered()
        XCTAssertEqual(s.state, .working)
        refreshGate.release()
        await t.value
        guard case .signedIn = s.state else { return XCTFail("\(s.state)") }
    }

    func test_registrationClosed() async {
        let (s, auth, calls) = make()
        calls.enqueueError(.createAccount, BankError.registrationClosed)
        await s.signIn()
        XCTAssertEqual(s.state, .registrationClosed)
        XCTAssertEqual(auth.events, ["signIn", "signOut"])
    }

    func test_claimsMissingAfterRefresh_failsWithMessage() async {
        let (s, auth, _) = make()
        auth.claims = .success((bankId: nil, role: nil, displayName: "Robin", email: "robin@example.com"))
        await s.signIn()
        XCTAssertEqual(s.state, .failed(.notInABank))
        XCTAssertEqual(BankError.notInABank.message, "This account does not belong to a bank.")
    }

    func test_unknownRole_fails() async {
        let (s, auth, _) = make()
        auth.claims = .success((bankId: "bank-1", role: "owner", displayName: "Robin", email: "robin@example.com"))
        await s.signIn()
        XCTAssertEqual(s.state, .failed(.refused("This account has a role this app does not recognise.")))
    }

    func test_start_withExistingUser_repairsAndSignsIn() async {
        let (s, auth, calls) = make(uid: "member-1")
        await s.start()
        XCTAssertEqual(calls.calls, [.createAccount(signIn: false)], "relaunch with a saved session is not a fresh sign-in")
        XCTAssertEqual(auth.events, ["refresh"])
        guard case .signedIn = s.state else { return XCTFail("\(s.state)") }
    }

    func test_start_withNoUser_staysSignedOut() async {
        let (s, auth, calls) = make()
        await s.start()
        XCTAssertEqual(s.state, .signedOut)
        XCTAssertTrue(calls.calls.isEmpty)
        XCTAssertTrue(auth.events.isEmpty)
    }

    func test_refreshRole_memberBecomesManager() async {
        let (s, auth, _) = make()
        await s.signIn()
        auth.claims = .success((bankId: "bank-1", role: "manager", displayName: "Robin", email: "robin@example.com"))
        await s.refreshRole()
        guard case .signedIn(let id) = s.state else { return XCTFail("\(s.state)") }
        XCTAssertEqual(id.role, .manager)
    }

    func test_refreshRole_failureKeepsIdentity() async {
        let (s, auth, _) = make()
        await s.signIn()
        let before = s.state
        auth.claims = .failure(BankError.offline)
        await s.refreshRole()
        XCTAssertEqual(s.state, before)
    }

    func test_refreshRole_recordsTheVisit_withoutTheSignInFlag() async {
        let (s, _, calls) = make()
        await s.signIn()
        await s.refreshRole()
        XCTAssertEqual(calls.calls, [.createAccount(signIn: true), .createAccount(signIn: false)])
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var t = Date(timeIntervalSince1970: 1_700_000_000)
        var now: Date { lock.withLock { t } }
        func advance(_ seconds: TimeInterval) { lock.withLock { t = t.addingTimeInterval(seconds) } }
    }
    private func makeClocked() -> (Session, FakeAuth, FakeBankCalling, TestClock) {
        let auth = FakeAuth(uid: nil)
        let calls = FakeBankCalling()
        let clock = TestClock()
        return (Session(auth: auth, calls: calls, now: { clock.now }), auth, calls, clock)
    }
    private func visits(_ calls: FakeBankCalling) -> Int { calls.calls.filter { $0 == .createAccount(signIn: false) }.count }

    func test_twoForegroundsWithinTheHour_makeOneCheckIn() async {
        let (s, _, calls, clock) = makeClocked()
        await s.signIn()
        await s.refreshRole()
        clock.advance(59 * 60)
        await s.refreshRole()
        XCTAssertEqual(visits(calls), 1)
    }

    func test_aForegroundAfterAnHour_checksInAgain() async {
        let (s, _, calls, clock) = makeClocked()
        await s.signIn()
        await s.refreshRole()
        clock.advance(3_600)
        await s.refreshRole()
        XCTAssertEqual(visits(calls), 2)
    }

    func test_afterSignOutAndAnotherUsersSignIn_theNextForegroundChecksIn() async {
        let (s, auth, calls, _) = makeClocked()
        await s.signIn()
        await s.refreshRole()
        await s.signOut(before: {})
        auth.signInUid = "member-2"
        await s.signIn()
        await s.refreshRole()
        XCTAssertEqual(visits(calls), 2)
    }

    func test_aFreshSignIn_isNeverThrottled_andTheRoleStillRefreshesWhenThrottled() async {
        let (s, auth, calls, _) = makeClocked()
        await s.signIn()
        await s.refreshRole()
        await s.signOut(before: {})
        await s.signIn()
        XCTAssertEqual(calls.calls.filter { $0 == .createAccount(signIn: true) }.count, 2)
        await s.refreshRole()
        auth.claims = .success((bankId: "bank-1", role: "manager", displayName: "Robin", email: "robin@example.com"))
        await s.refreshRole()      // throttled check-in, but the role is read every time
        guard case .signedIn(let id) = s.state else { return XCTFail("\(s.state)") }
        XCTAssertEqual(id.role, .manager)
        XCTAssertEqual(visits(calls), 2, "one before the sign-out, one after the new sign-in; the last was throttled")
    }

    func test_refreshRole_createAccountFailure_keepsIdentity() async {
        let (s, _, calls) = make()
        await s.signIn()
        let before = s.state
        calls.enqueueError(.createAccount, BankError.registrationClosed)
        await s.refreshRole()
        XCTAssertEqual(s.state, before)
    }

    func test_refreshRole_whenSignedOut_makesNoCall() async {
        let (s, _, calls) = make()
        await s.refreshRole()
        XCTAssertTrue(calls.calls.isEmpty)
    }

    func test_refreshRole_claimsLost_fails() async {
        let (s, auth, _) = make()
        await s.signIn()
        auth.claims = .success((bankId: nil, role: "member", displayName: "Robin", email: "robin@example.com"))
        await s.refreshRole()
        XCTAssertEqual(s.state, .failed(.notInABank))
    }

    func test_refreshRole_whenSignedOut_doesNothing() async {
        let (s, auth, _) = make()
        await s.refreshRole()
        XCTAssertEqual(s.state, .signedOut)
        XCTAssertTrue(auth.events.isEmpty)
    }

    func test_signOut_runsCleanupFirst() async {
        let (s, auth, _) = make()
        await s.signIn()
        var order: [String] = []
        await s.signOut(before: { order.append("cleanup:\(auth.events.last ?? "")") })
        XCTAssertEqual(order, ["cleanup:refresh"])
        XCTAssertEqual(auth.events.last, "signOut")
        XCTAssertEqual(s.state, .signedOut)
    }

    func test_signOut_completesWhenCleanupThrows() async {
        let (s, auth, _) = make()
        await s.signIn()
        await s.signOut(before: { _ = try? { throw FakeFailure() }() })
        XCTAssertEqual(auth.events.last, "signOut")
        XCTAssertEqual(s.state, .signedOut)
    }

    func test_signOut_completesWhenCleanupHangs() async {
        let (s, auth, _) = make(limit: .milliseconds(50))
        await s.signIn()
        let never = Gate()  // a cleanup that waits on this ignores cancellation
        let started = Date()
        await s.signOut(before: { await never.wait() })
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(auth.events.last, "signOut")
        XCTAssertEqual(s.state, .signedOut)
        never.release()
    }

    func test_signIn_cancelled_returnsToSignedOutWithoutError() async {
        let (s, auth, calls) = make()
        auth.signInResult = .failure(SignInCancelled())
        await s.signIn()
        XCTAssertEqual(s.state, .signedOut)
        XCTAssertTrue(calls.calls.isEmpty)
    }

    func test_createAccountRetryable_failsAndStaysSignedInToFirebase() async {
        let (s, auth, calls) = make()
        let err = BankError.retryable(code: "unavailable", message: "Try again.")
        calls.enqueueError(.createAccount, err)
        await s.signIn()
        XCTAssertEqual(s.state, .failed(err))
        XCTAssertFalse(auth.events.contains("signOut"))
        XCTAssertNotNil(auth.currentUid)
        await s.start()
        guard case .signedIn = s.state else { return XCTFail("\(s.state)") }
    }

    func test_signIn_whileWorking_doesNothing() async {
        let (s, auth, _) = make()
        var nested: Task<Void, Never>?
        auth.refreshHook = { nested = Task { @MainActor in await s.signIn() } }
        await s.signIn()
        await nested?.value
        XCTAssertEqual(auth.events.filter { $0 == "signIn" }.count, 1)
    }

    func test_displayName_fallsBackToEmail() async {
        let (s, auth, _) = make()
        auth.claims = .success((bankId: "bank-1", role: "member", displayName: "", email: "sam@example.com"))
        await s.signIn()
        guard case .signedIn(let id) = s.state else { return XCTFail("\(s.state)") }
        XCTAssertEqual(id.displayName, "sam@example.com")
    }

    // MARK: - Interleavings

    private func makeGated(uid: String? = nil, limit: Duration = .seconds(5)) -> (Session, FakeAuth, GatedBankCalling) {
        let auth = FakeAuth(uid: uid)
        let calls = GatedBankCalling()
        return (Session(auth: auth, calls: calls, cleanupLimit: limit), auth, calls)
    }

    func test_signOutDuringCreateAccount_staysSignedOut() async {
        let (s, auth, calls) = makeGated()
        let gate = calls.holdCreateAccount()
        let t = Task { @MainActor in await s.signIn() }
        await gate.waitUntilEntered()
        await s.signOut(before: {})
        gate.release()
        await t.value
        XCTAssertEqual(s.state, .signedOut)
        XCTAssertNil(auth.currentUid)
    }

    func test_signOutDuringClaimsRefresh_staysSignedOut() async {
        let (s, auth, _) = makeGated()
        let gate = auth.holdRefresh()
        let t = Task { @MainActor in await s.signIn() }
        await gate.waitUntilEntered()
        await s.signOut(before: {})
        gate.release()
        await t.value
        XCTAssertEqual(s.state, .signedOut)
        XCTAssertNil(auth.currentUid)
    }

    func test_signOutDuringRefreshRole_staysSignedOut() async {
        let (s, auth, _) = makeGated()
        await s.signIn()
        let gate = auth.holdRefresh()
        let t = Task { @MainActor in await s.refreshRole() }
        await gate.waitUntilEntered()
        await s.signOut(before: {})
        gate.release()
        await t.value
        XCTAssertEqual(s.state, .signedOut)
    }

    func test_refreshRoleInFlight_thenAnotherPersonSignsIn_keepsTheirOwnIdentity() async {
        let (s, auth, _) = makeGated()
        await s.signIn()  // Robin, member-1
        let gate = auth.holdRefresh()
        let t = Task { @MainActor in await s.refreshRole() }
        await gate.waitUntilEntered()
        await s.signOut(before: {})
        auth.signInUid = "member-2"
        auth.claims = .success((bankId: "bank-1", role: "manager", displayName: "Sam", email: "sam@example.com"))
        await s.signIn()
        gate.release()
        await t.value
        XCTAssertEqual(s.state, .signedIn(Identity(uid: "member-2", bankId: "bank-1", role: .manager, displayName: "Sam", email: "sam@example.com")))
    }

    func test_signOut_whenAuthSignOutThrowsOnce_retriesAndSignsOut() async {
        let (s, auth, _) = makeGated()
        await s.signIn()
        auth.signOutFailures = 1
        await s.signOut(before: {})
        XCTAssertEqual(s.state, .signedOut)
        XCTAssertNil(auth.currentUid)
        XCTAssertEqual(auth.events.filter { $0 == "signOut" }.count, 2)
    }

    func test_signOut_whenAuthSignOutAlwaysThrows_failsAndStartTriesAgainFirst() async {
        let (s, auth, calls) = makeGated()
        await s.signIn()
        auth.signOutFailures = 100
        await s.signOut(before: {})
        XCTAssertEqual(s.state, .failed(.retryable(code: "sign-out-failed", message: "Sign-out did not complete. Try again.")))
        XCTAssertNotNil(auth.currentUid)
        auth.signOutFailures = 0
        let createCountBefore = calls.calls.count
        await s.start()
        XCTAssertEqual(s.state, .signedOut)
        XCTAssertNil(auth.currentUid)
        XCTAssertEqual(calls.calls.count, createCountBefore)  // did not re-establish
    }

    func test_secondSignOutDuringCleanup_doesNothing() async {
        let (s, auth, _) = makeGated()
        await s.signIn()
        let cleanupGate = Gate()
        var cleanups = 0
        let t = Task { @MainActor in await s.signOut(before: { cleanups += 1; await cleanupGate.wait() }) }
        await cleanupGate.waitUntilEntered()
        XCTAssertEqual(s.state, .working)
        await s.signOut(before: { cleanups += 1 })
        await s.refreshRole()
        cleanupGate.release()
        await t.value
        XCTAssertEqual(cleanups, 1)
        XCTAssertEqual(auth.events.filter { $0 == "signOut" }.count, 1)
        XCTAssertEqual(s.state, .signedOut)
    }

    func test_start_whileWorking_doesNothing() async {
        let (s, _, calls) = makeGated(uid: "member-1")
        let gate = calls.holdCreateAccount()
        let t = Task { @MainActor in await s.start() }
        await gate.waitUntilEntered()
        await s.start()
        gate.release()
        await t.value
        XCTAssertEqual(calls.calls.filter { $0 == .createAccount(signIn: false) }.count, 1)
    }

    // MARK: - Round 2

    func test_signOutDuringGoogleSignIn_signsTheLateUserOut() async {
        let (s, auth, _) = makeGated()
        let gate = auth.holdSignIn()
        let t = Task { @MainActor in await s.signIn() }
        await gate.waitUntilEntered()
        await s.signOut(before: {})
        gate.release()
        await t.value
        XCTAssertEqual(s.state, .signedOut)
        XCTAssertNil(auth.currentUid)
        await s.start()
        XCTAssertEqual(s.state, .signedOut)
    }

    // Only the epoch can catch this: the uid never changes.
    func test_signOutDuringCreateAccount_thenRetryableError_staysSignedOut() async {
        let (s, auth, calls) = makeGated()
        calls.inner.enqueueError(.createAccount, BankError.retryable(code: "unavailable", message: "Try again."))
        let gate = calls.holdCreateAccount()
        let t = Task { @MainActor in await s.signIn() }
        await gate.waitUntilEntered()
        await s.signOut(before: {})
        gate.release()
        await t.value
        XCTAssertEqual(s.state, .signedOut)
        XCTAssertNil(auth.currentUid)
    }

    // Only the uid check can catch these: no signOut call, so the epoch does not change.
    func test_uidChangesDuringRefreshRole_staleClaimsDropped() async {
        let (s, auth, _) = makeGated()
        await s.signIn()
        let before = s.state
        let gate = auth.holdRefresh()
        let t = Task { @MainActor in await s.refreshRole() }
        await gate.waitUntilEntered()
        auth.setUid("member-2")
        auth.claims = .success((bankId: "bank-1", role: "manager", displayName: "Sam", email: "sam@example.com"))
        gate.release()
        await t.value
        XCTAssertEqual(s.state, before)
    }

    func test_uidChangesDuringSignInRefresh_staleClaimsDropped() async {
        let (s, auth, _) = makeGated()
        let gate = auth.holdRefresh()
        let t = Task { @MainActor in await s.signIn() }
        await gate.waitUntilEntered()
        auth.setUid("member-2")
        auth.claims = .success((bankId: "bank-1", role: "manager", displayName: "Sam", email: "sam@example.com"))
        gate.release()
        await t.value
        XCTAssertEqual(s.state, .signedOut)  // dropped: no Identity is published for the stale claims
    }

    func test_pendingSignOut_clearedByLaterSuccessfulSignIn() async {
        let (s, auth, calls) = makeGated()
        await s.signIn()
        auth.signOutFailures = 100
        await s.signOut(before: {})
        auth.signOutFailures = 0
        let err = BankError.retryable(code: "unavailable", message: "Try again.")
        calls.inner.enqueueError(.createAccount, err)
        await s.signIn()
        XCTAssertEqual(s.state, .failed(err))
        await s.start()  // "Try again": must establish, not sign out
        guard case .signedIn = s.state else { return XCTFail("\(s.state)") }
    }
}

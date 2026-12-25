import XCTest
@testable import BankCore

/// A launch check-in that is slow, not absent: the 10 second limit, the wider rule for opening the saved identity, and the
/// prompt retries by themselves after it.
@MainActor
final class SessionLaunchCheckInTests: XCTestCase {
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
    private let sam = Identity(uid: "member-2", bankId: "bank-1", role: .member, displayName: "Sam", email: "sam@example.com")
    private let timedOut = BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again.")
    private let unavailable = BankError.retryable(code: "unavailable", message: "The service is unavailable. Send the same request again.")

    private func make(uid: String? = "member-1", stored: Identity? = nil, pause: @escaping @Sendable (Duration) async -> Void = { _ in },
                      launchPause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) })
        -> (Session, FakeAuth, FakeBankCalling, MemoryIdentityStore) {
        let auth = FakeAuth(uid: uid)
        let calls = FakeBankCalling()
        let store = MemoryIdentityStore(stored)
        return (Session(auth: auth, calls: calls, identityStore: store, pause: pause, launchPause: launchPause), auth, calls, store)
    }
    private func checkIns(_ calls: FakeBankCalling) -> Int { calls.calls.filter { $0 == .createAccount(signIn: false) }.count }

    func test_theLaunchLimitIsTenSeconds() {
        XCTAssertEqual(Session.launchCheckInTimeout, 10)
    }

    func test_launchTimeout_withTheSavedIdentity_opensUnverified() async {
        let (s, _, calls, _) = make(stored: robin, pause: { _ in try? await Task.sleep(for: .seconds(3600)) })
        calls.enqueueError(.createAccount, timedOut)
        await s.start()
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertTrue(s.isUnverified)
    }

    func test_launchUnavailable_withTheSavedIdentity_opensUnverified() async {
        let (s, _, calls, _) = make(stored: robin, pause: { _ in try? await Task.sleep(for: .seconds(3600)) })
        calls.enqueueError(.createAccount, unavailable)
        await s.start()
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertTrue(s.isUnverified)
    }

    func test_launchTimeout_withNoSavedIdentity_keepsTheErrorScreen() async {
        let (s, _, calls, _) = make()
        calls.enqueueError(.createAccount, timedOut)
        await s.start()
        XCTAssertEqual(s.state, .failed(timedOut))
        XCTAssertFalse(s.isUnverified)
    }

    func test_launchTimeout_withAnotherPersonsIdentity_fails() async {
        let (s, _, calls, _) = make(stored: sam)
        calls.enqueueError(.createAccount, timedOut)
        await s.start()
        XCTAssertEqual(s.state, .failed(timedOut))
    }

    func test_otherTransientFaults_stillFail() async {
        for e in [BankError.retryable(code: "internal", message: "x"), .retryable(code: "aborted", message: "x"),
                  .retryable(code: "unknown", message: "x")] {
            let (s, _, calls, _) = make(stored: robin)
            calls.enqueueError(.createAccount, e)
            await s.start()
            XCTAssertEqual(s.state, .failed(e))
        }
    }

    func test_aServerAnswerAboutThePerson_neverOpensTheSavedIdentity() async {
        for e in [BankError.notInABank, .notSignedIn, .refused("No."), .managersOnly] {
            let (s, _, calls, store) = make(stored: robin)
            calls.enqueueError(.createAccount, e)
            await s.start()
            XCTAssertEqual(s.state, .failed(e))
            XCTAssertNil(store.load())
        }
        let (s, _, calls, _) = make(stored: robin)
        calls.enqueueError(.createAccount, BankError.registrationClosed)
        await s.start()
        XCTAssertEqual(s.state, .registrationClosed)
    }

    func test_aSlowClaimsRefresh_atLaunch_opensTheSavedIdentityToo() async {
        let (s, auth, _, _) = make(stored: robin, pause: { _ in try? await Task.sleep(for: .seconds(3600)) })
        auth.claims = .failure(timedOut)
        await s.start()
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertTrue(s.isUnverified)
    }

    func test_aFreshSignIn_neverOpensTheSavedIdentity_onATimeout() async {
        let (s, _, calls, _) = make(uid: nil, stored: robin)
        calls.enqueueError(.createAccount, timedOut)
        await s.signIn()
        XCTAssertEqual(s.state, .failed(timedOut))
        XCTAssertFalse(s.isUnverified)
    }

    func test_theHourlyCheckIn_afterVerification_keepsItsOwnRules() async {
        let (s, _, calls, _) = make()
        await s.start()
        XCTAssertFalse(s.isUnverified)
        calls.enqueueError(.createAccount, timedOut)
        await s.refreshRole()
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertFalse(s.isUnverified)
    }

    func test_launchUsesTheLaunchCheckInCall_andOthersDoNot() async {
        let (s, _, calls, _) = make()
        await s.start()
        XCTAssertEqual(calls.launchCheckIns, 1)
        await s.refreshRole()
        XCTAssertEqual(calls.launchCheckIns, 1)
    }

    // MARK: retries by themselves

    func test_afterOpeningOnTheSavedIdentity_verificationRetriesAndStopsWhenVerified() async {
        let delays = DelayLog()
        let (s, _, calls, _) = make(stored: robin, pause: { await delays.add($0) })
        calls.enqueueError(.createAccount, timedOut)      // launch
        calls.enqueueError(.createAccount, BankError.offline)   // first retry
        await s.start()
        XCTAssertTrue(s.isUnverified)
        await s.waitForVerifyRetries()
        XCTAssertFalse(s.isUnverified)
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertEqual(checkIns(calls), 3)
        let d = await delays.all
        XCTAssertEqual(d, [.seconds(2), .seconds(4)], "a modest backoff")
    }

    func test_backoffGrowsToACapAndStays() async {
        let delays = DelayLog()
        let (s, _, calls, _) = make(stored: robin, pause: { await delays.add($0) })
        for _ in 0..<9 { calls.enqueueError(.createAccount, BankError.offline) }
        await s.start()
        await s.waitForVerifyRetries()
        let d = await delays.all
        XCTAssertEqual(d.prefix(7), [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32), .seconds(60), .seconds(60)])
        XCTAssertFalse(s.isUnverified)
    }

    func test_retriesStop_whenSignedOut() async {
        let gate = HeldPause()
        let (s, _, calls, _) = make(stored: robin, pause: { await gate.pause($0) })
        calls.enqueueError(.createAccount, BankError.offline)
        await s.start()
        XCTAssertTrue(s.isUnverified)
        await s.signOut(before: {})
        let before = checkIns(calls)
        gate.releaseAllWhenAsked()
        await s.waitForVerifyRetries()
        XCTAssertEqual(checkIns(calls), before, "nothing is sent for a person who signed out")
        XCTAssertEqual(s.state, .signedOut)
    }

    func test_retriesStop_whenForegroundAlreadyVerified() async {
        let gate = HeldPause()
        let (s, _, calls, _) = make(stored: robin, pause: { await gate.pause($0) })
        calls.enqueueError(.createAccount, BankError.offline)
        await s.start()
        await s.refreshRole()          // foreground or network return verifies
        XCTAssertFalse(s.isUnverified)
        let before = checkIns(calls)
        gate.releaseAllWhenAsked()
        await s.waitForVerifyRetries()
        XCTAssertEqual(checkIns(calls), before)
    }

    func test_aServerAnswerDuringARetry_endsTheRetries() async {
        let (s, _, calls, store) = make(stored: robin)
        calls.enqueueError(.createAccount, BankError.offline)
        calls.enqueueError(.createAccount, BankError.notInABank)
        await s.start()
        await s.waitForVerifyRetries()
        XCTAssertEqual(s.state, .failed(.notInABank))
        XCTAssertNil(store.load())
        XCTAssertEqual(checkIns(calls), 2)
    }

    func test_anOnlineLaunch_startsNoRetries() async {
        let delays = DelayLog()
        let (s, _, calls, _) = make(stored: robin, pause: { await delays.add($0) })
        await s.start()
        await s.waitForVerifyRetries()
        let d = await delays.all
        XCTAssertEqual(d, [])
        XCTAssertEqual(checkIns(calls), 1)
    }

    // MARK: one deadline around the whole launch leg

    private let forever: @Sendable (Duration) async -> Void = { _ in try? await Task.sleep(for: .seconds(3600)) }
    private let manager = Identity(uid: "member-1", bankId: "bank-1", role: .manager, displayName: "Robin", email: "robin@example.com")

    func test_aCheckInThatNeverReturns_endsAtTheDeadline_andOpensTheSavedIdentity() async {
        let (s, _, calls, _) = make(stored: robin, pause: forever, launchPause: { _ in })
        _ = calls.enqueuePending(.createAccount)
        await s.start()
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertTrue(s.isUnverified)
    }

    func test_aCheckInThatReturnsAfterTheDeadline_changesNothing() async {
        let (s, auth, calls, store) = make(stored: robin, pause: forever, launchPause: { _ in })
        auth.claims = .success((bankId: "bank-1", role: "manager", displayName: "Robin", email: "robin@example.com"))
        let held = calls.enqueuePending(.createAccount)
        await s.start()
        XCTAssertTrue(s.isUnverified)
        held.succeed((bankId: "bank-1", created: false))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(s.state, .signedIn(robin), "the late reply is dropped")
        XCTAssertTrue(s.isUnverified)
        XCTAssertEqual(store.load(), robin, "no identity from a late reply is saved")
    }

    func test_aCheckInThatReturnsAfterTheDeadline_doesNotGoOnToRefreshClaims() async {
        let (s, auth, calls, _) = make(stored: robin, pause: forever, launchPause: { _ in })
        let held = calls.enqueuePending(.createAccount)
        await s.start()
        XCTAssertTrue(s.isUnverified)
        held.succeed((bankId: "bank-1", created: false))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertFalse(auth.events.contains("refresh"), "the leg is over: no claims refresh for nobody")
    }

    func test_aClaimsRefreshThatNeverReturns_endsAtTheDeadline() async {
        let (s, auth, _, _) = make(stored: robin, pause: forever, launchPause: { _ in })
        _ = auth.holdRefresh()
        await s.start()
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertTrue(s.isUnverified)
    }

    func test_aClaimsRefreshThatReturnsAfterTheDeadline_changesNothing() async {
        let (s, auth, _, store) = make(stored: robin, pause: forever, launchPause: { _ in })
        auth.claims = .success((bankId: "bank-1", role: "manager", displayName: "Robin", email: "robin@example.com"))
        let gate = auth.holdRefresh()
        await s.start()
        XCTAssertTrue(s.isUnverified)
        gate.release()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertEqual(store.load(), robin)
    }

    func test_theDeadline_withNoSavedIdentity_isTheDeadlineError() async {
        let (s, _, calls, _) = make(pause: forever, launchPause: { _ in })
        _ = calls.enqueuePending(.createAccount)
        await s.start()
        guard case .failed(.retryable(let code, _)) = s.state else { return XCTFail("\(s.state)") }
        XCTAssertEqual(code, "deadline-exceeded")
    }

    func test_aFastLaunch_isNotCutShort() async {
        let (s, _, _, _) = make(stored: robin, pause: forever)
        await s.start()
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertFalse(s.isUnverified)
    }

    func test_theDeadlineIsOnlyForTheLaunch_aFreshSignInWaits() async {
        let (s, auth, calls, _) = make(uid: nil, stored: nil, launchPause: { _ in })
        auth.signInUid = "member-1"
        let held = calls.enqueuePending(.createAccount)
        let signing = Task { await s.signIn() }
        await held.waitUntilEntered()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(s.state, .working, "no limit of ours on a fresh sign-in")
        held.succeed((bankId: "bank-1", created: false))
        await signing.value
        XCTAssertEqual(s.state, .signedIn(robin))
    }

    // MARK: a retry's call in flight

    /// Launch offline, then the first retry's call is in flight.
    private func inFlight(stored: Identity? = nil) async -> (Session, FakeAuth, FakeBankCalling, MemoryIdentityStore, PendingCall) {
        let (s, auth, calls, store) = make(stored: stored ?? robin)
        calls.enqueueError(.createAccount, BankError.offline)
        let held = calls.enqueuePending(.createAccount)
        await s.start()
        XCTAssertTrue(s.isUnverified)
        await held.waitUntilEntered()
        return (s, auth, calls, store, held)
    }

    func test_signOutWhileARetryIsInFlight_theLateAnswerChangesNothing() async {
        let (s, _, _, store, held) = await inFlight()
        await s.signOut(before: {})
        held.succeed((bankId: "bank-1", created: false))
        await s.waitForVerifyRetries()
        XCTAssertEqual(s.state, .signedOut)
        XCTAssertNil(store.load())
        XCTAssertFalse(s.isUnverified)
    }

    func test_anotherPersonSignsInWhileARetryIsInFlight_theLateAnswerChangesNothing() async {
        let (s, auth, _, store, held) = await inFlight()
        await s.signOut(before: {})
        auth.signInUid = "member-2"
        auth.claims = .success((bankId: "bank-1", role: "member", displayName: "Sam", email: "sam@example.com"))
        await s.signIn()
        XCTAssertEqual(s.state, .signedIn(sam))
        held.succeed((bankId: "bank-1", created: false))
        await s.waitForVerifyRetries()
        XCTAssertEqual(s.state, .signedIn(sam))
        XCTAssertFalse(s.isUnverified)
        XCTAssertEqual(store.load(), sam)
    }

    func test_aForegroundVerification_whileTheLoopIsInFlight_sendsNothingMore_andTheLoopFinishes() async {
        let (s, _, calls, _, held) = await inFlight()
        let before = checkIns(calls)
        await s.refreshRole()
        XCTAssertEqual(checkIns(calls), before, "the call in flight is the only one")
        XCTAssertTrue(s.isUnverified)
        held.succeed((bankId: "bank-1", created: false))
        await s.waitForVerifyRetries()
        XCTAssertFalse(s.isUnverified)
        XCTAssertEqual(s.state, .signedIn(robin))
    }

    func test_aForegroundVerification_thenTheLoop_doNotBothSend() async {
        let (s, _, calls, _) = make(stored: robin, pause: forever)
        calls.enqueueError(.createAccount, BankError.offline)
        await s.start()
        await s.refreshRole()
        XCTAssertFalse(s.isUnverified)
        XCTAssertEqual(checkIns(calls), 2)
        await s.waitForVerifyRetries()
        XCTAssertEqual(checkIns(calls), 2)
    }
}

actor DelayLog {
    private(set) var all: [Duration] = []
    func add(_ d: Duration) { all.append(d) }
}

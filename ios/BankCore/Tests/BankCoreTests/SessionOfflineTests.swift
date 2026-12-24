import XCTest
@testable import BankCore

final class MemoryIdentityStore: IdentityStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Identity?
    init(_ value: Identity? = nil) { self.value = value }
    func load() -> Identity? { lock.withLock { value } }
    func save(_ identity: Identity) { lock.withLock { value = identity } }
    func clear() { lock.withLock { value = nil } }
}

@MainActor
final class SessionOfflineTests: XCTestCase {
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")

    private func make(uid: String? = "member-1", stored: Identity? = nil)
        -> (Session, FakeAuth, FakeBankCalling, MemoryIdentityStore) {
        let auth = FakeAuth(uid: uid)
        let calls = FakeBankCalling()
        let store = MemoryIdentityStore(stored)
        return (Session(auth: auth, calls: calls, identityStore: store), auth, calls, store)
    }
    private func checkIns(_ calls: FakeBankCalling) -> Int { calls.calls.filter { $0 == .createAccount(signIn: false) }.count }

    func test_onlineLaunch_savesTheIdentity() async {
        let (s, _, _, store) = make()
        await s.start()
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertFalse(s.isUnverified)
        XCTAssertEqual(store.load(), robin)
    }

    func test_freshSignIn_savesTheIdentity() async {
        let (s, _, _, store) = make(uid: nil)
        await s.signIn()
        XCTAssertEqual(store.load(), robin)
    }

    func test_offlineLaunch_withMatchingStoredIdentity_isSignedInAndUnverified() async {
        let (s, _, calls, _) = make(stored: robin)
        calls.enqueueError(.createAccount, BankError.offline)
        await s.start()
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertTrue(s.isUnverified)
    }

    func test_offlineClaimsRefresh_withMatchingStoredIdentity_isSignedInAndUnverified() async {
        let (s, auth, _, _) = make(stored: robin)
        auth.claims = .failure(BankError.offline)
        await s.start()
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertTrue(s.isUnverified)
    }

    func test_offlineLaunch_withNoStoredIdentity_fails() async {
        let (s, _, calls, _) = make()
        calls.enqueueError(.createAccount, BankError.offline)
        await s.start()
        XCTAssertEqual(s.state, .failed(.offline))
        XCTAssertFalse(s.isUnverified)
    }

    func test_offlineLaunch_withAnotherUsersIdentity_fails() async {
        let sam = Identity(uid: "member-2", bankId: "bank-1", role: .member, displayName: "Sam", email: "sam@example.com")
        let (s, _, calls, _) = make(stored: sam)
        calls.enqueueError(.createAccount, BankError.offline)
        await s.start()
        XCTAssertEqual(s.state, .failed(.offline))
        XCTAssertFalse(s.isUnverified)
    }

    func test_otherError_withStoredIdentity_failsAsToday() async {
        let (s, _, calls, _) = make(stored: robin)
        let err = BankError.retryable(code: "unavailable", message: "Try again.")
        calls.enqueueError(.createAccount, err)
        await s.start()
        XCTAssertEqual(s.state, .failed(err))
        XCTAssertFalse(s.isUnverified)
    }

    func test_signIn_neverUsesTheStoredIdentity() async {
        let (s, _, calls, _) = make(uid: nil, stored: robin)
        calls.enqueueError(.createAccount, BankError.offline)
        await s.signIn()
        XCTAssertEqual(s.state, .failed(.offline))
        XCTAssertFalse(s.isUnverified)
    }

    func test_unverified_thenForegroundOnline_verifiesWithOneCheckIn_andSavesTheUpdate() async {
        let (s, auth, calls, store) = make(stored: robin)
        calls.enqueueError(.createAccount, BankError.offline)
        await s.start()
        XCTAssertTrue(s.isUnverified)
        auth.claims = .success((bankId: "bank-1", role: "member", displayName: "Robin R", email: "robin@example.com"))
        await s.refreshRole()
        XCTAssertFalse(s.isUnverified)
        guard case .signedIn(let id) = s.state else { return XCTFail("\(s.state)") }
        XCTAssertEqual(id.displayName, "Robin R")
        XCTAssertEqual(store.load(), id)
        XCTAssertEqual(checkIns(calls), 2, "the failed launch attempt and one check-in")
        await s.refreshRole()
        XCTAssertEqual(checkIns(calls), 2, "verified: the hourly throttle applies again")
    }

    func test_unverified_foregroundOfflineAgain_staysAsIs_andTriesAgainNextTime() async {
        let (s, _, calls, store) = make(stored: robin)
        calls.enqueueError(.createAccount, BankError.offline)
        calls.enqueueError(.createAccount, BankError.offline)
        await s.start()
        await s.refreshRole()
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertTrue(s.isUnverified)
        XCTAssertEqual(store.load(), robin)
        await s.refreshRole()
        XCTAssertFalse(s.isUnverified)
        XCTAssertEqual(checkIns(calls), 3, "no throttle while unverified")
    }

    func test_unverified_foregroundClaimsOffline_staysAsIs() async {
        let (s, auth, calls, _) = make(stored: robin)
        calls.enqueueError(.createAccount, BankError.offline)
        await s.start()
        auth.claims = .failure(BankError.offline)
        await s.refreshRole()
        XCTAssertEqual(s.state, .signedIn(robin))
        XCTAssertTrue(s.isUnverified)
    }

    func test_unverified_foregroundRegistrationClosed_signsOutAndClearsTheStore() async {
        let (s, auth, calls, store) = make(stored: robin)
        calls.enqueueError(.createAccount, BankError.offline)
        await s.start()
        calls.enqueueError(.createAccount, BankError.registrationClosed)
        await s.refreshRole()
        XCTAssertEqual(s.state, .registrationClosed)
        XCTAssertFalse(s.isUnverified)
        XCTAssertNil(store.load())
        XCTAssertNil(auth.currentUid)
    }

    func test_unverified_foregroundIdentityFailure_failsAsEstablishDoes() async {
        let (s, auth, calls, _) = make(stored: robin)
        calls.enqueueError(.createAccount, BankError.offline)
        await s.start()
        auth.claims = .success((bankId: nil, role: nil, displayName: "Robin", email: "robin@example.com"))
        await s.refreshRole()
        XCTAssertEqual(s.state, .failed(.notInABank))
        XCTAssertFalse(s.isUnverified)
    }

    func test_signOut_clearsTheStore_andUnverified() async {
        let (s, _, calls, store) = make(stored: robin)
        calls.enqueueError(.createAccount, BankError.offline)
        await s.start()
        await s.signOut(before: {})
        XCTAssertEqual(s.state, .signedOut)
        XCTAssertFalse(s.isUnverified)
        XCTAssertNil(store.load())
    }

    func test_signOut_thatDidNotComplete_alsoClearsTheStore() async {
        let (s, auth, _, store) = make()
        await s.start()
        XCTAssertNotNil(store.load())
        auth.signOutFailures = 5
        await s.signOut(before: {})
        XCTAssertNil(store.load())
    }

    func test_registrationClosedAtLaunch_clearsTheStore() async {
        let (s, _, calls, store) = make(stored: robin)
        calls.enqueueError(.createAccount, BankError.registrationClosed)
        await s.start()
        XCTAssertEqual(s.state, .registrationClosed)
        XCTAssertNil(store.load())
    }
}

// MARK: - Fix round 1: server answers forget the identity; verification behaves like establish; stale answers change nothing

@MainActor
final class SessionServerAnswerTests: XCTestCase {
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
    private typealias Claims = FakeAuth.Claims
    private let noBank: Claims = (bankId: nil, role: nil, displayName: "Robin", email: "robin@example.com")

    private func make(stored: Identity? = nil) -> (Session, FakeAuth, FakeBankCalling, MemoryIdentityStore) {
        let auth = FakeAuth(uid: "member-1")
        let calls = FakeBankCalling()
        let store = MemoryIdentityStore(stored)
        return (Session(auth: auth, calls: calls, identityStore: store), auth, calls, store)
    }
    /// Unverified: an offline launch with the saved identity.
    private func unverified() async -> (Session, FakeAuth, FakeBankCalling, MemoryIdentityStore) {
        let r = make(stored: robin)
        r.2.enqueueError(.createAccount, BankError.offline)
        await r.0.start()
        XCTAssertTrue(r.0.isUnverified)
        return r
    }
    private let serverAnswers: [BankError] = [.notSignedIn, .notInABank, .managersOnly, .refused("No.")]

    // R2: establish
    func test_establish_serverAnswers_clearTheStore() async {
        for answer in serverAnswers {
            let (s, _, calls, store) = make(stored: robin)
            calls.enqueueError(.createAccount, answer)
            await s.start()
            XCTAssertEqual(s.state, .failed(answer))
            XCTAssertNil(store.load(), "\(answer)")
        }
        for answer in serverAnswers {
            let (s, auth, _, store) = make(stored: robin)
            auth.claims = .failure(answer)
            await s.start()
            XCTAssertEqual(s.state, .failed(answer))
            XCTAssertNil(store.load(), "claims \(answer)")
        }
    }
    func test_establish_identityFailure_clearsTheStore() async {
        let (s, auth, _, store) = make(stored: robin)
        auth.claims = .success(noBank)
        await s.start()
        XCTAssertEqual(s.state, .failed(.notInABank))
        XCTAssertNil(store.load())
    }
    func test_establish_offlineAndRetryable_keepTheStore() async {
        for err in [BankError.offline, .retryable(code: "unavailable", message: "Try again.")] {
            let (s, auth, _, store) = make(stored: robin)
            auth.claims = .failure(err)
            await s.start()
            XCTAssertEqual(store.load(), robin, "\(err)")
        }
    }

    // R2: the normal foreground path
    func test_refreshRole_identityFailure_clearsTheStore() async {
        let (s, auth, _, store) = make()
        await s.start()
        XCTAssertEqual(store.load(), robin)
        auth.claims = .success(noBank)
        await s.refreshRole()
        XCTAssertEqual(s.state, .failed(.notInABank))
        XCTAssertNil(store.load())
    }
    func test_refreshRole_claimsServerAnswer_clears_offline_keeps() async {
        let (s, auth, _, store) = make()
        await s.start()
        auth.claims = .failure(BankError.offline)
        await s.refreshRole()
        XCTAssertEqual(store.load(), robin)
        auth.claims = .failure(BankError.retryable(code: "unavailable", message: "Try again."))
        await s.refreshRole()
        XCTAssertEqual(store.load(), robin)
        auth.claims = .failure(BankError.notSignedIn)
        await s.refreshRole()
        XCTAssertNil(store.load())
        XCTAssertEqual(s.state, .signedIn(robin), "the state of a blip-free path is not touched by a claims error")
    }

    // R2 and R3: the unverified verification
    func test_verify_identityFailure_failsAndClearsTheStore() async {
        let (s, auth, _, store) = await unverified()
        auth.claims = .success(noBank)
        await s.refreshRole()
        XCTAssertEqual(s.state, .failed(.notInABank))
        XCTAssertFalse(s.isUnverified)
        XCTAssertNil(store.load())
    }
    func test_verify_serverAnswersFromCheckIn_endInTheSameFailedStateAsEstablish() async {
        for answer in serverAnswers {
            let (s, _, calls, store) = await unverified()
            calls.enqueueError(.createAccount, answer)
            await s.refreshRole()
            XCTAssertEqual(s.state, .failed(answer))
            XCTAssertFalse(s.isUnverified)
            XCTAssertNil(store.load(), "\(answer)")
        }
    }
    func test_verify_serverAnswerFromClaims_ends_failed() async {
        let (s, auth, _, store) = await unverified()
        auth.claims = .failure(BankError.notSignedIn)
        await s.refreshRole()
        XCTAssertEqual(s.state, .failed(.notSignedIn))
        XCTAssertFalse(s.isUnverified)
        XCTAssertNil(store.load())
    }
    func test_verify_offlineAndRetryable_keepTheIdentityAndStayUnverified() async {
        for err in [BankError.offline, .retryable(code: "unavailable", message: "Try again."),
                    .retryable(code: "unknown", message: "Something went wrong.")] {
            let (s, _, calls, store) = await unverified()
            calls.enqueueError(.createAccount, err)
            await s.refreshRole()
            XCTAssertEqual(s.state, .signedIn(robin), "\(err)")
            XCTAssertTrue(s.isUnverified)
            XCTAssertEqual(store.load(), robin)
        }
        let (s, auth, _, store) = await unverified()
        auth.claims = .failure(BankError.offline)
        await s.refreshRole()
        XCTAssertTrue(s.isUnverified)
        XCTAssertEqual(store.load(), robin)
    }

    // R5: the epoch guards on the verification path
    private func gatedUnverified() async -> (Session, FakeAuth, GatedBankCalling, MemoryIdentityStore) {
        let auth = FakeAuth(uid: "member-1")
        let calls = GatedBankCalling()
        let store = MemoryIdentityStore(robin)
        let s = Session(auth: auth, calls: calls, identityStore: store)
        calls.inner.enqueueError(.createAccount, BankError.offline)
        await s.start()
        XCTAssertTrue(s.isUnverified)
        return (s, auth, calls, store)
    }

    func test_signOutDuringVerification_lateAnswerChangesNothing() async {
        for late in [Optional<BankError>.none, .registrationClosed, .notSignedIn] {
            let (s, _, calls, store) = await gatedUnverified()
            let gate = calls.holdCreateAccount()
            if let late { calls.inner.enqueueError(.createAccount, late) }
            let t = Task { @MainActor in await s.refreshRole() }
            await gate.waitUntilEntered()
            await s.signOut(before: {})
            XCTAssertEqual(s.state, .signedOut)
            gate.release()
            await t.value
            XCTAssertEqual(s.state, .signedOut, "\(String(describing: late))")
            XCTAssertFalse(s.isUnverified)
            XCTAssertNil(store.load())
        }
    }

    func test_signInAsAnotherUserDuringVerification_lateAnswerChangesNothing() async {
        let (s, auth, calls, store) = await gatedUnverified()
        let gate = calls.holdCreateAccount()
        let t = Task { @MainActor in await s.refreshRole() }
        await gate.waitUntilEntered()
        await s.signOut(before: {})
        auth.signInUid = "member-2"
        auth.claims = .success((bankId: "bank-1", role: "member", displayName: "Sam", email: "sam@example.com"))
        await s.signIn()                                                    // Sam is signed in while the stale call is out
        calls.inner.enqueueError(.createAccount, BankError.notSignedIn)    // the stale answer, read when the gate opens
        gate.release()
        await t.value
        let sam = Identity(uid: "member-2", bankId: "bank-1", role: .member, displayName: "Sam", email: "sam@example.com")
        XCTAssertEqual(s.state, .signedIn(sam))
        XCTAssertFalse(s.isUnverified)
        XCTAssertEqual(store.load(), sam)
    }
}

final class UserDefaultsIdentityStoreTests: XCTestCase {
    func test_roundTrip_andClear() {
        let suite = "test-identity-store-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsIdentityStore(defaults: defaults)
        XCTAssertNil(store.load())
        let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")
        store.save(pat)
        XCTAssertEqual(store.load(), pat)
        store.clear()
        XCTAssertNil(store.load())
    }
}

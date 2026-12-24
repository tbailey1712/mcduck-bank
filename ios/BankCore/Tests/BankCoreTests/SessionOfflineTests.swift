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

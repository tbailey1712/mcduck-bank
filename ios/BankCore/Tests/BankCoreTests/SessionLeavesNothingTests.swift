import XCTest
@testable import BankCore

/// Sign-out leaves nothing behind: the saved copy of the bank's data and the delivered notifications.
@MainActor
final class SessionLeavesNothingTests: XCTestCase {
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")

    @MainActor private final class Rig {
        let auth: FakeAuth
        let calls = GatedBankCalling()
        let data = FakeSavedData()
        let owners: MemoryOwnerStore
        let store: MemoryIdentityStore
        let limit: Duration
        var notices = 0
        private(set) lazy var session = makeSession()

        init(uid: String?, owner: SavedDataOwner, stored: Identity? = nil, limit: Duration = .seconds(5)) {
            auth = FakeAuth(uid: uid)
            owners = MemoryOwnerStore(owner)
            store = MemoryIdentityStore(stored)
            self.limit = limit
        }
        /// A new launch of the app on the same device.
        func makeSession() -> Session {
            Session(auth: auth, calls: calls, identityStore: store,
                    savedData: SavedDataKeeper(data: data, owners: owners, limit: limit), clearNotices: { [unowned self] in notices += 1 })
        }
        func signInAs(_ uid: String) async {
            auth.signInUid = uid
            await session.signIn()
        }
    }

    // MARK: clearing on sign-out

    func test_manualSignOut_clearsAfterTheAuthSignOut_beforeAnyoneCanSignIn() async {
        let r = Rig(uid: "member-1", owner: .person(uid: "member-1"))
        await r.session.start()
        XCTAssertEqual(r.data.clears, 0)
        let gate = r.data.hold()
        let t = Task { @MainActor in await r.session.signOut(before: {}) }
        await gate.waitUntilEntered()
        XCTAssertNil(r.auth.currentUid)
        XCTAssertEqual(r.session.state, .working)
        await r.session.signIn()     // another window's button: nothing can start yet
        XCTAssertFalse(r.auth.events.contains("signIn"))
        XCTAssertEqual(r.owners.load(), .person(uid: "member-1"), "killed here, the next launch still knows")
        gate.release()
        await t.value
        XCTAssertEqual(r.session.state, .signedOut)
        XCTAssertEqual(r.data.clears, 1)
        XCTAssertEqual(r.owners.load(), .nobody)
        XCTAssertEqual(r.notices, 1)
    }

    func test_registrationClosed_atSignIn_andWhileVerifying_clears() async {
        let r = Rig(uid: nil, owner: .nobody)
        r.calls.inner.enqueueError(.createAccount, BankError.registrationClosed)
        await r.session.signIn()
        XCTAssertEqual(r.session.state, .registrationClosed)
        XCTAssertEqual(r.data.clears, 1)
        XCTAssertEqual(r.notices, 1)

        let v = Rig(uid: "member-1", owner: .person(uid: "member-1"), stored: robin)
        v.calls.inner.enqueueError(.createAccount, BankError.offline)
        await v.session.start()
        XCTAssertTrue(v.session.isUnverified)
        v.calls.inner.enqueueError(.createAccount, BankError.registrationClosed)
        let gate = v.data.hold()
        let t = Task { @MainActor in await v.session.refreshRole() }
        await gate.waitUntilEntered()
        XCTAssertEqual(v.session.state, .working, "no signed-in screen while its data is cleared")
        gate.release()
        await t.value
        XCTAssertEqual(v.session.state, .registrationClosed)
        XCTAssertEqual(v.data.clears, 1)
        XCTAssertEqual(v.notices, 1)
    }

    func test_refusedIdentity_clearsNotices_andTheDataAtTheSignOutThatFollows() async {
        let refusals: [(Rig) -> Void] = [
            { $0.auth.claims = .success((bankId: nil, role: nil, displayName: "Robin", email: "robin@example.com")) },
            { $0.calls.inner.enqueueError(.createAccount, BankError.notInABank) },
        ]
        for refuse in refusals {
            let r = Rig(uid: "member-1", owner: .person(uid: "member-1"))
            refuse(r)
            await r.session.start()
            XCTAssertEqual(r.session.state, .failed(.notInABank))
            XCTAssertEqual(r.notices, 1)
            XCTAssertEqual(r.data.clears, 0, "still signed in to Firebase")
            await r.session.signOut(before: {})
            XCTAssertEqual(r.data.clears, 1)
        }
        let later = Rig(uid: "member-1", owner: .person(uid: "member-1"))
        await later.session.start()
        later.auth.claims = .success((bankId: nil, role: nil, displayName: "Robin", email: "robin@example.com"))
        await later.session.refreshRole()
        XCTAssertEqual(later.notices, 1)
    }

    func test_signOutThatDidNotComplete_doesNotClear_theRetryDoes() async {
        let r = Rig(uid: "member-1", owner: .person(uid: "member-1"))
        await r.session.start()
        r.auth.signOutFailures = 2
        await r.session.signOut(before: {})
        XCTAssertEqual(r.data.clears, 0)
        await r.session.start()
        XCTAssertEqual(r.session.state, .signedOut)
        XCTAssertEqual(r.data.clears, 1)
    }

    func test_googleSheetFinishingWhileTheDataIsCleared_isSignedOutAgain() async {
        let r = Rig(uid: "member-1", owner: .person(uid: "member-1"))
        await r.session.start()
        let gate = r.data.hold()
        let t = Task { @MainActor in await r.session.signOut(before: {}) }
        await gate.waitUntilEntered()
        r.auth.setUid("member-2")
        gate.release()
        await t.value
        XCTAssertEqual(r.session.state, .signedOut)
        XCTAssertNil(r.auth.currentUid)
    }

    // MARK: staying signed in clears nothing

    func test_launchesAndForegrounds_ofTheSamePerson_clearNothing() async {
        for owner in [SavedDataOwner.person(uid: "member-1"), .unknown] {
            for error in [BankError?.none, .offline, .retryable(code: "unavailable", message: "Try again.")] {
                let r = Rig(uid: "member-1", owner: owner, stored: robin)
                if let error { r.calls.inner.enqueueError(.createAccount, error) }
                await r.session.start()
                await r.session.refreshRole()
                XCTAssertEqual(r.data.clears, 0)
                XCTAssertEqual(r.notices, 0)
                XCTAssertEqual(r.owners.load(), .person(uid: "member-1"))
            }
        }
    }

    // MARK: a clear that failed or never ran

    func test_nextLaunch_withNobodySignedIn_clearsWhatWasLeft_once() async {
        for owner in [SavedDataOwner.person(uid: "member-1"), .unknown] {
            let r = Rig(uid: nil, owner: owner)
            let gate = r.data.hold()
            let t = Task { @MainActor in await r.session.start() }
            await gate.waitUntilEntered()
            XCTAssertEqual(r.session.state, .working, "nobody can sign in while it runs")
            await r.session.start()      // a second window
            gate.release()
            await t.value
            XCTAssertEqual(r.session.state, .signedOut)
            XCTAssertEqual(r.owners.load(), .nobody)
            await r.session.start()
            XCTAssertEqual(r.data.clears, 1)
        }
    }

    func test_failedClear_stillSignsOut_andTheNextLaunchClears() async {
        let r = Rig(uid: "member-1", owner: .person(uid: "member-1"))
        await r.session.start()
        r.data.fail = true
        await r.session.signOut(before: {})
        XCTAssertEqual(r.session.state, .signedOut)
        XCTAssertEqual(r.owners.load(), .person(uid: "member-1"))
        r.data.fail = false
        let next = r.makeSession()
        await next.start()
        XCTAssertEqual(r.data.clears, 2)
        XCTAssertEqual(r.owners.load(), .nobody)
    }

    func test_failedClear_thenTheSamePersonSignsIn_keepsTheirData() async {
        let r = Rig(uid: "member-1", owner: .person(uid: "member-1"))
        await r.session.start()
        r.data.fail = true
        await r.session.signOut(before: {})
        await r.signInAs("member-1")
        guard case .signedIn = r.session.state else { return XCTFail("\(r.session.state)") }
        XCTAssertEqual(r.data.clears, 1, "no clear under a live listener")
        let next = r.makeSession()     // and none at their next, offline, launch
        r.calls.inner.enqueueError(.createAccount, BankError.offline)
        await next.start()
        XCTAssertTrue(next.isUnverified)
        XCTAssertEqual(r.data.clears, 1)
    }

    func test_failedClear_thenAnotherPersonSignsIn_clearsBeforeTheirFirstRead() async {
        let r = Rig(uid: "member-1", owner: .person(uid: "member-1"))
        await r.session.start()
        r.data.fail = true
        await r.session.signOut(before: {})
        await r.signInAs("member-2")
        guard case .failed(.retryable(let code, _)) = r.session.state else { return XCTFail("\(r.session.state)") }
        XCTAssertEqual(code, "saved-data-not-cleared")
        XCTAssertEqual(r.owners.load(), .person(uid: "member-1"))
        r.data.fail = false
        await r.session.start()       // "Try again"
        guard case .signedIn(let id) = r.session.state else { return XCTFail("\(r.session.state)") }
        XCTAssertEqual(id.uid, "member-2")
        XCTAssertEqual(r.owners.load(), .person(uid: "member-2"))
        XCTAssertEqual(r.data.clears, 3)
    }

    /// The clear takes longer than the sign-out waits for it. Nobody gets in until it has really ended.
    func test_slowClear_signOutEnds_butNobodyReadsUntilItIsDone() async {
        for uid in ["member-1", "member-2"] {
            let r = Rig(uid: "member-1", owner: .person(uid: "member-1"), limit: .milliseconds(50))
            await r.session.start()
            let gate = r.data.hold()
            await r.session.signOut(before: {})
            XCTAssertEqual(r.session.state, .signedOut)
            await r.signInAs(uid)
            guard case .failed(.retryable) = r.session.state else { return XCTFail("\(r.session.state)") }
            gate.release()
            for _ in 0..<200 where r.owners.load() != .nobody { try? await Task.sleep(for: .milliseconds(5)) }
            await r.session.start()
            guard case .signedIn = r.session.state else { return XCTFail("\(r.session.state)") }
            XCTAssertEqual(r.data.clears, 1)
            XCTAssertEqual(r.owners.load(), .person(uid: uid))
        }
    }

    /// Firebase dropped the user itself (disabled account), so no sign-out ran: the next person still starts clean.
    func test_personReplacedWithoutASignOut_isCleared() async {
        let r = Rig(uid: "member-1", owner: .person(uid: "member-1"))
        r.calls.inner.enqueueError(.createAccount, BankError.notSignedIn)
        await r.session.start()
        r.auth.setUid(nil)
        await r.signInAs("member-2")
        guard case .signedIn = r.session.state else { return XCTFail("\(r.session.state)") }
        XCTAssertEqual(r.data.clears, 1)
        XCTAssertEqual(r.owners.load(), .person(uid: "member-2"))
    }

    func test_ownerStore_roundTrip() {
        let name = "SessionLeavesNothingTests"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let s = UserDefaultsSavedDataOwnerStore(defaults: defaults)
        XCTAssertEqual(s.load(), .unknown)
        s.save(.person(uid: "member-1")); XCTAssertEqual(s.load(), .person(uid: "member-1"))
        s.save(.nobody); XCTAssertEqual(s.load(), .nobody)
        s.save(.somebody); XCTAssertEqual(s.load(), .somebody)
        s.save(.unknown); XCTAssertEqual(s.load(), .unknown)
    }

    // MARK: fix round 1

    /// Updated from a version that kept no owner, with nobody signed in, and the clear fails: whoever signs in is not let in by
    /// a second try or a relaunch.
    func test_unknownLeftovers_failedClear_nobodyGetsInByTryingAgainOrRelaunching() async {
        for relaunch in [false, true] {
            for launchedSignedOut in [true, false] {
                let r = Rig(uid: nil, owner: .unknown)
                r.data.fail = true
                if launchedSignedOut { await r.session.start() }
                await r.signInAs("member-2")
                guard case .failed(.retryable) = r.session.state else { return XCTFail("\(r.session.state)") }
                let session = relaunch ? r.makeSession() : r.session
                await session.start()
                guard case .failed(.retryable) = session.state else { return XCTFail("let in: \(session.state)") }
                XCTAssertEqual(r.owners.load(), .somebody)
                r.data.fail = false
                await session.start()
                guard case .signedIn = session.state else { return XCTFail("\(session.state)") }
                XCTAssertEqual(r.owners.load(), .person(uid: "member-2"))
            }
        }
    }

    /// Killed after the Google sign-in, before the clear ended: the mark was already on the device.
    func test_unknownLeftovers_areMarkedBeforeTheGoogleSheetOpens() async {
        let r = Rig(uid: nil, owner: .unknown)
        let gate = r.auth.holdSignIn()
        let t = Task { @MainActor in await r.session.signIn() }
        await gate.waitUntilEntered()
        XCTAssertEqual(r.owners.load(), .somebody)
        gate.release()
        await t.value
        XCTAssertEqual(r.data.clears, 1)
    }

    func test_signInGeneration_risesWithEachCompletedSignOut_only() async {
        let r = Rig(uid: "member-1", owner: .person(uid: "member-1"))
        await r.session.start()
        await r.session.refreshRole()
        XCTAssertEqual(r.session.signInGeneration, 0)
        r.auth.signOutFailures = 2
        await r.session.signOut(before: {})
        XCTAssertEqual(r.session.signInGeneration, 0, "not completed")
        await r.session.start()
        XCTAssertEqual(r.session.signInGeneration, 1)
        await r.signInAs("member-1")
        XCTAssertEqual(r.session.signInGeneration, 1)
        await r.session.signOut(before: {})
        XCTAssertEqual(r.session.signInGeneration, 2)
    }

    /// Firebase dropped the user without a sign-out, and another window's launch then clears what was left.
    func test_signInGeneration_risesWhenLeftoversAreCleared() async {
        let r = Rig(uid: "member-1", owner: .person(uid: "member-1"))
        r.calls.inner.enqueueError(.createAccount, BankError.notSignedIn)
        await r.session.start()
        r.auth.setUid(nil)
        await r.session.start()
        XCTAssertEqual(r.data.clears, 1)
        XCTAssertEqual(r.session.signInGeneration, 1)
    }

    /// Signed out while the clear before their first read was running: they are not recorded as the owner.
    func test_signedOutWhilePreparing_isNotRecordedAsOwner() async {
        let r = Rig(uid: nil, owner: .person(uid: "member-1"))
        let gate = r.data.hold()
        r.auth.signInUid = "member-2"
        let signIn = Task { @MainActor in await r.session.signIn() }
        await gate.waitUntilEntered()
        let out = Task { @MainActor in await r.session.signOut(before: {}) }
        for _ in 0..<100 { await Task.yield() }
        gate.release()
        await signIn.value; await out.value
        XCTAssertEqual(r.session.state, .signedOut)
        XCTAssertEqual(r.owners.load(), .nobody)
    }

    func test_notClearedMessage_doesNotSayWhoseDataItIs() async {
        let r = Rig(uid: "member-1", owner: .person(uid: "member-1"), limit: .milliseconds(50))
        await r.session.start()
        let gate = r.data.hold()
        await r.session.signOut(before: {})
        await r.signInAs("member-1")
        guard case .failed(let error) = r.session.state else { return XCTFail("\(r.session.state)") }
        XCTAssertFalse(error.message.contains("person"), error.message)
        gate.release()
    }
}

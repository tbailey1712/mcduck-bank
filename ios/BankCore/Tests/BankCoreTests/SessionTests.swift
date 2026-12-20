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
        XCTAssertEqual(callsSeenAtRefresh, [.createAccount])
        guard case .signedIn(let id) = s.state else { return XCTFail("\(s.state)") }
        XCTAssertEqual(id, Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com"))
    }

    func test_listenersStartOnlyAfterClaims() async {
        let (s, auth, _) = make()
        var stateDuringRefresh: Session.State?
        auth.refreshHook = { stateDuringRefresh = s.state }
        await s.signIn()
        XCTAssertEqual(stateDuringRefresh, .working)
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
        guard case .failed = s.state else { return XCTFail("\(s.state)") }
    }

    func test_start_withExistingUser_repairsAndSignsIn() async {
        let (s, auth, calls) = make(uid: "member-1")
        await s.start()
        XCTAssertEqual(calls.calls, [.createAccount])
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
        await s.signOut(before: { try? await Task.sleep(for: .seconds(30)) })
        XCTAssertEqual(auth.events.last, "signOut")
        XCTAssertEqual(s.state, .signedOut)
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
}

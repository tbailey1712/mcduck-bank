import XCTest
@testable import BankCore

@MainActor
private final class FakeSigningOut: SigningOut {
    var calls = 0
    var gate: Gate?
    func signOut(before: @escaping () async -> Void) async {
        calls += 1
        if calls == 1 { await gate?.wait() }  // only the first call is held, so a second one shows up as a second call
        await before()
    }
}

private final class FakeNotifications: NotificationStatus, @unchecked Sendable {
    var value: NotificationPermission = .notAsked
    var gate: Gate?
    func current() async -> NotificationPermission {
        let v = value
        await gate?.wait()
        return v
    }
}

@MainActor
final class ProfileModelTests: XCTestCase {
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")

    private func bank(_ rate: String = "2") -> Bank {
        Bank(id: "bank-1", name: "Family Bank", allowNewUsers: false, ratePercent: Decimal(string: rate)!,
             premiumPercent: Decimal(string: "-2.14")!, benchmarkPercent: Decimal(string: "4.14")!)
    }

    private func make(info: AppInfo = AppInfo(version: "1.0", build: "14", environmentName: nil),
                      session: SigningOut? = nil, notifications: NotificationStatus? = nil)
        -> (ProfileModel, FakeBankReading, FakeSigningOut, FakeNotifications) {
        let reads = FakeBankReading()
        let out = FakeSigningOut()
        let notes = FakeNotifications()
        let m = ProfileModel(identity: robin, reads: reads, session: session ?? out, notifications: notifications ?? notes, info: info)
        return (m, reads, out, notes)
    }

    // MARK: brief tests

    func test_rateText() {
        let (m, reads, _, _) = make()
        m.start()
        XCTAssertNil(m.rateText)
        XCTAssertEqual(m.bank, .loading)
        reads.bankListeners.push(.loaded(bank("2")))
        XCTAssertEqual(m.rateText, "2.00% a year, paid monthly")
        reads.bankListeners.push(.loaded(bank("2.5")))
        XCTAssertEqual(m.rateText, "2.50% a year, paid monthly")
    }

    func test_bankListenerFails_showsErrorForRateOnly() {
        let (m, reads, _, _) = make(info: AppInfo(version: "1.0", build: "14", environmentName: "Stage"))
        m.start()
        reads.bankListeners.push(.failed(.offline))
        XCTAssertEqual(m.bank, .failed(.offline))
        XCTAssertNil(m.rateText)
        XCTAssertEqual(m.name, "Robin")
        XCTAssertEqual(m.email, "robin@example.com")
        XCTAssertEqual(m.versionText, "1.0 (14)")
        XCTAssertTrue(m.canSignOut)
    }

    func test_signOut_callsSession() async {
        let auth = FakeAuth(uid: "member-1")
        let session = Session(auth: auth, calls: FakeBankCalling())
        await session.start()
        guard case .signedIn(let id) = session.state else { return XCTFail("\(session.state)") }
        let m = ProfileModel(identity: id, reads: FakeBankReading(), session: session, notifications: FakeNotifications(),
                             info: AppInfo(version: "1.0", build: "1", environmentName: nil))
        await m.signOut()
        XCTAssertEqual(session.state, .signedOut)
        XCTAssertEqual(auth.events.last, "signOut")
    }

    // MARK: beyond the brief

    func test_signOut_secondTapWhileRunning_makesOneCall() async {
        let (m, _, out, _) = make()
        let gate = Gate()
        out.gate = gate
        let first = Task { @MainActor in await m.signOut() }
        await gate.waitUntilEntered()
        XCTAssertTrue(m.isSigningOut)
        XCTAssertFalse(m.canSignOut)
        await m.signOut()
        XCTAssertEqual(out.calls, 1)
        gate.release()
        await first.value
        XCTAssertEqual(out.calls, 1)
        XCTAssertFalse(m.isSigningOut)
        XCTAssertTrue(m.canSignOut)
    }

    func test_signOut_stopsTheBankListener() async {
        let (m, reads, _, _) = make()
        m.start()
        XCTAssertEqual(reads.bankListeners.activeCount, 1)
        await m.signOut()
        XCTAssertEqual(reads.bankListeners.activeCount, 0)
    }

    func test_signOut_passesTheCleanupItWasGiven() async {
        let reads = FakeBankReading()
        let out = FakeSigningOut()
        var ran = 0
        let m = ProfileModel(identity: robin, reads: reads, session: out, notifications: FakeNotifications(),
                             info: AppInfo(version: "1", build: "1", environmentName: nil), cleanup: { ran += 1 })
        await m.signOut()
        XCTAssertEqual(ran, 1)
    }

    func test_valueAfterStop_isIgnored() {
        let (m, reads, _, _) = make()
        m.start()
        reads.bankListeners.push(.loaded(bank("2")))
        m.stop()
        XCTAssertEqual(reads.bankListeners.activeCount, 0)
        // A late callback that was already in flight: deliver straight to the handler captured before stop.
        let (m2, _, _, _) = make()
        var late: ((Loadable<Bank>) -> Void)?
        let spy = CapturingBankReading { late = $0 }
        let m3 = ProfileModel(identity: robin, reads: spy, session: FakeSigningOut(), notifications: FakeNotifications(),
                              info: AppInfo(version: "1", build: "1", environmentName: nil))
        _ = m2
        m3.start()
        m3.stop()
        late?(.loaded(bank("9")))
        XCTAssertEqual(m3.bank, .loading)
        XCTAssertNil(m3.rateText)
    }

    func test_retry_restartsTheBankListener() {
        let (m, reads, _, _) = make()
        m.start()
        reads.bankListeners.push(.failed(.offline))
        m.retry()
        XCTAssertEqual(m.bank, .loading)
        XCTAssertEqual(reads.bankListeners.startedCount, 2)
        XCTAssertEqual(reads.bankListeners.activeCount, 1)
    }

    func test_versionText() {
        XCTAssertEqual(AppInfo(version: "1.2", build: "34", environmentName: nil).versionText, "1.2 (34)")
        XCTAssertEqual(AppInfo(version: "1.2", build: "34", environmentName: "Stage").versionText, "1.2 (34)")
        XCTAssertEqual(AppInfo(version: "1.2", build: "34", environmentName: "Stage").environmentText, "Stage")
        XCTAssertNil(AppInfo(version: "1.2", build: "34", environmentName: nil).environmentText)
        XCTAssertEqual(AppInfo(version: nil, build: nil, environmentName: nil).versionText, "Unknown")
        XCTAssertEqual(AppInfo(version: "1.2", build: nil, environmentName: nil).versionText, "1.2")
        XCTAssertEqual(AppInfo(version: "1.2", build: "", environmentName: "").environmentText, nil)
    }

    func test_updateIdentity_changesNameAndEmailWhileOpen() {
        let (m, _, _, _) = make()
        m.updateIdentity(Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin R", email: "robin.r@example.com"))
        XCTAssertEqual(m.name, "Robin R")
        XCTAssertEqual(m.email, "robin.r@example.com")
    }

    func test_start_twice_startsOneListener() {
        let (m, reads, _, _) = make()
        m.start()
        m.start()
        XCTAssertEqual(reads.bankListeners.startedCount, 1)
        XCTAssertEqual(reads.bankListeners.activeCount, 1)
        m.stop()
        XCTAssertEqual(reads.bankListeners.activeCount, 0)
    }

    func test_versionText_buildOnly() {
        XCTAssertEqual(AppInfo(version: nil, build: "14", environmentName: nil).versionText, "build 14")
        XCTAssertEqual(AppInfo(version: "", build: "14", environmentName: nil).versionText, "build 14")
        XCTAssertEqual(AppInfo(version: "1.0", build: "14", environmentName: nil).versionText, "1.0 (14)")
    }

    func test_bundleInfo_readsTheDictionary() {
        let info = AppInfo(infoDictionary: ["CFBundleShortVersionString": "3.1", "CFBundleVersion": "77"], environmentName: "Emulator")
        XCTAssertEqual(info.versionText, "3.1 (77)")
        XCTAssertEqual(info.environmentText, "Emulator")
    }

    func test_notificationStatus_mapping() async {
        let (m, _, _, notes) = make()
        XCTAssertEqual(m.notificationText, "Not set up")
        for (permission, text) in [(NotificationPermission.notAsked, "Not set up"), (.allowed, "On"), (.denied, "Off in Settings")] {
            notes.value = permission
            await m.refreshNotifications()
            XCTAssertEqual(m.notificationText, text, "\(permission)")
        }
    }

    func test_notificationAction_turnOnWhenNotAsked_pointerWhenDenied_nothingWhenOn() async {
        let (m, _, _, notes) = make()
        for (permission, action) in [(NotificationPermission.notAsked, NotificationAction.turnOn), (.denied, .openSettings), (.allowed, nil)] {
            notes.value = permission
            await m.refreshNotifications()
            XCTAssertEqual(m.notificationAction, action, "\(permission)")
        }
        XCTAssertEqual(NotificationAction.turnOn.title, "Turn on")
        XCTAssertEqual(NotificationAction.openSettings.title, "Open Settings")
        XCTAssertEqual(NotificationAction.openSettings.hint, "Notifications are off for McDuck Bank. Turn them on in Settings.")
    }

    func test_turnOn_runsTheRequestThenReadsTheStatusAgain() async {
        let notes = FakeNotifications()
        var asked = 0
        let m = ProfileModel(identity: robin, reads: FakeBankReading(), session: FakeSigningOut(), notifications: notes,
                             info: AppInfo(version: "1.0", build: "1", environmentName: nil),
                             enableNotifications: { asked += 1; notes.value = .allowed })
        await m.refreshNotifications()
        XCTAssertEqual(m.notificationAction, .turnOn)
        await m.turnOnNotifications()
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(m.notificationText, "On")
        XCTAssertNil(m.notificationAction)
    }

    func test_notificationStatus_lateAnswerAfterStopIsIgnored() async {
        let (m, _, _, notes) = make()
        notes.value = .allowed
        let gate = Gate()
        notes.gate = gate
        m.start()
        let t = Task { @MainActor in await m.refreshNotifications() }
        await gate.waitUntilEntered()
        m.stop()
        gate.release()
        await t.value
        XCTAssertEqual(m.notificationText, "Not set up")
    }
}

/// A reader whose bank listener hands its callback to the test, so a test can call it after `stop`.
private final class CapturingBankReading: BankReading, @unchecked Sendable {
    private let capture: (@escaping (Loadable<Bank>) -> Void) -> Void
    private let inner = FakeBankReading()
    init(_ capture: @escaping (@escaping (Loadable<Bank>) -> Void) -> Void) { self.capture = capture }
    func bank(onChange: @escaping (Loadable<Bank>) -> Void) -> Listening { capture(onChange); return inner.bank(onChange: { _ in }) }
    func account(uid: String, onChange: @escaping (Loadable<Account>) -> Void) -> Listening { inner.account(uid: uid, onChange: onChange) }
    func accounts(onChange: @escaping (Loadable<[Account]>) -> Void) -> Listening { inner.accounts(onChange: onChange) }
    func settings(onChange: @escaping (Loadable<BankSettings>) -> Void) -> Listening { inner.settings(onChange: onChange) }
    func requests(uid: String, status: RequestStatus, onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening { inner.requests(uid: uid, status: status, onChange: onChange) }
    func pendingRequests(onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening { inner.pendingRequests(onChange: onChange) }
    func pendingRateChanges(onChange: @escaping (Loadable<[RateChange]>) -> Void) -> Listening { inner.pendingRateChanges(onChange: onChange) }
    func accountsListed(onChange: @escaping (Loadable<Listed<Account>>) -> Void) -> Listening { inner.accountsListed(onChange: onChange) }
    func requestsListed(uid: String, status: RequestStatus, onChange: @escaping (Loadable<Listed<WithdrawalRequest>>) -> Void) -> Listening { inner.requestsListed(uid: uid, status: status, onChange: onChange) }
    func pendingRequestsListed(onChange: @escaping (Loadable<Listed<WithdrawalRequest>>) -> Void) -> Listening { inner.pendingRequestsListed(onChange: onChange) }
    func pendingRateChangesListed(onChange: @escaping (Loadable<Listed<RateChange>>) -> Void) -> Listening { inner.pendingRateChangesListed(onChange: onChange) }
    func recentRows(uid: String, limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening { inner.recentRows(uid: uid, limit: limit, onChange: onChange) }
    func rowsPage(uid: String, after: LedgerCursor?, limit: Int) async throws -> LedgerPage { try await inner.rowsPage(uid: uid, after: after, limit: limit) }
    func recentAllRows(limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening { inner.recentAllRows(limit: limit, onChange: onChange) }
    func allRowsPage(after: LedgerCursor?, limit: Int) async throws -> LedgerPage { try await inner.allRowsPage(after: after, limit: limit) }
    func rows(uid: String, transferId: String) async throws -> [LedgerRow] { try await inner.rows(uid: uid, transferId: transferId) }
    func decidedRequestsPage(after: RequestCursor?, limit: Int) async throws -> RequestPage { try await inner.decidedRequestsPage(after: after, limit: limit) }
    func auditPage(archive: Bool, after: AuditCursor?, limit: Int) async throws -> AuditPage { try await inner.auditPage(archive: archive, after: after, limit: limit) }
}

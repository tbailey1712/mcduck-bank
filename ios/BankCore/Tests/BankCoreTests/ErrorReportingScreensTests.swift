import XCTest
@testable import BankCore

/// Each screen reports a reportable failure once, with its fixed screen and action, and nothing expected.
@MainActor
final class ErrorReportingScreensTests: XCTestCase {
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
    private let boom = BankError.retryable(code: "internal", message: "The server could not complete this request.")

    func test_transactions_internalFailureReportedOnce_withFixedContext() async {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        reads.enqueueRowsPage(.failure(boom))
        let m = TransactionsModel(identity: robin, accountUid: "member-1", reads: reads, reporter: rec)
        m.start()
        await m.waitForLoad()
        m.retry()
        await m.waitForLoad()   // the default page result is empty: loaded
        guard rec.reports.count == 1 else { return XCTFail("reports: \(rec.reports.count)") }
        XCTAssertEqual(rec.reports[0].context.screen, "transactions")
        XCTAssertEqual(rec.reports[0].context.action, "firstPage")
        XCTAssertEqual(rec.reports[0].context.serverCode, "internal")
    }

    func test_transactions_offlineAndRefusalAreNotReported() async {
        for err in [BankError.offline, .refused("You do not have access to this."), .retryable(code: "unavailable", message: "x")] {
            let rec = RecordingReporter()
            let reads = FakeBankReading()
            reads.enqueueRowsPage(.failure(err))
            let m = TransactionsModel(identity: robin, accountUid: "member-1", reads: reads, reporter: rec)
            m.start()
            await m.waitForLoad()
            XCTAssertTrue(rec.reports.isEmpty, "\(err)")
        }
    }

    func test_transactions_skippedRowsAreReportedAsDecodeFailure_withFieldNotValue() async {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        reads.rowsPageSkipped = 2
        reads.rowsPageSkippedFailures = [DecodeFailure(path: "transactions/uid-abc", field: "direction"),
                                         DecodeFailure(path: "transactions/uid-def", field: "direction")]
        let m = TransactionsModel(identity: robin, accountUid: "member-1", reads: reads, reporter: rec)
        m.start()
        await m.waitForLoad()
        XCTAssertTrue(m.hasSkippedRows)
        guard rec.reports.count == 1 else { return XCTFail("reports: \(rec.reports.count)") }
        XCTAssertEqual(rec.reports[0].error as? DecodeFailure, DecodeFailure(collection: "transactions", field: "direction"))
        XCTAssertEqual(rec.reports[0].context.screen, "transactions")
    }

    func test_transactions_skippedWithoutDetailStillReports() async {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        reads.rowsPageSkipped = 1
        let m = TransactionsModel(identity: robin, accountUid: "member-1", reads: reads, reporter: rec)
        m.start()
        await m.waitForLoad()
        guard rec.reports.count == 1 else { return XCTFail("reports: \(rec.reports.count)") }
        XCTAssertEqual(rec.reports[0].error as? DecodeFailure, DecodeFailure(collection: "transactions", field: "unknown"))
    }

    func test_requestWithdrawal_serverFaultReported_refusalAndOfflineNot() async {
        let rec = RecordingReporter()
        let calls = FakeBankCalling()
        let m = RequestWithdrawalModel(available: Cents(value: 98_000), calls: calls, locale: Locale(identifier: "en_US"), reporter: rec)
        m.amountText = "20.00"; m.description = "Birthday gift"
        calls.enqueueError(.createWithdrawalRequest, boom)
        await m.send()
        guard rec.reports.count == 1 else { return XCTFail("reports: \(rec.reports.count)") }
        XCTAssertEqual(rec.reports[0].context.screen, "requestWithdrawal")
        XCTAssertEqual(rec.reports[0].context.action, "send")
        for err in [BankError.offline, .refused("Not enough available balance.")] {
            let r2 = RecordingReporter()
            let c2 = FakeBankCalling()
            let m2 = RequestWithdrawalModel(available: Cents(value: 98_000), calls: c2, locale: Locale(identifier: "en_US"), reporter: r2)
            m2.amountText = "20.00"; m2.description = "Birthday gift"
            c2.enqueueError(.createWithdrawalRequest, err)
            await m2.send()
            XCTAssertTrue(r2.reports.isEmpty, "\(err)")
        }
    }

    func test_home_listenerFailureReportedOnce_notPerRedraw() {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        let m = HomeModel(identity: robin, accountUid: "member-1", reads: reads, calls: FakeBankCalling(), reporter: rec)
        m.start()
        reads.accountListeners.push(.failed(boom))
        reads.accountListeners.push(.failed(boom))
        reads.bankListeners.push(.failed(.offline))
        guard rec.reports.count == 1 else { return XCTFail("reports: \(rec.reports.count)") }
        XCTAssertEqual(rec.reports[0].context.screen, "home")
        XCTAssertEqual(rec.reports[0].context.action, "account")
    }

    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")

    private func assertOne(_ rec: RecordingReporter, _ screen: String, _ action: String, file: StaticString = #filePath, line: UInt = #line) {
        guard rec.reports.count == 1 else { return XCTFail("reports: \(rec.reports.count)", file: file, line: line) }
        XCTAssertEqual(rec.reports[0].context.screen, screen, file: file, line: line)
        XCTAssertEqual(rec.reports[0].context.action, action, file: file, line: line)
    }

    func test_activity_firstPageFault_reported_offlineNot() async {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        reads.auditPageResult = .failure(boom)
        let m = ActivityModel(reads: reads, reporter: rec)
        m.start()
        await m.waitForLoad()
        assertOne(rec, "activity", "firstPage")

        let quiet = RecordingReporter()
        let r2 = FakeBankReading()
        r2.auditPageResult = .failure(BankError.offline)
        let m2 = ActivityModel(reads: r2, reporter: quiet)
        m2.start()
        await m2.waitForLoad()
        XCTAssertTrue(quiet.reports.isEmpty)
    }

    func test_activity_skippedEntriesAreReportedByCollectionAndField() async {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        reads.auditPageResult = .success(AuditPage(entries: [], next: nil, skipped: 1,
                                                  skippedFailures: [DecodeFailure(path: "audit/uid-x", field: "kind")]))
        let m = ActivityModel(reads: reads, reporter: rec)
        m.start()
        await m.waitForLoad()
        guard rec.reports.count == 1 else { return XCTFail("reports: \(rec.reports.count)") }
        XCTAssertEqual(rec.reports[0].error as? DecodeFailure, DecodeFailure(collection: "audit", field: "kind"))
        XCTAssertEqual(rec.reports[0].context.screen, "activity")
    }

    func test_profile_bankListenerFault_reported() {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        let m = ProfileModel(identity: robin, reads: reads, session: ReportingSigningOut(), notifications: ReportingNotifications(),
                             info: AppInfo(version: "1.0", build: "1", environmentName: nil), reporter: rec)
        m.start()
        reads.bankListeners.push(.failed(boom))
        assertOne(rec, "profile", "bank")
    }

    func test_customers_listenerFaults_reported() {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        let m = CustomersModel(identity: pat, reads: reads, reporter: rec)
        m.start()
        reads.accountsListeners.push(.failed(boom))
        reads.pendingRequestsListeners.push(.failed(.offline))
        assertOne(rec, "customers", "accounts")
    }

    func test_requests_listenerFaults_reported() {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        let m = RequestsModel(identity: pat, reads: reads, calls: FakeBankCalling(), reporter: rec)
        m.start()
        reads.pendingRequestsListeners.push(.failed(boom))
        reads.pendingRateChangesListeners.push(.failed(.refused("You do not have access to this.")))
        assertOne(rec, "requests", "requests")
    }

    func test_settings_listenerFaults_reported() {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        let m = SettingsModel(identity: pat, reads: reads, calls: FakeBankCalling(), reporter: rec)
        m.start()
        reads.settingsListeners.push(.failed(boom))
        assertOne(rec, "settings", "settings")
    }

    func test_reverse_sendFault_reported() async {
        let rec = RecordingReporter()
        let calls = FakeBankCalling()
        calls.enqueueError(.reverseTransaction, boom)
        let row = LedgerRow(id: "r-1", userId: "member-1", amount: Cents(value: 1_500), direction: .debit, type: .withdrawal,
                            rawType: "withdrawal", description: "Books", timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                            businessDate: "2026-11-20", transferId: "t-1", balanceAfter: nil, requestId: nil, reverses: nil, reversedBy: nil)
        let m = ReverseModel(row: row, calls: calls, reporter: rec)
        m.reason = "Entered twice"
        _ = await m.send()
        assertOne(rec, "reverse", "send")
    }

    func test_addTransaction_sendFault_reported() async {
        let rec = RecordingReporter()
        let calls = FakeBankCalling()
        calls.enqueueError(.adminCreateTransaction, boom)
        let robinAccount = Account(id: "member-1", displayName: "Robin", email: "robin@example.com", balance: Cents(value: 100_000), held: Cents(value: 0))
        let m = AddTransactionModel(accounts: [robinAccount], uid: "member-1", calls: calls, locale: Locale(identifier: "en_US"), reporter: rec)
        m.amountText = "25.00"; m.description = "Weekly allowance"
        m.review()
        await m.send()
        assertOne(rec, "addTransaction", "send")
    }

    func test_session_createAccountServerFault_reportedOnce() async {
        let rec = RecordingReporter()
        let calls = FakeBankCalling()
        calls.enqueueError(.createAccount, boom)
        let s = Session(auth: FakeAuth(), calls: calls, reporter: rec)
        await s.signIn()
        guard rec.reports.count == 1 else { return XCTFail("reports: \(rec.reports.count)") }
        XCTAssertEqual(rec.reports[0].context.screen, "session")
        XCTAssertEqual(rec.reports[0].context.action, "createAccount")
        XCTAssertEqual(rec.reports[0].context.serverCode, "internal")
    }

    func test_session_signInFailure_reported_cancelAndOfflineNot() async {
        struct SdkFailure: Error {}
        let rec = RecordingReporter()
        let auth = FakeAuth()
        auth.signInResult = .failure(SdkFailure())
        let s = Session(auth: auth, calls: FakeBankCalling(), reporter: rec)
        await s.signIn()
        guard rec.reports.count == 1 else { return XCTFail("reports: \(rec.reports.count)") }
        XCTAssertEqual(rec.reports[0].context.action, "signIn")
        XCTAssertNil(rec.reports[0].context.serverCode)

        for quiet: Error in [SignInCancelled(), BankError.offline] {
            let r2 = RecordingReporter()
            let a2 = FakeAuth()
            a2.signInResult = .failure(quiet)
            await Session(auth: a2, calls: FakeBankCalling(), reporter: r2).signIn()
            XCTAssertTrue(r2.reports.isEmpty, "\(quiet)")
        }
    }

    func test_session_refusals_andRegistrationClosed_areNotReported() async {
        for err in [BankError.registrationClosed, .refused("x"), .offline] {
            let rec = RecordingReporter()
            let calls = FakeBankCalling()
            calls.enqueueError(.createAccount, err)
            await Session(auth: FakeAuth(), calls: calls, reporter: rec).signIn()
            XCTAssertTrue(rec.reports.isEmpty, "\(err)")
        }
    }

    func test_session_failedSignOut_isReported() async {
        let rec = RecordingReporter()
        let auth = FakeAuth()
        let s = Session(auth: auth, calls: FakeBankCalling(), reporter: rec)
        await s.signIn()
        auth.signOutFailures = 2
        await s.signOut(before: {})
        guard rec.reports.count == 1 else { return XCTFail("reports: \(rec.reports.count)") }
        XCTAssertEqual(rec.reports[0].context.action, "signOut")
        XCTAssertEqual(rec.reports[0].context.serverCode, "sign-out-failed")
    }

    func test_push_tokenWriteFailure_reportedOnce_offlineNot() async {
        struct SdkFailure: Error {}
        let rec = RecordingReporter()
        let device = FakeDeviceRegistering()
        let push = PushCoordinator(system: FakeNotificationSystem(.allowed), memory: FakePromptMemory(), tokens: FakePushTokens(),
                                   makeRegistrar: { _ in device }, reporter: rec)
        await push.signedIn(robin)
        device.registerError = SdkFailure()
        await push.tokenReceived("a")
        await push.retryRegistration()
        guard rec.reports.count == 1 else { return XCTFail("reports: \(rec.reports.count)") }
        XCTAssertEqual(rec.reports[0].context.screen, "push")
        XCTAssertEqual(rec.reports[0].context.action, "registerToken")

        let r2 = RecordingReporter()
        let d2 = FakeDeviceRegistering()
        d2.failRegister = true   // offline
        let p2 = PushCoordinator(system: FakeNotificationSystem(.allowed), memory: FakePromptMemory(), tokens: FakePushTokens(),
                                 makeRegistrar: { _ in d2 }, reporter: r2)
        await p2.signedIn(robin)
        await p2.tokenReceived("a")
        XCTAssertTrue(r2.reports.isEmpty)
    }
}

@MainActor private final class ReportingSigningOut: SigningOut {
    func signOut(before: @escaping () async -> Void) async {}
}
private struct ReportingNotifications: NotificationStatus {
    func current() async -> NotificationPermission { .notAsked }
}

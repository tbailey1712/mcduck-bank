import XCTest
@testable import BankCore

/// One test per report call site (and per reporter pass-through): removing the call, or the `reporter:` argument handed
/// to a child model, fails one of these.
@MainActor
final class ErrorReportingSitesTests: XCTestCase {
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")
    private let boom = BankError.retryable(code: "internal", message: "The server could not complete this request.")
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private struct Sdk: Error {}

    private func seen(_ rec: RecordingReporter) -> [String] { rec.reports.map { "\($0.context.screen)/\($0.context.action ?? "-")" } }
    private func expect(_ rec: RecordingReporter, _ want: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(seen(rec), want, file: file, line: line)
    }

    private func account(_ id: String = "member-1", _ name: String = "Robin") -> Account {
        Account(id: id, displayName: name, email: "\(name.lowercased())@example.com", balance: Cents(value: 100_000), held: Cents(value: 0))
    }
    private func request(_ id: String = "req-1") -> WithdrawalRequest {
        WithdrawalRequest(id: id, userId: "member-1", amount: Cents(value: 2_000), description: "Birthday gift", status: .pending,
                          createdAt: t0, reason: nil, transferId: nil, reversedByTransferId: nil)
    }
    private func row(_ id: String = "r-1") -> LedgerRow {
        LedgerRow(id: id, userId: "member-1", amount: Cents(value: 100), direction: .credit, type: .deposit, rawType: "deposit",
                  description: id, timestamp: t0, businessDate: "2026-12-01", transferId: "t-\(id)", balanceAfter: nil,
                  requestId: nil, reverses: nil, reversedBy: nil)
    }
    private func entry(_ id: String) -> AuditEntry {
        AuditEntry(id: id, at: t0, actorUid: "manager-1", action: "transaction.create", targetUid: "member-1", summary: "x",
                   details: AuditDetails(amount: Cents(value: 500), entryType: "deposit"))
    }
    private func dec(_ s: String) -> Decimal { Decimal(string: s)! }
    private var bank: Bank { Bank(id: "bank-1", name: "Family Bank", allowNewUsers: false, ratePercent: dec("2.00"), premiumPercent: dec("-2.14"), benchmarkPercent: dec("4.14")) }
    private var settings: BankSettings {
        BankSettings(houseAccountUid: "manager-1", managerUids: ["manager-1"], pendingRateChangeId: nil, latestBenchmarkPercent: nil, latestBenchmarkDate: nil)
    }

    // MARK: Home

    private func home(_ body: (HomeModel, FakeBankReading, FakeBankCalling) async -> Void) async -> [String] {
        let rec = RecordingReporter()
        let reads = FakeBankReading(), calls = FakeBankCalling()
        let m = HomeModel(identity: robin, accountUid: "member-1", reads: reads, calls: calls, reporter: rec)
        m.start()
        await body(m, reads, calls)
        return seen(rec)
    }

    func test_home_eachListener() async {
        let a = await home { _, r, _ in r.accountListeners.push(.failed(self.boom)) }
        let b = await home { _, r, _ in r.bankListeners.push(.failed(self.boom)) }
        let p = await home { _, r, _ in r.requestsListeners.push(.failed(self.boom)) }
        let c = await home { _, r, _ in r.recentRowsListeners.push(.failed(self.boom)) }
        XCTAssertEqual(a, ["home/account"]); XCTAssertEqual(b, ["home/bank"])
        XCTAssertEqual(p, ["home/pending"]); XCTAssertEqual(c, ["home/recent"])
    }

    func test_home_cancel() async {
        let got = await home { m, reads, calls in
            reads.requestsListeners.push(.loaded([self.request()]))
            calls.enqueueError(.cancelWithdrawalRequest, Sdk())   // a retryable error would be resent by BankOperation
            await m.cancel(self.request())
        }
        XCTAssertEqual(got, ["home/cancel"])
    }

    func test_home_historyFailure_andSkippedRows() async {
        let failed = await home { m, reads, _ in
            reads.rowsPageResult = .failure(self.boom)
            reads.recentRowsListeners.push(.loaded([]))
            await m.waitForHistory()
        }
        XCTAssertEqual(failed, ["home/history"])
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        reads.rowsPageSkipped = 1
        reads.rowsPageSkippedFailures = [DecodeFailure(path: "transactions/uid-1", field: "direction")]
        let m = HomeModel(identity: robin, accountUid: "member-1", reads: reads, calls: FakeBankCalling(), reporter: rec)
        m.start()
        reads.recentRowsListeners.push(.loaded([]))
        await m.waitForHistory()
        expect(rec, ["home/history"])
        XCTAssertEqual(rec.reports.first?.error as? DecodeFailure, DecodeFailure(collection: "transactions", field: "direction"))
    }

    func test_home_handsItsReporterToTheWithdrawalForm() async {
        let rec = RecordingReporter()
        let reads = FakeBankReading(), calls = FakeBankCalling()
        let m = HomeModel(identity: robin, accountUid: "member-1", reads: reads, calls: calls, reporter: rec)
        m.start()
        reads.accountListeners.push(.loaded(account()))
        guard let form = m.makeRequestWithdrawalModel() else { return XCTFail("no form") }
        form.amountText = "20.00"; form.description = "Birthday gift"
        calls.enqueueError(.createWithdrawalRequest, boom)
        await form.send()
        expect(rec, ["requestWithdrawal/send"])
    }

    #if DEBUG
    func test_home_screenshotFormAlsoKeepsTheReporter() async {
        let rec = RecordingReporter()
        let reads = FakeBankReading(), calls = FakeBankCalling()
        let m = HomeModel(identity: robin, accountUid: "member-1", reads: reads, calls: calls, reporter: rec)
        m.start()
        reads.accountListeners.push(.loaded(account()))
        guard let form = m.makeRequestWithdrawalModel(forcingAvailable: Cents(value: 5_000), wrapCalls: { $0 }) else { return XCTFail("no form") }
        form.amountText = "20.00"; form.description = "Birthday gift"
        calls.enqueueError(.createWithdrawalRequest, boom)
        await form.send()
        expect(rec, ["requestWithdrawal/send"])
    }
    #endif

    func test_customerAccount_modelsShareTheReporter() async {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        let models = CustomerAccount.models(identity: pat, uid: "member-1", reads: reads, calls: FakeBankCalling(), reporter: rec)
        reads.rowsPageResult = .failure(boom)
        models.transactions.start()
        await models.transactions.waitForLoad()
        models.home.start()
        reads.accountListeners.push(.failed(boom))
        expect(rec, ["transactions/firstPage", "home/account"])
    }

    // MARK: Transactions

    func test_transactions_refresh_andLoadMore() async {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        reads.enqueueRowsPage(.success((rows: [row()], next: FakeBankReading.fakeCursor(1))))
        let m = TransactionsModel(identity: robin, accountUid: "member-1", reads: reads, reporter: rec)
        m.start()
        await m.waitForLoad()
        reads.enqueueRowsPage(.failure(Sdk()))
        await m.loadMore()
        expect(rec, ["transactions/loadMore"])
        reads.enqueueRowsPage(.failure(boom))
        await m.refresh()
        expect(rec, ["transactions/loadMore", "transactions/refresh"])
    }

    // MARK: Activity

    func test_activity_refresh_loadMore_andNames() async {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        reads.enqueueAuditPage(.success(AuditPage(entries: [entry("n1")], next: FakeBankReading.fakeAuditCursor(1))))
        let m = ActivityModel(reads: reads, now: { self.t0 }, reporter: rec)
        m.start()
        await m.waitForLoad()
        reads.enqueueAuditPage(.failure(Sdk()))
        await m.loadMore()
        expect(rec, ["activity/loadMore"])
        reads.enqueueAuditPage(.failure(boom))
        await m.refresh()
        expect(rec, ["activity/loadMore", "activity/refresh"])
        reads.accountsListeners.push(.failed(boom))
        expect(rec, ["activity/loadMore", "activity/refresh", "activity/names"])
    }

    // MARK: Requests

    func test_requests_eachListener_andDecide() async {
        let rec = RecordingReporter()
        let reads = FakeBankReading(), calls = FakeBankCalling()
        let m = RequestsModel(identity: pat, reads: reads, calls: calls, reporter: rec)
        m.start()
        reads.accountsListeners.push(.failed(boom))
        reads.pendingRateChangesListeners.push(.failed(boom))
        reads.pendingRequestsListeners.push(.failed(boom))
        expect(rec, ["requests/accounts", "requests/rateChanges", "requests/requests"])

        let rec2 = RecordingReporter()
        let reads2 = FakeBankReading(), calls2 = FakeBankCalling()
        let m2 = RequestsModel(identity: pat, reads: reads2, calls: calls2, reporter: rec2)
        m2.start()
        reads2.pendingRequestsListeners.push(.loaded([request()]))
        reads2.accountsListeners.push(.loaded([account()]))
        reads2.pendingRateChangesListeners.push(.loaded([]))
        calls2.enqueueError(.approveWithdrawalRequest, boom)
        await m2.approve(request())
        expect(rec2, ["requests/decide"])
    }

    // MARK: Customers

    func test_customers_eachListener() {
        let rec = RecordingReporter()
        let reads = FakeBankReading()
        let m = CustomersModel(identity: pat, reads: reads, reporter: rec)
        m.start()
        reads.accountsListeners.push(.failed(boom))
        reads.pendingRequestsListeners.push(.failed(boom))
        reads.settingsListeners.push(.failed(boom))
        expect(rec, ["customers/accounts", "customers/pending", "customers/settings"])
    }

    // MARK: Settings

    private func settingsModel(_ rec: RecordingReporter) -> (SettingsModel, FakeBankReading, FakeBankCalling) {
        let reads = FakeBankReading(), calls = FakeBankCalling()
        let m = SettingsModel(identity: pat, reads: reads, calls: calls, locale: Locale(identifier: "en_US"), now: { CentralDate.date(from: "2027-01-10")! }, reporter: rec)
        m.start()
        return (m, reads, calls)
    }

    func test_settings_eachListener() {
        let rec = RecordingReporter()
        let (m, reads, _) = settingsModel(rec)
        defer { m.stop() }
        reads.bankListeners.push(.failed(boom))
        reads.settingsListeners.push(.failed(boom))
        reads.accountsListeners.push(.failed(boom))
        reads.pendingRateChangesListeners.push(.failed(boom))
        expect(rec, ["settings/bank", "settings/settings", "settings/accounts", "settings/rateChanges"])
    }

    func test_settings_premium_registration_andStatements() async {
        let rec = RecordingReporter()
        let (m, reads, calls) = settingsModel(rec)
        reads.bankListeners.push(.loaded(bank))
        reads.settingsListeners.push(.loaded(settings))
        reads.pendingRateChangesListeners.push(.loaded([]))
        reads.accountsListeners.push(.loaded([account("member-1", "Robin"), account("manager-1", "Pat")]))
        calls.enqueueError(.updateBankSettings, boom)
        m.premiumText = "-1.89"
        _ = await m.proposePremium()
        expect(rec, ["settings/premium"])
        calls.enqueueError(.updateBankSettings, BankError.retryable(code: "unknown", message: "x"))
        await m.setRegistration(true)
        expect(rec, ["settings/premium", "settings/registration"])
        calls.enqueueError(.sendStatements, boom)
        await m.sendStatements()
        expect(rec, ["settings/premium", "settings/registration", "settings/statements"])
    }

    // MARK: Session

    func test_session_refreshClaimsFailure() async {
        let rec = RecordingReporter()
        let auth = FakeAuth()
        auth.claims = .failure(Sdk())
        await Session(auth: auth, calls: FakeBankCalling(), reporter: rec).signIn()
        expect(rec, ["session/refreshClaims"])
    }

    func test_session_unrecognisedRoleIsAFault_noBankIsNot() async {
        let rec = RecordingReporter()
        let auth = FakeAuth()
        auth.claims = .success((bankId: "bank-1", role: "wizard", displayName: "Robin", email: "robin@example.com"))
        await Session(auth: auth, calls: FakeBankCalling(), reporter: rec).signIn()
        expect(rec, ["session/identity"])
        XCTAssertEqual(rec.reports.first?.error as? FixedFault, FixedFault("unrecognised-role"))

        let quiet = RecordingReporter()
        let a2 = FakeAuth()
        a2.claims = .success((bankId: nil, role: nil, displayName: "Robin", email: "robin@example.com"))
        await Session(auth: a2, calls: FakeBankCalling(), reporter: quiet).signIn()
        expect(quiet, [])
    }
}

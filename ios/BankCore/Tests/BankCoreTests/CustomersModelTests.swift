import XCTest
@testable import BankCore

@MainActor
final class CustomersModelTests: XCTestCase {
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func account(_ id: String, _ name: String, balance: Int = 100_000, held: Int = 0, email: String? = nil,
                         photoURL: URL? = nil, lastLoginAt: Date? = nil) -> Account {
        Account(id: id, displayName: name, email: email ?? "\(id)@example.com", balance: Cents(value: balance), held: Cents(value: held),
                photoURL: photoURL, lastLoginAt: lastLoginAt)
    }
    private func request(_ id: String, uid: String, cents: Int = 2_000) -> WithdrawalRequest {
        WithdrawalRequest(id: id, userId: uid, amount: Cents(value: cents), description: "Gift", status: .pending,
                          createdAt: t0, reason: nil, transferId: nil, reversedByTransferId: nil)
    }
    private func make() -> (CustomersModel, FakeBankReading) {
        let reads = FakeBankReading()
        let m = CustomersModel(identity: pat, reads: reads, timeZone: TimeZone(identifier: "America/Chicago")!)
        m.start()
        return (m, reads)
    }
    private func rows(_ m: CustomersModel) -> [CustomersModel.Row]? {
        if case .loaded(let r) = m.rows { return r }
        return nil
    }

    func test_customers_sortedByName_withPendingMarker() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("member-2", "sam"), account("member-1", "Robin"), account("manager-1", "Pat")]))
        reads.pendingRequestsListeners.push(.loaded([request("a", uid: "member-1"), request("b", uid: "member-1")]))
        let r = rows(m)
        XCTAssertEqual(r?.map(\.name), ["Pat", "Robin", "sam"], "case-insensitive order")
        XCTAssertEqual(r?.map(\.markerText), [nil, "2 waiting", nil])
        reads.pendingRequestsListeners.push(.loaded([request("a", uid: "member-1")]))
        XCTAssertEqual(rows(m)?.map(\.markerText), [nil, "1 waiting", nil])
    }

    func test_rows_carryEachCustomersPhoto() {
        let (m, reads) = make()
        let url = URL(string: "https://example.com/robin.jpg")
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", photoURL: url), account("member-2", "Sam")]))
        XCTAssertEqual(rows(m)?.map(\.photoURL), [url, nil])
    }

    func test_equalNames_keepTheirDeliveredOrder() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("z-2", "Sam"), account("a-1", "sam"), account("m-3", "Sam")]))
        XCTAssertEqual(rows(m)?.map(\.id), ["z-2", "a-1", "m-3"])
    }

    func test_loadingUntilAccountsArrive_markersMayArriveLater() {
        let (m, reads) = make()
        XCTAssertEqual(m.rows, .loading)
        reads.pendingRequestsListeners.push(.loaded([request("a", uid: "member-1")]))
        XCTAssertEqual(m.rows, .loading, "pending alone is not a list")
        reads.accountsListeners.push(.loaded([account("member-1", "Robin")]))
        XCTAssertEqual(rows(m)?.first?.markerText, "1 waiting")
    }

    func test_pendingStillLoading_listShownWithoutMarkers_noNotice() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("member-1", "Robin")]))
        XCTAssertEqual(rows(m)?.map(\.name), ["Robin"])
        XCTAssertNil(rows(m)?.first?.markerText)
        XCTAssertNil(m.markersNotice)
    }

    func test_pendingListenerFails_listStaysTrue_noMarkers_plainNotice() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("member-1", "Robin")]))
        reads.pendingRequestsListeners.push(.failed(.offline))
        XCTAssertEqual(rows(m)?.map(\.name), ["Robin"])
        XCTAssertNil(rows(m)?.first?.markerText)
        XCTAssertEqual(m.markersNotice, "Waiting requests could not be shown. The list itself is up to date.")
        reads.pendingRequestsListeners.push(.loaded([request("a", uid: "member-1")]))
        XCTAssertNil(m.markersNotice, "cleared when the listener recovers")
        XCTAssertEqual(rows(m)?.first?.markerText, "1 waiting")
    }

    func test_accountsFail_isAnError_andRetryStartsAgain() {
        let (m, reads) = make()
        reads.accountsListeners.push(.failed(.offline))
        XCTAssertEqual(m.rows, .failed(.offline))
        let before = reads.accountsListeners.startedCount
        m.retry()
        XCTAssertEqual(m.rows, .loading)
        XCTAssertEqual(reads.accountsListeners.startedCount, before + 1)
        XCTAssertEqual(reads.accountsListeners.activeCount, 1, "the failed listener was stopped")
        reads.accountsListeners.push(.loaded([account("member-1", "Robin")]))
        XCTAssertEqual(rows(m)?.count, 1)
    }

    func test_rowFigures_availableShownOnlyWhenItDiffers() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", balance: 100_000, held: 2_000),
                                              account("member-2", "Sam", balance: 24_000, held: 0)]))
        guard let r = rows(m) else { return XCTFail("no rows") }
        XCTAssertEqual(r.at(0)?.balanceText, "$1,000.00")
        XCTAssertEqual(r.at(0)?.availableText, "Available $980.00")
        XCTAssertEqual(r.at(1)?.balanceText, "$240.00")
        XCTAssertNil(r.at(1)?.availableText)
    }

    func test_negativeBalance_isShownWithItsSign() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", balance: -500, held: 0)]))
        XCTAssertEqual(rows(m)?.first?.balanceText, "-$5.00")
    }

    func test_ownAccount_isLabelledAsTheirs() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("manager-1", "Pat"), account("member-1", "Robin")]))
        guard let r = rows(m) else { return XCTFail("no rows") }
        XCTAssertEqual(r.at(0)?.isMine, true)
        XCTAssertEqual(r.at(0)?.ownerLabel, "Your account")
        XCTAssertEqual(r.at(1)?.isMine, false)
        XCTAssertNil(r.at(1)?.ownerLabel)
    }

    func test_blankName_fallsBackToEmail() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("member-9", "  ", email: "kim@example.com")]))
        XCTAssertEqual(rows(m)?.first?.name, "kim@example.com")
    }

    func test_pendingForUnknownAccount_isIgnored() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("member-1", "Robin")]))
        reads.pendingRequestsListeners.push(.loaded([request("a", uid: "gone-1")]))
        XCTAssertEqual(rows(m)?.map(\.markerText), [nil])
    }

    func test_spokenSummary_readsEverythingOnTheRow() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", balance: 100_000, held: 2_000)]))
        reads.pendingRequestsListeners.push(.loaded([request("a", uid: "member-1")]))
        XCTAssertEqual(rows(m)?.first?.spokenSummary,
                       "Robin, balance 1,000 dollars, available 980 dollars, Last Login: never, 1 waiting")
    }

    func test_lastLoginText_inTheDevicesZone_orNever() {
        let (m, reads) = make()
        // 2026-12-23 12:00 UTC is 6 AM that day in Chicago.
        let noon = Date(timeIntervalSince1970: 1_798_027_200)
        // 2026-12-24 03:00 UTC is still the 23rd in Chicago (9 PM).
        let late = Date(timeIntervalSince1970: 1_798_081_200)
        reads.accountsListeners.push(.loaded([account("member-1", "Robin", lastLoginAt: noon),
                                              account("member-2", "Sam", lastLoginAt: late),
                                              account("member-3", "Jo")]))
        XCTAssertEqual(rows(m)?.map(\.lastLoginText), ["Last Login: never", "Last Login: 12/23/2026", "Last Login: 12/23/2026"])
    }

    func test_showsBalance_falseOnlyForTheHouseRow() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("manager-1", "Pat"), account("member-1", "Robin")]))
        XCTAssertEqual(rows(m)?.map(\.showsBalance), [true, true], "house not known yet")
        reads.settingsListeners.push(.loaded(BankSettings(houseAccountUid: "manager-1", managerUids: ["manager-1"], pendingRateChangeId: nil,
                                                          latestBenchmarkPercent: nil, latestBenchmarkDate: nil)))
        XCTAssertEqual(rows(m)?.map(\.showsBalance), [false, true], "rows follow the house uid arriving later")
        XCTAssertEqual(rows(m)?.map(\.id), ["manager-1", "member-1"])
    }

    func test_spokenSummary_houseRowOmitsBalance_andEveryRowSaysLastLogin() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("manager-1", "Pat", balance: 5_000_000),
                                              account("member-1", "Robin", balance: 100_000, lastLoginAt: Date(timeIntervalSince1970: 1_798_027_200))]))
        reads.settingsListeners.push(.loaded(BankSettings(houseAccountUid: "manager-1", managerUids: ["manager-1"], pendingRateChangeId: nil,
                                                          latestBenchmarkPercent: nil, latestBenchmarkDate: nil)))
        XCTAssertEqual(rows(m)?.first?.spokenSummary, "Pat, Last Login: never, your account")
        XCTAssertEqual(rows(m)?.last?.spokenSummary, "Robin, balance 1,000 dollars, Last Login: 12/23/2026")
    }

    func test_spokenSummary_houseRowWithHeldMoney_omitsAvailableToo() {
        let (m, reads) = make()
        reads.accountsListeners.push(.loaded([account("manager-1", "Pat", balance: 5_000_000, held: 2_000)]))
        reads.settingsListeners.push(.loaded(BankSettings(houseAccountUid: "manager-1", managerUids: ["manager-1"], pendingRateChangeId: nil,
                                                          latestBenchmarkPercent: nil, latestBenchmarkDate: nil)))
        XCTAssertEqual(rows(m)?.first?.spokenSummary, "Pat, Last Login: never, your account")
    }

    func test_accountsList_andHouseUid_areExposedForTheSheets() {
        let (m, reads) = make()
        XCTAssertNil(m.houseUid)
        reads.settingsListeners.push(.loaded(BankSettings(houseAccountUid: "manager-1", managerUids: ["manager-1"], pendingRateChangeId: nil,
                                                          latestBenchmarkPercent: nil, latestBenchmarkDate: nil)))
        XCTAssertEqual(m.houseUid, "manager-1")
        reads.accountsListeners.push(.loaded([account("member-2", "Sam"), account("member-1", "Robin")]))
        XCTAssertEqual(m.accounts.map(\.id), ["member-1", "member-2"], "same order as the list")
    }

    func test_stop_stopsEveryListener_andLaterPushesAreIgnored() {
        let (m, reads) = make()
        m.stop()
        XCTAssertEqual(reads.accountsListeners.activeCount, 0)
        XCTAssertEqual(reads.pendingRequestsListeners.activeCount, 0)
        XCTAssertEqual(reads.settingsListeners.activeCount, 0)
        reads.accountsListeners.push(.loaded([account("member-1", "Robin")]))
        XCTAssertEqual(m.rows, .loading)
    }

    func test_startTwice_startsOnce() {
        let (m, reads) = make()
        m.start()
        XCTAssertEqual(reads.accountsListeners.startedCount, 1)
    }

    // MARK: the customer's account view

    func test_customerView_readsTheCustomersUid_notTheManagers() async {
        let reads = FakeBankReading()
        let (home, transactions) = CustomerAccount.models(identity: pat, uid: "member-1", reads: reads, calls: FakeBankCalling())
        XCTAssertEqual(home.accountUid, "member-1")
        XCTAssertEqual(transactions.accountUid, "member-1")
        home.start()
        transactions.start()
        await transactions.waitForLoad()
        XCTAssertEqual(reads.accountListeners.arguments, ["member-1"])
        XCTAssertEqual(reads.requestsListeners.arguments, ["member-1/pending"])
        XCTAssertEqual(reads.recentRowsListeners.arguments, ["member-1/5"])
        XCTAssertEqual(reads.rowsPageCalls.map(\.uid), ["member-1"])
        XCTAssertFalse(home.isOwner)
        XCTAssertFalse(home.canCancel, "a manager cannot cancel someone else's request (contract 2.5)")
        XCTAssertFalse(home.canRequestWithdrawal)
        XCTAssertNil(home.makeRequestWithdrawalModel())
    }

    func test_customerView_ofTheManagersOwnAccount_isTheirs() {
        let reads = FakeBankReading()
        let (home, _) = CustomerAccount.models(identity: pat, uid: "manager-1", reads: reads, calls: FakeBankCalling())
        XCTAssertTrue(home.isOwner)
        XCTAssertTrue(home.canCancel, "a manager may cancel their own request")
    }

    func test_reverseIsOfferedOnlyToAManager_andOnlyForAReversibleEntry() {
        func row(_ type: EntryType, reversedBy: String? = nil, reverses: String? = nil) -> LedgerRow {
            LedgerRow(id: "k_0", userId: "member-1", amount: Cents(value: 100), direction: .debit, type: type, rawType: type.rawValue,
                      description: "", timestamp: Date(), businessDate: "2026-11-20", transferId: "k", balanceAfter: nil,
                      requestId: nil, reverses: reverses, reversedBy: reversedBy)
        }
        let reads = FakeBankReading()
        let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
        let asManager = TransactionsModel(identity: pat, accountUid: "member-1", reads: reads)
        let asMember = TransactionsModel(identity: robin, accountUid: "member-1", reads: reads)
        XCTAssertTrue(asManager.canReverse(row(.withdrawal)))
        XCTAssertFalse(asMember.canReverse(row(.withdrawal)), "members never see Reverse")
        XCTAssertFalse(asManager.canReverse(row(.withdrawal, reversedBy: "x_0")))
        XCTAssertFalse(asManager.canReverse(row(.reversal, reverses: "y_0")))
    }
}

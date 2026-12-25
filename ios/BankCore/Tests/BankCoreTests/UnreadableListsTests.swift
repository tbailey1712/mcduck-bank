import XCTest
@testable import BankCore

/// A document of a list that cannot be read is skipped, counted, and said so: the bank's totals are never shown as if
/// the whole list had been read.
@MainActor
final class UnreadableListsTests: XCTestCase {
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func account(_ id: String, _ name: String, _ balance: Int = 10_000) -> Account {
        Account(id: id, displayName: name, email: "\(id)@example.com", balance: Cents(value: balance), held: Cents(value: 0))
    }
    private func request(_ id: String = "req-1") -> WithdrawalRequest {
        WithdrawalRequest(id: id, userId: "member-1", amount: Cents(value: 2_000), description: "Gift", status: .pending,
                          createdAt: t0, reason: nil, transferId: nil, reversedByTransferId: nil)
    }

    func test_words() {
        XCTAssertNil(DisplayText.couldNotBeRead(0, one: "account", many: "accounts"))
        XCTAssertEqual(DisplayText.couldNotBeRead(1, one: "account", many: "accounts"), "1 account could not be read.")
        XCTAssertEqual(DisplayText.couldNotBeRead(2, one: "account", many: "accounts"), "2 accounts could not be read.")
        XCTAssertEqual(DisplayText.couldNotBeRead(1, one: "request", many: "requests"), "1 request could not be read.")
        XCTAssertEqual(DisplayText.couldNotBeRead(2, one: "request", many: "requests"), "2 requests could not be read.")
    }

    // MARK: Customers

    func test_customers_showTheReadableOnes_andSayHowManyCouldNot() {
        let reads = FakeBankReading()
        let m = CustomersModel(identity: pat, reads: reads, timeZone: TimeZone(identifier: "America/Chicago")!)
        m.start()
        XCTAssertNil(m.unreadableAccountsText)
        reads.accountsSkipped = 1
        reads.accountsListeners.push(.loaded([account("member-1", "Robin"), account("member-2", "Sam")]))
        guard case .loaded(let rows) = m.rows else { return XCTFail("\(m.rows)") }
        XCTAssertEqual(rows.map(\.name), ["Robin", "Sam"])
        XCTAssertEqual(m.unreadableAccountsText, "1 account could not be read.")
        reads.accountsSkipped = 2
        reads.accountsListeners.push(.loaded([account("member-1", "Robin"), account("member-2", "Sam")]))
        XCTAssertEqual(m.unreadableAccountsText, "2 accounts could not be read.")
        reads.accountsSkipped = 0
        reads.accountsListeners.push(.loaded([account("member-1", "Robin"), account("member-2", "Sam")]))
        XCTAssertNil(m.unreadableAccountsText, "it goes away with the next good delivery")
    }

    func test_customers_aListOfOnlyUnreadableAccounts_isEmptyWithTheLine() {
        let reads = FakeBankReading()
        let m = CustomersModel(identity: pat, reads: reads)
        m.start()
        reads.accountsSkipped = 3
        reads.accountsListeners.push(.loaded([]))
        XCTAssertEqual(m.rows, .loaded([]))
        XCTAssertEqual(m.unreadableAccountsText, "3 accounts could not be read.")
    }

    // MARK: Bank summary

    private func summary() -> (BankSummaryModel, FakeBankReading) {
        let reads = FakeBankReading()
        let m = BankSummaryModel(identity: pat, reads: reads)
        m.start()
        reads.settingsListeners.push(.loaded(BankSettings(houseAccountUid: "manager-1", managerUids: ["manager-1"], pendingRateChangeId: nil,
                                                          latestBenchmarkPercent: nil, latestBenchmarkDate: nil)))
        return (m, reads)
    }

    func test_summary_heldIsNotShownAsCompleteWhenAnAccountCannotBeRead() {
        let (m, reads) = summary()
        reads.accountsSkipped = 1
        reads.accountsListeners.push(.loaded([account("member-1", "Robin"), account("manager-1", "Pat")]))
        guard case .failed(let e) = m.held else { return XCTFail("\(m.held)") }
        XCTAssertEqual(e, .retryable(code: "incomplete-accounts", message: "Some accounts could not be read."))
    }

    func test_summary_heldRecoversByItselfWithTheNextGoodDelivery() {
        let (m, reads) = summary()
        reads.accountsSkipped = 1
        reads.accountsListeners.push(.loaded([account("member-1", "Robin"), account("manager-1", "Pat")]))
        reads.accountsSkipped = 0
        reads.accountsListeners.push(.loaded([account("member-1", "Robin"), account("member-3", "Jo", 500), account("manager-1", "Pat")]))
        guard case .loaded(let held) = m.held else { return XCTFail("\(m.held)") }
        XCTAssertEqual(held.total, Cents(value: 10_500))
        XCTAssertEqual(held.customers, 2)
    }

    func test_summary_noneSkipped_isAsBefore() {
        let (m, reads) = summary()
        reads.accountsListeners.push(.loaded([account("member-1", "Robin"), account("manager-1", "Pat")]))
        guard case .loaded(let held) = m.held else { return XCTFail("\(m.held)") }
        XCTAssertEqual(held.customers, 1)
    }

    // MARK: Requests

    func test_requests_listShowsTheReadableOnes_andSaysHowManyCouldNotBeRead() {
        let reads = FakeBankReading()
        let m = RequestsModel(identity: pat, reads: reads, calls: FakeBankCalling())
        m.start()
        XCTAssertNil(m.unreadableRequestsText)
        reads.requestsSkipped = 2
        reads.pendingRequestsListeners.push(.loaded([request()]))
        reads.accountsListeners.push(.loaded([account("member-1", "Robin")]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        guard case .loaded(let all) = m.items else { return XCTFail("\(m.items)") }
        XCTAssertEqual(all.map(\.id), ["req-1"])
        XCTAssertEqual(m.unreadableRequestsText, "2 requests could not be read.")
        reads.requestsSkipped = 1
        reads.pendingRequestsListeners.push(.loaded([request()]))
        XCTAssertEqual(m.unreadableRequestsText, "1 request could not be read.")
        reads.requestsSkipped = 0
        reads.pendingRequestsListeners.push(.loaded([request()]))
        XCTAssertNil(m.unreadableRequestsText)
    }

    func test_requests_onlyUnreadableOnes_isNotTheEmptyList() {
        let reads = FakeBankReading()
        let m = RequestsModel(identity: pat, reads: reads, calls: FakeBankCalling())
        m.start()
        reads.requestsSkipped = 1
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.accountsListeners.push(.loaded([]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        XCTAssertEqual(m.items, .loaded([]))
        XCTAssertEqual(m.unreadableRequestsText, "1 request could not be read.", "the view shows this line instead of the 'nothing waiting' text")
    }

    // MARK: the gate carries it

    func test_gate_carriesTheSkippedCount_andDeliversWhenTheServerConfirms() {
        var seen: [Loadable<Listed<Int>>] = []
        let gate = ListenGate<Listed<Int>>(whenAbsent: .loaded(Listed([])), scheduler: ManualGateScheduler()) { seen.append($0) }
        gate.receive(.present(Listed([1], skipped: 1, confirmed: false), fromCache: true))
        gate.receive(.present(Listed([1], skipped: 1, confirmed: true), fromCache: false))   // only the confirmation changed
        gate.receive(.present(Listed([1], skipped: 1, confirmed: true), fromCache: false))   // a plain repeat
        gate.receive(.present(Listed([1], skipped: 2), fromCache: false))
        XCTAssertEqual(seen, [.loaded(Listed([1], skipped: 1, confirmed: false)), .loaded(Listed([1], skipped: 1)), .loaded(Listed([1], skipped: 2))])
    }

    // MARK: skipped requests and rate proposals on the summary and the Requests tab

    func test_summary_waitingSaysHowManyRequestsAndRateProposalsCouldNotBeRead() {
        let (m, reads) = summary()
        XCTAssertNil(m.unreadableWaitingTexts.requests)
        reads.requestsSkipped = 2
        reads.rateChangesSkipped = 1
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        XCTAssertEqual(m.unreadableWaitingTexts.requests, "2 requests could not be read.")
        XCTAssertEqual(m.unreadableWaitingTexts.rateProposals, "1 rate proposal could not be read.")
        reads.requestsSkipped = 0
        reads.rateChangesSkipped = 0
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        XCTAssertNil(m.unreadableWaitingTexts.requests)
        XCTAssertNil(m.unreadableWaitingTexts.rateProposals)
    }

    func test_requests_skippedRateChangesAreSaid() {
        let reads = FakeBankReading()
        let m = RequestsModel(identity: pat, reads: reads, calls: FakeBankCalling())
        m.start()
        reads.rateChangesSkipped = 2
        reads.pendingRequestsListeners.push(.loaded([]))
        reads.accountsListeners.push(.loaded([]))
        reads.pendingRateChangesListeners.push(.loaded([]))
        XCTAssertEqual(m.unreadableRateChangesText, "2 rate proposals could not be read.")
        reads.rateChangesSkipped = 1
        reads.pendingRateChangesListeners.push(.loaded([]))
        XCTAssertEqual(m.unreadableRateChangesText, "1 rate proposal could not be read.")
    }
}

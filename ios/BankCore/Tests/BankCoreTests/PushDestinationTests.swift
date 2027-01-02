import XCTest
@testable import BankCore

@MainActor
final class PushDestinationTests: XCTestCase {
    private let robin = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")

    private func row(_ transferId: String) -> LedgerRow {
        LedgerRow(id: "row-\(transferId)", userId: "member-1", amount: Cents(value: 2_000), direction: .credit, type: .deposit, rawType: "deposit",
                  description: "Allowance", timestamp: Date(timeIntervalSince1970: 1_800_000_000), businessDate: "2027-01-15",
                  transferId: transferId, balanceAfter: Cents(value: 12_000), requestId: nil, reverses: nil, reversedBy: nil)
    }

    private func resolve(_ route: PushRoute, _ identity: Identity, _ reads: FakeBankReading = FakeBankReading()) async -> PushDestination? {
        await PushDestination.resolve(route, identity: identity, reads: reads)
    }

    func test_none_opensNothing() async {
        let none = await resolve(.none, robin)
        XCTAssertNil(none)
    }

    func test_requestsAndRateChanges_openTheManagersRequestsTab() async {
        for route in [PushRoute.requests, .request(id: "r1"), .rateChange(id: "rc1")] {
            let d = await resolve(route, pat)
            XCTAssertEqual(d, .tab(.requests), "\(route)")
        }
    }

    func test_aMembersRequest_opensHome_whereTheirRequestsAre() async {
        let a = await resolve(.request(id: "r1"), robin)
        let b = await resolve(.requests, robin)
        XCTAssertEqual(a, .tab(.home))
        XCTAssertEqual(b, .tab(.home))
    }

    func test_bankRate_memberProfile_managerSettings() async {
        let m = await resolve(.bankRate, robin)
        let p = await resolve(.bankRate, pat)
        XCTAssertEqual(m, .tab(.profile))
        XCTAssertEqual(p, .tab(.settings))
    }

    func test_jobProblem_opensSettings() async {
        let p = await resolve(.jobProblem, pat)
        XCTAssertEqual(p, .tab(.settings))
    }

    func test_customer_opensThatCustomer() async {
        let p = await resolve(.customer(uid: "member-2"), pat)
        XCTAssertEqual(p, .customer(uid: "member-2"))
    }

    func test_entry_looksTheRowUpByTransferIdForOwnUid() async {
        let reads = FakeBankReading()
        reads.rowsResult = .success([row("t1")])
        let d = await resolve(.entry(transferId: "t1"), robin, reads)
        XCTAssertEqual(d, .entry(row("t1")))
        XCTAssertEqual(reads.rowsCalls.count, 1)
        XCTAssertEqual(reads.rowsCalls.first?.uid, "member-1")
        XCTAssertEqual(reads.rowsCalls.first?.transferId, "t1")
    }

    func test_entry_notFound_opensTheList_notAnError() async {
        let reads = FakeBankReading()
        reads.rowsResult = .success([])
        let m = await resolve(.entry(transferId: "gone"), robin, reads)
        let p = await resolve(.entry(transferId: "gone"), pat, reads)
        XCTAssertEqual(m, .tab(.transactions))
        XCTAssertEqual(p, .tab(.customers), "a manager has no Transactions tab; their own account's entries are under Customers")
    }

    func test_entryOnTheManagersOwnAccount_isShownUnderCustomers() async {
        let reads = FakeBankReading()
        reads.rowsResult = .success([row("t1")])
        let d = await resolve(.entry(transferId: "t1"), pat, reads)
        XCTAssertEqual(d, .entry(row("t1")))
        XCTAssertEqual(reads.rowsCalls.first?.uid, "manager-1")
        XCTAssertEqual(PushDestination.entrySection(for: pat.role), .customers)
        XCTAssertEqual(PushDestination.entrySection(for: robin.role), .transactions, "members are unchanged")
        XCTAssertTrue(AppSection.sections(for: .manager).contains(.customers))
    }

    func test_entry_offline_forAManager_fallsBackToCustomers() async {
        let reads = FakeBankReading()
        reads.rowsResult = .failure(BankError.offline)
        let d = await resolve(.entry(transferId: "t1"), pat, reads)
        XCTAssertEqual(d, .entryUnavailable(fallback: .customers, error: .offline))
    }

    func test_entry_offline_isNeverNotFound() async {
        let reads = FakeBankReading()
        reads.rowsResult = .failure(BankError.offline)
        let d = await resolve(.entry(transferId: "t1"), robin, reads)
        XCTAssertEqual(d, .entryUnavailable(fallback: .transactions, error: .offline))
    }

    func test_entry_unknownFailure_showsOurWordsNotTheSDKs() async {
        struct SDKError: Error, LocalizedError { var errorDescription: String? { "FIRFirestoreErrorDomain 14 secret detail" } }
        let reads = FakeBankReading()
        reads.rowsResult = .failure(SDKError())
        let d = await resolve(.entry(transferId: "t1"), robin, reads)
        guard case .entryUnavailable(_, let error)? = d else { return XCTFail("\(String(describing: d))") }
        XCTAssertFalse(error.message.contains("FIR"))
        XCTAssertEqual(error.message, "Something went wrong. Try again.")
    }

    func test_everyTabReturned_existsForTheRole() async {
        let routes: [PushRoute] = [.requests, .request(id: "a"), .rateChange(id: "a"), .bankRate, .jobProblem]
        for identity in [robin, pat] {
            for route in routes {
                if case .tab(let t)? = await resolve(route, identity) {
                    XCTAssertTrue(AppSection.sections(for: identity.role).contains(t), "\(route) for \(identity.role): \(t)")
                }
            }
        }
    }

    func test_customer_forAMember_opensNothing() async {
        let d = await resolve(.customer(uid: "member-2"), robin)
        XCTAssertNil(d)
    }

    func test_appUpdate_opensTestFlight_withoutReadingTheBank() async {
        let reads = FakeBankReading()
        let withId = await resolve(.appUpdate(appStoreId: "123456"), robin, reads)
        XCTAssertEqual(withId, .testFlight(URL(string: "itms-beta://beta.itunes.apple.com/v1/app/123456")!))
        let without = await resolve(.appUpdate(appStoreId: nil), pat, reads)
        XCTAssertEqual(without, .testFlight(URL(string: "itms-beta://")!))
    }
}

import XCTest
@testable import BankCore

/// One case per `data.type` of contract 5.2, for the recipient the server sends it to, plus the cases the server
/// never produces (a member given a manager-only type, an unknown type, a missing id).
final class PushRouteTests: XCTestCase {
    private func route(_ data: [String: String], _ role: Role) -> PushRoute { PushRoute.from(data: data, role: role) }

    func test_withdrawalRequest_manager_opensThatRequest() {
        XCTAssertEqual(route(["type": "withdrawal_request", "request_id": "r1"], .manager), .request(id: "r1"))
    }
    func test_withdrawalRequest_member_goesNowhere() {
        XCTAssertEqual(route(["type": "withdrawal_request", "request_id": "r1"], .member), .none)
    }
    func test_withdrawalRequest_withoutAnId_opensTheQueue() {
        XCTAssertEqual(route(["type": "withdrawal_request"], .manager), .requests)
        XCTAssertEqual(route(["type": "withdrawal_request", "request_id": ""], .manager), .requests)
    }
    func test_withdrawalApproved_opensThatRequest() {
        XCTAssertEqual(route(["type": "withdrawal_approved", "request_id": "r2"], .member), .request(id: "r2"))
        XCTAssertEqual(route(["type": "withdrawal_approved", "request_id": "r2"], .manager), .request(id: "r2"))
    }
    func test_withdrawalRejected_opensThatRequest() {
        XCTAssertEqual(route(["type": "withdrawal_rejected", "request_id": "r3"], .member), .request(id: "r3"))
    }
    func test_withdrawalDecided_withoutAnId_opensTheList() {
        XCTAssertEqual(route(["type": "withdrawal_approved"], .member), .requests)
        XCTAssertEqual(route(["type": "withdrawal_rejected"], .manager), .requests)
    }
    func test_transactionPosted_opensTheEntry() {
        XCTAssertEqual(route(["type": "transaction_posted", "transfer_id": "t1"], .member), .entry(transferId: "t1"))
        XCTAssertEqual(route(["type": "transaction_posted", "transfer_id": "interest_member-1_202611"], .member),
                       .entry(transferId: "interest_member-1_202611"))
        XCTAssertEqual(route(["type": "transaction_posted", "transfer_id": "t1"], .manager), .entry(transferId: "t1"))
    }
    func test_transactionReversed_opensTheReversalEntry() {
        XCTAssertEqual(route(["type": "transaction_reversed", "transfer_id": "t9"], .member), .entry(transferId: "t9"))
    }
    func test_entryWithoutATransferId_goesNowhere() {
        XCTAssertEqual(route(["type": "transaction_posted"], .member), .none)
        XCTAssertEqual(route(["type": "transaction_reversed", "transfer_id": ""], .member), .none)
    }
    func test_accountNegative_manager_opensThatCustomer() {
        XCTAssertEqual(route(["type": "account_negative", "transfer_id": "t9", "uid": "member-2"], .manager), .customer(uid: "member-2"))
    }
    func test_accountNegative_member_goesNowhere() {
        XCTAssertEqual(route(["type": "account_negative", "transfer_id": "t9", "uid": "member-2"], .member), .none)
    }
    func test_accountNegative_withoutAUid_goesNowhere() {
        XCTAssertEqual(route(["type": "account_negative", "transfer_id": "t9"], .manager), .none)
    }
    func test_rateChangeProposed_manager_opensThatRateChange() {
        XCTAssertEqual(route(["type": "rate_change_proposed", "rate_change_id": "rc1"], .manager), .rateChange(id: "rc1"))
    }
    func test_rateChangeProposed_member_goesNowhere() {
        XCTAssertEqual(route(["type": "rate_change_proposed", "rate_change_id": "rc1"], .member), .none)
    }
    func test_rateChangeProposed_withoutAnId_opensTheQueue() {
        XCTAssertEqual(route(["type": "rate_change_proposed"], .manager), .requests)
    }
    func test_rateChanged_everyone_opensTheBankRate() {
        XCTAssertEqual(route(["type": "rate_changed"], .member), .bankRate)
        XCTAssertEqual(route(["type": "rate_changed"], .manager), .bankRate)
    }
    func test_jobProblems_manager_openJobProblem() {
        for type in ["rate_check_failed", "interest_failed", "reconcile_mismatch", "reconcile_failed"] {
            XCTAssertEqual(route(["type": type], .manager), .jobProblem, type)
        }
    }
    func test_jobProblems_member_goNowhere() {
        for type in ["rate_check_failed", "interest_failed", "reconcile_mismatch", "reconcile_failed"] {
            XCTAssertEqual(route(["type": type], .member), .none, type)
        }
    }
    func test_unknownTypeAndMissingType_goNowhere() {
        XCTAssertEqual(route(["type": "something_new", "request_id": "r1"], .manager), .none)
        XCTAssertEqual(route([:], .manager), .none)
        XCTAssertEqual(route(["request_id": "r1"], .member), .none)
    }
    func test_everyTypeOfTheContractIsCovered() {
        // The twelve types of contract 5.2. A manager gets a route for each of them.
        let types = ["withdrawal_request", "withdrawal_approved", "withdrawal_rejected", "transaction_posted", "transaction_reversed",
                     "account_negative", "rate_change_proposed", "rate_check_failed", "rate_changed", "interest_failed",
                     "reconcile_mismatch", "reconcile_failed"]
        XCTAssertEqual(types.count, 12)
        let data = ["request_id": "x", "transfer_id": "x", "uid": "x", "rate_change_id": "x"]
        for type in types {
            XCTAssertNotEqual(route(data.merging(["type": type]) { $1 }, .manager), .none, type)
        }
    }

    func test_requestReopenedAndCancelled_routeToTheRequestsScreenOfTheRole() async {
        for type in ["request_reopened", "request_cancelled"] {
            XCTAssertEqual(route(["type": type, "request_id": "r1"], .member), .request(id: "r1"), type)
            XCTAssertEqual(route(["type": type, "request_id": "r1"], .manager), .request(id: "r1"), type)
            XCTAssertEqual(route(["type": type], .member), .requests, type)
            let member = Identity(uid: "member-1", bankId: "bank-1", role: .member, displayName: "Robin", email: "robin@example.com")
            let manager = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")
            let m = await PushDestination.resolve(route(["type": type, "request_id": "r1"], .member), identity: member, reads: FakeBankReading())
            let p = await PushDestination.resolve(route(["type": type, "request_id": "r1"], .manager), identity: manager, reads: FakeBankReading())
            XCTAssertEqual(m, .tab(.home), type)
            XCTAssertEqual(p, .tab(.requests), type)
        }
    }

    // MARK: app update (the id in the data is not trusted: ASCII digits only, at most 20)

    func test_appUpdate_withAnId_isForMembersAndManagers() {
        XCTAssertEqual(route(["type": "app_update", "app_store_id": "123456"], .member), .appUpdate(appStoreId: "123456"))
        XCTAssertEqual(route(["type": "app_update", "app_store_id": "123456"], .manager), .appUpdate(appStoreId: "123456"))
    }
    func test_appUpdate_withoutAUsableId_hasNoId() {
        let bad = ["", "12a", "1/../x", "12 34", "١٢٣", String(repeating: "1", count: 21)]
        for id in bad {
            XCTAssertEqual(route(["type": "app_update", "app_store_id": id], .member), .appUpdate(appStoreId: nil), "\(id)")
        }
        XCTAssertEqual(route(["type": "app_update"], .manager), .appUpdate(appStoreId: nil))
        XCTAssertEqual(route(["type": "app_update", "app_store_id": String(repeating: "9", count: 20)], .member),
                       .appUpdate(appStoreId: String(repeating: "9", count: 20)))
    }
}

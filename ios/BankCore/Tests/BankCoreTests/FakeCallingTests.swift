import XCTest
@testable import BankCore

final class FakeCallingTests: XCTestCase {
    func test_pendingCallsOverlapAndResolveIndependently() async throws {
        let f = FakeBankCalling()
        let first = f.enqueuePending(.approveWithdrawalRequest)
        let second = f.enqueuePending(.approveWithdrawalRequest)
        async let a = f.approveWithdrawalRequest(key: OperationKey(value: "k-1"), requestId: "r1")
        await first.waitUntilEntered()
        async let b = f.approveWithdrawalRequest(key: OperationKey(value: "k-2"), requestId: "r2")
        await second.waitUntilEntered()
        XCTAssertEqual(f.calls.count, 2)
        second.fail(BankError.refused("no"))
        first.succeed("t-1")
        let r1 = try await a
        XCTAssertEqual(r1, "t-1")
        do { _ = try await b; XCTFail("expected throw") } catch {
            XCTAssertEqual(error as? BankError, .refused("no"))
        }
    }
}

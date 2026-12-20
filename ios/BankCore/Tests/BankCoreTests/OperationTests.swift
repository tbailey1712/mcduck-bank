import XCTest
@testable import BankCore
import class BankCore.Operation

final class OperationTests: XCTestCase {
    private let busy = BankError.retryable(code: "aborted", message: "busy")

    private func op(_ calling: FakeBankCalling) -> Operation<String> {
        Operation(delay: { _ in }) { key in
            try await calling.createWithdrawalRequest(key: key, amount: Cents(value: 500), description: "Game")
        }
    }
    func test_keyFormat() {
        let v = OperationKey.new().value
        XCTAssertNotNil(v.range(of: "^[a-z0-9-]{36}$", options: .regularExpression))
        XCTAssertNotEqual(OperationKey.new(), OperationKey.new())
    }

    func test_retryReusesKey() async throws {
        let f = FakeBankCalling()
        f.enqueueError(.createWithdrawalRequest, busy)
        f.enqueueError(.createWithdrawalRequest, busy)
        f.enqueue(.createWithdrawalRequest, "req-1")
        let result = try await op(f).send()
        XCTAssertEqual(result, "req-1")
        XCTAssertEqual(f.calls.count, 3)
        XCTAssertEqual(Set(f.calls.compactMap { $0.key }).count, 1)
    }

    func test_givesUpAfterThreeAttempts() async {
        let f = FakeBankCalling()
        for _ in 0..<5 { f.enqueueError(.createWithdrawalRequest, busy) }
        do { _ = try await op(f).send(); XCTFail("expected throw") } catch {
            XCTAssertEqual(error as? BankError, busy)
        }
        XCTAssertEqual(f.calls.count, 3)
    }

    func test_refusedIsNotRetried() async {
        let f = FakeBankCalling()
        f.enqueueError(.createWithdrawalRequest, BankError.refused("Not enough available balance."))
        do { _ = try await op(f).send(); XCTFail("expected throw") } catch {
            XCTAssertEqual(error as? BankError, .refused("Not enough available balance."))
        }
        XCTAssertEqual(f.calls.count, 1)
    }

    func test_secondSendAfterFailureReusesKey() async throws {
        let f = FakeBankCalling()
        f.enqueueError(.createWithdrawalRequest, BankError.refused("no"))
        f.enqueue(.createWithdrawalRequest, "req-2")
        let o = op(f)
        _ = try? await o.send()
        let r = try await o.send()
        XCTAssertEqual(r, "req-2")
        XCTAssertEqual(f.calls.count, 2)
        XCTAssertEqual(Set(f.calls.compactMap { $0.key }).count, 1)
    }

    func test_concurrentSendsShareOneCall() async throws {
        let counter = Counter()
        let o = Operation<Int>(delay: { _ in }) { _ in
            await counter.bump()
            try await Task.sleep(nanoseconds: 50_000_000)
            return 7
        }
        async let a = o.send()
        async let b = o.send()
        let (x, y) = try await (a, b)
        XCTAssertEqual([x, y], [7, 7])
        let n = await counter.n
        XCTAssertEqual(n, 1)
    }

    func test_defaultDelaysAreHalfAndOneAndAHalfSecond() {
        XCTAssertEqual(Operation<Int>.defaultDelays, [0.5, 1.5])
    }
}

private actor Counter {
    var n = 0
    func bump() { n += 1 }
}

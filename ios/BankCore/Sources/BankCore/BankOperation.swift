import Foundation

public struct OperationKey: Hashable, Sendable {
    public let value: String
    public init(value: String) { self.value = value }
    public static func new() -> OperationKey { OperationKey(value: UUID().uuidString.lowercased()) }
}

/// One user action. Holds its key for life, so every retry and every later `send()` reuses it.
/// Concurrent `send()` calls share one in-flight attempt. Cancelling the caller does not cancel the call
/// (right for money moves), and adapters must throw only `BankError`.
public final class BankOperation<Output>: @unchecked Sendable {
    public static var defaultDelays: [TimeInterval] { [0.5, 1.5] }

    public let key: OperationKey
    private let run: (OperationKey) async throws -> Output
    private let delay: (TimeInterval) async -> Void
    private let delays: [TimeInterval]
    private let lock = NSLock()
    private var inFlight: Task<Output, Error>?

    public init(delays: [TimeInterval] = BankOperation.defaultDelays,
                delay: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                _ run: @escaping (OperationKey) async throws -> Output) {
        self.key = .new()
        self.delays = delays
        self.delay = delay
        self.run = run
    }

    public func send() async throws -> Output {
        let task: Task<Output, Error> = lock.withLock {
            if let t = inFlight { return t }
            let t = Task { [self] in
                defer { lock.withLock { inFlight = nil } }
                var attempt = 0
                while true {
                    do { return try await run(key) }
                    catch let e as BankError where e.isRetryable && attempt < delays.count {
                        await delay(delays[attempt])
                        attempt += 1
                    }
                }
            }
            inFlight = t
            return t
        }
        return try await task.value
    }
}

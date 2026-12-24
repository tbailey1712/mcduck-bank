import Foundation

/// A timer that can be cancelled. The app's one is `DispatchGateScheduler`; tests use a manual clock.
public protocol GateTimer: Sendable { func cancel() }

/// Runs `work` once after `seconds`, unless the returned timer is cancelled first.
public protocol GateScheduling: Sendable {
    func schedule(after seconds: TimeInterval, _ work: @escaping @Sendable () -> Void) -> GateTimer
}

/// Real time, on the main queue (where every listener callback is delivered).
public struct DispatchGateScheduler: GateScheduling {
    public init() {}
    private final class Timer: GateTimer, @unchecked Sendable {
        let item: DispatchWorkItem
        init(_ item: DispatchWorkItem) { self.item = item }
        func cancel() { item.cancel() }
    }
    public func schedule(after seconds: TimeInterval, _ work: @escaping @Sendable () -> Void) -> GateTimer {
        let item = DispatchWorkItem(block: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        return Timer(item)
    }
}

/// What one listener delivery says, with no Firebase types.
public enum ListenFact<Value> {
    /// The query has documents (or the document exists), already decoded. `fromCache` does not matter for what is shown.
    case present(Value, fromCache: Bool)
    /// The query is empty (or the document does not exist).
    case absent(fromCache: Bool)
    /// The listener failed (or the document could not be read).
    case failure(BankError)
}

/// Decides what a listener shows, given the facts its snapshots deliver. One gate per listener registration.
///
/// The problem: with no connection and nothing cached a listener delivers an empty snapshot marked "from cache", which
/// must not read as "loaded, empty". But with the persistent cache a list that really is empty also first arrives from
/// the cache, and the server's confirmation comes later (the listener must be added with `includeMetadataChanges`).
///
/// Rules:
/// - Anything present is shown at once, from the cache or not, and is never replaced by an offline error.
/// - Empty from the server: shown as `whenAbsent` (`.loaded([])` for a list, a "missing" failure for a required document).
/// - Empty from the cache, with nothing shown yet: not known yet. Nothing is delivered (the screen stays loading) and a
///   timer of `grace` seconds starts. If no later fact arrives in time, `.failed(.offline)` is delivered. A later server
///   fact replaces it, with no action by the person.
/// - Empty from the cache after something was shown (rows, an empty list, an error): ignored. It tells nothing new.
/// - A repeat of what was last delivered (a metadata-only change) is not delivered again.
/// - After `stop()` nothing is delivered, whether a fact or a timer arrives. A restart is a new gate.
///
/// Thread safety: state is locked; `emit` is called after the lock is released. All callers use the main thread.
public final class ListenGate<Value: Equatable>: @unchecked Sendable {
    public static var defaultGrace: TimeInterval { 3 }

    private let lock = NSLock()
    private let grace: TimeInterval
    private let scheduler: GateScheduling
    private let whenAbsent: Loadable<Value>
    private let emit: (Loadable<Value>) -> Void
    private var last: Loadable<Value>?
    private var timer: GateTimer?
    private var timerGeneration = 0
    private var stopped = false

    public init(whenAbsent: Loadable<Value>, grace: TimeInterval = ListenGate.defaultGrace, scheduler: GateScheduling,
                emit: @escaping (Loadable<Value>) -> Void) {
        self.whenAbsent = whenAbsent
        self.grace = grace
        self.scheduler = scheduler
        self.emit = emit
    }

    public func receive(_ fact: ListenFact<Value>) {
        var out: Loadable<Value>?
        lock.lock()
        if !stopped {
            switch fact {
            case .present(let v, _): out = settle(.loaded(v))
            case .failure(let e): out = settle(.failed(e))
            case .absent(let fromCache):
                if !fromCache {
                    out = settle(whenAbsent)
                } else if last == nil, timer == nil {
                    startTimer()
                }
            }
        }
        lock.unlock()
        if let out { emit(out) }
    }

    /// Nothing is delivered after this, and a pending timer is cancelled.
    public func stop() {
        lock.lock()
        stopped = true
        cancelTimer()
        lock.unlock()
    }

    // MARK: private (lock held)

    /// Cancels the wait and returns the value to deliver, or nil when it is what was delivered last.
    private func settle(_ value: Loadable<Value>) -> Loadable<Value>? {
        cancelTimer()
        if let last, last == value { return nil }
        last = value
        return value
    }

    private func cancelTimer() {
        timerGeneration += 1
        timer?.cancel()
        timer = nil
    }

    private func startTimer() {
        timerGeneration += 1
        let mine = timerGeneration
        timer = scheduler.schedule(after: grace) { [weak self] in self?.graceEnded(mine) }
    }

    private func graceEnded(_ generation: Int) {
        var out: Loadable<Value>?
        lock.lock()
        if !stopped, generation == timerGeneration, timer != nil {
            timer = nil
            out = settle(.failed(.offline))
        }
        lock.unlock()
        if let out { emit(out) }
    }
}

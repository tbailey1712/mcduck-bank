import Foundation
import FirebaseFirestore
import BankCore

/// The only place that asks for the Firestore instance, because the instance does not live as long as the app: clearing its
/// saved data means terminating it, and starting anything on a terminated instance raises an exception.
///
/// Everybody else holds a `Lease`. A lease belongs to one instance; after a clear, whatever is asked of an old lease (a window
/// in the background, a slow task) is answered "offline" and never reaches a dead instance or the next person's one.
final class FirestoreStore: SavedDataClearing, @unchecked Sendable {
    static let shared = FirestoreStore()

    /// Recursive only for safety: Firestore delivers its callbacks later, on the main queue, never inside the call.
    private let lock = NSRecursiveLock()
    private var makeSettings: (() -> FirestoreSettings)?
    private var current: Firestore?
    private var closed = false
    private var waiting: [UUID: () -> Void] = [:]

    /// The settings of every instance opened from now on (the emulator's host and cache). Without them, the SDK's defaults.
    func setSettings(_ make: @escaping () -> FirestoreSettings) { lock.withLock { makeSettings = make } }

    /// Opens the instance if there is none. Nothing connects, and no saved data is read, until something is asked of it.
    func open() { lock.withLock { if current == nil { current = newInstance() } } }

    struct Lease {
        fileprivate let store: FirestoreStore
        /// For building queries. Start them only through `start` or `once`.
        let firestore: Firestore

        /// Runs `work` while the instance is certainly alive; nil when it is not.
        func start<T>(_ work: () -> T) -> T? { store.whileOpen(firestore, work) }

        /// A one-shot request. The SDK never answers one that is open when its instance is terminated; this fails it instead.
        func once<T>(_ begin: (@escaping @Sendable (T?, Error?) -> Void) -> Void) async throws -> T {
            try await withCheckedThrowingContinuation { cont in
                let answer = Answer<T>(cont)
                let id = UUID()
                let started: Void? = start {
                    store.waiting[id] = { answer.give(.failure(FirestoreStore.closedError)) }
                    begin { [store] value, error in
                        store.lock.withLock { store.waiting[id] = nil }
                        if let value { answer.give(.success(value)) } else { answer.give(.failure(error ?? FirestoreStore.closedError)) }
                    }
                }
                if started == nil { answer.give(.failure(FirestoreStore.closedError)) }
            }
        }

        /// A write or delete: answered when the server has it.
        func write(_ begin: (@escaping @Sendable (Error?) -> Void) -> Void) async throws {
            let _: Bool = try await once { done in begin { error in done(error == nil ? true : nil, error) } }
        }
    }

    func lease() -> Lease {
        lock.withLock {
            let db = current ?? newInstance()
            current = db
            return Lease(store: self, firestore: db)
        }
    }

    /// Deletes what is saved on this device (never anything on the server) and opens a fresh instance with the same settings.
    /// Also after a failure the new instance is usable; `SavedDataKeeper` decides who may use it.
    func clearSavedData() async throws {
        open()
        let (old, interrupted): (Firestore?, [() -> Void]) = lock.withLock {
            guard !closed else { return (nil, []) }
            closed = true
            defer { waiting = [:] }
            return (current, Array(waiting.values))
        }
        guard let old else { throw Self.closedError }
        interrupted.forEach { $0() }
        defer { lock.withLock { current = newInstance(); closed = false } }
        try await old.terminate()
        try await old.clearPersistence()
    }

    /// What Firestore itself says without a connection.
    static let closedError = NSError(domain: FirestoreErrorDomain, code: FirestoreErrorCode.unavailable.rawValue)

    private func whileOpen<T>(_ db: Firestore, _ work: () -> T) -> T? {
        lock.withLock { !closed && current === db ? work() : nil }
    }

    /// Lock held. The SDK forgets a terminated instance, so this is a new one after a clear.
    private func newInstance() -> Firestore {
        let db = Firestore.firestore()
        if let makeSettings { db.settings = makeSettings() }
        return db
    }

    private final class Answer<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<T, Error>?
        init(_ c: CheckedContinuation<T, Error>) { cont = c }
        func give(_ result: Result<T, Error>) {
            let c = lock.withLock { () -> CheckedContinuation<T, Error>? in
                defer { cont = nil }
                return cont
            }
            c?.resume(with: result)
        }
    }
}

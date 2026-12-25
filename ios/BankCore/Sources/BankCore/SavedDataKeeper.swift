import Foundation

/// The app's saved copy of the bank's data on this device (Firestore's offline cache). Nothing on the server is touched.
public protocol SavedDataClearing: Sendable {
    /// Closes the store, deletes what it saved, and opens a fresh one. Throws when the data could not be deleted.
    func clearSavedData() async throws
}

/// Whose data the saved copy may hold.
public enum SavedDataOwner: Equatable, Sendable {
    /// Never recorded: a new installation, or one updated from a version that did not keep track.
    case unknown
    /// Cleared, and nobody has signed in since.
    case nobody
    /// Somebody's data from before the app kept track, with nobody signed in: nobody may read it, so it is clean for no one.
    case somebody
    case person(uid: String)
}

public protocol SavedDataOwnerStore: Sendable {
    func load() -> SavedDataOwner
    func save(_ owner: SavedDataOwner)
}

/// One string in `UserDefaults`: the uid, empty for nobody, or a mark that is no uid for somebody unknown.
public final class UserDefaultsSavedDataOwnerStore: SavedDataOwnerStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let key: String
    private static let somebody = "?somebody"

    public init(defaults: UserDefaults = .standard, key: String = "com.mcducklabs.mcduckbank.savedDataOwner") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> SavedDataOwner {
        guard let text = defaults.string(forKey: key) else { return .unknown }
        if text == Self.somebody { return .somebody }
        return text.isEmpty ? .nobody : .person(uid: text)
    }

    public func save(_ owner: SavedDataOwner) {
        switch owner {
        case .unknown: defaults.removeObject(forKey: key)
        case .nobody: defaults.set("", forKey: key)
        case .somebody: defaults.set(Self.somebody, forKey: key)
        case .person(let uid): defaults.set(uid, forKey: key)
        }
    }
}

/// Decides when the saved copy of the bank's data is deleted, so a shared device never shows one person's data to another.
///
/// There is no "clear is pending" flag. The owner is recorded before a person's first read and becomes `.nobody` only when a
/// clear has succeeded. So a clear that failed, or that never ran because the app was killed, is still visible afterwards: the
/// owner is a person who is not signed in.
@MainActor
public final class SavedDataKeeper {
    private let data: SavedDataClearing
    private let owners: SavedDataOwnerStore
    private let limit: Duration
    private let failures: FailureReporter
    /// The one clear that is running. Everybody who needs a clear meanwhile waits for this one.
    private var clearing: Task<Bool, Never>?

    /// `limit` bounds how long a caller waits. A clear that takes longer goes on, and nobody can start reading until it ends.
    public init(data: SavedDataClearing, owners: SavedDataOwnerStore, limit: Duration = .seconds(10), reporter: ErrorReporting = NoOpReporter()) {
        self.data = data
        self.owners = owners
        self.limit = limit
        failures = FailureReporter(screen: "savedData", reporter: reporter)
    }

    /// With nobody signed in: true when there may be something to clear.
    public var mayHoldLeftovers: Bool { clearing != nil || owners.load() != .nobody }

    /// Nobody is signed in, so data with no recorded owner can no longer be taken for the next person's own. Recorded before the
    /// clear, so a failure, a second try or a relaunch does not forget it.
    public func nobodyIsSignedIn() {
        if owners.load() == .unknown { owners.save(.somebody) }
    }

    /// Deletes the saved copy. False when that failed or is taking too long.
    @discardableResult
    public func clear() async -> Bool {
        nobodyIsSignedIn()   // whoever's it is, it is on its way out
        let job = clearing ?? Task { @MainActor in
            var done = false
            do {
                try await data.clearSavedData()
                owners.save(.nobody)
                done = true
            } catch {
                failures.failed(FixedFault("saved-data-not-cleared"), action: "clear")
            }
            clearing = nil
            return done
        }
        clearing = job
        return await answer(of: job)
    }

    /// Before `uid` reads anything: true when the saved copy is theirs or empty. Somebody else's copy is cleared first; the
    /// person's own copy never is. An unknown owner at a launch is the person who was already signed in; at a fresh sign-in it
    /// could be anybody. A sign-in that is no longer current by the end is not recorded as the owner (and gets false).
    public func prepare(for uid: String, freshSignIn: Bool, isCurrent: () -> Bool = { true }) async -> Bool {
        if let clearing { _ = await answer(of: clearing) }
        guard clearing == nil, isCurrent() else { return false }
        let clean: Bool
        switch owners.load() {
        case .nobody: clean = true
        case .person(let owner): clean = owner == uid
        case .unknown: clean = !freshSignIn
        case .somebody: clean = false
        }
        if !clean {
            guard await clear(), isCurrent() else { return false }
        }
        owners.save(.person(uid: uid))
        return true
    }

    /// The job's answer, or false when the limit comes first. The job itself is never cancelled.
    private func answer(of job: Task<Bool, Never>) async -> Bool {
        let limit = self.limit
        return await withCheckedContinuation { cont in
            let once = FirstAnswer(cont)
            let timer = Task {
                try? await Task.sleep(for: limit)
                once.give(false)
            }
            Task {
                once.give(await job.value)
                timer.cancel()
            }
        }
    }
}

private final class FirstAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Bool, Never>?
    init(_ c: CheckedContinuation<Bool, Never>) { cont = c }
    func give(_ value: Bool) {
        let c = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            defer { cont = nil }
            return cont
        }
        c?.resume(returning: value)
    }
}

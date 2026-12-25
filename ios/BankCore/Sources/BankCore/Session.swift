import Foundation
import Observation

/// Who is signed in, once the token carries a bank id and a known role.
/// Only `Session` creates one; the initializer is internal to the package.
public struct Identity: Equatable, Sendable {
    public let uid: String
    public let bankId: String
    public let role: Role
    public let displayName: String
    public let email: String

    init(uid: String, bankId: String, role: Role, displayName: String, email: String) {
        self.uid = uid
        self.bankId = bankId
        self.role = role
        self.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? email : displayName
        self.email = email
    }
}

#if DEBUG
extension Identity {
    /// For SwiftUI previews and test doubles only: a real identity comes from `Session`.
    public static func preview(uid: String, bankId: String = "bank-1", role: Role, displayName: String, email: String) -> Identity {
        Identity(uid: uid, bankId: bankId, role: role, displayName: displayName, email: email)
    }
}
#endif

/// Thrown by an `AuthClient` when the person closes the Google sheet without choosing an account.
public struct SignInCancelled: Error, Equatable, Sendable { public init() {} }

public protocol AuthClient: Sendable {
    var currentUid: String? { get }
    func signInWithGoogle() async throws
    /// Forces a token refresh and returns the claims and profile it now carries.
    func refreshClaims() async throws -> (bankId: String?, role: String?, displayName: String, email: String)
    func signOut() throws
}

@MainActor
@Observable
public final class Session {
    public enum State: Equatable {
        case signedOut, working, registrationClosed, failed(BankError), signedIn(Identity)
    }

    public private(set) var state: State = .signedOut {
        didSet { if case .signedIn = state {} else if isUnverified { isUnverified = false } }
    }
    /// Signed in from the identity saved on this device because the bank could not be reached at launch. The data shown is only
    /// what is cached here; the next time the app is active the check-in runs again and this turns false. False in every other state.
    public private(set) var isUnverified = false {
        didSet { if !isUnverified { verifyTask?.cancel() } }   // verified by any route, or gone: the automatic tries end
    }
    /// Raised each time the saved data's store is closed with nobody signed in (every completed sign-out). A window's signed-in
    /// screen must be made again when it changes, even for the same person: listeners from before it are dead.
    public private(set) var signInGeneration = 0

    @ObservationIgnored private let auth: AuthClient
    @ObservationIgnored private let calls: BankCalling
    @ObservationIgnored private let cleanupLimit: Duration
    @ObservationIgnored private let failures: FailureReporter
    /// Bumped by every sign-in and every sign-out. An operation that finds it changed after an `await` is stale and drops its result.
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var signingOut = false
    /// Set when `auth.signOut()` failed: `start()` retries it before anything else.
    @ObservationIgnored private var signOutPending = false
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let identityStore: IdentityStore
    @ObservationIgnored private let savedData: SavedDataKeeper?
    @ObservationIgnored private let clearNotices: @MainActor () -> Void
    @ObservationIgnored private var verifying = false
    /// The last foreground check-in ("Last Login") sent for the signed-in user; in memory only, so a cold launch checks in again.
    @ObservationIgnored private var lastCheckIn: (uid: String, at: Date)?
    /// At most one foreground check-in per user per hour.
    static let checkInInterval: TimeInterval = 3_600
    /// The limit, in seconds, of the check-in at launch only. A fresh sign-in, money calls and the hourly check keep the usual limit.
    public static let launchCheckInTimeout: TimeInterval = 10
    /// Waits between the tries that follow a launch opened on the saved identity; the last wait repeats until verified or signed out.
    static let verifyBackoff: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32), .seconds(60)]
    @ObservationIgnored private let pause: @Sendable (Duration) async -> Void
    @ObservationIgnored private let launchPause: @Sendable (Duration) async -> Void
    @ObservationIgnored private var verifyTask: Task<Void, Never>?

    /// `savedData` clears the saved copy of the bank's data; `clearNotices` removes delivered notifications and resets the badge.
    public init(auth: AuthClient, calls: BankCalling, cleanupLimit: Duration = .seconds(5), reporter: ErrorReporting = NoOpReporter(),
                now: @escaping @Sendable () -> Date = { Date() }, identityStore: IdentityStore = NoIdentityStore(),
                savedData: SavedDataKeeper? = nil, clearNotices: @escaping @MainActor () -> Void = {},
                pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
                launchPause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.pause = pause
        self.launchPause = launchPause
        self.identityStore = identityStore
        self.savedData = savedData
        self.clearNotices = clearNotices
        self.now = now
        self.failures = FailureReporter(screen: "session", reporter: reporter)
        self.auth = auth
        self.calls = calls
        self.cleanupLimit = cleanupLimit
    }

    /// On launch: if a user exists, run the same steps as after sign-in.
    public func start() async {
        switch state {
        case .signedOut, .failed: break
        default: return
        }
        if signOutPending {
            state = .working
            await finishSignOut(clean: performAuthSignOut())
            return
        }
        guard auth.currentUid != nil else { await clearLeftovers(); return }
        epoch += 1
        await establish(epoch, freshSignIn: false)
    }

    public func signIn() async {
        guard state != .working else { return }
        state = .working
        epoch += 1
        let e = epoch
        if auth.currentUid == nil { savedData?.nobodyIsSignedIn() }
        do {
            try await auth.signInWithGoogle()
        } catch is SignInCancelled {
            if e == epoch { state = .signedOut }
            return
        } catch {
            failures.failed(error, action: "signIn")
            if e == epoch { state = .failed(Self.bankError(error)) }
            return
        }
        guard e == epoch else {
            // Signed out while the Google sheet was open: the late user must not stay signed in to Firebase.
            // (If a sign-out is still running it signs the late user out itself; if a newer sign-in owns the session, leave it.)
            if !signingOut, state == .signedOut, auth.currentUid != nil { await finishSignOut(clean: performAuthSignOut()) }
            return
        }
        signOutPending = false
        lastCheckIn = nil
        await establish(e, freshSignIn: true)
    }

    /// On return to foreground: refresh the token and update the identity. Does nothing unless signed in.
    public func refreshRole() async {
        guard case .signedIn(let current) = state else { return }
        if isUnverified { await verifyLaunchIdentity(current); return }
        let e = epoch
        let claims: (bankId: String?, role: String?, displayName: String, email: String)
        do { claims = try await auth.refreshClaims() } catch {  // a network blip keeps the identity
            if e == epoch, auth.currentUid == current.uid { forgetIfRefused(error) }
            return
        }
        guard e == epoch, auth.currentUid == current.uid else { return }
        switch Self.identity(uid: current.uid, claims: claims) {
        case .success(let id): identityStore.save(id); state = .signedIn(id)
        case .failure(let err): noteIdentityFailure(err); forgetPerson(); state = .failed(err)
        }
        // Coming back to the app counts as a login for "Last Login", at most once an hour per user. Best effort, after the
        // claims are settled: every error is ignored and the state is not touched.
        let at = now()
        if let last = lastCheckIn, last.uid == current.uid, at.timeIntervalSince(last.at) >= 0,
           at.timeIntervalSince(last.at) < Self.checkInInterval { return }
        lastCheckIn = (current.uid, at)
        do { _ = try await calls.createAccount(signIn: false) } catch {
            // Not recorded: the next foreground tries again. (Only if no sign-out or other user has replaced the entry.)
            if let l = lastCheckIn, l.uid == current.uid, l.at == at { lastCheckIn = nil }
        }
    }

    /// Runs `before` (device cleanup) for at most the time limit, then always signs out and clears what is saved on the device.
    /// `before` should honour cancellation and must not write after it is cancelled: a cleanup that
    /// outlives the limit is abandoned, not stopped, and a cleanup that blocks the main actor cannot be bounded.
    public func signOut(before: @escaping () async -> Void) async {
        guard !signingOut else { return }
        signingOut = true
        defer { signingOut = false }
        epoch += 1
        lastCheckIn = nil
        state = .working
        await runLimited(before)
        await finishSignOut(clean: performAuthSignOut())
    }

    // MARK: - Private

    private func performAuthSignOut() -> Bool {
        for _ in 0..<2 {
            try? auth.signOut()
            if auth.currentUid == nil { return true }
        }
        return false
    }

    /// Everything after the Firebase sign-out. The state stays `.working` until the saved data is cleared, so no window shows a
    /// signed-in screen over a closed store and nobody can sign in before the clear has ended.
    private func finishSignOut(clean: Bool, then end: State = .signedOut) async {
        epoch += 1
        let e = epoch
        forgetPerson()
        lastCheckIn = nil
        signOutPending = !clean
        var clean = clean
        if clean { signInGeneration += 1 }
        if clean, let savedData {
            state = .working
            await savedData.clear()   // on failure the keeper remembers: see `clearLeftovers` and `prepare`
            guard e == epoch else { return }
            // A Google sheet that was still open may have signed somebody in meanwhile: this sign-out is the last word.
            if auth.currentUid != nil { clean = performAuthSignOut(); signOutPending = !clean }
        }
        if !clean { failures.failed(BankError.retryable(code: "sign-out-failed", message: ""), action: "signOut") }
        state = clean ? end
            : .failed(.retryable(code: "sign-out-failed", message: "Sign-out did not complete. Try again."))
    }

    /// Launch with nobody signed in: a clear that failed, or that the app was killed before, is done now, before any read.
    private func clearLeftovers() async {
        guard let savedData, savedData.mayHoldLeftovers else { return }
        let before = state
        epoch += 1
        let e = epoch
        state = .working
        signInGeneration += 1
        clearNotices()
        await savedData.clear()
        if e == epoch { state = before }
    }

    /// The person is refused or gone: nothing on the device names them any more. (The saved bank data goes at the sign-out.)
    private func forgetPerson() {
        identityStore.clear()
        clearNotices()
    }

    private func establish(_ e: Int, freshSignIn: Bool) async {
        state = .working
        guard let uid = auth.currentUid else { state = .signedOut; return }
        if let savedData {
            let ready = await savedData.prepare(for: uid, freshSignIn: freshSignIn, isCurrent: { self.epoch == e })
            guard e == epoch else { return }
            guard ready else {
                state = .failed(.retryable(code: "saved-data-not-cleared",
                    message: "Saved data on this device could not be cleared yet. Try again, or close the app and open it again."))
                return
            }
        }
        let claims: (bankId: String?, role: String?, displayName: String, email: String)
        if freshSignIn {
            do {
                _ = try await calls.createAccount(signIn: true)
            } catch let err as BankError where err == .registrationClosed {
                guard e == epoch else { return }
                await finishSignOut(clean: performAuthSignOut(), then: .registrationClosed)
                return
            } catch {
                failures.failed(error, action: "createAccount")
                if e == epoch { forgetIfRefused(error); state = .failed(Self.bankError(error)) }
                return
            }
            guard e == epoch else { return }
            do { claims = try await auth.refreshClaims() } catch {
                failures.failed(error, action: "refreshClaims")
                if e == epoch { forgetIfRefused(error); state = .failed(Self.bankError(error)) }
                return
            }
        } else {
            switch await launchLeg() {
            case .success(let c): claims = c
            case .failure(let leg):
                guard e == epoch else { return }
                if leg.action == "createAccount", (leg.error as? BankError) == .registrationClosed {
                    await finishSignOut(clean: performAuthSignOut(), then: .registrationClosed)
                    return
                }
                if openFromSavedIdentity(uid: uid, after: leg.error) { return }
                failures.failed(leg.error, action: leg.action)
                forgetIfRefused(leg.error)
                state = .failed(Self.bankError(leg.error))
                return
            }
        }
        guard e == epoch else { return }
        guard auth.currentUid == uid else { state = .signedOut; return }
        switch Self.identity(uid: uid, claims: claims) {
        case .success(let id): identityStore.save(id); state = .signedIn(id)
        case .failure(let err): noteIdentityFailure(err); forgetPerson(); state = .failed(err)
        }
    }

    private struct LaunchLegFailure: Error { let action: String; let error: Error }
    private typealias Claims = (bankId: String?, role: String?, displayName: String, email: String)

    /// The launch check-in and the claims refresh after it, under ONE deadline (`launchCheckInTimeout`): the SDK's own limit does not
    /// cover the ID-token refresh before a call or the claims refresh after it. At the deadline this answers as `deadline-exceeded`
    /// and the leg's late answer is dropped here, before it can reach any state, identity or retry. Launch only.
    private func launchLeg() async -> Result<Claims, LaunchLegFailure> {
        let calls = self.calls, auth = self.auth, pause = launchPause
        let limit = Duration.seconds(Self.launchCheckInTimeout)
        return await withCheckedContinuation { (cont: CheckedContinuation<Result<Claims, LaunchLegFailure>, Never>) in
            let once = OnceResult(cont)
            let timer = Task {
                await pause(limit)
                guard !Task.isCancelled else { return }
                once.resume(.failure(LaunchLegFailure(action: "createAccount", error: BankError.retryable(
                    code: "deadline-exceeded", message: "The request took too long. Send the same request again."))))
            }
            Task {
                do { _ = try await calls.launchCheckIn() } catch {
                    once.resume(.failure(LaunchLegFailure(action: "createAccount", error: error)))
                    timer.cancel()
                    return
                }
                if once.isDone { return }   // the deadline passed while the check-in ran: the leg is over, no claims refresh
                do { once.resume(.success(try await auth.refreshClaims())) } catch {
                    once.resume(.failure(LaunchLegFailure(action: "refreshClaims", error: error)))
                }
                timer.cancel()
            }
        }
    }

    /// True for an answer the server gave about this person (not here, not allowed, not signed in), as opposed to a
    /// connection problem or a transient fault. Only these make the device forget the saved identity.
    private static func isServerAnswer(_ error: Error) -> Bool {
        guard let e = error as? BankError else { return false }
        switch e {
        case .notSignedIn, .notInABank, .managersOnly, .registrationClosed, .refused, .keyReused: return true
        case .retryable, .offline: return false
        }
    }

    private func forgetIfRefused(_ error: Error) {
        if Self.isServerAnswer(error) { forgetPerson() }
    }

    /// Launch with no connection, or a bank too slow to answer: if the identity saved on this device is this Firebase user's,
    /// open on it, marked unverified. A server answer about the person never gets here (see `isServerAnswer`).
    private func openFromSavedIdentity(uid: String, after error: Error) -> Bool {
        guard Self.isOfflineOrSlow(error), auth.currentUid == uid,
              let saved = identityStore.load(), saved.uid == uid else { return false }
        state = .signedIn(saved)
        isUnverified = true
        startVerifyRetries()
        return true
    }

    /// No connection, or the bank did not answer in time (the Functions SDK reports a timeout as `deadline-exceeded`).
    private static func isOfflineOrSlow(_ error: Error) -> Bool {
        switch error as? BankError {
        case .offline?: return true
        case .retryable(let code, _)?: return code == "deadline-exceeded" || code == "unavailable"
        default: return false
        }
    }

    /// A cold server can take longer than the launch limit: try the full check-in again by itself, with a modest backoff, until
    /// it verifies or the person is gone. The foreground and the network return also verify; `verifying` keeps these from overlapping.
    private func startVerifyRetries() {
        verifyTask?.cancel()
        let e = epoch
        verifyTask = Task { [weak self, pause] in
            var step = 0
            while !Task.isCancelled {
                await pause(Self.verifyBackoff[min(step, Self.verifyBackoff.count - 1)])
                step += 1
                guard !Task.isCancelled, let self, self.epoch == e, self.isUnverified,
                      case .signedIn(let current) = self.state else { return }
                await self.verifyLaunchIdentity(current)
                guard self.epoch == e, self.isUnverified else { return }
            }
        }
    }

    /// Lets a test wait until the automatic tries have ended.
    func waitForVerifyRetries() async { await verifyTask?.value }

    /// The full check-in that `start()` could not make: the same steps as `establish`, but a failure to reach the bank leaves
    /// things as they are. The hourly throttle is bypassed.
    private func verifyLaunchIdentity(_ current: Identity) async {
        guard !verifying else { return }
        verifying = true
        defer { verifying = false }
        let e = epoch
        let at = now()
        do { _ = try await calls.createAccount(signIn: false) } catch let err as BankError where err == .registrationClosed {
            guard e == epoch else { return }
            await finishSignOut(clean: performAuthSignOut(), then: .registrationClosed)
            return
        } catch {
            // The same answers `establish` gives: a server answer about this person ends unverified in `.failed`; offline or a
            // transient fault keeps the saved identity and stays unverified (the next time the app is active tries again).
            guard e == epoch, Self.isServerAnswer(error) else { return }
            failures.failed(error, action: "createAccount")
            forgetPerson()
            state = .failed(Self.bankError(error))
            return
        }
        guard e == epoch else { return }
        let claims: (bankId: String?, role: String?, displayName: String, email: String)
        do { claims = try await auth.refreshClaims() } catch {
            guard e == epoch, Self.isServerAnswer(error) else { return }
            failures.failed(error, action: "refreshClaims")
            forgetPerson()
            state = .failed(Self.bankError(error))
            return
        }
        guard e == epoch else { return }
        guard auth.currentUid == current.uid else { state = .signedOut; return }
        lastCheckIn = (current.uid, at)
        switch Self.identity(uid: current.uid, claims: claims) {
        case .success(let id): identityStore.save(id); state = .signedIn(id); isUnverified = false
        case .failure(let err): noteIdentityFailure(err); forgetPerson(); state = .failed(err)
        }
    }

    private static func identity(uid: String, claims: (bankId: String?, role: String?, displayName: String, email: String)) -> Result<Identity, BankError> {
        guard let bankId = claims.bankId, !bankId.isEmpty, let roleText = claims.role else { return .failure(.notInABank) }
        guard let role = Role(rawValue: roleText) else {
            return .failure(.refused(Self.unrecognisedRoleMessage))
        }
        return .success(Identity(uid: uid, bankId: bankId, role: role, displayName: claims.displayName, email: claims.email))
    }

    static let unrecognisedRoleMessage = "This account has a role this app does not recognise."

    /// A role the app does not know is a fault of the app or the server, not something the person did.
    private func noteIdentityFailure(_ err: BankError) {
        if err == .refused(Self.unrecognisedRoleMessage) { failures.failed(FixedFault("unrecognised-role"), action: "identity") }
    }

    private static func bankError(_ error: Error) -> BankError {
        if let e = error as? BankError { return e }
        return .retryable(code: "unknown", message: "Something went wrong. Try again.")
    }

    /// Waits for `work`, or for the limit, whichever is first. A hung `work` is abandoned.
    private func runLimited(_ work: @escaping () async -> Void) async {
        let limit = cleanupLimit
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let once = Once(cont)
            let timer = Task {
                try? await Task.sleep(for: limit)
                once.resume()
            }
            let job = Task { @MainActor in
                await work()
                timer.cancel()
                once.resume()
            }
            Task {
                await timer.value
                job.cancel()
            }
        }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Void, Never>?
    init(_ c: CheckedContinuation<Void, Never>) { cont = c }
    func resume() {
        let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { cont = nil }
            return cont
        }
        c?.resume()
    }
}

/// Hands one result to a continuation, once; later results are dropped.
private final class OnceResult<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Never>?
    init(_ c: CheckedContinuation<T, Never>) { cont = c }
    /// True once a result has been handed over: nobody is waiting any more.
    var isDone: Bool { lock.withLock { cont == nil } }
    func resume(_ value: T) {
        let c = lock.withLock { () -> CheckedContinuation<T, Never>? in
            defer { cont = nil }
            return cont
        }
        c?.resume(returning: value)
    }
}

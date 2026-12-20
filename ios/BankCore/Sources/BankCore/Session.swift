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
        self.displayName = displayName.isEmpty ? email : displayName
        self.email = email
    }
}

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

    public private(set) var state: State = .signedOut

    @ObservationIgnored private let auth: AuthClient
    @ObservationIgnored private let calls: BankCalling
    @ObservationIgnored private let cleanupLimit: Duration

    public init(auth: AuthClient, calls: BankCalling, cleanupLimit: Duration = .seconds(5)) {
        self.auth = auth
        self.calls = calls
        self.cleanupLimit = cleanupLimit
    }

    /// On launch: if a user exists, run the same steps as after sign-in.
    public func start() async {
        guard state != .working, auth.currentUid != nil else { return }
        await establish()
    }

    public func signIn() async {
        guard state != .working else { return }
        state = .working
        do {
            try await auth.signInWithGoogle()
        } catch is SignInCancelled {
            state = .signedOut
            return
        } catch {
            state = .failed(Self.bankError(error))
            return
        }
        await establish()
    }

    /// On return to foreground: refresh the token and update the identity. Does nothing unless signed in.
    public func refreshRole() async {
        guard case .signedIn(let current) = state else { return }
        let claims: (bankId: String?, role: String?, displayName: String, email: String)
        do { claims = try await auth.refreshClaims() } catch { return }  // a network blip keeps the identity
        switch Self.identity(uid: current.uid, claims: claims) {
        case .success(let id): state = .signedIn(id)
        case .failure(let e): state = .failed(e)
        }
    }

    /// Runs `before` (device cleanup) for at most the time limit, then always signs out.
    public func signOut(before: @escaping () async -> Void) async {
        await runLimited(before)
        try? auth.signOut()
        state = .signedOut
    }

    // MARK: - Private

    private func establish() async {
        state = .working
        guard let uid = auth.currentUid else { state = .signedOut; return }
        do {
            _ = try await calls.createAccount()
        } catch let e as BankError where e == .registrationClosed {
            try? auth.signOut()
            state = .registrationClosed
            return
        } catch {
            state = .failed(Self.bankError(error))
            return
        }
        let claims: (bankId: String?, role: String?, displayName: String, email: String)
        do { claims = try await auth.refreshClaims() } catch {
            state = .failed(Self.bankError(error))
            return
        }
        switch Self.identity(uid: uid, claims: claims) {
        case .success(let id): state = .signedIn(id)
        case .failure(let e): state = .failed(e)
        }
    }

    private static func identity(uid: String, claims: (bankId: String?, role: String?, displayName: String, email: String)) -> Result<Identity, BankError> {
        guard let bankId = claims.bankId, !bankId.isEmpty, let roleText = claims.role else { return .failure(.notInABank) }
        guard let role = Role(rawValue: roleText) else {
            return .failure(.refused("This account has a role this app does not recognise."))
        }
        return .success(Identity(uid: uid, bankId: bankId, role: role, displayName: claims.displayName, email: claims.email))
    }

    private static func bankError(_ error: Error) -> BankError {
        if let e = error as? BankError { return e }
        return .retryable(code: "unknown", message: error.localizedDescription)
    }

    /// Waits for `work`, or for the limit, whichever is first. A hung `work` is abandoned.
    private func runLimited(_ work: @escaping () async -> Void) async {
        let limit = cleanupLimit
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let once = Once(cont)
            let job = Task { @MainActor in
                await work()
                once.resume()
            }
            Task {
                try? await Task.sleep(for: limit)
                once.resume()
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

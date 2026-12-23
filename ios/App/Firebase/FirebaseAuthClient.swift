import Foundation
import FirebaseCore
import FirebaseAuth
import GoogleSignIn
import BankCore
import os
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Firebase Auth + Google Sign-In behind BankCore's `AuthClient`.
///
/// `signInWithGoogle()` uses the GoogleSignIn SDK and needs a real OAuth client id (from GoogleService-Info.plist),
/// so it is NOT exercised by any test. Tests sign in with `signInAsTestUser(_:)`, emulator only.
final class FirebaseAuthClient: AuthClient, @unchecked Sendable {
    private let faults: FaultReporter

    init(reporter: ErrorReporting = NoOpReporter()) { faults = FaultReporter(screen: "auth", reporter: reporter) }

    /// What the adapter throws for an SDK error. The raw (domain, code) is reported here when the policy calls it a fault,
    /// and the BankError is noted so `Session` does not report it again. `action` is a fixed string.
    func failed(_ error: Error, action: String) -> Error {
        let mapped = Self.map(error)
        guard !(error is BankError), !(error is SignInCancelled), let bank = mapped as? BankError else { return mapped }
        let ns = error as NSError
        return faults.raw(domain: ns.domain, code: ns.code, source: .auth, action: action, thrown: bank)
    }

    var currentUid: String? { Auth.auth().currentUser?.uid }

    func signInWithGoogle() async throws {
        guard let clientID = FirebaseApp.app()?.options.clientID else {
            throw BankError.refused("Google sign-in is not set up in this build.")
        }
        let urlTypes = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        guard GoogleURLScheme.isRegistered(clientID: clientID, urlTypes: urlTypes) else {
            throw BankError.refused("Google sign-in is not set up in this build.")
        }
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID)
        let result: GIDSignInResult
        do {
            result = try await Self.presentGoogleSheet()
        } catch let error as NSError where error.domain == kGIDSignInErrorDomain && error.code == GIDSignInError.canceled.rawValue {
            throw SignInCancelled()
        } catch {
            throw failed(error, action: "googleSheet")
        }
        guard let idToken = result.user.idToken?.tokenString else {
            throw BankError.refused("Google did not return a sign-in token. Try again.")
        }
        let credential = GoogleAuthProvider.credential(withIDToken: idToken, accessToken: result.user.accessToken.tokenString)
        do { _ = try await Auth.auth().signIn(with: credential) } catch { throw failed(error, action: "firebaseSignIn") }
    }

    @MainActor
    private static func presentGoogleSheet() async throws -> GIDSignInResult {
        #if canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.flatMap(\.windows).first
        guard var top = window?.rootViewController else { throw BankError.refused("There is no window to show Google sign-in in.") }
        while let presented = top.presentedViewController { top = presented }
        return try await GIDSignIn.sharedInstance.signIn(withPresenting: top)
        #else
        guard let window = NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first else {
            throw BankError.refused("There is no window to show Google sign-in in.")
        }
        return try await GIDSignIn.sharedInstance.signIn(withPresenting: window)
        #endif
    }

    func refreshClaims() async throws -> (bankId: String?, role: String?, displayName: String, email: String) {
        guard let user = Auth.auth().currentUser else { throw BankError.notSignedIn }
        do {
            let token = try await user.getIDTokenResult(forcingRefresh: true)
            let claims = token.claims
            let name = (user.displayName ?? claims["name"] as? String) ?? ""
            return (claims["bank_id"] as? String, claims["role"] as? String, name, user.email ?? (claims["email"] as? String) ?? "")
        } catch { throw failed(error, action: "refreshClaims") }
    }

    func signOut() throws {
        do { try Auth.auth().signOut() } catch { throw BankError.retryable(code: "sign-out-failed", message: "Signing out did not work. Try again.") }
        GIDSignIn.sharedInstance.signOut()
    }

    /// Network trouble is `.offline`; anything else is a retryable problem, never a raw Firebase error.
    private static func map(_ error: Error) -> Error {
        if error is BankError || error is SignInCancelled { return error }
        let ns = error as NSError
        Logger(subsystem: "com.mcducklabs.mcduckbank", category: "auth").error("auth error domain=\(ns.domain, privacy: .public) code=\(ns.code)")
        if ns.domain == AuthErrorDomain, ns.code == AuthErrorCode.networkError.rawValue { return BankError.offline }
        if ns.domain == AuthErrorDomain, [AuthErrorCode.userNotFound, .userDisabled, .userTokenExpired, .invalidUserToken]
            .map(\.rawValue).contains(ns.code) { return BankError.notSignedIn }
        if ns.domain == NSURLErrorDomain, FirebaseBankCalls.offlineURLErrors.contains(ns.code) { return BankError.offline }
        return BankError.retryable(code: "unknown", message: "Sign-in did not work. Try again.")
    }

    // MARK: emulator only (compiled out of Stage and Release)

    /// The fake Google identity for a test user. Emulator only.
    /// The emulator's Google sign-in accepts an unsigned JSON "ID token": its `sub` picks the user. The seed
    /// (server/functions/test/e2e/seed-app.js) links google.com with id == uid to manager-1, member-1, member-2 and member-3, so
    /// those sign in as the seeded users. Any other uid is a new Google user with that `sub` and no account.
    #if DEBUG
    static func fakeGoogleToken(for uid: String) -> String {
        let people = ["manager-1": ("Pat", "pat@example.com"), "member-1": ("Robin", "robin@example.com"),
                      "member-2": ("Sam", "sam@example.com"), "member-3": ("Jo", "jo@example.com")]
        let (name, email) = people[uid] ?? ("New Person", "\(uid)@example.com")
        let json: [String: Any] = ["sub": uid, "email": email, "name": name, "email_verified": true]
        let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        return String(data: data ?? Data(), encoding: .utf8) ?? "{}"
    }

    func signInAsTestUser(_ uid: String) async throws {
        guard AppEnvironment.current == .emulator else {
            throw BankError.refused("Test sign-in exists only in the emulator environment.")
        }
        let credential = GoogleAuthProvider.credential(withIDToken: Self.fakeGoogleToken(for: uid), accessToken: "emulator-access-token")
        do { _ = try await Auth.auth().signIn(with: credential) } catch { throw Self.map(error) }
    }
    #endif
}

import Foundation

public enum BankError: Error, Equatable {
    case notSignedIn, notInABank, managersOnly, registrationClosed
    /// failed-precondition, not-found, permission-denied, invalid-argument: the server's own message.
    case refused(String)
    /// aborted, unavailable, deadline-exceeded, internal. Keeps the code so callers can tell them apart.
    case retryable(code: String, message: String)
    case keyReused, offline

    public var message: String {
        switch self {
        case .notSignedIn: return "Sign in to continue."
        case .notInABank: return "This account does not belong to a bank."
        case .managersOnly: return "Only a manager can do this."
        case .registrationClosed: return "New accounts are not being accepted right now."
        case .refused(let m): return m
        case .retryable(_, let m): return m
        case .keyReused: return "This request key was already used for a different request."
        case .offline: return "You appear to be offline. Check your connection and try again."
        }
    }

    public var isRetryable: Bool {
        if case .retryable = self { return true }
        return false
    }

    /// The server checks sign-in and role before it looks at the key (contract 2.1), so these answers to a retry prove
    /// nothing about an earlier attempt whose outcome was unknown: that attempt may still have been applied.
    public var saysNothingAboutEarlierAttempt: Bool {
        switch self {
        case .notSignedIn, .notInABank, .managersOnly: return true
        default: return false
        }
    }

    /// `code` is the Firebase callable error code, lower-case and hyphenated.
    public static func from(code: String, message: String) -> BankError {
        let message = message.isEmpty ? "Something went wrong. Please try again." : message
        switch (code, message) {
        case ("unauthenticated", _): return .notSignedIn
        case ("permission-denied", "This account does not belong to a bank."): return .notInABank
        case ("permission-denied", "Only a manager can do this."): return .managersOnly
        case ("failed-precondition", "New accounts are not being accepted right now."): return .registrationClosed
        case ("already-exists", "This request key was already used for a different request."): return .keyReused
        case ("aborted", _), ("unavailable", _), ("deadline-exceeded", _), ("internal", _):
            return .retryable(code: code, message: message)
        case ("invalid-argument", _), ("not-found", _), ("already-exists", _), ("permission-denied", _),
             ("failed-precondition", _), ("out-of-range", _):
            return .refused(message)
        // Any other code (cancelled, unknown, data-loss, resource-exhausted, unimplemented, a new one) may have reached the
        // server: the outcome is unknown, so the same operation key is kept and the person tries again.
        default: return .retryable(code: code, message: message)
        }
    }
}

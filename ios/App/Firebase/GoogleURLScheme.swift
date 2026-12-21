import Foundation

/// Google Sign-In raises an exception when the reversed client id is not a registered URL scheme.
/// This is the pure decision, so sign-in can refuse instead of crashing.
enum GoogleURLScheme {
    /// "123-abc.apps.googleusercontent.com" becomes "com.googleusercontent.apps.123-abc".
    static func reversed(clientID: String) -> String {
        clientID.split(separator: ".").reversed().joined(separator: ".")
    }

    /// `urlTypes` is the bundle's `CFBundleURLTypes`.
    static func isRegistered(clientID: String, urlTypes: [[String: Any]]?) -> Bool {
        let wanted = reversed(clientID: clientID).lowercased()
        guard !wanted.isEmpty else { return false }
        let schemes = (urlTypes ?? []).flatMap { ($0["CFBundleURLSchemes"] as? [String]) ?? [] }
        return schemes.contains { $0.lowercased() == wanted }
    }
}

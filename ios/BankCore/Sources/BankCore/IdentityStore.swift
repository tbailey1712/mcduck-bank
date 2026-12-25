import Foundation

/// Where the last verified `Identity` is kept on the device, so the app can open to the data already cached here when it
/// starts with no connection. It is not authorization for anything: the server decides what each user can read.
public protocol IdentityStore: Sendable {
    func load() -> Identity?
    func save(_ identity: Identity)
    func clear()
}

/// Keeps nothing. The default for a `Session` that was not given a store.
public struct NoIdentityStore: IdentityStore {
    public init() {}
    public func load() -> Identity? { nil }
    public func save(_ identity: Identity) {}
    public func clear() {}
}

/// The app's store: one small record in `UserDefaults`. (Lives here because only the package can make an `Identity`.)
public final class UserDefaultsIdentityStore: IdentityStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "com.mcducklabs.mcduckbank.savedIdentity") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> Identity? {
        guard let d = defaults.dictionary(forKey: key),
              let uid = d["uid"] as? String, let bankId = d["bankId"] as? String,
              let roleText = d["role"] as? String, let role = Role(rawValue: roleText),
              let name = d["displayName"] as? String, let email = d["email"] as? String,
              !uid.isEmpty, !bankId.isEmpty else { return nil }
        return Identity(uid: uid, bankId: bankId, role: role, displayName: name, email: email)
    }

    public func save(_ identity: Identity) {
        defaults.set(["uid": identity.uid, "bankId": identity.bankId, "role": identity.role.rawValue,
                      "displayName": identity.displayName, "email": identity.email], forKey: key)
    }

    public func clear() { defaults.removeObject(forKey: key) }
}

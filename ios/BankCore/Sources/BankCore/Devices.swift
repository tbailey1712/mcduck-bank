import Foundation

/// Registers and removes this device's push token for the signed-in person.
public protocol DeviceRegistering: Sendable {
    func register(token: String) async throws
    func unregister() async throws
}

public enum DeviceFieldValue: Equatable, Sendable {
    case string(String)
    case timestamp(Date)
}
public typealias DeviceFields = [String: DeviceFieldValue]

/// `banks/{bankId}/accounts/{uid}/devices/{deviceId}`: the adapter does the Firestore write and delete.
public protocol DeviceStore: Sendable {
    /// Replaces the whole document (`setData`, no merge).
    func set(bankId: String, uid: String, deviceId: String, fields: DeviceFields) async throws
    func delete(bankId: String, uid: String, deviceId: String) async throws
}

/// One device document per installation: `{ token, platform, updated_at }` and nothing else (contract 5.3, rules `validDevice`).
public final class DeviceRegistrar: DeviceRegistering, @unchecked Sendable {
    public static let allowedKeys: Set<String> = ["token", "platform", "updated_at"]
    /// The rules refuse an empty token or one over 4096 characters.
    public static let maxTokenLength = 4096

    private let bankId: String
    private let uid: String
    private let platform: String
    private let deviceId: @Sendable () async throws -> String
    private let store: DeviceStore
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var resolvedId: String?

    public init(bankId: String, uid: String, platform: String, deviceId: @escaping @Sendable () async throws -> String,
                store: DeviceStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.bankId = bankId; self.uid = uid; self.platform = platform
        self.deviceId = deviceId; self.store = store; self.now = now
    }

    public func register(token: String) async throws {
        guard !token.isEmpty, token.count <= Self.maxTokenLength else {
            throw BankError.refused("This device could not be set up for notifications.")
        }
        let fields: DeviceFields = ["token": .string(token), "platform": .string(platform), "updated_at": .timestamp(now())]
        try await store.set(bankId: bankId, uid: uid, deviceId: try await id(), fields: fields)
    }

    public func unregister() async throws {
        try await store.delete(bankId: bankId, uid: uid, deviceId: try await id())
    }

    /// Resolved once, so a write and a delete of this registrar can never name different documents.
    private func id() async throws -> String {
        if let known = lock.withLock({ resolvedId }) { return known }
        let fresh = try await deviceId()
        return lock.withLock { resolvedId = resolvedId ?? fresh; return resolvedId ?? fresh }
    }
}

/// The system's own notification switch, as the Profile screen and the sign-in prompt need it.
public protocol NotificationSystem: NotificationStatus {
    /// The system prompt. True when the person allowed notifications.
    func requestAuthorization() async -> Bool
    /// Asks the system for a push token (it answers later, through the app delegate).
    func registerForRemoteNotifications() async
    /// Removes this app's delivered notifications from the system's list and sets the badge to zero.
    func clearDelivered()
}

/// The push service's token for this installation.
public protocol PushTokenControl: Sendable {
    /// Invalidates the current token, so a device document that still holds it can never be sent to again.
    func deleteToken() async throws
    /// The token the push service gives this installation now (a new one after `deleteToken`); nil when there is none (no signing, no network).
    func currentToken() async throws -> String?
}

/// Small per-device settings that must survive a relaunch.
public protocol PromptMemory: Sendable {
    /// The app has offered notifications on this device, so it is offered once.
    var wasOffered: Bool { get }
    func markOffered()
    /// A sign-out's device-document delete was not confirmed: the token it holds may still be live.
    var deleteUnconfirmed: Bool { get }
    func setDeleteUnconfirmed(_ value: Bool)
}

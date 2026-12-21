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
public struct DeviceRegistrar: DeviceRegistering {
    public static let allowedKeys: Set<String> = ["token", "platform", "updated_at"]
    /// The rules refuse an empty token or one over 4096 characters.
    public static let maxTokenLength = 4096

    private let bankId: String
    private let uid: String
    private let platform: String
    private let deviceId: @Sendable () async throws -> String
    private let store: DeviceStore
    private let now: @Sendable () -> Date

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
        try await store.set(bankId: bankId, uid: uid, deviceId: try await deviceId(), fields: fields)
    }

    public func unregister() async throws {
        try await store.delete(bankId: bankId, uid: uid, deviceId: try await deviceId())
    }
}

/// The system's own notification switch, as the Profile screen and the sign-in prompt need it.
public protocol NotificationSystem: NotificationStatus {
    /// The system prompt. True when the person allowed notifications.
    func requestAuthorization() async -> Bool
    /// Asks the system for a push token (it answers later, through the app delegate).
    func registerForRemoteNotifications() async
}

/// Remembers that the app has offered notifications on this device, so it is offered once.
public protocol PromptMemory: Sendable {
    var wasOffered: Bool { get }
    func markOffered()
}

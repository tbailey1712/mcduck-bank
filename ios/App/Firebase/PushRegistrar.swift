import Foundation
import FirebaseCore
import FirebaseFirestore
import FirebaseInstallations
import FirebaseMessaging
import UserNotifications
import BankCore
import os
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The Firestore side of device registration: `banks/{bankId}/accounts/{uid}/devices/{deviceId}`.
final class FirebaseDeviceStore: DeviceStore, @unchecked Sendable {
    private func document(_ bankId: String, _ uid: String, _ deviceId: String) -> DocumentReference {
        Firestore.firestore().collection("banks").document(bankId).collection("accounts").document(uid)
            .collection("devices").document(deviceId)
    }

    func set(bankId: String, uid: String, deviceId: String, fields: DeviceFields) async throws {
        var data: [String: Any] = [:]
        for (key, value) in fields {
            switch value {
            case .string(let s): data[key] = s
            case .timestamp(let d): data[key] = Timestamp(date: d)
            }
        }
        do { try await document(bankId, uid, deviceId).setData(data) } catch { throw Self.map(error) }
    }

    func delete(bankId: String, uid: String, deviceId: String) async throws {
        do { try await document(bankId, uid, deviceId).delete() } catch { throw Self.map(error) }
    }

    /// Never raw SDK text: the caller keeps this quiet, but any message that did surface is ours.
    private static func map(_ error: Error) -> BankError {
        let ns = error as NSError
        if ns.domain == FirestoreErrorDomain, ns.code == FirestoreErrorCode.unavailable.rawValue { return .offline }
        return .retryable(code: "unknown", message: "Notifications could not be set up on this device.")
    }
}

/// The device id is the Firebase installation id: one stable id per installation, so a refreshed token overwrites the same document.
enum DeviceIdentity {
    static var platform: String {
        #if os(macOS)
        "macos"
        #else
        "ios"
        #endif
    }

    @Sendable static func installationId() async throws -> String {
        try await Installations.installations().installationID()
    }
}

/// The system's notification switch (UNUserNotificationCenter) behind BankCore's `NotificationSystem`.
struct SystemNotificationSystem: NotificationSystem {
    func current() async -> NotificationPermission {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notAsked
        case .denied: return .denied
        case .authorized, .provisional, .ephemeral: return .allowed
        @unknown default: return .denied
        }
    }

    func requestAuthorization() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    @MainActor func registerForRemoteNotifications() async {
        // The emulator environment never talks to the real push service (its Firebase project is a stand-in).
        guard AppEnvironment.current != .emulator else { return }
        #if canImport(UIKit)
        UIApplication.shared.registerForRemoteNotifications()
        #else
        NSApplication.shared.registerForRemoteNotifications()
        #endif
    }
}

struct UserDefaultsPromptMemory: PromptMemory {
    private static let key = "notificationPromptOffered"
    private var defaults: UserDefaults { .standard }
    var wasOffered: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-skipNotificationPrompt") { return true }
        #endif
        return defaults.bool(forKey: Self.key)
    }
    func markOffered() { defaults.set(true, forKey: Self.key) }
}

/// Owns the one `PushCoordinator` and receives what the app delegate is told: the push token and tapped notifications.
/// A missing APNs or FCM token (no signing, no network) is normal and silent.
@MainActor
final class PushBridge: NSObject, MessagingDelegate, UNUserNotificationCenterDelegate {
    static let shared = PushBridge()
    let coordinator: PushCoordinator
    private let log = Logger(subsystem: "com.mcducklabs.mcduckbank", category: "push")
    private var messagingStarted = false

    private override init() {
        let store = FirebaseDeviceStore()
        coordinator = PushCoordinator(system: SystemNotificationSystem(), memory: UserDefaultsPromptMemory(), makeRegistrar: { identity in
            DeviceRegistrar(bankId: identity.bankId, uid: identity.uid, platform: DeviceIdentity.platform,
                            deviceId: DeviceIdentity.installationId, store: store)
        })
        super.init()
    }

    /// Takes notification callbacks (foreground banners, taps). Call before the app finishes launching so a cold-start tap is not lost.
    func installNotificationCenterDelegate() { UNUserNotificationCenter.current().delegate = self }

    /// After `FirebaseApp.configure`. Not in the emulator environment, whose Firebase project is a stand-in.
    func startMessaging() {
        guard !messagingStarted, AppEnvironment.current != .emulator, FirebaseApp.app() != nil else { return }
        messagingStarted = true
        Messaging.messaging().delegate = self
    }

    func apnsTokenReceived(_ deviceToken: Data) {
        guard FirebaseApp.app() != nil, AppEnvironment.current != .emulator else { return }
        Messaging.messaging().apnsToken = deviceToken
    }

    func apnsRegistrationFailed(_ error: Error) {
        // Expected on an unsigned build (no aps-environment entitlement). Nothing is registered and nothing is shown.
        let ns = error as NSError
        log.info("no push token: domain=\(ns.domain, privacy: .public) code=\(ns.code)")
    }

    nonisolated func messaging(_ messaging: Messaging, didReceiveRegistrationToken fcmToken: String?) {
        guard let fcmToken, !fcmToken.isEmpty else { return }
        Task { @MainActor in await PushBridge.shared.coordinator.tokenReceived(fcmToken) }
    }

    // A notification that arrives while the app is open still shows as a banner; nothing navigates until it is tapped.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let data = Self.stringData(response.notification.request.content.userInfo)
        await MainActor.run { PushBridge.shared.coordinator.received(tap: data) }
    }

    /// FCM puts the `data` map at the top level of `userInfo` next to `aps` and `gcm.*`; only string pairs are routing data.
    nonisolated static func stringData(_ userInfo: [AnyHashable: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in userInfo {
            if let k = key as? String, let v = value as? String { out[k] = v }
        }
        return out
    }
}

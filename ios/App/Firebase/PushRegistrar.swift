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
    private let faults: FaultReporter

    /// The Firestore instance of the sign-in these writes belong to: one that arrives after its sign-out goes nowhere.
    private let store: FirestoreStore.Lease

    init(reporter: ErrorReporting = NoOpReporter(), store: FirestoreStore.Lease = FirestoreStore.shared.lease()) {
        faults = FaultReporter(screen: "devices", reporter: reporter)
        self.store = store
    }

    private func document(_ bankId: String, _ uid: String, _ deviceId: String) -> DocumentReference {
        store.firestore.collection("banks").document(bankId).collection("accounts").document(uid)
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
        do { try await store.write { document(bankId, uid, deviceId).setData(data, completion: $0) } } catch { throw failed(error, action: "set") }
    }

    func delete(bankId: String, uid: String, deviceId: String) async throws {
        do { try await store.write { document(bankId, uid, deviceId).delete(completion: $0) } } catch { throw failed(error, action: "delete") }
    }

    /// Judges the raw Firestore error once, here (permission and connectivity outcomes stay unreported), then returns what the
    /// caller gets. Reporting is a synchronous in-memory hand-off, so sign-out timing is unchanged.
    func failed(_ error: Error, action: String) -> BankError {
        let ns = error as NSError
        return faults.raw(domain: ns.domain, code: ns.code, source: .read, action: action, thrown: Self.map(error))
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

    /// What the emulator environment uses instead of an installation id: that environment's Firebase project is a
    /// stand-in, and the Installations SDK would contact Google's real service with its placeholder key.
    static let emulatorDeviceId = "emulator-device"

    /// The device id: the installation id, or the fixed stand-in when `live` is false. `fetch` is not called when not live.
    static func deviceId(live: Bool, fetch: @Sendable () async throws -> String) async throws -> String {
        guard live else { return emulatorDeviceId }
        return try await fetch()
    }

    @Sendable static func installationId() async throws -> String {
        try await deviceId(live: AppEnvironment.current != .emulator) {
            try await Installations.installations().installationID()
        }
    }
}

/// FCM token control behind BankCore's `PushTokenControl`. Not live (the emulator environment): every call is a quiet no-op
/// that never reaches the SDK.
struct FirebasePushTokens: PushTokenControl {
    var live: Bool = AppEnvironment.current != .emulator
    var delete: @Sendable () async throws -> Void = { try await Messaging.messaging().deleteToken() }
    var fetch: @Sendable () async throws -> String = { try await Messaging.messaging().token() }

    func deleteToken() async throws {
        guard live else { return }
        try await delete()
    }

    func currentToken() async throws -> String? {
        guard live else { return nil }
        return try await fetch()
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

    func clearDelivered() {
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.setBadgeCount(0)
    }
}

struct UserDefaultsPromptMemory: PromptMemory {
    private static let key = "notificationPromptOffered"
    private var defaults: UserDefaults { .standard }
    private static let unconfirmedKey = "deviceDeleteUnconfirmed"
    var wasOffered: Bool {
        #if DEBUG
        if Self.skipsPrompt(arguments: ProcessInfo.processInfo.arguments, environment: AppEnvironment.current) { return true }
        #endif
        return defaults.bool(forKey: Self.key)
    }
    func markOffered() { defaults.set(true, forKey: Self.key) }
    var deleteUnconfirmed: Bool { defaults.bool(forKey: Self.unconfirmedKey) }
    func setDeleteUnconfirmed(_ value: Bool) { defaults.set(value, forKey: Self.unconfirmedKey) }

    /// `-skipNotificationPrompt` is a screenshot aid: honoured in a Debug build, and only in the emulator environment.
    static func skipsPrompt(arguments: [String], environment: AppEnvironment) -> Bool {
        environment == .emulator && arguments.contains("-skipNotificationPrompt")
    }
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
        coordinator = PushCoordinator(system: SystemNotificationSystem(), memory: UserDefaultsPromptMemory(), tokens: FirebasePushTokens(),
                                      makeRegistrar: { identity in
            DeviceRegistrar(bankId: identity.bankId, uid: identity.uid, platform: DeviceIdentity.platform,
                            deviceId: DeviceIdentity.installationId, store: FirebaseDeviceStore(reporter: AppReporting.shared))
        }, reporter: AppReporting.shared)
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

    // The completion-handler forms, not the async ones: the async forms resume on an arbitrary executor on some iOS versions,
    // and PushBridge is main-actor isolated. Each method hops to the main thread explicitly, does its main-actor work there,
    // then calls the handler, so a tap can never run main-actor code (or trip a main-thread check) off the main thread.

    // A notification that arrives while the app is open still shows as a banner; nothing navigates until it is tapped.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { completionHandler(); return }
        let data = Self.stringData(response.notification.request.content.userInfo)
        DispatchQueue.main.async {
            MainActor.assumeIsolated { PushBridge.shared.coordinator.received(tap: data) }
            completionHandler()
        }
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

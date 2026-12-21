import Foundation
import UserNotifications
#if canImport(UIKit)
import UIKit

/// Hands the push token, a failed registration and notification taps to `PushBridge`.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        MainActor.assumeIsolated { PushBridge.shared.installNotificationCenterDelegate() }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { PushBridge.shared.apnsTokenReceived(deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        MainActor.assumeIsolated { PushBridge.shared.apnsRegistrationFailed(error) }
    }
}
#elseif canImport(AppKit)
import AppKit

/// The Mac twin of the iOS delegate: same registration and tap handling.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { PushBridge.shared.installNotificationCenterDelegate() }
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { PushBridge.shared.apnsTokenReceived(deviceToken) }
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        MainActor.assumeIsolated { PushBridge.shared.apnsRegistrationFailed(error) }
    }
}
#endif

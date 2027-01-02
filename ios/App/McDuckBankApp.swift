import SwiftUI
import BankCore
import FirebaseCore
import FirebaseAuth
import FirebaseFirestore
import FirebaseFunctions
import GoogleSignIn

@main
struct McDuckBankApp: App {
    #if canImport(UIKit)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #elseif canImport(AppKit)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif
    @State private var session: Session
    /// One for the whole app: every window shows the same offline line.
    @State private var offline: OfflineNotice
    /// One for the whole app: only the first loading screen of a cold start plays the opening animation, not a second window's.
    @State private var intro = LaunchIntro()
    private let auth: FirebaseAuthClient
    private let calls: FirebaseBankCalls
    /// One watcher for the whole app, owned here and not by any window. It feeds the shared offline notice and verifies a session
    /// opened from saved data; an unconfirmed push-token removal is retried when the connection returns.
    private let connectivity: ConnectivityWatcher

    init() {
        AppReporting.startIfConfigured()
        Self.configureFirebase(for: AppEnvironment.current)
        PushBridge.shared.startMessaging()
        let auth = FirebaseAuthClient(reporter: AppReporting.shared)
        let calls = FirebaseBankCalls(reporter: AppReporting.shared)
        self.auth = auth
        self.calls = calls
        let session = Session(auth: auth, calls: calls, reporter: AppReporting.shared,
                              identityStore: UserDefaultsIdentityStore(),
                              savedData: Self.savedDataKeeper(),
                              clearNotices: { SystemNotificationSystem().clearDelivered() })
        let offline = OfflineNotice()
        let push = PushBridge.shared.coordinator
        connectivity = ConnectivityWatcher(
            onUsable: {
                #if DEBUG
                if DebugLaunch.arguments.contains("-offlineNotice") { return }   // screenshots: the line stays up
                #endif
                offline.setDeviceOnline($0)
            },
            onSatisfied: {
                if session.isUnverified { Task { await session.refreshRole() } }
                Task { await push.connectionReturned() }
            })
        _session = State(initialValue: session)
        _offline = State(initialValue: offline)
    }

    var body: some Scene {
        WindowGroup {
            RootView(session: session, offline: offline, connectivity: connectivity, auth: auth, calls: calls, push: PushBridge.shared.coordinator, intro: $intro)
                // Google sign-in returns through the app's reversed-client-id URL scheme.
                .onOpenURL { url in _ = GIDSignIn.sharedInstance.handle(url) }
                #if os(macOS)
                .frame(minWidth: 900, minHeight: 600)
                #if DEBUG
                .onAppear { DebugSnapshot.scheduleIfAsked() }
                #endif
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1100, height: 720)
        .commands { SessionCommands() }
        #endif
    }

    /// Not in a test host: its launch would clear the store under the tests that are using it.
    private static func savedDataKeeper() -> SavedDataKeeper? {
        guard !AppReporting.isRunningTests else { return nil }
        return SavedDataKeeper(data: FirestoreStore.shared, owners: UserDefaultsSavedDataOwnerStore(), reporter: AppReporting.shared)
    }

    #if DEBUG
    nonisolated static func emulatorFirestoreSettings(cache: LocalCacheSettings & NSObject) -> FirestoreSettings {
        let settings = FirestoreSettings()
        settings.host = "127.0.0.1:8181"
        settings.isSSLEnabled = false
        settings.cacheSettings = cache
        return settings
    }
    #endif

    static func configureFirebase(for environment: AppEnvironment) {
        switch environment {
        case .emulator:
            #if DEBUG
            let options = FirebaseOptions(googleAppID: "1:000000000000:ios:0000000000000000", gcmSenderID: "000000000000")
            options.projectID = "demo-mcduck"
            // Non-secret placeholder for the emulator project demo-mcduck. Firebase only checks the
            // shape (39 characters, "AIza" prefix); the emulators accept any key.
            options.apiKey = "AIza" + "FAKE-EMULATOR-KEY-DEMO-MCDUCK-00000"
            FirebaseApp.configure(options: options)

            Auth.auth().useEmulator(withHost: "127.0.0.1", port: 9099)
            FirestoreStore.shared.setSettings { emulatorFirestoreSettings(cache: MemoryCacheSettings()) }
            FirestoreStore.shared.open()
            Functions.functions(region: "us-central1").useEmulator(withHost: "127.0.0.1", port: 5001)
            #else
            fatalError("The emulator environment exists only in Debug builds.")
            #endif
        case .stage, .production:
            let name = environment.plistName ?? "GoogleService-Info"
            guard let path = Bundle.main.path(forResource: name, ofType: "plist"),
                  let options = FirebaseOptions(contentsOfFile: path) else {
                fatalError("Missing \(name).plist in the app bundle. Put it in ios/App/ (git-ignored) and run ios/scripts/generate.sh.")
            }
            FirebaseApp.configure(options: options)
        }
    }
}

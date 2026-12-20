import SwiftUI
import FirebaseCore
import FirebaseAuth
import FirebaseFirestore
import FirebaseFunctions

@main
struct McDuckBankApp: App {
    init() {
        Self.configureFirebase(for: AppEnvironment.current)
    }

    var body: some Scene {
        WindowGroup {
            PlaceholderView(environment: AppEnvironment.current)
                .preferredColorScheme(.dark)
        }
    }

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
            let settings = Firestore.firestore().settings
            settings.host = "127.0.0.1:8181"
            settings.isSSLEnabled = false
            settings.cacheSettings = MemoryCacheSettings()
            Firestore.firestore().settings = settings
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

struct PlaceholderView: View {
    let environment: AppEnvironment

    var body: some View {
        VStack(spacing: Theme.Spacing.gutterMd) {
            Text("McDuck Bank")
                .textStyle(Theme.Typography.headlineLg)
                .foregroundStyle(Theme.gold)
            Text(environment.displayName)
                .textStyle(Theme.Typography.bodyLg)
                .foregroundStyle(Theme.onSurfaceVariant)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.surface)
    }
}

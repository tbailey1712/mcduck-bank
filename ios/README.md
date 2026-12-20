# McDuck Bank (SwiftUI: iPhone, iPad, native Mac)

## Tooling and versions
- XcodeGen 2.49.1 (`brew install xcodegen`), Xcode 27.2, Swift 6.4 (project `SWIFT_VERSION: 5`)
- firebase-ios-sdk 13.3.0 (FirebaseAuth, FirebaseFirestore, FirebaseFunctions, FirebaseMessaging)
- GoogleSignIn-iOS 10.1.0 (GoogleSignIn, GoogleSignInSwift)
- Deployment targets: iOS 17.0, macOS 14.0

## Commands
- `scripts/generate.sh` generates `McDuckBank.xcodeproj` (git-ignored) and restores the committed pins (`ios/Package.resolved`) into it.
- `scripts/test-core.sh` runs the BankCore package tests.
- `scripts/test-app.sh` builds for Mac, iPhone 17 Pro and iPad Air 11-inch (M4) simulators (iOS 26.5 runtimes) and runs the app unit tests on Mac. It copies the resolved pins back to `ios/Package.resolved`; commit that file when versions change.

## Environments
Debug builds run against the emulator (`-environment emulator`, the default; ports Auth 9099, Firestore 8181, Functions 5001 on 127.0.0.1). Stage and Release configs read `App/GoogleService-Info-Stage.plist` / `App/GoogleService-Info.plist` (git-ignored, copied into the bundle by a build phase when present; the app stops at launch naming the missing file).

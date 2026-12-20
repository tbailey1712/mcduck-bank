# McDuck Bank (SwiftUI: iPhone, iPad, native Mac)

## Tooling and versions
- XcodeGen 2.49.1 (`brew install xcodegen`), Xcode 27.2, Swift 6.4 (project `SWIFT_VERSION: 5`)
- firebase-ios-sdk 13.3.0 (FirebaseAuth, FirebaseFirestore, FirebaseFunctions, FirebaseMessaging)
- GoogleSignIn-iOS 10.1.0 (GoogleSignIn, GoogleSignInSwift)
- Deployment targets: iOS 17.0, macOS 14.0

## Commands
- `scripts/generate.sh` generates `McDuckBank.xcodeproj` (git-ignored) and restores the committed pins (`ios/Package.resolved`) into it.
- `scripts/test-core.sh` runs the BankCore package tests.
- `scripts/test-app.sh` builds for Mac, iPhone 17 Pro and iPad Air 11-inch (M4) simulators (newest available runtime, resolved by `scripts/sim-destination.sh`; override with `IOS_SIM_UDID` / `IPAD_SIM_UDID`) and runs the app unit tests on Mac. Full output of each step is in `build/logs/`; a failure prints the last 60 lines. `test-app.sh` first fetches packages into `build/` (works from a fresh clone) and fails if the resolved pins differ from the tracked file; the builds then do not re-resolve packages: `scripts/update-pins.sh` is the deliberate way to upgrade and refresh `ios/Package.resolved`.

## Environments
Debug builds run against the emulator (`-environment emulator`, the default; ports Auth 9099, Firestore 8181, Functions 5001 on 127.0.0.1). Stage and Release configs read `App/GoogleService-Info-Stage.plist` / `App/GoogleService-Info.plist` (git-ignored, copied into the bundle by a build phase when present; the app stops at launch naming the missing file).

## Notes for later tasks
- Entitlements are set only under `entitlements.properties` in `project.yml`. XcodeGen rewrites `App/McDuckBank.entitlements` (and `App/Info.plist`) on every generate, so never edit those files by hand.
- The push entitlement (`aps-environment`) is deliberately not present yet: it is restricted and breaks ad-hoc Mac signing. Add it under `entitlements.properties` in the task that has a signing team.
- The shared scheme launches and tests with `-environment emulator`; Debug also defaults to the emulator.
- The emulator Firebase API key in `McDuckBankApp.swift` is a non-secret placeholder for the project `demo-mcduck`.
- `xcodebuild` cannot pass app arguments, so `-environment emulator` reaches the app through the shared scheme's Run and Test actions (`commandLineArguments` in `project.yml`); `test-app.sh` verifies the generated scheme carries it in both. Any script that launches the built app must pass `-environment emulator` itself.

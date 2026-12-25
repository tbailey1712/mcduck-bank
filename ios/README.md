# McDuck Bank (SwiftUI: iPhone, iPad, native Mac)

## Tooling and versions
- XcodeGen 2.49.1 (`brew install xcodegen`), Xcode 27.2, Swift 6.4 (project `SWIFT_VERSION: 5`)
- firebase-ios-sdk 13.3.0 (FirebaseAuth, FirebaseFirestore, FirebaseFunctions, FirebaseMessaging)
- GoogleSignIn-iOS 10.1.0 (GoogleSignIn, GoogleSignInSwift)
- sentry-cocoa 8.58.4, pinned exactly (product `Sentry`; used only in `App/Firebase/SentryReporter.swift`)
- Deployment targets: iOS 17.0, macOS 14.0

## Commands
- `scripts/generate.sh` generates `McDuckBank.xcodeproj` (git-ignored) and restores the committed pins (`ios/Package.resolved`) into it.
- `scripts/test-core.sh` runs the BankCore package tests.
- `scripts/test-release-checks.sh` tests the archive release checks (the Sentry DSN form) on made-up values; it needs no Xcode, archive or network.
- `scripts/test-app.sh` builds for Mac, iPhone 17 Pro and iPad Air 11-inch (M4) simulators (newest available runtime, resolved by `scripts/sim-destination.sh`; override with `IOS_SIM_UDID` / `IPAD_SIM_UDID`) and runs the app unit tests on Mac and on the iPhone simulator. Full output of each step is in `build/logs/`; a failure prints the last 60 lines. `test-app.sh` first fetches packages into `build/` (works from a fresh clone) and fails if the resolved pins differ from the tracked file; the builds then do not re-resolve packages: `scripts/update-pins.sh` is the deliberate way to upgrade and refresh `ios/Package.resolved`.

## Environments
Debug builds run against the emulator (`-environment emulator`, the default; ports Auth 9099, Firestore 8181, Functions 5001 on 127.0.0.1). Stage and Release configs read `App/GoogleService-Info-Stage.plist` / `App/GoogleService-Info.plist` (git-ignored, copied into the bundle by a build phase when present; the app stops at launch naming the missing file).

## Notes for later tasks
- Entitlements are hand-written files chosen per configuration by `CODE_SIGN_ENTITLEMENTS` in `project.yml`: Debug uses `App/McDuckBank.entitlements` (sandbox + network, no push: `aps-environment` is restricted and breaks ad-hoc Mac signing); Stage and Release use `App/Entitlements/{Stage,Release}-{iOS,macOS}.entitlements` (push, keychain group). XcodeGen still rewrites `App/Info.plist` on every generate, so never edit that by hand.
- The shared scheme launches and tests with `-environment emulator`; Debug also defaults to the emulator.
- The emulator Firebase API key in `McDuckBankApp.swift` is a non-secret placeholder for the project `demo-mcduck`.
- `xcodebuild` cannot pass app arguments, so `-environment emulator` reaches the app through the shared scheme's Run and Test actions (`commandLineArguments` in `project.yml`); `test-app.sh` verifies the generated scheme carries it in both. Any script that launches the built app must pass `-environment emulator` itself.

## Emulator tests (Task 6)
- `scripts/with-emulators.sh <command...>` starts Auth 9099, Firestore 8181 and Functions 5001 for `demo-mcduck` under the isolation of `server/functions/test/e2e/run.js` (empty config dirs, no credentials, `login:list` pre-check), seeds them with `server/functions/test/e2e/seed-app.js`, runs the command, stops the emulators, and fails if the emulator log shows contact with a real Google service. It refuses to start when any of the three ports is in use.
- `scripts/with-emulators.sh scripts/test-app.sh` runs `EmulatorTests` against the seeded emulators. Plain `scripts/test-app.sh` skips them (XCTSkip).
- Firebase Auth keeps its user in the data-protection keychain, which an ad-hoc signed Mac host does not have (no signing team). On Mac `EmulatorTests` therefore skip; they run on the iPhone simulator step.
- Seed: `manager-1` Pat (house account), `member-1` Robin (100000 cents, pending request `seed-request-member-1-0001` of 2000 "Birthday gift"), `member-2` Sam (5000); rate 2.00, premium -2.14, benchmark 4.14, registration closed, one pending rate change to 2.25.
- To sign in as a seeded user in the emulator build: `try await FirebaseAuthClient().signInAsTestUser("member-1")` (any other uid is a brand-new Google user without an account).

## Sign-out and saved data
- A completed sign-out terminates Firestore, deletes its saved data and opens a new instance in the same launch. `SavedDataKeeper` (BankCore) decides when; `App/Firebase/FirestoreStore.swift` does it. Never call `Firestore.firestore()` anywhere else: ask `FirestoreStore.shared.lease()` and start requests through the lease, because using a terminated instance crashes the app.
- A clear that failed or never ran is done at the next launch with nobody signed in, or before a different person's first read.

## Error reporting (Sentry, Task 19)
- Errors and crashes only; nothing personal leaves the device. `BankCore` decides what is reported (`ReportPolicy`) and scrubs text; only `App/Firebase/SentryReporter.swift` touches the SDK.
- Without a DSN it is a complete no-op, and the SDK never starts in the emulator environment (Debug) or under tests. A fresh clone builds with no `Config/Secrets.xcconfig`.
- To switch it on: copy `Config/Secrets.example.xcconfig` to `Config/Secrets.xcconfig` (git-ignored) and fill `SENTRY_DSN_STAGE` (Stage builds) and `SENTRY_DSN_PRODUCTION` (Release builds). In xcconfig `//` starts a comment, so write `https:/$()/key@host/1` for `https://key@host/1`. Then run `scripts/generate.sh` and build.
- Sentry binary frameworks are downloaded by SwiftPM from GitHub releases (about 470 MB for the five variants the manifest lists).

## Signing and the Stage build
- Debug is never team-signed (ad hoc, emulator). Stage and Release use Xcode automatic signing with your team.
- `Config/Secrets.xcconfig` (git-ignored; template `Secrets.example.xcconfig`) holds: `DEVELOPMENT_TEAM` (your Apple team id), `GOOGLE_REVERSED_CLIENT_ID_STAGE` (the `REVERSED_CLIENT_ID` from `App/GoogleService-Info-Stage.plist`, registered as the Google sign-in URL scheme, checked against the plist by the build; `GOOGLE_REVERSED_CLIENT_ID_PRODUCTION` is empty until a production app is registered) and the Sentry DSNs. Without the file, Debug still generates and builds.
- Stage bundle id is `com.mcducklabs.mcduckbank.stage`; its Firebase plist must be at `App/GoogleService-Info-Stage.plist`.
- Mac: `scripts/generate.sh`, then `xcodebuild -project McDuckBank.xcodeproj -scheme "McDuckBank Stage" -configuration Stage -destination 'platform=macOS' -allowProvisioningUpdates build`. The Mac must be registered on your developer account first (Xcode: select the Stage scheme and My Mac, Signing & Capabilities, Register Device).
- iPhone: connect and trust the phone, enable Developer Mode (Settings, Privacy & Security), then build with `-destination 'generic/platform=iOS'` (or the device) and `-allowProvisioningUpdates`, or run the Stage scheme from Xcode. A device must be registered for the development profile to include it.
- Release entitlements say `aps-environment` `development`, as the automatic development profile requires; an App Store or TestFlight export re-signs with a distribution profile and carries `production`. A Stage build exported that way therefore targets the production APNs environment: the APNs key uploaded for the staging server must cover both.

## TestFlight builds (Stage and Production)
- `scripts/archive.sh stage archive [build-number]` regenerates the project and archives the Stage scheme (staging backend, bundle id `com.mcducklabs.mcduckbank.stage`); the build number defaults to a UTC timestamp (`date -u +%Y%m%d%H%M`) and must increase with every upload. `archive-stage.sh` still works as a wrapper for it.
- `scripts/archive.sh production archive [build-number]` archives the `McDuckBank` scheme in Release (bundle id `com.mcducklabs.mcduckbank`); refuses unless `App/GoogleService-Info.plist` exists. Every archive is checked for the right bundle id, icon and a present, well-formed Sentry DSN (the value is never printed).
- `scripts/archive.sh <stage|production> export` makes a local `.ipa` in `build/archives/export-<target>`; uploads nothing.
- `MCDUCK_CONFIRM_UPLOAD=yes scripts/archive.sh stage upload` sends the Stage archive to App Store Connect for TestFlight; without the variable it only refuses.
- `MCDUCK_CONFIRM_UPLOAD=yes MCDUCK_CONFIRM_PRODUCTION=yes scripts/archive.sh production upload` uploads the PRODUCTION app; both variables are required.
- `MCDUCK_DRY_RUN=yes scripts/archive.sh <stage|production> <archive|upload>` prints (redacted) the `xcodebuild` command it would run and runs nothing; a dry run writes no file (it prints the export options it would write) and needs no confirmation variable because it uploads nothing. `MCDUCK_DRY_RUN` and `MCDUCK_CI_SIGNING` refuse any other value. `scripts/ci-signing.sh` (CI only) installs and removes the signing material.
- CI mode: `MCDUCK_CI_SIGNING=manual` archives with manual signing (Apple Distribution certificate and App Store profile already installed, no `-allowProvisioningUpdates`) and uploads with an App Store Connect API key. It needs `MCDUCK_PROFILE_NAME` (the signing settings reach only the app target, through `MCDUCK_CODE_SIGN_*`/`MCDUCK_PROFILE_SPECIFIER` in `project.yml`; the team comes from `Secrets.xcconfig`), and for upload `MCDUCK_TEAM_ID` (export options), `MCDUCK_ASC_KEY_PATH`, `MCDUCK_ASC_KEY_ID`, `MCDUCK_ASC_ISSUER_ID`); the export options are generated into `build/archives` from `Config/ExportOptions-TestFlight-Upload-CI.plist.template`. The confirmation variables are still required. Used by `.github/workflows/app-release.yml` on a version tag; see `RELEASE.md`. Unset, the script behaves as on the Mac.

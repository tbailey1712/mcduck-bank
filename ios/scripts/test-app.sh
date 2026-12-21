#!/bin/bash
# Builds the app for native Mac, iPhone simulator and iPad simulator, then runs the app unit tests on Mac and on the iPhone simulator.
# Full xcodebuild output goes to build/logs/<step>.log; a failure prints the last 60 lines and exits non-zero.
# Simulators are resolved by scripts/sim-destination.sh (override: IOS_SIM_UDID, IPAD_SIM_UDID).
# Pins: builds refuse to re-resolve packages; run scripts/update-pins.sh for a deliberate upgrade.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/logs
./scripts/generate.sh

# Fetch package checkouts into build/ (a fresh clone has none), honouring the tracked pins,
# then fail if resolution would change them.
RESOLVED="McDuckBank.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
if ! xcodebuild -resolvePackageDependencies -project McDuckBank.xcodeproj -scheme McDuckBank \
    -derivedDataPath build > build/logs/resolve.log 2>&1; then
  echo "[resolve] FAILED, full log: ios/build/logs/resolve.log (last 60 lines):" >&2
  tail -n 60 build/logs/resolve.log >&2
  exit 1
fi
if ! diff -q Package.resolved "$RESOLVED" > /dev/null; then
  echo "[resolve] FAILED: resolved packages differ from the tracked ios/Package.resolved." >&2
  echo "Run ios/scripts/update-pins.sh to upgrade deliberately, or restore the tracked file." >&2
  diff Package.resolved "$RESOLVED" >&2 || true
  exit 1
fi
echo "[resolve] pins match ios/Package.resolved"

# xcodebuild cannot pass app arguments directly; the scheme's test (and run) action must carry them.
for action in LaunchAction TestAction; do
  if ! awk "/<$action/,/<\/$action>/" "McDuckBank.xcodeproj/xcshareddata/xcschemes/McDuckBank.xcscheme" | grep -q 'argument = "-environment emulator"'; then
    echo "scheme McDuckBank $action lacks -environment emulator" >&2; exit 1
  fi
done

IPHONE="$(./scripts/sim-destination.sh "iPhone 17 Pro")"
IPAD="$(./scripts/sim-destination.sh "iPad Air 11-inch (M4)")"

run() {  # run <step> <xcodebuild args...>
  local step="$1"; shift
  local log="build/logs/$step.log"
  if xcodebuild "$@" -project McDuckBank.xcodeproj -scheme McDuckBank -configuration Debug \
      -derivedDataPath build -disableAutomaticPackageResolution > "$log" 2>&1; then
    grep -E "BUILD SUCCEEDED|TEST SUCCEEDED|Executed [0-9]+ test" "$log" | sed "s/^/[$step] /"
  else
    echo "[$step] FAILED, full log: ios/$log (last 60 lines):" >&2
    tail -n 60 "$log" >&2
    exit 1
  fi
}

# The test run launches the host app with -environment emulator from the scheme's TestAction (checked above).
run build-mac    build -destination "platform=macOS" CODE_SIGNING_ALLOWED=YES
run build-iphone build -destination "$IPHONE" CODE_SIGNING_ALLOWED=NO
run build-ipad   build -destination "$IPAD" CODE_SIGNING_ALLOWED=NO
run test-mac     test  -destination "platform=macOS"
# The emulator tests (EmulatorTests) sign in through Firebase Auth, which needs the data-protection keychain. An ad-hoc
# signed Mac host has none (no signing team), so there they skip; the iPhone simulator has it, so they run here
# (when ios/scripts/with-emulators.sh has the emulators up; otherwise they skip too).
echo "[test-mac] note: EmulatorTests skip on Mac by design (no keychain without a signing team); they run in test-iphone."
run test-iphone  test  -destination "$IPHONE" CODE_SIGNING_ALLOWED=YES
# Under with-emulators.sh (TEST_RUNNER_REQUIRE_EMULATORS=1) the twenty-seven emulator tests must have run, none skipped.
if [ "${TEST_RUNNER_REQUIRE_EMULATORS:-}" = "1" ]; then
  ran=$(grep -cE "Test Case '-\[McDuckBankAppTests\.EmulatorTests [A-Za-z0-9_]+\]' passed" build/logs/test-iphone.log || true)
  skipped=$(grep -cE "Test Case '-\[McDuckBankAppTests\.EmulatorTests [A-Za-z0-9_]+\]' skipped" build/logs/test-iphone.log || true)
  if [ "$ran" -ne 27 ] || [ "$skipped" -ne 0 ]; then
    echo "[test-iphone] FAILED: expected the 27 EmulatorTests to pass with none skipped (passed=$ran skipped=$skipped)" >&2
    exit 1
  fi
  echo "[test-iphone] EmulatorTests: $ran passed, $skipped skipped"
fi

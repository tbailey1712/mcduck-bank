#!/bin/bash
# Builds the app for native Mac, iPhone simulator and iPad simulator, then runs the app unit tests on Mac.
# Full xcodebuild output goes to build/logs/<step>.log; a failure prints the last 60 lines and exits non-zero.
# Simulators are resolved by scripts/sim-destination.sh (override: IOS_SIM_UDID, IPAD_SIM_UDID).
# Pins: builds refuse to re-resolve packages; run scripts/update-pins.sh for a deliberate upgrade.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/logs
./scripts/generate.sh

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

# The scheme (run and test) passes -environment emulator.
run build-mac    build -destination "platform=macOS" CODE_SIGNING_ALLOWED=YES
run build-iphone build -destination "$IPHONE" CODE_SIGNING_ALLOWED=NO
run build-ipad   build -destination "$IPAD" CODE_SIGNING_ALLOWED=NO
run test-mac     test  -destination "platform=macOS"

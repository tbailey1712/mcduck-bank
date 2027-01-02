#!/bin/bash
# Usage (under the emulators): ios/scripts/with-emulators.sh ios/scripts/test-ipad-ui.sh [shot-dir]
# Runs the UI tests (compact width, sending sheet across a size change, swipe and menu on a completed request) on the iPad Air 11-inch simulator. Not part
# of test-app.sh. Screenshots go to <shot-dir> (default build/ui-shots).
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/logs "${1:-build/ui-shots}"
export TEST_RUNNER_UI_SHOT_DIR="$(cd "${1:-build/ui-shots}" && pwd)"
./scripts/generate.sh > /dev/null
xcodebuild test -project McDuckBank.xcodeproj -scheme "McDuckBank iPad UI" -configuration Debug -derivedDataPath build \
  -disableAutomaticPackageResolution -destination "$(./scripts/sim-destination.sh "iPad Air 11-inch (M4)")" CODE_SIGNING_ALLOWED=YES ${UI_TEST_ARGS:-} \
  > build/logs/test-ipad-ui.log 2>&1 && grep -E "Executed [0-9]+ test|TEST SUCCEEDED" build/logs/test-ipad-ui.log | tail -2 \
  || { grep -E "error:|failed|XCTAssert" build/logs/test-ipad-ui.log | head -30; exit 1; }

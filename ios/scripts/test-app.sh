#!/bin/bash
# Builds the app for native Mac, iPhone simulator and iPad simulator, then runs the app unit tests on Mac.
# Also copies the resolved package pins back to ios/Package.resolved (tracked).
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/generate.sh
RESOLVED="McDuckBank.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
build() {
  xcodebuild build -project McDuckBank.xcodeproj -scheme McDuckBank -configuration Debug \
    -destination "$1" -derivedDataPath build CODE_SIGNING_ALLOWED="$2" 2>&1 | grep -E "error:|BUILD (SUCCEEDED|FAILED)"
}
build "platform=macOS" YES
build "platform=iOS Simulator,name=iPhone 17 Pro,OS=26.5" NO
build "platform=iOS Simulator,name=iPad Air 11-inch (M4),OS=26.5" NO
[ -f "$RESOLVED" ] && cp "$RESOLVED" Package.resolved
xcodebuild test -project McDuckBank.xcodeproj -scheme McDuckBank -configuration Debug \
  -destination "platform=macOS" -derivedDataPath build 2>&1 | grep -E "error:|Executed|TEST (SUCCEEDED|FAILED)"

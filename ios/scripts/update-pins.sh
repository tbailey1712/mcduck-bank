#!/bin/bash
# Deliberate package upgrade: re-resolves and copies the result to the tracked ios/Package.resolved.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/generate.sh
xcodebuild -resolvePackageDependencies -project McDuckBank.xcodeproj -scheme McDuckBank -derivedDataPath build
cp McDuckBank.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved Package.resolved
echo "Package.resolved updated; review and commit it."

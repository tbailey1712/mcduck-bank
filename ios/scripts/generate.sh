#!/bin/bash
# Generates McDuckBank.xcodeproj and restores the committed package pins into it.
set -euo pipefail
cd "$(dirname "$0")/.."
xcodegen generate --spec project.yml
RESOLVED_DIR="McDuckBank.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
if [ -f Package.resolved ]; then
  mkdir -p "$RESOLVED_DIR"
  cp Package.resolved "$RESOLVED_DIR/Package.resolved"
fi

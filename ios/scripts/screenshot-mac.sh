#!/bin/bash
# Usage: screenshot-mac.sh <uid> <output.png> [extra launch args...]
# Builds the Debug Mac app (ad-hoc signed), launches it with `-environment emulator -testUser <uid>` (uid "none": no
# sign-in; pass `-standInRole manager|member` for the real screens on preview data, which is how the Mac captures are
# made because the unsigned build cannot sign in), waits until the
# app writes a picture of its own window (see App/DebugSnapshot.swift; no Screen Recording permission needed) and copies it out.
# Run under the emulators: ios/scripts/with-emulators.sh ios/scripts/screenshot-mac.sh manager-1 out.png -startTab requests
# The ad-hoc build has no keychain, so Firebase sign-in may fail there;
# the screenshot then shows whatever the app shows (see the report of Task 16).
set -euo pipefail
cd "$(dirname "$0")/.."
UID_ARG="${1:?usage: screenshot-mac.sh <uid> <output.png> [extra launch args...]}"
OUT="${2:?usage: screenshot-mac.sh <uid> <output.png> [extra launch args...]}"
shift 2
mkdir -p build/logs "$(dirname "$OUT")"
xcodebuild build -project McDuckBank.xcodeproj -scheme McDuckBank -configuration Debug -derivedDataPath build \
  -disableAutomaticPackageResolution -destination "platform=macOS" CODE_SIGNING_ALLOWED=YES > build/logs/screenshot-mac-build.log 2>&1 || {
  echo "[screenshot-mac] build FAILED, see ios/build/logs/screenshot-mac-build.log" >&2; tail -n 40 build/logs/screenshot-mac-build.log >&2; exit 1; }
BIN="build/Build/Products/Debug/McDuckBank.app/Contents/MacOS/McDuckBank"
ARGS=(-environment emulator -skipNotificationPrompt)
if [ "$UID_ARG" != "none" ]; then ARGS+=(-testUser "$UID_ARG"); fi
# The app is sandboxed: it writes its own window picture (-snapshotTo, Debug and emulator only) inside its container.
SNAP="$HOME/Library/Containers/com.mcducklabs.mcduckbank/Data/tmp/screenshot-mac.png"
rm -f "$SNAP" "${SNAP%.png}-sheet.png"
"$BIN" "${ARGS[@]}" -snapshotTo "$SNAP" "$@" > build/logs/screenshot-mac-run.log 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null || true' EXIT
for i in $(seq 1 60); do [ -f "$SNAP" ] && break; sleep 1; done
[ -f "$SNAP" ] || { echo "[screenshot-mac] the app wrote no snapshot" >&2; exit 1; }
sleep 1
cp "$SNAP" "$OUT"
# An open sheet is a window of its own; the app writes its picture beside the main one.
if [ -f "${SNAP%.png}-sheet.png" ]; then cp "${SNAP%.png}-sheet.png" "${OUT%.png}-sheet.png"; echo "[screenshot-mac] saved ${OUT%.png}-sheet.png"; fi
echo "[screenshot-mac] saved $OUT"

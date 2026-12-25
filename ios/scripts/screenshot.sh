#!/bin/bash
# Usage: screenshot.sh <uid|none> <output.png> [extra launch args...]
# Boots the iPhone 17 Pro simulator (or the one named in SCREENSHOT_DEVICE, for example "iPad Air 11-inch (M4)") (resolved by sim-destination.sh), builds and installs the Debug app, launches it
# with `-environment emulator -testUser <uid>` (no -testUser when the uid is "none", which shows the sign-in screen),
# waits until two screenshots a second apart are identical (at most 40 s; a spinner never settles), and saves the screenshot.
# The seeded emulators must be running: ios/scripts/with-emulators.sh ios/scripts/screenshot.sh member-1 out.png
# Debug-only launch arguments the app understands (all emulator environment only): -forceCompact, -flipCompactAfter <s> [-compactSeconds <n>], -collapseSidebar, -toggleSidebarAfter <s> [-restoreSidebar], -standInRole, -testUser <uid>, -showGoogleButton, -hideTestUsers (sign-in as a release
# build shows it), -homeScrolled, -readsMode loading|fail|empty [-readsOnly account,accounts,requests,rateChanges,recent,pages,audit] (hold, fail or empty the data reads so the real screens show those states), -offlineNotice (with -standInRole: shows the offline line), -callsHold (a withdrawal request or add-transaction send waits, for the sending state). Set SCREENSHOT_CONTENT_SIZE (for example accessibility-extra-extra-extra-large) to take the
# shot at that Dynamic Type size; it is reset to large afterwards.
# Each run starts from a clean keychain and app data, so a previous run's sign-in cannot leak into this one.
set -euo pipefail
cd "$(dirname "$0")/.."
UID_ARG="${1:?usage: screenshot.sh <uid|none> <output.png> [extra launch args...]}"
OUT="${2:?usage: screenshot.sh <uid|none> <output.png> [extra launch args...]}"
shift 2
mkdir -p build/logs "$(dirname "$OUT")"

DEST="$(./scripts/sim-destination.sh "${SCREENSHOT_DEVICE:-iPhone 17 Pro}")"
UDID="${DEST#id=}"
BUNDLE="com.mcducklabs.mcduckbank"

xcodebuild build -project McDuckBank.xcodeproj -scheme McDuckBank -configuration Debug -derivedDataPath build \
  -disableAutomaticPackageResolution -destination "$DEST" CODE_SIGNING_ALLOWED=YES > build/logs/screenshot-build.log 2>&1 || {
  echo "[screenshot] build FAILED, see ios/build/logs/screenshot-build.log" >&2; tail -n 40 build/logs/screenshot-build.log >&2; exit 1; }
APP="build/Build/Products/Debug-iphonesimulator/McDuckBank.app"

WE_BOOTED=0
if ! xcrun simctl list devices booted | grep -q "$UDID"; then
  xcrun simctl boot "$UDID"; WE_BOOTED=1
fi
cleanup() { if [ "$WE_BOOTED" = 1 ]; then xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true; fi; }
trap cleanup EXIT
xcrun simctl bootstatus "$UDID" -b > /dev/null

xcrun simctl terminate "$UDID" "$BUNDLE" > /dev/null 2>&1 || true
xcrun simctl uninstall "$UDID" "$BUNDLE" > /dev/null 2>&1 || true
xcrun simctl keychain "$UDID" reset > /dev/null 2>&1 || true
xcrun simctl status_bar "$UDID" override --time 9:41 --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3 > /dev/null 2>&1 || true
xcrun simctl install "$UDID" "$APP"
if [ -n "${SCREENSHOT_CONTENT_SIZE:-}" ]; then xcrun simctl ui "$UDID" content_size "$SCREENSHOT_CONTENT_SIZE" > /dev/null; fi

ARGS=(-environment emulator)
if [ "$UID_ARG" != "none" ]; then ARGS+=(-testUser "$UID_ARG"); fi
xcrun simctl launch "$UDID" "$BUNDLE" "${ARGS[@]}" "$@" > build/logs/screenshot-launch.log

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"; cleanup' EXIT
sleep 3
prev=""
for i in $(seq 1 40); do
  xcrun simctl io "$UDID" screenshot "$TMP/now.png" > /dev/null 2>&1
  if [ -n "$prev" ] && cmp -s "$prev" "$TMP/now.png"; then break; fi
  cp "$TMP/now.png" "$TMP/prev.png"; prev="$TMP/prev.png"
  sleep 1
done
cp "$TMP/now.png" "$OUT"
# SCREENSHOT_AT="8 16": further shots at those seconds after the main shot (for launch arguments that change the screen over time,
# such as -flipCompactAfter), saved as <output>-<seconds>.png.
if [ -n "${SCREENSHOT_AT:-}" ]; then
  START=$(date +%s)
  for t in $SCREENSHOT_AT; do
    now=$(( $(date +%s) - START )); [ "$t" -gt "$now" ] && sleep $(( t - now ))
    xcrun simctl io "$UDID" screenshot "${OUT%.png}-$t.png" > /dev/null 2>&1
  done
fi
xcrun simctl terminate "$UDID" "$BUNDLE" > /dev/null 2>&1 || true
xcrun simctl status_bar "$UDID" clear > /dev/null 2>&1 || true
if [ -n "${SCREENSHOT_CONTENT_SIZE:-}" ]; then xcrun simctl ui "$UDID" content_size large > /dev/null 2>&1 || true; fi
echo "[screenshot] saved $OUT"

#!/bin/bash
# Archives the Stage build for TestFlight (iPhone/iPad), and exports or uploads it.
# Usage: scripts/archive-stage.sh archive [build-number] | export | upload
set -euo pipefail
cd "$(dirname "$0")/.."

SCHEME="McDuckBank Stage"
ARCHIVE_DIR="build/archives"
ARCHIVE="$ARCHIVE_DIR/McDuckBank-Stage.xcarchive"
LOG="$ARCHIVE_DIR/archive.log"

usage() {
  cat <<USAGE
Usage: scripts/archive-stage.sh <command>
  archive [build-number]  Generate the project and archive the Stage build (default build number: date +%Y%m%d%H%M).
  export                  Make a local .ipa in $ARCHIVE_DIR/export from the archive. Uploads nothing.
  upload                  Upload the archive to App Store Connect (TestFlight). Needs MCDUCK_CONFIRM_UPLOAD=yes.
USAGE
}

# Keeps the team id, Google reversed client id and Sentry DSN out of anything printed.
filter() { grep -v -e DEVELOPMENT_TEAM -e REVERSED -e SENTRY -e sentry.io || true; }

require_archive() {
  [ -d "$ARCHIVE" ] || { echo "No archive at ios/$ARCHIVE; run: scripts/archive-stage.sh archive" >&2; exit 1; }
}

archived_value() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$ARCHIVE/Products/Applications/McDuckBank.app/Info.plist" 2>/dev/null || echo "?"
}

case "${1:-}" in
  archive)
    BUILD_NUMBER="${2:-$(date +%Y%m%d%H%M)}"
    case "$BUILD_NUMBER" in ''|*[!0-9]*) echo "Build number must be numeric, got '$BUILD_NUMBER'" >&2; exit 1;; esac
    mkdir -p "$ARCHIVE_DIR"
    scripts/generate.sh >/dev/null
    rm -rf "$ARCHIVE"
    echo "Archiving $SCHEME, build $BUILD_NUMBER (log: ios/$LOG)"
    if ! xcodebuild -project McDuckBank.xcodeproj -scheme "$SCHEME" -configuration Stage \
        -destination "generic/platform=iOS" -derivedDataPath build -archivePath "$ARCHIVE" \
        -allowProvisioningUpdates CURRENT_PROJECT_VERSION="$BUILD_NUMBER" archive >"$LOG" 2>&1; then
      tail -n 60 "$LOG" | filter
      echo "ARCHIVE FAILED" >&2
      exit 1
    fi
    tail -n 3 "$LOG" | filter
    echo "Bundle id:      $(archived_value CFBundleIdentifier)"
    echo "Version:        $(archived_value CFBundleShortVersionString)"
    echo "Build number:   $(archived_value CFBundleVersion)"
    ;;
  export)
    require_archive
    xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist Config/ExportOptions-TestFlight.plist \
      -exportPath "$ARCHIVE_DIR/export" -allowProvisioningUpdates 2>&1 | filter
    ;;
  upload)
    require_archive
    if [ "${MCDUCK_CONFIRM_UPLOAD:-}" != "yes" ]; then
      echo "Refusing to upload. This would send $(archived_value CFBundleIdentifier) version $(archived_value CFBundleShortVersionString) build $(archived_value CFBundleVersion)" >&2
      echo "from ios/$ARCHIVE to App Store Connect (TestFlight). Re-run with MCDUCK_CONFIRM_UPLOAD=yes to proceed." >&2
      exit 1
    fi
    xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist Config/ExportOptions-TestFlight-Upload.plist \
      -exportPath "$ARCHIVE_DIR/export" -allowProvisioningUpdates 2>&1 | filter
    ;;
  *)
    usage
    [ -z "${1:-}" ] || exit 1
    ;;
esac

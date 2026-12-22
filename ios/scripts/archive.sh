#!/bin/bash
# Archives the Stage or Production build for TestFlight (iPhone/iPad), and exports or uploads it.
# Usage: scripts/archive.sh <stage|production> <archive [build-number]|export|upload>
set -euo pipefail
cd "$(dirname "$0")/.."

ARCHIVE_DIR="build/archives"

usage() {
  cat <<USAGE
Usage: scripts/archive.sh <stage|production> <command>
  archive [build-number]  Generate the project and archive the target (default build number: date +%Y%m%d%H%M).
  export                  Make a local .ipa in $ARCHIVE_DIR/export-<target> from the archive. Uploads nothing.
  upload                  Upload the archive to App Store Connect (TestFlight). Needs MCDUCK_CONFIRM_UPLOAD=yes;
                          production also needs MCDUCK_CONFIRM_PRODUCTION=yes.
USAGE
}

TARGET="${1:-}"
case "$TARGET" in
  stage)
    SCHEME="McDuckBank Stage"; CONFIGURATION="Stage"; NAME="Stage"
    EXPECTED_BUNDLE_ID="com.mcducklabs.mcduckbank.stage" ;;
  production)
    SCHEME="McDuckBank"; CONFIGURATION="Release"; NAME="Production"
    EXPECTED_BUNDLE_ID="com.mcducklabs.mcduckbank" ;;
  *) usage; [ -z "$TARGET" ] || exit 1; exit 0 ;;
esac
shift
ARCHIVE="$ARCHIVE_DIR/McDuckBank-$NAME.xcarchive"
EXPORT_DIR="$ARCHIVE_DIR/export-$TARGET"
LOG="$ARCHIVE_DIR/archive-$TARGET.log"

# The logs under build/archives/ are the raw, UNFILTERED xcodebuild output (they can hold the team id, the Google
# reversed client id and Sentry DSNs). Never paste or attach them anywhere. Everything the script prints goes through redact.
redact() {
  sed -E \
    -e 's/[A-Z0-9]{10}\.com\.mcducklabs/<redacted>.com.mcducklabs/g' \
    -e 's/(team-identifier"? *= *)"?[A-Za-z0-9]+"?/\1<redacted>/g' \
    -e 's/com\.googleusercontent\.apps\.[^ "\\]+/<redacted-google-scheme>/g' \
    -e 's/([Tt]eam ?(ID|Id|id)?[ :=]*)"[^"]*"/\1"<redacted>"/g' \
    -e 's/(Apple (Development|Distribution)[^()]*)\([A-Z0-9]{10}\)/\1(<redacted>)/g' \
    -e 's/(teamID[ =:]+)[A-Za-z0-9]+/\1<redacted>/g' \
    -e 's#https://[^ ]*@[^ ]*sentry[^ ]*#<redacted-dsn>#g'
}

# Prints only the error lines and the FAILED block of an xcodebuild log, redacted.
print_failure() {
  grep -E "error:|\*\* .* FAILED \*\*" "$1" | tail -n 40 | redact || true
}

# run_logged <log> <xcodebuild args...>: full output to the log, nothing else printed.
run_logged() {
  local log="$1"; shift
  mkdir -p "$ARCHIVE_DIR"
  if ! xcodebuild "$@" > "$log" 2>&1; then
    print_failure "$log"
    echo "FAILED (raw log: ios/$log, do not share it)" >&2
    exit 1
  fi
}

require_archive() {
  [ -d "$ARCHIVE" ] || { echo "No archive at ios/$ARCHIVE; run: scripts/archive.sh $TARGET archive" >&2; exit 1; }
}

archived_value() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$ARCHIVE/Products/Applications/McDuckBank.app/Info.plist" 2>/dev/null || echo "?"
}

# Fails when the archive is not the app this target promises (wrong bundle id, or the Stage icon in Production and vice versa).
verify_archive() {
  local bundle icon
  bundle="$(archived_value CFBundleIdentifier)"
  icon="$(archived_value CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName)"
  if [ "$bundle" != "$EXPECTED_BUNDLE_ID" ]; then
    echo "Archive check FAILED: bundle id is '$bundle', expected '$EXPECTED_BUNDLE_ID' for $TARGET." >&2; exit 1
  fi
  if [ "$TARGET" = "production" ] && [ "$icon" != "AppIcon" ]; then
    echo "Archive check FAILED: production archive icon is '$icon', expected AppIcon." >&2; exit 1
  fi
  if [ "$TARGET" = "stage" ] && [ "$icon" != "AppIcon-Stage" ]; then
    echo "Archive check FAILED: stage archive icon is '$icon', expected AppIcon-Stage." >&2; exit 1
  fi
  echo "Icon name:      $icon"
}

case "${1:-}" in
  archive)
    BUILD_NUMBER="${2:-$(date +%Y%m%d%H%M)}"
    case "$BUILD_NUMBER" in ''|*[!0-9]*) echo "Build number must be numeric, got '$BUILD_NUMBER'" >&2; exit 1;; esac
    if [ "$TARGET" = "production" ] && [ ! -e App/GoogleService-Info.plist ]; then
      echo "Refusing to archive Production: ios/App/GoogleService-Info.plist does not exist (the production Firebase config)." >&2
      echo "Nothing was built. Add the production plist (it is not committed), then re-run." >&2
      exit 1
    fi
    if [ "$TARGET" = "stage" ] && [ ! -e App/GoogleService-Info-Stage.plist ]; then
      echo "Refusing to archive Stage: ios/App/GoogleService-Info-Stage.plist does not exist (the staging Firebase config)." >&2
      echo "Nothing was built." >&2
      exit 1
    fi
    mkdir -p "$ARCHIVE_DIR"
    scripts/generate.sh >/dev/null
    rm -rf "$ARCHIVE"
    echo "Archiving $SCHEME, build $BUILD_NUMBER (log: ios/$LOG)"
    run_logged "$LOG" -project McDuckBank.xcodeproj -scheme "$SCHEME" -configuration "$CONFIGURATION" \
      -destination "generic/platform=iOS" -derivedDataPath build -archivePath "$ARCHIVE" \
      -disableAutomaticPackageResolution -allowProvisioningUpdates CURRENT_PROJECT_VERSION="$BUILD_NUMBER" archive
    grep -E "ARCHIVE SUCCEEDED" "$LOG" | tail -n 1
    echo "Bundle id:      $(archived_value CFBundleIdentifier)"
    echo "Version:        $(archived_value CFBundleShortVersionString)"
    echo "Build number:   $(archived_value CFBundleVersion)"
    verify_archive
    ;;
  export)
    require_archive
    verify_archive >/dev/null
    run_logged "$ARCHIVE_DIR/export-$TARGET.log" -exportArchive -archivePath "$ARCHIVE" \
      -exportOptionsPlist Config/ExportOptions-TestFlight.plist -exportPath "$EXPORT_DIR" -allowProvisioningUpdates
    echo "EXPORT SUCCEEDED: $EXPORT_DIR"
    ;;
  upload)
    if [ "${MCDUCK_CONFIRM_UPLOAD:-}" != "yes" ]; then
      echo "Refusing to upload $NAME to App Store Connect (TestFlight). Re-run with MCDUCK_CONFIRM_UPLOAD=yes to proceed." >&2
      [ "$TARGET" != "production" ] || echo "This uploads the PRODUCTION app; it also needs MCDUCK_CONFIRM_PRODUCTION=yes." >&2
      exit 1
    fi
    if [ "$TARGET" = "production" ] && [ "${MCDUCK_CONFIRM_PRODUCTION:-}" != "yes" ]; then
      echo "Refusing to upload. This uploads the PRODUCTION app (com.mcducklabs.mcduckbank) to App Store Connect." >&2
      echo "Re-run with both MCDUCK_CONFIRM_UPLOAD=yes and MCDUCK_CONFIRM_PRODUCTION=yes to proceed." >&2
      exit 1
    fi
    require_archive
    verify_archive >/dev/null
    echo "Uploading $(archived_value CFBundleIdentifier) version $(archived_value CFBundleShortVersionString) build $(archived_value CFBundleVersion)"
    echo "Archive modified: $(stat -f %Sm "$ARCHIVE")"
    run_logged "$ARCHIVE_DIR/upload-$TARGET.log" -exportArchive -archivePath "$ARCHIVE" \
      -exportOptionsPlist Config/ExportOptions-TestFlight-Upload.plist -exportPath "$EXPORT_DIR" -allowProvisioningUpdates
    echo "UPLOAD SUCCEEDED"
    ;;
  *)
    usage
    [ -z "${1:-}" ] || exit 1
    ;;
esac

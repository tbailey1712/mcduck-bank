#!/bin/bash
# Archives the Stage or Production build for TestFlight (iPhone/iPad), and exports or uploads it.
# Usage: scripts/archive.sh <stage|production> <archive [build-number]|export|upload>
set -euo pipefail
cd "$(dirname "$0")/.."

ARCHIVE_DIR="build/archives"
. scripts/release-checks.sh

usage() {
  cat <<USAGE
Usage: scripts/archive.sh <stage|production> <command>
  archive [build-number]  Generate the project and archive the target (default build number: date -u +%Y%m%d%H%M, UTC).
  export                  Make a local .ipa in $ARCHIVE_DIR/export-<target> from the archive. Uploads nothing.
  upload                  Upload the archive to App Store Connect (TestFlight). Needs MCDUCK_CONFIRM_UPLOAD=yes;
                          production also needs MCDUCK_CONFIRM_PRODUCTION=yes.
Environment:
  MCDUCK_DRY_RUN=yes      Print (redacted) the xcodebuild command(s) the step would run, and exit 0 without running them.
  MCDUCK_CI_SIGNING=manual  CI mode (GitHub Actions): manual signing with a distribution certificate and an App Store profile
                          already installed, instead of Xcode automatic signing. Needs MCDUCK_PROFILE_NAME (upload also MCDUCK_TEAM_ID, for the export options);
                          upload also needs MCDUCK_ASC_KEY_PATH, MCDUCK_ASC_KEY_ID and MCDUCK_ASC_ISSUER_ID (App Store Connect API key).
                          The export command is not available in CI mode.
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

# CI mode (MCDUCK_CI_SIGNING=manual) and dry run (MCDUCK_DRY_RUN=yes). Unset, the script behaves as it always has.
CI_MODE=0
case "${MCDUCK_CI_SIGNING:-}" in
  "") ;;
  manual) CI_MODE=1 ;;
  *) echo "MCDUCK_CI_SIGNING must be 'manual' or unset." >&2; exit 1 ;;
esac
DRY_RUN=0
case "${MCDUCK_DRY_RUN:-}" in
  "") ;;
  yes) DRY_RUN=1 ;;
  *) echo "MCDUCK_DRY_RUN must be 'yes' or unset." >&2; exit 1 ;;
esac

# In CI mode the values that identify the signing setup are also redacted literally, wherever they appear in output.
sed_literal() { printf '%s' "$1" | sed -e 's/[][\.*^$#+?(){}|/&]/\\&/g'; }
EXTRA_REDACT=()
add_redaction() { # <value> <placeholder>
  [ -z "$1" ] || EXTRA_REDACT+=(-e "s#$(sed_literal "$1")#$2#g")
}
if [ "$CI_MODE" = 1 ]; then
  add_redaction "${MCDUCK_ASC_KEY_PATH:-}" "<asc-key-path>"
  add_redaction "${MCDUCK_PROFILE_NAME:-}" "<profile-name>"
  _xml_name="${MCDUCK_PROFILE_NAME:-}"; _xml_name="${_xml_name//&/&amp;}"; _xml_name="${_xml_name//</&lt;}"; _xml_name="${_xml_name//>/&gt;}"
  [ "$_xml_name" = "${MCDUCK_PROFILE_NAME:-}" ] || add_redaction "$_xml_name" "<profile-name>"
  add_redaction "${MCDUCK_ASC_KEY_ID:-}" "<asc-key-id>"
  add_redaction "${MCDUCK_ASC_ISSUER_ID:-}" "<asc-issuer-id>"
  add_redaction "${MCDUCK_TEAM_ID:-}" "<team-id>"
fi

# The logs under build/archives/ are the raw, UNFILTERED xcodebuild output (they can hold the team id, the Google
# reversed client id and Sentry DSNs). Never paste or attach them anywhere. Everything the script prints goes through redact.
redact() {
  sed -E ${EXTRA_REDACT[@]+"${EXTRA_REDACT[@]}"} \
    -e 's/[A-Z0-9]{10}\.com\.mcducklabs/<redacted>.com.mcducklabs/g' \
    -e 's/(team-identifier"? *= *)"?[A-Za-z0-9]+"?/\1<redacted>/g' \
    -e 's/com\.googleusercontent\.apps\.[^ "\\]+/<redacted-google-scheme>/g' \
    -e 's/([Tt]eam ?(ID|Id|id)?[ :=]*)"[^"]*"/\1"<redacted>"/g' \
    -e 's/(Apple (Development|Distribution): )[^(]*\(/\1<redacted> (/g' \
    -e 's/(Apple (Development|Distribution): )[^()"]+("|\)|$)/\1<redacted>\3/g' \
    -e 's/(Apple (Development|Distribution)[^()]*)\([A-Z0-9]{10}\)/\1(<redacted>)/g' \
    -e 's/(teamID[ =:]+)[A-Za-z0-9]+/\1<redacted>/g' \
    -e 's#https://[^ ]*@[^ ]*sentry[^ ]*#<redacted-dsn>#g'
}

# Prints only the error lines and the FAILED block of an xcodebuild log, redacted.
print_failure() {
  local pattern="error:|\*\* .* FAILED \*\*"
  # CI has no one to open the raw log, so its summary also keeps the export and upload error lines.
  [ "$CI_MODE" = 0 ] || pattern="$pattern|Error Domain|NSLocalizedDescription|ITMS-[0-9]+|[Uu]pload failed|exportArchive:"
  grep -E "$pattern" "$1" | tail -n 40 | redact || true
}

# run_logged <log> <xcodebuild args...>: full output to the log, nothing else printed.
# In a dry run it only prints the command (redacted) and runs nothing.
run_logged() {
  local log="$1"; shift
  if [ "$DRY_RUN" = 1 ]; then
    local line="xcodebuild" arg
    for arg in "$@"; do
      case "$arg" in
        ''|*[!A-Za-z0-9_./:=@%+,-]*) line="$line '$arg'" ;;
        *) line="$line $arg" ;;
      esac
    done
    echo "DRY RUN, not executed: $(printf '%s' "$line" | redact)"
    return 0
  fi
  mkdir -p "$ARCHIVE_DIR"
  if ! xcodebuild "$@" > "$log" 2>&1; then
    print_failure "$log"
    echo "FAILED (raw log: ios/$log, do not share it)" >&2
    exit 1
  fi
}

# CI mode: the settings every archive carries, and the export options generated from the tracked template.
require_ci_env() { # <variable...>
  local v
  for v in "$@"; do
    [ -n "${!v:-}" ] || { echo "CI mode needs $v." >&2; exit 1; }
  done
}

generate_ci_export_options() {
  local template="Config/ExportOptions-TestFlight-Upload-CI.plist.template" out="$ARCHIVE_DIR/ExportOptions-$TARGET-CI.plist" name content
  [ -f "$template" ] || { echo "Missing $template" >&2; exit 1; }
  name="${MCDUCK_PROFILE_NAME//&/&amp;}"; name="${name//</&lt;}"; name="${name//>/&gt;}"
  content="$(cat "$template")"
  content="${content//__TEAM_ID__/$MCDUCK_TEAM_ID}"
  content="${content//__BUNDLE_ID__/$EXPECTED_BUNDLE_ID}"
  content="${content//__PROFILE_NAME__/$name}"
  printf '%s\n' "$content" | plutil -lint - >/dev/null || { echo "The generated export options are not a valid plist." >&2; exit 1; }
  CI_EXPORT_OPTIONS="$out"
  if [ "$DRY_RUN" = 1 ]; then
    # A dry run writes nothing: it shows the file it would write.
    echo "Export options that would be written to ios/$out:"
    printf '%s\n' "$content" | redact
  else
    mkdir -p "$ARCHIVE_DIR"
    ( umask 077; printf '%s\n' "$content" > "$out" )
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
  # The DSN is read from the ARCHIVED app, where the xcconfig value has been expanded. Only pass or fail is ever printed.
  local state=missing dsn="" problem
  if dsn="$(/usr/libexec/PlistBuddy -c "Print :SentryDSN" "$ARCHIVE/Products/Applications/McDuckBank.app/Info.plist" 2>/dev/null)"; then
    state=present
  fi
  if ! problem="$(sentry_dsn_problem "$state" "$dsn")"; then
    sentry_dsn_failure_message "$NAME" "$problem" >&2; exit 1
  fi
  echo "Icon name:      $icon"
  echo "Sentry DSN:     present, well formed"
}

case "${1:-}" in
  archive)
    BUILD_NUMBER="${2:-$(date -u +%Y%m%d%H%M)}"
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
    SIGN_ARGS=(-allowProvisioningUpdates)
    SIGN_SETTINGS=()
    if [ "$CI_MODE" = 1 ]; then
      require_ci_env MCDUCK_PROFILE_NAME
      SIGN_ARGS=()
      # Indirection: project.yml reads these MCDUCK_* names in the app target's Stage and Release configs only, so Swift
      # package targets (which reject a provisioning profile) never see a signing setting. The team comes from Secrets.xcconfig.
      SIGN_SETTINGS=(MCDUCK_CODE_SIGN_STYLE=Manual MCDUCK_CODE_SIGN_IDENTITY="Apple Distribution"
        MCDUCK_PROFILE_SPECIFIER="$MCDUCK_PROFILE_NAME")
    fi
    if [ "$DRY_RUN" = 0 ]; then
      mkdir -p "$ARCHIVE_DIR"
      scripts/generate.sh >/dev/null
      rm -rf "$ARCHIVE"
    fi
    echo "Archiving $SCHEME, build $BUILD_NUMBER (log: ios/$LOG)"
    [ "$CI_MODE" = 0 ] || echo "Signing: manual (CI mode), Apple Distribution, profile from the environment, team from Secrets.xcconfig"
    run_logged "$LOG" -project McDuckBank.xcodeproj -scheme "$SCHEME" -configuration "$CONFIGURATION" \
      -destination "generic/platform=iOS" -derivedDataPath build -archivePath "$ARCHIVE" \
      -disableAutomaticPackageResolution ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
      ${SIGN_SETTINGS[@]+"${SIGN_SETTINGS[@]}"} archive
    [ "$DRY_RUN" = 0 ] || { echo "DRY RUN: nothing was run"; exit 0; }
    grep -E "ARCHIVE SUCCEEDED" "$LOG" | tail -n 1
    echo "Bundle id:      $(archived_value CFBundleIdentifier)"
    echo "Version:        $(archived_value CFBundleShortVersionString)"
    echo "Build number:   $(archived_value CFBundleVersion)"
    verify_archive
    ;;
  export)
    if [ "$CI_MODE" = 1 ]; then
      echo "export is not available in CI mode (it uses automatic signing); use upload." >&2; exit 1
    fi
    if [ "$DRY_RUN" = 0 ]; then
      require_archive
      verify_archive >/dev/null
    fi
    run_logged "$ARCHIVE_DIR/export-$TARGET.log" -exportArchive -archivePath "$ARCHIVE" \
      -exportOptionsPlist Config/ExportOptions-TestFlight.plist -exportPath "$EXPORT_DIR" -allowProvisioningUpdates
    [ "$DRY_RUN" = 0 ] || { echo "DRY RUN: nothing was run"; exit 0; }
    echo "EXPORT SUCCEEDED: $EXPORT_DIR"
    ;;
  upload)
    # A dry run uploads nothing, so it needs no confirmation (the real upload still does).
    if [ "$DRY_RUN" = 0 ] && [ "${MCDUCK_CONFIRM_UPLOAD:-}" != "yes" ]; then
      echo "Refusing to upload $NAME to App Store Connect (TestFlight). Re-run with MCDUCK_CONFIRM_UPLOAD=yes to proceed." >&2
      [ "$TARGET" != "production" ] || echo "This uploads the PRODUCTION app; it also needs MCDUCK_CONFIRM_PRODUCTION=yes." >&2
      exit 1
    fi
    if [ "$DRY_RUN" = 0 ] && [ "$TARGET" = "production" ] && [ "${MCDUCK_CONFIRM_PRODUCTION:-}" != "yes" ]; then
      echo "Refusing to upload. This uploads the PRODUCTION app (com.mcducklabs.mcduckbank) to App Store Connect." >&2
      echo "Re-run with both MCDUCK_CONFIRM_UPLOAD=yes and MCDUCK_CONFIRM_PRODUCTION=yes to proceed." >&2
      exit 1
    fi
    UPLOAD_OPTIONS="Config/ExportOptions-TestFlight-Upload.plist"
    UPLOAD_ARGS=(-allowProvisioningUpdates)
    if [ "$CI_MODE" = 1 ]; then
      require_ci_env MCDUCK_TEAM_ID MCDUCK_PROFILE_NAME MCDUCK_ASC_KEY_PATH MCDUCK_ASC_KEY_ID MCDUCK_ASC_ISSUER_ID
      [ "$DRY_RUN" = 1 ] || [ -f "$MCDUCK_ASC_KEY_PATH" ] || { echo "MCDUCK_ASC_KEY_PATH does not point to a file." >&2; exit 1; }
      generate_ci_export_options
      UPLOAD_OPTIONS="$CI_EXPORT_OPTIONS"
      UPLOAD_ARGS=(-authenticationKeyPath "$MCDUCK_ASC_KEY_PATH" -authenticationKeyID "$MCDUCK_ASC_KEY_ID"
        -authenticationKeyIssuerID "$MCDUCK_ASC_ISSUER_ID")
    fi
    if [ "$DRY_RUN" = 0 ]; then
      require_archive
      verify_archive >/dev/null
      echo "Uploading $(archived_value CFBundleIdentifier) version $(archived_value CFBundleShortVersionString) build $(archived_value CFBundleVersion)"
      echo "Archive modified: $(stat -f %Sm "$ARCHIVE")"
    else
      echo "Would upload $EXPECTED_BUNDLE_ID ($ARCHIVE)"
    fi
    run_logged "$ARCHIVE_DIR/upload-$TARGET.log" -exportArchive -archivePath "$ARCHIVE" \
      -exportOptionsPlist "$UPLOAD_OPTIONS" -exportPath "$EXPORT_DIR" "${UPLOAD_ARGS[@]}"
    [ "$DRY_RUN" = 0 ] || { echo "DRY RUN: nothing was run"; exit 0; }
    echo "UPLOAD SUCCEEDED"
    ;;
  *)
    usage
    [ -z "${1:-}" ] || exit 1
    ;;
esac

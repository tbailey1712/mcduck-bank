#!/bin/bash
# CI only (GitHub Actions, .github/workflows/app-release.yml): installs the signing material before an archive and removes it after.
#   scripts/ci-signing.sh setup <stage|production>
#   scripts/ci-signing.sh cleanup
# Everything secret arrives in environment variables (set by the workflow's env:), never as arguments. Nothing here prints a
# secret, a certificate name, a profile name or a UUID: security's own output is discarded, and failures print fixed text that
# names the secret to fix. No tracing (set -x) anywhere.
set -euo pipefail
umask 077
# Setup and cleanup both refuse anywhere but a GitHub-hosted runner: cleanup deletes config files and profiles the owner needs on the Mac.
if [ "${GITHUB_ACTIONS:-}" != "true" ] || [ "${RUNNER_ENVIRONMENT:-}" != "github-hosted" ] || [ -z "${RUNNER_TEMP:-}" ]; then
  echo "ci-signing.sh runs only on a GitHub-hosted runner (it deletes config files and profiles that are needed on a Mac). Nothing was changed." >&2
  exit 1
fi
cd "$(dirname "$0")/../.."   # repository root

CI_DIR="${CI_DIR:-${RUNNER_TEMP:?RUNNER_TEMP or CI_DIR must be set}/mcduck-ci}"
KEYCHAIN="$CI_DIR/signing.keychain-db"
PLISTBUDDY=/usr/libexec/PlistBuddy

fail() { echo "$*" >&2; exit 1; }

# decode <SECRET_NAME> <file>: base64-decodes the env var of that name into the file; fails by secret name when empty or invalid.
decode() {
  local name="$1" file="$2"
  [ -n "${!name:-}" ] || fail "Secret $name is missing or empty in this environment."
  printf '%s' "${!name}" | base64 -D > "$file" 2>/dev/null || fail "Secret $name is not valid base64."
  [ -s "$file" ] || fail "Secret $name decodes to an empty file."
}

setup() {
  local target="${1:-}" bundle_id google_plist
  case "$target" in
    stage) bundle_id="com.mcducklabs.mcduckbank.stage"; google_plist="ios/App/GoogleService-Info-Stage.plist" ;;
    production) bundle_id="com.mcducklabs.mcduckbank"; google_plist="ios/App/GoogleService-Info.plist" ;;
    *) fail "Usage: ci-signing.sh setup <stage|production>" ;;
  esac
  local v
  for v in DIST_CERT_PASSWORD PROFILE_NAME TEAM_ID ASC_KEY_ID ASC_ISSUER_ID; do
    [ -n "${!v:-}" ] || fail "Secret $v is missing or empty in this environment."
  done
  mkdir -p "$CI_DIR"

  # Temporary keychain, first in the search list. The original list is saved for cleanup.
  local keychain_password
  keychain_password="$(openssl rand -base64 32)"
  echo "::add-mask::$keychain_password"
  security list-keychains -d user | tr -d '"' | sed 's/^ *//' > "$CI_DIR/keychains.txt"
  security create-keychain -p "$keychain_password" "$KEYCHAIN"
  security set-keychain-settings -lut 21600 "$KEYCHAIN"
  security unlock-keychain -p "$keychain_password" "$KEYCHAIN"
  # shellcheck disable=SC2046
  security list-keychains -d user -s "$KEYCHAIN" $(cat "$CI_DIR/keychains.txt")

  # The certificate: imported, then the .p12 is deleted at once.
  decode DIST_CERT_P12_BASE64 "$CI_DIR/dist.p12"
  if ! security import "$CI_DIR/dist.p12" -k "$KEYCHAIN" -P "$DIST_CERT_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security >/dev/null 2>&1; then
    rm -f "$CI_DIR/dist.p12"
    fail "Importing the certificate failed: check DIST_CERT_P12_BASE64 and DIST_CERT_PASSWORD."
  fi
  rm -f "$CI_DIR/dist.p12"
  security set-key-partition-list -S apple-tool:,apple: -s -k "$keychain_password" "$KEYCHAIN" >/dev/null 2>&1 \
    || fail "Could not allow codesign to use the imported key (set-key-partition-list failed)."
  local identities
  identities="$(security find-identity -v -p codesigning "$KEYCHAIN" | grep -c 'Apple Distribution' || true)"
  [ "$identities" -ge 1 ] || fail "DIST_CERT_P12_BASE64 holds no valid Apple Distribution identity."
  echo "Apple Distribution identities in the temporary keychain: $identities"

  # The provisioning profile, installed under its UUID. Checked, never printed.
  decode PROFILE_BASE64 "$CI_DIR/profile.mobileprovision"
  security cms -D -i "$CI_DIR/profile.mobileprovision" > "$CI_DIR/profile.plist" 2>/dev/null \
    || fail "Secret PROFILE_BASE64 is not a provisioning profile."
  plutil -lint "$CI_DIR/profile.plist" >/dev/null 2>&1 || fail "Secret PROFILE_BASE64 does not contain a readable profile."
  local uuid
  uuid="$("$PLISTBUDDY" -c 'Print :UUID' "$CI_DIR/profile.plist")"
  echo "::add-mask::$uuid"
  [ "$("$PLISTBUDDY" -c 'Print :Name' "$CI_DIR/profile.plist")" = "$PROFILE_NAME" ] \
    || fail "PROFILE_NAME does not match the name inside PROFILE_BASE64."
  [ "$("$PLISTBUDDY" -c 'Print :Entitlements:application-identifier' "$CI_DIR/profile.plist")" = "$TEAM_ID.$bundle_id" ] \
    || fail "The profile in PROFILE_BASE64 is not for TEAM_ID and $bundle_id."
  # Both locations Xcode reads. Each installed path is recorded before the copy, so cleanup removes exactly these files.
  local profile_dir profile_dirs=("$HOME/Library/MobileDevice/Provisioning Profiles" "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles")
  : > "$CI_DIR/profile-paths.txt"
  for profile_dir in "${profile_dirs[@]}"; do
    mkdir -p "$profile_dir"
    printf '%s\n' "$profile_dir/$uuid.mobileprovision" >> "$CI_DIR/profile-paths.txt"
    cp "$CI_DIR/profile.mobileprovision" "$profile_dir/$uuid.mobileprovision"
  done
  rm -f "$CI_DIR/profile.plist" "$CI_DIR/profile.mobileprovision"
  echo "Profile for $bundle_id installed."

  # App Store Connect API key, Firebase plist, Secrets.xcconfig.
  decode ASC_KEY_P8_BASE64 "$CI_DIR/AuthKey.p8"
  grep -q "BEGIN PRIVATE KEY" "$CI_DIR/AuthKey.p8" || fail "Secret ASC_KEY_P8_BASE64 is not a .p8 private key."
  decode GOOGLE_PLIST_BASE64 "$google_plist"
  plutil -lint "$google_plist" >/dev/null 2>&1 || fail "Secret GOOGLE_PLIST_BASE64 is not a valid plist."
  decode SECRETS_XCCONFIG_BASE64 ios/Config/Secrets.xcconfig
  local key missing=""
  for key in $(sed -nE 's/^([A-Z][A-Z0-9_]*)[[:space:]]*=.*/\1/p' ios/Config/Secrets.example.xcconfig); do
    grep -qE "^[[:space:]]*${key}[[:space:]]*=" ios/Config/Secrets.xcconfig || missing="$missing $key"
  done
  [ -z "$missing" ] || fail "Secret SECRETS_XCCONFIG_BASE64 lacks these keys:$missing"
  local xc_team
  xc_team="$(sed -nE 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*"?([A-Za-z0-9]*)"?[[:space:]]*(\/\/.*)?$/\1/p' ios/Config/Secrets.xcconfig | tail -n 1)"
  [ -n "$xc_team" ] && [ "$xc_team" = "$TEAM_ID" ] || fail "DEVELOPMENT_TEAM in SECRETS_XCCONFIG_BASE64 does not equal the TEAM_ID secret."
  echo "Signing and configuration ready."
}

cleanup() {
  # Every command may find nothing to do (an earlier step failed): keep going.
  set +e
  if [ -f "$CI_DIR/keychains.txt" ]; then
    # shellcheck disable=SC2046
    security list-keychains -d user -s $(cat "$CI_DIR/keychains.txt")
  fi
  security delete-keychain "$KEYCHAIN" 2>/dev/null
  if [ -f "$CI_DIR/profile-paths.txt" ]; then
    while IFS= read -r recorded; do
      [ -z "$recorded" ] || rm -f "$recorded"
    done < "$CI_DIR/profile-paths.txt"
  fi
  rm -rf "$CI_DIR"
  rm -f ios/App/GoogleService-Info-Stage.plist ios/App/GoogleService-Info.plist ios/Config/Secrets.xcconfig
  echo "Signing material removed."
  return 0
}

case "${1:-}" in
  setup) shift; setup "$@" ;;
  cleanup) cleanup ;;
  *) fail "Usage: ci-signing.sh <setup <stage|production>|cleanup>" ;;
esac

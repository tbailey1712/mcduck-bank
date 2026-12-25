#!/bin/bash
# Tests the release check functions in scripts/release-checks.sh on made-up values. Touches no archive, no network.
# Usage: scripts/test-release-checks.sh
set -u
cd "$(dirname "$0")"
# shellcheck source=release-checks.sh
. ./release-checks.sh

FAILS=0
# expect <label> <expected word, or "ok"> <state> <value>
expect() {
  local label="$1" want="$2" state="$3" value="$4" got rc=0
  got="$(sentry_dsn_problem "$state" "$value")" || rc=$?
  if [ "$want" = ok ]; then
    [ "$rc" = 0 ] && [ -z "$got" ] || { echo "FAIL: $label (expected ok, got '$got' rc $rc)"; FAILS=$((FAILS + 1)); return; }
  else
    [ "$rc" != 0 ] && [ "$got" = "$want" ] || { echo "FAIL: $label (expected '$want', got '$got' rc $rc)"; FAILS=$((FAILS + 1)); return; }
  fi
  echo "ok:   $label"
}

expect "well formed"                     ok        present "https://abc123@o1.ingest.example.com/42"
expect "well formed, long project id"    ok        present "https://k@sentry.example.com/4500000000"
expect "key absent from the plist"       missing   missing ""
expect "empty"                           empty     present ""
expect "comment ate the rest (https:)"   malformed present "https:"
expect "slashes lost"                    malformed present "https:abc@host.example.com/1"
expect "single slash"                    malformed present "https:/abc@host.example.com/1"
expect "http, not https"                 malformed present "http://abc@host.example.com/1"
expect "no key"                          malformed present "https://@host.example.com/1"
expect "no at sign"                      malformed present "https://host.example.com/1"
expect "no host"                         malformed present "https://abc@/1"
expect "no project id"                   malformed present "https://abc@host.example.com/"
expect "no path"                         malformed present "https://abc@host.example.com"
expect "project id not digits"           malformed present "https://abc@host.example.com/x1"
expect "trailing path"                   malformed present "https://abc@host.example.com/1/2"
expect "space inside"                    malformed present "https://ab c@host.example.com/1"
expect "trailing space"                  malformed present "https://abc@host.example.com/1 "
expect "leading space"                   malformed present " https://abc@host.example.com/1"
expect "trailing newline"                malformed present "$(printf 'https://abc@host.example.com/1\n')x"
expect "unexpanded variable"             malformed present '$(SENTRY_DSN_STAGE)'
expect "unexpanded in key"               malformed present 'https://$(KEY)@host.example.com/1'
expect "unexpanded in host"              malformed present 'https://abc@$(HOST)/1'
expect "the placeholder word"            malformed present "?"
expect "non-ASCII digits"                malformed present "https://abc@host.example.com/$(printf '\xd9\xa1')"

# The message never carries the value.
secret="https://topsecretkey@host.example.com/x"
out="$(sentry_dsn_failure_message "Stage" "$(sentry_dsn_problem present "$secret")" 2>&1)"
case "$out" in
  *topsecretkey*|*host.example.com*) echo "FAIL: message prints the value"; FAILS=$((FAILS + 1)) ;;
  *malformed*|*"not of the form"*) echo "ok:   message names the check and hides the value" ;;
  *) echo "FAIL: message names no check: $out"; FAILS=$((FAILS + 1)) ;;
esac

if [ "$FAILS" -ne 0 ]; then echo "$FAILS failed"; exit 1; fi
echo "All release check tests passed."

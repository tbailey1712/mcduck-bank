#!/bin/bash
# Release checks shared by archive.sh and tested by test-release-checks.sh. Source it; it runs nothing by itself.
# Works with bash 3.2 (macOS). Nothing here ever prints the value it checks.

# sentry_dsn_problem <present|missing> <value>
# Prints nothing and returns 0 when the value is https://<key>@<host>/<digits>.
# Otherwise prints one word (missing, empty or malformed) and returns 1.
sentry_dsn_problem() {
  local state="$1" value="$2" LC_ALL=C
  if [ "$state" != present ]; then echo missing; return 1; fi
  if [ -z "$value" ]; then echo empty; return 1; fi
  # Key and host are non-empty with no space, '@' or '/'; no unexpanded $( ); the project id is ASCII digits only.
  local form='^https://[^@/[:space:]]+@[^@/[:space:]]+/[0-9]+$'
  case "$value" in *'$('*) echo malformed; return 1 ;; esac
  if [[ "$value" =~ $form ]]; then return 0; fi
  echo malformed; return 1
}

# sentry_dsn_failure_message <Stage|Production> <missing|empty|malformed>: the line archive.sh prints. No value in it.
sentry_dsn_failure_message() {
  local what
  case "$2" in
    missing) what="the SentryDSN key is missing from the app's Info.plist" ;;
    empty) what="the Sentry DSN is empty" ;;
    *) what="the Sentry DSN is malformed (not of the form https://<key>@<host>/<digits>)" ;;
  esac
  echo "Archive check FAILED: $what in the $1 archive. The value is not shown. Check SENTRY_DSN_$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]') in Config/Secrets.xcconfig (write https:/\$()/key@host/1: in an xcconfig // starts a comment)."
}

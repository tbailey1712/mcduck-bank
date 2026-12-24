#!/usr/bin/env bash
# Emergency rollback of the server to an older commit of main, deployed by hand. See "Emergency rollback" in
# server/DEPLOY.md before using it.
#
#   bash rollback.sh <40-hex commit> --project <mcduck-bank-2027 | mcduck-bank-2027-stage>
#
# Run it from your own checkout of the repository, from the copy on origin/main (DEPLOY.md gives the two lines), never
# from the old commit. It works in a fresh detached copy of the commit in a temporary directory, so nothing of yours is
# switched or cleaned and your working changes cannot reach production. It prints neither the env file nor any secret.
# Whatever happens, the copy, the copied env file and the temporary directory are removed on the way out, and the LAST
# line is either
#   ROLLBACK OK: <project> runs <commit>              (exit 0)
#   ROLLBACK FAILED at <step>: <what is live now, first action>   (non-zero exit)
# It is safe to run again after any failure: each step is repeatable.
# Needs bash, git, node, npm, firebase and gcloud (logged in). Written for bash 3.2 (macOS).
set -euo pipefail
# Character ranges such as [a-f] follow the locale's collation in bash 3.2 (they can match capital letters). Pin it.
export LC_ALL=C

STEP="arguments"
OK=0
TMP=""
WT=""
ENV_COPY=""
ROOT=""
PROJECT=""
COMMIT=""

# What is live, and the first action, for the step that was running when the script stopped.
live_note() {
  case "$STEP" in
    checkout) echo "nothing was changed; first action: cd into your checkout of the repository (the folder that holds server/) and run this script again" ;;
    arguments) echo "nothing was changed; first action: give a full 40-character lowercase commit and --project mcduck-bank-2027 or mcduck-bank-2027-stage" ;;
    fetch|commit|copy|env-file|script-copies|dependencies|precheck)
      echo "nothing was deployed, production is unchanged; first action: fix the cause printed above, then run this script again" ;;
    confirmation) echo "nothing was deployed; first action: run this script again and type the project id exactly to go on" ;;
    deploy-indexes) echo "nothing of the rollback is live yet (an index may have started to build); first action: read the error above, then run this script again" ;;
    deploy-functions) echo "the indexes of the commit are live, the functions may be part-updated, the rules are unchanged; first action: run 'gcloud functions list --v2 --project $PROJECT' to see them, then run this script again (if the error says an account does not exist, see 'Functions run as functions-runtime' in server/DEPLOY.md)" ;;
    deploy-rules) echo "the indexes and functions are the commit's, the rules are still the old ones; first action: run this script again (it repeats the rules deploy)" ;;
    align) echo "the indexes, functions and rules are the commit's but scheduled jobs may still call their functions as the old account; first action: run this script again" ;;
    verify) echo "everything was deployed and aligned but the check found problems, so the project may be half-updated; first action: read the problem lines above, then run this script again" ;;
    cleanup) echo "the rollback itself finished but the temporary copy could not be removed (it holds the env file); first action: remove the directory printed above by hand" ;;
    *) echo "unknown; first action: run 'gcloud functions list --v2 --project $PROJECT' and compare it with the commit, then run this script again" ;;
  esac
}

cleanup() {
  rc=$?
  # A second Ctrl-C (or a closed terminal) while cleaning up must not leave the env copy behind. Ignored signals are
  # inherited by the programs started below, so git is not cut off either.
  trap '' INT TERM HUP
  trap - EXIT
  set +e
  [ -n "$ENV_COPY" ] && rm -f "$ENV_COPY"
  if [ -n "$WT" ] && [ -n "$ROOT" ]; then
    # If git cannot remove it, removing the directory is enough; a stale entry in git's list is harmless (git prunes it
    # itself, and nothing here depends on the list) and is not a failure.
    (cd "$ROOT" && git worktree remove --force "$WT" >/dev/null 2>&1)
    [ -e "$WT" ] && rm -rf "$WT"
  fi
  [ -n "$TMP" ] && rm -rf "$TMP"
  if [ -n "$ENV_COPY" ] && [ -e "$ENV_COPY" ]; then
    echo "The copied env file is still there: $ENV_COPY"; STEP="cleanup"; rc=1
  elif [ -n "$TMP" ] && [ -e "$TMP" ]; then
    echo "The temporary directory is still there: $TMP"; STEP="cleanup"; rc=1
  fi
  if [ "$rc" -eq 0 ] && [ "$OK" -eq 1 ]; then
    echo "ROLLBACK OK: $PROJECT runs $COMMIT"
    exit 0
  fi
  [ "$rc" -eq 0 ] && rc=1
  echo "ROLLBACK FAILED at $STEP: $(live_note)"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

stop() { echo "STOP: $*"; exit 1; }

# ---- arguments ----
[ "$#" -eq 3 ] && [ "$2" = "--project" ] || { echo "usage: bash rollback.sh <40-hex commit> --project <mcduck-bank-2027|mcduck-bank-2027-stage>"; exit 2; }
COMMIT="$1"
PROJECT="$3"
case "$PROJECT" in
  mcduck-bank-2027) SCHEDULES="enabled" ;;
  mcduck-bank-2027-stage) SCHEDULES="paused" ;;
  *) echo "STOP: the project must be mcduck-bank-2027 or mcduck-bank-2027-stage"; PROJECT="(refused)"; exit 2 ;;
esac
case "$COMMIT" in
  *[!0123456789abcdef]*) echo "STOP: the commit must be the full 40 characters, lowercase hex"; exit 2 ;;
esac
[ "${#COMMIT}" -eq 40 ] || { echo "STOP: the commit must be the full 40 characters, lowercase hex"; exit 2; }

STEP="checkout"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || { ROOT=""; stop "run this from inside your checkout of the repository"; }
cd "$ROOT"

# ---- the commit must be on origin/main ----
STEP="fetch"
git fetch origin main >/dev/null 2>&1 || stop "git fetch origin main failed"
echo "FETCH: OK"
STEP="commit"
git cat-file -e "$COMMIT^{commit}" 2>/dev/null || stop "that commit is not known here, so it is not on origin/main"
git merge-base --is-ancestor "$COMMIT" origin/main 2>/dev/null || stop "that commit is not on origin/main"
echo "ON MAIN: OK"

# ---- the copy, in its own temporary directory ----
STEP="copy"
TMP="$(mktemp -d)" || stop "could not make a temporary directory"
WT="$TMP/rollback"
git worktree add --detach "$WT" "$COMMIT" >/dev/null 2>&1 || stop "could not create the copy at that commit"
[ "$(cd "$WT" && git rev-parse HEAD)" = "$COMMIT" ] || stop "the copy is not at the commit you gave"
echo "COPY: OK"

STEP="env-file"
SRC_ENV="$ROOT/server/functions/.env.$PROJECT"
[ -f "$SRC_ENV" ] || stop "server/functions/.env.$PROJECT is missing in your checkout"
ENV_COPY="$WT/server/functions/.env.$PROJECT"
cp "$SRC_ENV" "$ENV_COPY" 2>/dev/null || stop "could not copy server/functions/.env.$PROJECT"
chmod 600 "$ENV_COPY" 2>/dev/null || true
echo "ENV FILE: OK (not printed)"

# The checks run from origin/main's scripts: an older commit's may lack --precheck-removed or not exist at all.
STEP="script-copies"
CHECK="$TMP/verify-deploy.js"
ALIGN="$TMP/align-schedules.js"
git show origin/main:server/functions/scripts/verify-deploy.js > "$CHECK" 2>/dev/null && [ -s "$CHECK" ] || stop "could not read verify-deploy.js from origin/main"
git show origin/main:server/functions/scripts/align-schedules.js > "$ALIGN" 2>/dev/null && [ -s "$ALIGN" ] || stop "could not read align-schedules.js from origin/main"
echo "SCRIPT COPIES: OK"

STEP="dependencies"
(cd "$WT" && npm ci --prefix server/functions >/dev/null) || stop "dependencies did not install"
echo "DEPENDENCIES: OK"

STEP="precheck"
(cd "$WT" && node "$CHECK" --project "$PROJECT" --precheck-removed --index server/functions/index.js) || stop "the pre-deploy check refused; do not deploy"
echo "PRECHECK: OK"

# ---- the owner decides ----
STEP="confirmation"
echo ""
echo "About to roll the server back:"
echo "  commit:  $COMMIT"
echo "  subject: $(git log -1 --format=%s "$COMMIT" | tr -d '\000-\037')"
echo "  project: $PROJECT"
printf 'Type the project id to deploy, anything else stops: '
TYPED=""
IFS= read -r TYPED || true
echo ""
[ "$TYPED" = "$PROJECT" ] || stop "what you typed is not the project id"

# ---- deploy: indexes, functions, rules, then align, then verify; the first failure stops everything ----
STEP="deploy-indexes"
(cd "$WT/server" && firebase deploy --only firestore:indexes --project "$PROJECT") || stop "the indexes deploy failed"
STEP="deploy-functions"
(cd "$WT/server" && firebase deploy --only functions --project "$PROJECT") || stop "the functions deploy failed"
STEP="deploy-rules"
(cd "$WT/server" && firebase deploy --only firestore:rules --project "$PROJECT") || stop "the rules deploy failed"
STEP="align"
(cd "$WT" && node "$ALIGN" --project "$PROJECT" --index server/functions/index.js) || stop "aligning the scheduled jobs failed"
STEP="verify"
(cd "$WT" && node "$CHECK" --project "$PROJECT" --schedules "$SCHEDULES" --index server/functions/index.js) || stop "the verify failed"
OK=1
exit 0

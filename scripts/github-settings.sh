#!/usr/bin/env bash
# Applies the repository's GitHub settings with the `gh` CLI of whoever runs it.
#
#   scripts/github-settings.sh            dry run (default): reads settings, prints every change it would make
#   scripts/github-settings.sh --apply    makes the changes, then reads them back (summary below)
#   scripts/github-settings.sh --verify   reads the settings back and checks them; changes nothing
#
# Order matters: environments (with their branch/tag policies and reviewers) are protected FIRST, then the Actions
# settings, then the rulesets. A failure at a later call therefore leaves the environments already protected.
# Nothing in server/DEPLOY.md's secrets step may be run before --apply has succeeded and the summary shows OK.
#
# Idempotent: every write is a PUT of the wanted state, or a create-if-missing / update-by-id.
# Prints the name of each API call. Sets no secrets and no variables (see server/DEPLOY.md).
# Never touches the existing ruleset "ProtectBranch": only the two rulesets named below are created or updated.
# Needs `gh auth login` as a repository admin. Set REPO=owner/name to target another repository.
set -euo pipefail

REPO="${REPO:-tbailey1712/mcduck-bank}"
MAIN_RULESET="main-requires-pull-request-and-checks"
TAG_RULESET="version-tags-admin-only"
APPLY=0
# Required status checks on main, comma separated, used by both --apply and --verify. Add app here once it has
# passed on a hosted runner (see server/DEPLOY.md).
REQUIRED_CHECKS="server,terraform"

case "${1:-}" in
  "") ;;
  --apply) APPLY=1 ;;
  --dry-run) ;;
  --verify) VERIFY_ONLY=1 ;;
  *) echo "usage: $0 [--apply | --verify]" >&2; exit 2 ;;
esac
VERIFY_ONLY="${VERIFY_ONLY:-0}"

if [ "$VERIFY_ONLY" -eq 1 ]; then echo "== VERIFY $REPO (reads only) =="
elif [ "$APPLY" -eq 1 ]; then echo "== APPLYING to $REPO =="
else echo "== DRY RUN for $REPO (reads only; pass --apply to change anything) =="; fi

# read PATH [gh api args...]: always performed.
read_api() {
  local path=$1; shift
  echo "API read   GET $path" >&2
  gh api "$path" "$@"
}

# write METHOD PATH [JSON on stdin]: performed only with --apply.
write_api() {
  local method=$1 path=$2 body
  body=$(cat)
  if [ "$APPLY" -eq 1 ]; then
    echo "API write  $method $path"
    if [ -n "$body" ]; then printf '%s' "$body" | gh api -X "$method" "$path" --input - >/dev/null
    else gh api -X "$method" "$path" >/dev/null; fi
  else
    echo "WOULD call $method $path"
    [ -n "$body" ] && printf '%s\n' "$body" | sed 's/^/    /'
  fi
  return 0
}

# api_exists PATH: 0 if it exists, 1 on HTTP 404, anything else aborts the script.
api_exists() {
  local out
  echo "API read   GET $1 (existence check)" >&2
  if out=$(gh api "$1" 2>&1 >/dev/null); then return 0; fi
  case "$out" in
    *"HTTP 404"*) return 1 ;;
    *) echo "error: unexpected failure reading $1: $out" >&2; exit 1 ;;
  esac
}

# env_setup NAME KIND PATTERN REVIEWER(yes|no)
# The environment PUT REPLACES the reviewer list, by design: re-running the script restores exactly the wanted
# reviewers (none, or the authenticated user) and removes any other.
env_setup() {
  local name=$1 kind=$2 pattern=$3 reviewer=$4 reviewers='[]'
  [ "$reviewer" = yes ] && reviewers="[{\"type\":\"User\",\"id\":$USER_ID}]"
  echo "-- Environment $name: $kind $pattern only, reviewer: $reviewer"
  write_api PUT "/repos/$REPO/environments/$name" <<JSON
{"wait_timer": 0, "prevent_self_review": false, "reviewers": $reviewers,
 "deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
JSON
  local existing="" found=0 pid ptype pname
  if api_exists "/repos/$REPO/environments/$name"; then
    existing=$(read_api "/repos/$REPO/environments/$name/deployment-branch-policies" \
      --jq '.branch_policies[] | "\(.id)\t\(.type // "branch")\t\(.name)"')
  else
    echo "   (environment does not exist yet; its policy list would start empty)"
  fi
  while IFS=$'\t' read -r pid ptype pname; do
    [ -z "$pid" ] && continue
    if [ "$ptype" = "$kind" ] && [ "$pname" = "$pattern" ]; then found=1
    else write_api DELETE "/repos/$REPO/environments/$name/deployment-branch-policies/$pid" </dev/null; fi
  done <<<"$existing"
  if [ "$found" -eq 0 ]; then
    write_api POST "/repos/$REPO/environments/$name/deployment-branch-policies" <<JSON
{"name": "$pattern", "type": "$kind"}
JSON
  fi
}

# verify_env NAME KIND PATTERN REVIEWER_COUNT: reads back and prints one line; sets BAD=1 on a mismatch.
verify_env() {
  local name=$1 kind=$2 pattern=$3 want=$4 got custom policies
  got=$(read_api "/repos/$REPO/environments/$name" \
    --jq '[.protection_rules[]? | select(.type == "required_reviewers") | .reviewers | length] | add // 0')
  custom=$(read_api "/repos/$REPO/environments/$name" --jq '.deployment_branch_policy.custom_branch_policies')
  policies=$(read_api "/repos/$REPO/environments/$name/deployment-branch-policies" \
    --jq '[.branch_policies[] | "\(.type // "branch"):\(.name)"] | sort | join(",")')
  if [ "$got" = "$want" ] && [ "$policies" = "$kind:$pattern" ] && [ "$custom" = "true" ]; then
    echo "OK        environment $name: custom-branch-policies $custom, policy names [$policies], reviewers $got"
  else
    echo "MISMATCH  environment $name: custom-branch-policies $custom (want true), policy names [$policies] (want $kind:$pattern), reviewers $got (want $want)"; BAD=1
  fi
}

# verify_ruleset NAME WANTED_CHECKS(comma list, may be empty) WANTED_BYPASS_COUNT
verify_ruleset() {
  local name=$1 want_checks=$2 want_bypass=$3 id enforcement checks bypass
  id=$(read_api "/repos/$REPO/rulesets" --jq ".[] | select(.name == \"$name\") | .id")
  if [ -z "$id" ]; then echo "MISMATCH  ruleset $name: missing"; BAD=1; return 0; fi
  enforcement=$(read_api "/repos/$REPO/rulesets/$id" --jq '.enforcement')
  checks=$(read_api "/repos/$REPO/rulesets/$id" \
    --jq '[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context] | sort | join(",")')
  bypass=$(read_api "/repos/$REPO/rulesets/$id" --jq '.bypass_actors | length')
  want_checks=$(printf '%s' "$want_checks" | tr ',' '\n' | sort | paste -sd, -)
  if [ "$enforcement" = "active" ] && [ "$checks" = "$want_checks" ] && [ "$bypass" = "$want_bypass" ]; then
    echo "OK        ruleset $name: enforcement $enforcement, required checks [$checks], bypass actors $bypass"
  else
    echo "MISMATCH  ruleset $name: enforcement $enforcement (want active), required checks [$checks] (want [$want_checks]), bypass actors $bypass (want $want_bypass)"; BAD=1
  fi
}

verify_all() {
  BAD=0
  echo "== Read-back =="
  verify_env staging branch main 0
  verify_env production branch main 1
  verify_env app-release tag 'v*' 0
  verify_env app-release-production tag 'v*' 1
  local tok
  tok=$(read_api "/repos/$REPO/actions/permissions/workflow" \
    --jq '"default_workflow_permissions=\(.default_workflow_permissions) can_approve_pull_request_reviews=\(.can_approve_pull_request_reviews)"')
  if [ "$tok" = "default_workflow_permissions=read can_approve_pull_request_reviews=false" ]; then echo "OK        $tok"
  else echo "MISMATCH  $tok"; BAD=1; fi
  local fork
  fork=$(read_api "/repos/$REPO/actions/permissions/fork-pr-contributor-approval" --jq '.approval_policy')
  if [ "$fork" = "all_external_contributors" ]; then echo "OK        fork pull request approval policy: $fork"
  else echo "MISMATCH  fork pull request approval policy: $fork (want all_external_contributors)"; BAD=1; fi
  verify_ruleset "$MAIN_RULESET" "$REQUIRED_CHECKS" 0
  verify_ruleset "$TAG_RULESET" "" 1
  if [ "$BAD" -eq 0 ]; then echo "== all protections in place =="; else echo "== NOT SAFE: fix the MISMATCH lines, then re-run --apply =="; return 1; fi
}

# --- the authenticated user (required reviewer), looked up now, never hard-coded
USER_ID=$(read_api /user --jq .id)
case "$USER_ID" in ''|*[!0-9]*) echo "could not read the authenticated user id" >&2; exit 1 ;; esac

if [ "$VERIFY_ONLY" -eq 1 ]; then verify_all; exit $?; fi

# --- 1. environments first
env_setup staging branch main no
env_setup production branch main yes
env_setup app-release tag 'v*' no
env_setup app-release-production tag 'v*' yes

# --- 2. Actions settings
echo "-- Actions: read-only workflow token, Actions cannot approve pull requests"
write_api PUT "/repos/$REPO/actions/permissions/workflow" <<'JSON'
{"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}
JSON

echo "-- Actions: fork pull request workflows need approval for all outside collaborators"
write_api PUT "/repos/$REPO/actions/permissions/fork-pr-contributor-approval" <<'JSON'
{"approval_policy":"all_external_contributors"}
JSON

# --- 3. rulesets (created or updated by name; ProtectBranch is never listed in the lookup below)
ruleset_id() { # name -> id or empty
  read_api "/repos/$REPO/rulesets" --jq ".[] | select(.name == \"$1\") | .id"
}

upsert_ruleset() { # name, JSON on stdin
  local name=$1 id body
  body=$(cat)
  id=$(ruleset_id "$name")
  if [ -n "$id" ]; then
    printf '%s' "$body" | write_api PUT "/repos/$REPO/rulesets/$id"
  else
    printf '%s' "$body" | write_api POST "/repos/$REPO/rulesets"
  fi
}

CHECKS_JSON=$(printf '%s' "$REQUIRED_CHECKS" | awk -F, '{ printf "["; for (i = 1; i <= NF; i++) printf "%s{\"context\": \"%s\"}", (i > 1 ? "," : ""), $i; printf "]" }')
echo "-- Ruleset $MAIN_RULESET: pull request (no required approvals) and checks $REQUIRED_CHECKS on main"
upsert_ruleset "$MAIN_RULESET" <<JSON
{
  "name": "$MAIN_RULESET",
  "target": "branch",
  "enforcement": "active",
  "bypass_actors": [],
  "conditions": {"ref_name": {"include": ["refs/heads/main"], "exclude": []}},
  "rules": [
    {"type": "pull_request", "parameters": {
      "required_approving_review_count": 0,
      "dismiss_stale_reviews_on_push": false,
      "require_code_owner_review": false,
      "require_last_push_approval": false,
      "required_review_thread_resolution": false}},
    {"type": "required_status_checks", "parameters": {
      "strict_required_status_checks_policy": false,
      "required_status_checks": $CHECKS_JSON}}
  ]
}
JSON

echo "-- Ruleset $TAG_RULESET: only repository admins may create, update or delete v* tags"
# actor_id 5 is GitHub's built-in "Admin" repository role (a role id, not a person).
upsert_ruleset "$TAG_RULESET" <<JSON
{
  "name": "$TAG_RULESET",
  "target": "tag",
  "enforcement": "active",
  "bypass_actors": [{"actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": "always"}],
  "conditions": {"ref_name": {"include": ["refs/tags/v*"], "exclude": []}},
  "rules": [{"type": "creation"}, {"type": "update"}, {"type": "deletion"}]
}
JSON

if [ "$APPLY" -eq 1 ]; then
  verify_all
else
  echo "== dry run: nothing was changed =="
fi

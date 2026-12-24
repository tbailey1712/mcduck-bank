#!/usr/bin/env bash
# Applies the repository's GitHub settings with the `gh` CLI of whoever runs it.
#
#   scripts/github-settings.sh            dry run (default): reads settings, prints every change it would make
#   scripts/github-settings.sh --apply    makes the changes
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

case "${1:-}" in
  "") ;;
  --apply) APPLY=1 ;;
  --dry-run) ;;
  *) echo "usage: $0 [--apply]" >&2; exit 2 ;;
esac

if [ "$APPLY" -eq 1 ]; then echo "== APPLYING to $REPO =="; else echo "== DRY RUN for $REPO (reads only; pass --apply to change anything) =="; fi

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

# --- the authenticated user (required reviewer), looked up now, never hard-coded
USER_ID=$(read_api /user --jq .id)
case "$USER_ID" in ''|*[!0-9]*) echo "could not read the authenticated user id" >&2; exit 1 ;; esac

# --- Actions settings
echo "-- Actions: read-only workflow token, Actions cannot approve pull requests"
write_api PUT "/repos/$REPO/actions/permissions/workflow" <<'JSON'
{"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}
JSON

echo "-- Actions: fork pull request workflows need approval for all outside collaborators"
write_api PUT "/repos/$REPO/actions/permissions/fork-pr-contributor-approval" <<'JSON'
{"approval_policy":"all_external_contributors"}
JSON

# --- rulesets (created or updated by name; ProtectBranch is never listed in the lookup below)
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

echo "-- Ruleset $MAIN_RULESET: pull request (no required approvals) and checks server, app, terraform on main"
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
      "required_status_checks": [
        {"context": "server"},
        {"context": "app"},
        {"context": "terraform"}]}}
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

# --- environments
# env_setup NAME KIND PATTERN REVIEWER(yes|no)
env_setup() {
  local name=$1 kind=$2 pattern=$3 reviewer=$4 reviewers='[]'
  [ "$reviewer" = yes ] && reviewers="[{\"type\":\"User\",\"id\":$USER_ID}]"
  echo "-- Environment $name: $kind $pattern only, reviewer: $reviewer"
  write_api PUT "/repos/$REPO/environments/$name" <<JSON
{"wait_timer": 0, "prevent_self_review": false, "reviewers": $reviewers,
 "deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
JSON
  local existing found=0 pid ptype pname
  echo "API read   GET /repos/$REPO/environments/$name (existence check)" >&2
  if [ "$APPLY" -eq 0 ] && ! gh api "/repos/$REPO/environments/$name" >/dev/null 2>&1; then
    echo "   (environment does not exist yet; its policy list would start empty)"
    existing=""
  else
    existing=$(read_api "/repos/$REPO/environments/$name/deployment-branch-policies" \
      --jq '.branch_policies[] | "\(.id)\t\(.type // "branch")\t\(.name)"')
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

env_setup staging branch main no
env_setup production branch main yes
env_setup app-release tag 'v*' no
env_setup app-release-production tag 'v*' yes

echo "== done ($([ "$APPLY" -eq 1 ] && echo applied || echo "dry run: nothing was changed")) =="

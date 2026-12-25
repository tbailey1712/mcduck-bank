#!/usr/bin/env bash
# Runs from server/functions. Verifies the deployed project: staging with schedules paused, production enabled.
# --allow-pause is never passed. With a previous successful deployment, the ancestor check runs here too.
set -euo pipefail
: "${GCP_PROJECT_ID:?}" "${SCHEDULES:?}" "${GITHUB_SHA:?}"
args=(--project "$GCP_PROJECT_ID" --schedules "$SCHEDULES")
if [ -n "${LAST_DEPLOYED:-}" ]; then
  args+=(--last-deployed "$LAST_DEPLOYED" --this "$GITHUB_SHA")
fi
node scripts/verify-deploy.js "${args[@]}" 2>&1 | sed -E -u 's/[0-9]{10,}/<digits>/g'

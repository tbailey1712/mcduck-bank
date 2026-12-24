#!/usr/bin/env bash
# Deploys rules, indexes and functions from server/ to $GCP_PROJECT_ID.
#   DEPLOY_FORCE=true   adds --force (staging): the CLI then also deletes functions removed from source and indexes
#                       missing from the index file, and sets the artifact cleanup policy without asking.
#   DEPLOY_FORCE=false  no --force (production): the CLI deletes nothing unattended. See server/DEPLOY.md.
# There is deliberately no default: the caller must choose.
# Runs the deploy at most twice. The output is filtered because the Actions logs are public: URLs are removed and any
# run of 10 or more digits (project numbers) is masked. Every other line, including all success, warning and error
# lines, is kept. No `set -x`, and the parameter file is never printed.
set -uo pipefail
: "${GCP_PROJECT_ID:?}"
case "${DEPLOY_FORCE:-}" in
  true) force_args=(--force) ;;
  false) force_args=() ;;
  *) echo "DEPLOY_FORCE must be true or false" >&2; exit 2 ;;
esac

filter() {
  sed -E -u \
    -e 's#[A-Za-z][A-Za-z0-9+.-]*://[^[:space:]"'"'"'<>)]+#<url>#g' \
    -e 's/[0-9]{10,}/<digits>/g'
}

deploy_once() {
  (
    cd server || exit 1
    firebase deploy --only firestore:rules,firestore:indexes,functions \
      --project "$GCP_PROJECT_ID" --non-interactive ${force_args[@]+"${force_args[@]}"} 2>&1 | filter
    exit "${PIPESTATUS[0]}"
  )
}

if deploy_once; then
  exit 0
fi
echo "::warning::The first deploy attempt failed; running the same command once more."
if deploy_once; then
  exit 0
fi
echo "::error::The deploy failed twice. See server/DEPLOY.md, section 'When a deploy fails twice'."
exit 1

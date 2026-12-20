#!/bin/bash
# Usage: with-emulators.sh <command...>
# Starts the Auth (9099), Firestore (8181) and Functions (5001) emulators for the project demo-mcduck under the
# same isolation as server/functions/test/e2e/run.js (empty config dirs, no credentials, login pre-check),
# seeds them (server/functions/test/e2e/seed-app.js), runs the command, then stops the emulators it started.
# Refuses to start if one of the ports is in use. Fails if the emulator log shows contact with a real service.
# Exit code: the command's, or 1 on any harness failure.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
export PATH="/opt/homebrew/opt/openjdk@21/bin:$PATH"
exec npx -y -p node@22 -- node "$HERE/with-emulators.js" "$@"

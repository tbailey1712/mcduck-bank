#!/usr/bin/env bash
# Writes server/functions/.env.<project id>, which the Firebase CLI reads for the two string params.
# Values come from the environment; nothing is echoed. The file is removed by an always() step.
set -euo pipefail
umask 077
: "${GCP_PROJECT_ID:?}" "${FROM_EMAIL:?}" "${DEFAULT_BANK_ID:?}"
for v in FROM_EMAIL DEFAULT_BANK_ID; do
  case "${!v}" in
    *$'\n'*|*$'\r'*|*'"'*|*'\'*|*'$'*|*'`'*)
      echo "$v contains a character that cannot be written safely to the parameter file (newline, quote, backslash, dollar or backtick)" >&2
      exit 1 ;;
  esac
done
file="server/functions/.env.${GCP_PROJECT_ID}"
printf 'FROM_EMAIL="%s"\nDEFAULT_BANK_ID="%s"\n' "$FROM_EMAIL" "$DEFAULT_BANK_ID" > "$file"
echo "wrote the parameter file for ${GCP_PROJECT_ID}"

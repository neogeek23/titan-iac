#!/usr/bin/env bash
set -euo pipefail

# Manual-only helper to clean Vaultwarden test users and invites from Postgres.
#
# Usage (dry-run):
#   scripts/test_vaultwarden_user_cleanup.sh --prefix e2e-
#
# Usage (apply):
#   scripts/test_vaultwarden_user_cleanup.sh --prefix e2e- --apply --confirm e2e-

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"

python3 "${SCRIPT_DIR}/test_vaultwarden_user_cleanup.py" "$@"


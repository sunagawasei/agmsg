#!/usr/bin/env bash
set -euo pipefail
# worker-should-exit.sh <team> <name> <bridge_pid> [exit|fence|in-use]: exit 0
# when the bridge must stop (in-use: 10 when the team is free) (ADR 0010). Both bridges run it as a separate process so that
# its libraries never mix with theirs.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/storage.sh"
agmsg_storage_load
for lib in actas-lock team-lifecycle instance-id session-team pending-teardown worker-lifecycle; do
  # shellcheck disable=SC1090
  source "$SCRIPT_DIR/lib/$lib.sh"
done
case "${4:-exit}" in
  fence) agmsg_worker_fence_stop "${1:?team}" "${2:?name}" "${3:?pid}" ;;
  in-use) agmsg_worker_team_in_use "${1:?team}" ;;
  *) agmsg_worker_should_exit "${1:?team}" "${2:?name}" "${3:?pid}" ;;
esac

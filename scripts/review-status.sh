#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/lib/storage.sh"
source "$SCRIPT_DIR/lib/instance-id.sh"
source "$SCRIPT_DIR/lib/review-status.sh"

client="${1:-}" sid="${2:-}" home="${3:-}"
case "$client" in
  codex) [[ "$home" = /* ]] || exit 2 ;;
  claude) [ -z "$home" ] || exit 2 ;;
  *) exit 2 ;;
esac
_agmsg_review_uuid "$sid" || exit 2
[ -f "$(_agmsg_review_db)" ] || { printf '{}\n'; exit 0; }

# Prefer verified active work when a newer request is queued on the same
# worker. Look only at the newest step in each of this owner's recent loops.
projection="$(_agmsg_review_sql "
  WITH recent AS (
    SELECT id,seq FROM review_loop WHERE client='$client' AND session='$sid'
      AND home=$(_agmsg_review_literal "$home") ORDER BY seq DESC LIMIT 16
  )
  SELECT json_object('state',s.state,'from',s.sender,'to',s.recipient,'phase',s.phase),
    s.state, coalesce(s.pid,''), coalesce(s.generation,''), coalesce(s.proof,''),
    s.at>=unixepoch()-3600 AND r.seq=(SELECT max(seq) FROM recent)
  FROM recent r JOIN review_step s ON s.seq=(
    SELECT seq FROM review_step WHERE loop=r.id ORDER BY seq DESC LIMIT 1
  )
  WHERE s.state='working'
    OR (s.at>=unixepoch()-3600 AND r.seq=(SELECT max(seq) FROM recent))
  ORDER BY r.seq DESC;" -readonly)"

live_generation() {
  local pid="$1" generation="$2" current
  [ -n "$pid" ] && [ -n "$generation" ] || return 1
  current="$(agmsg_pid_start_token "$pid" 2>/dev/null)" || return 1
  [ "$current" = "$generation" ]
}

fallback=""
while IFS=$'\x1f' read -r payload phase pid generation proof latest_fresh; do
  [ -n "$payload" ] || continue
  case "$phase" in
    working)
      case "$proof" in
        */*) ;;
        inflight-record.*)
          if [ -f "$SKILL_DIR/run/$proof" ] && [ ! -L "$SKILL_DIR/run/$proof" ] &&
              live_generation "$pid" "$generation"; then
            printf '%s\n' "$payload"
            exit 0
          fi
          ;;
      esac
      ;;
    sending)
      if live_generation "$pid" "$generation"; then
        printf '%s\n' "$payload"
        exit 0
      fi
      ;;
    *)
      [ -n "$fallback" ] || fallback="$payload"
      continue
      ;;
  esac
  if [ -z "$fallback" ] && [ "$latest_fresh" = 1 ]; then
    fallback="${payload/\"state\":\"$phase\"/\"state\":\"unknown\"}"
  fi
done <<< "$projection"

[ -n "$fallback" ] || fallback='{}'
printf '%s\n' "$fallback"

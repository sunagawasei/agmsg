#!/usr/bin/env bash
# Local, metadata-only projection of explicitly tagged collaboration packets.
[ -z "${_AGMSG_REVIEW_STATUS:-}" ] || return 0
_AGMSG_REVIEW_STATUS=1

_agmsg_review_db() {
  printf '%s/review-status.db' "$(agmsg_storage_dir)"
}

_agmsg_review_literal() {
  local q="'"
  printf "'%s'" "${1//$q/$q$q}"
}

_agmsg_review_sql() {
  local db sql="$1"
  shift
  db="$(_agmsg_review_db)" || return 1
  [ -f "$db" ] || return 1
  printf '%s\n' "$sql" | sqlite3 -batch -bail -separator $'\x1f' "$@" -cmd '.timeout 75' "$db"
}

_agmsg_review_init() {
  local dir
  dir="$(agmsg_storage_dir)" || return 1
  (umask 077
    mkdir -p "$dir" || exit 1
    sqlite3 -batch -bail -cmd '.timeout 75' "$(_agmsg_review_db)" <<'SQL'
CREATE TABLE IF NOT EXISTS review_loop (
  seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE,
  team TEXT NOT NULL, owner TEXT NOT NULL, client TEXT NOT NULL,
  session TEXT NOT NULL, home TEXT NOT NULL,
  created INTEGER NOT NULL DEFAULT (unixepoch())
);
CREATE INDEX IF NOT EXISTS review_owner ON review_loop(client, session, home, seq);
CREATE INDEX IF NOT EXISTS review_created ON review_loop(created);
CREATE TABLE IF NOT EXISTS review_step (
  seq INTEGER PRIMARY KEY AUTOINCREMENT, attempt TEXT NOT NULL UNIQUE,
  loop TEXT NOT NULL, sender TEXT NOT NULL, recipient TEXT NOT NULL,
  phase TEXT NOT NULL, state TEXT NOT NULL,
  pid INTEGER, generation TEXT, proof TEXT, at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS review_step_loop ON review_step(loop, seq);
BEGIN IMMEDIATE;
CREATE TEMP TABLE expired AS
  SELECT id FROM review_loop WHERE created < unixepoch()-86400 ORDER BY created LIMIT 50;
DELETE FROM review_step WHERE loop IN (SELECT id FROM expired);
DELETE FROM review_loop WHERE id IN (SELECT id FROM expired);
COMMIT;
SQL
  )
}

_agmsg_review_uuid() {
  [[ "$1" =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]]
}

# Accept a tag on either of the first two lines to preserve [loop] as a prefix.
agmsg_review_send_begin() {
  local body="$1" team="$2" from="$3" to="$4" line loop phase
  local client="" sid="" home="" registration="" candidate
  local format='^\[agmsg-(review|work):([a-fA-F0-9-]+):(request|relay|result)\]$'
  local first="${body%%$'\n'*}" rest="${body#*$'\n'}"
  AGMSG_REVIEW_ATTEMPT=""
  for line in "$first" "${rest%%$'\n'*}"; do
    [[ "$line" =~ $format ]] || continue
    loop="${BASH_REMATCH[2]}"
    phase="${BASH_REMATCH[3]}"
    if [ "${BASH_REMATCH[1]}" = work ]; then
      phase="work-$phase"
    fi
    break
  done
  [ -n "${loop:-}" ] && _agmsg_review_uuid "$loop" || return 0
  local l t f r latest
  l="$(_agmsg_review_literal "$loop")"
  t="$(_agmsg_review_literal "$team")"
  f="$(_agmsg_review_literal "$from")"
  r="$(_agmsg_review_literal "$to")"
  latest="seq=(SELECT seq FROM review_step WHERE loop=$l ORDER BY seq DESC LIMIT 1)"
  case "$phase" in
    request|work-request)
      if [ "$phase" = request ]; then
        [ "$to" = codex-review ] && [ "$from" != codex-review ] && [ "$from" != finding-triage ] || return 0
      else
        [ "$from" != "$to" ] || return 0
      fi
      [ -z "${CLAUDE_CODE_SESSION_ID:-}" ] || [ -z "${CODEX_THREAD_ID:-}" ] || return 0
      if _agmsg_review_uuid "${CLAUDE_CODE_SESSION_ID:-}"; then
        sid="$CLAUDE_CODE_SESSION_ID"
        [ "$team" = "s-$sid" ] && [ "$from" = claude ] || return 0
        client=claude
      elif _agmsg_review_uuid "${CODEX_THREAD_ID:-}"; then
        sid="$CODEX_THREAD_ID"
        client=codex
        home="$(cd "${CODEX_HOME:-$HOME/.codex}" && pwd -P)" || return 1
      else
        return 0
      fi
      _agmsg_review_init || return 1
      registration="INSERT OR IGNORE INTO review_loop(id,team,owner,client,session,home)
        VALUES ($l,$t,$f,'$client','$sid',$(_agmsg_review_literal "$home"));"
      candidate="owner=$f AND client='$client' AND session='$sid' AND home=$(_agmsg_review_literal "$home")
        AND NOT EXISTS (SELECT 1 FROM review_step WHERE loop=$l)"
      ;;
    relay)
      case "$from/$to" in
        codex-review/finding-triage|finding-triage/codex-review) ;;
        *) return 0 ;;
      esac
      candidate="EXISTS (SELECT 1 FROM review_step WHERE $latest AND recipient=$f
        AND phase IN ('request','relay')
        AND state IN ('sending','waiting','working','unknown'))"
      ;;
    result)
      [ "$from" = finding-triage ] || return 0
      candidate="owner=$r AND EXISTS (SELECT 1 FROM review_step WHERE $latest AND recipient=$f
        AND phase='relay' AND state IN ('sending','waiting','working','unknown'))"
      ;;
    work-result)
      candidate="owner=$r AND EXISTS (SELECT 1 FROM review_step WHERE $latest AND recipient=$f
        AND phase='work-request' AND state IN ('sending','waiting','working','unknown'))"
      ;;
    *) return 0 ;;
  esac

  [ -f "$(_agmsg_review_db)" ] || return 0
  local generation a
  a="$(agmsg_sqlite_uuid7)" || return 1
  # Sandboxed senders may be unable to inspect the process. Only the transient
  # sending display needs that proof. Use the storage acknowledgement to
  # advance the attempt even without a process witness.
  generation="$(agmsg_pid_start_token "$$")" || generation=""
  AGMSG_REVIEW_ATTEMPT="$(_agmsg_review_sql "
    BEGIN IMMEDIATE;
    $registration
    INSERT INTO review_step(attempt,loop,sender,recipient,phase,state,pid,generation,at)
      SELECT '$a',$l,$f,$r,'$phase','sending',$$,$(_agmsg_review_literal "$generation"),unixepoch()
      FROM review_loop WHERE id=$l AND team=$t AND ($candidate)
        AND NOT EXISTS (SELECT 1 FROM review_step WHERE loop=$l AND state='result');
    SELECT attempt FROM review_step WHERE attempt='$a';
    COMMIT;")" || AGMSG_REVIEW_ATTEMPT=""
}

agmsg_review_send_end() {
  local attempt="$1" message="$2"
  _agmsg_review_uuid "$attempt" || return 0
  if [ "$message" = "$attempt" ]; then
    _agmsg_review_sql "UPDATE review_step
      SET state=CASE WHEN phase IN ('result','work-result') THEN 'result' ELSE 'waiting' END, at=unixepoch()
      WHERE attempt='$attempt' AND state='sending';"
  else
    # A failed return from storage does not prove that its transaction rolled back.
    _agmsg_review_sql "UPDATE review_step SET state='unknown', at=unixepoch()
      WHERE attempt='$attempt' AND state='sending';"
  fi
}

agmsg_review_turn() {
  local state="$1" path="$2" child="${3:-}" ids list="" batch
  [ -f "$(_agmsg_review_db)" ] || return 0
  agmsg_inflight_read "$path" || return 0
  for ids in "${AGMSG_INFLIGHT_IDS[@]}"; do
    batch="$(_agmsg_inflight_sql_id_list "$ids")" || return 1
    list="${list:+$list,}$batch"
  done
  [ -n "$list" ] || return 0
  local team worker condition pid generation
  team="$(_agmsg_review_literal "$AGMSG_INFLIGHT_TEAM")"
  worker="$(_agmsg_review_literal "$AGMSG_INFLIGHT_WORKER")"
  condition="attempt IN ($list) AND recipient=$worker
    AND loop IN (SELECT id FROM review_loop WHERE team=$team)"
  case "$state" in
    working)
      pid="$AGMSG_INFLIGHT_BRIDGE_PID"
      generation="$AGMSG_INFLIGHT_BRIDGE_START"
      if [ -n "$child" ]; then
        pid="$child"
        generation="$(agmsg_pid_start_token "$pid")" || return 1
      fi
      _agmsg_review_sql "UPDATE review_step SET state='working', at=unixepoch(),
        pid=$pid, generation=$(_agmsg_review_literal "$generation"),
        proof=$(_agmsg_review_literal "${path##*/}")
        WHERE $condition AND state IN ('sending','waiting');"
      ;;
    unknown|interrupted)
      _agmsg_review_sql "UPDATE review_step SET state='$state', at=unixepoch()
        WHERE $condition AND state IN ('sending','waiting','working');"
      ;;
    *) return 1 ;;
  esac
}

#!/usr/bin/env bash
# Lifecycle of headless session-team workers (ADR 0010): owner evidence, activity
# time, and the "should this bridge exit now?" decision.
#
# The caller sets SKILL_DIR and sources storage, session-team, instance-id,
# team-lifecycle and pending-teardown before using these.

# A turn that just ended may still be relaying to a peer.
AGMSG_WORKER_SETTLE_S=60

agmsg_worker_owner_path() { printf '%s/run/owner.%s' "$SKILL_DIR" "$1"; }
agmsg_worker_activity_path() { printf '%s/run/activity.%s' "$SKILL_DIR" "$1"; }
agmsg_worker_stopping_path() { printf '%s/run/stopping.%s.%s' "$SKILL_DIR" "$1" "$2"; }
agmsg_worker_busy_path() { printf '%s/run/busy.%s.%s' "$SKILL_DIR" "$1" "$2"; }

# A sandboxed worker can write run/, so a predictable name must never be opened
# for writing: it could be a symlink that leads out of the sandbox.
_agmsg_worker_publish() {
  local path="$1" content="$2" tmp
  tmp="$SKILL_DIR/run/.wl.$$.$RANDOM$RANDOM"
  [ ! -d "$path" ] || return 1
  # One exclusive open for create and write. A file that was already there is
  # someone else's and stays.
  ( set -C; printf '%s' "$content" > "$tmp" ) 2>/dev/null || return 1
  if ! mv -f "$tmp" "$path"; then
    rm -f "$tmp"
    return 1
  fi
}

# Record who is using <team> right now. An owner that cannot be identified is
# written as "unknown" so an older owner's death never applies to this caller.
agmsg_worker_owner_write() {
  local team="$1" line=$'unknown\n'
  agmsg_pending_spawn_owner_capture
  if [ "${AGMSG_SPAWN_OWNER_TEAM:-}" = "$team" ]; then
    line="$AGMSG_SPAWN_OWNER_PID"$'\t'"$AGMSG_SPAWN_OWNER_START"$'\t'"${AGMSG_SPAWN_OWNER_INSTANCE%.*}"$'\n'
  fi
  _agmsg_worker_publish "$(agmsg_worker_owner_path "$team")" "$line"
}

# For a spawn that did not go through ensure-headless: claim only the caller's
# own session team, and never take it over from another live owner. A watchdog
# respawn is not a new user.
agmsg_worker_owner_claim() {
  local team="$1" state mine="" rc=0
  [ -z "${AGMSG_WATCHDOG_RESPAWN:-}${AGMSG_WATCHDOG_INTENT_TOKEN:-}" ] || return 0
  agmsg_session_resolve || return 0
  [ "$AGMSG_SESSION_STATE" = ok ] && [ "$AGMSG_SESSION_TEAM" = "$team" ] || return 0
  agmsg_team_lifecycle_lock_acquire "$team" 30 || return 1
  state="$(agmsg_worker_owner_state "$team")"
  case "$state" in
    "alive "*)
      agmsg_pending_spawn_owner_capture
      mine="alive $AGMSG_SPAWN_OWNER_PID $AGMSG_SPAWN_OWNER_START"
      if [ "$state" = "$mine" ]; then
        agmsg_worker_owner_write "$team" || rc=1
      else
        _agmsg_worker_publish "$(agmsg_worker_owner_path "$team")" $'unknown\n' || rc=1
      fi
      ;;
    unknown) ;;
    *) agmsg_worker_owner_write "$team" || rc=1 ;;
  esac
  agmsg_worker_touch "$team" || rc=1
  agmsg_team_lifecycle_lock_release "$team"
  return "$rc"
}

# The session id a session-team name carries.
_agmsg_worker_team_sid() {
  local decoded
  decoded="$(agmsg_session_team_decode "$1")"
  printf '%s' "${decoded#* }"
}

_agmsg_worker_token_ok() {
  local ps_re='^ps:(Mon|Tue|Wed|Thu|Fri|Sat|Sun) (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) +[0-9]{1,2} [0-9]{2}:[0-9]{2}:[0-9]{2} [0-9]{4}$'
  case "$1" in
    proc:*|windows:*) case "${1#*:}" in ''|*[!0-9]*) return 1 ;; esac ;;
    *) [[ "$1" =~ $ps_re ]] ;;
  esac
}

# 0 alive | 1 positively gone | 2 cannot tell.
_agmsg_worker_pid_state() {
  local pid="$1" out
  case "${MSYSTEM:-}" in
    MINGW*|MSYS*|UCRT*|CLANG*)
      out="$(MSYS_NO_PATHCONV=1 tasklist /FI "PID eq $pid" 2>/dev/null)" || return 2
      [ -n "$out" ] || return 2
      printf '%s' "$out" | grep -qw -- "$pid" || return 1
      return 0
      ;;
  esac
  _agmsg_pid_alive_local "$pid" || return 1
}

# Echo none (no record) | unknown | alive <pid> <start> | dead <pid> |
# superseded <pid> (the same process has since moved to another session).
agmsg_worker_owner_state() {
  local path pid="" start="" sid="" cur rc=0 marker now=""
  path="$(agmsg_worker_owner_path "$1")"
  [ -e "$path" ] || [ -L "$path" ] || { printf 'none'; return 0; }
  [ -f "$path" ] && [ ! -L "$path" ] || { printf 'unknown'; return 0; }
  IFS=$'\t' read -r pid start sid < "$path" 2>/dev/null || true
  _agmsg_pid_valid "$pid" || { printf 'unknown'; return 0; }
  [ -n "$sid" ] && [ "$sid" = "$(_agmsg_worker_team_sid "$1")" ] || { printf 'unknown'; return 0; }
  _agmsg_worker_token_ok "$start" || { printf 'unknown'; return 0; }
  _agmsg_worker_pid_state "$pid" || rc=$?
  if [ "$rc" -eq 1 ]; then printf 'dead %s' "$pid"; return 0; fi
  [ "$rc" -eq 0 ] || { printf 'unknown'; return 0; }
  cur="$(agmsg_pid_start_token "$pid" 2>/dev/null)" || { printf 'unknown'; return 0; }
  [ "${cur%%:*}" = "${start%%:*}" ] || { printf 'unknown'; return 0; }
  [ "$cur" = "$start" ] || { printf 'dead %s' "$pid"; return 0; }
  marker="$SKILL_DIR/run/cc-instance.$pid"
  if [ "$marker" -nt "$path" ] && now="$(agmsg_cc_instance_current "$pid")" \
    && [ "${now%.*}" != "$sid" ]; then
    printf 'superseded %s' "$pid"; return 0
  fi
  printf 'alive %s %s' "$pid" "$start"
}

agmsg_worker_touch() { _agmsg_worker_publish "$(agmsg_worker_activity_path "$1")" ""; }

agmsg_worker_busy_set() {
  _agmsg_worker_publish "$(agmsg_worker_busy_path "$1" "$2")" "$2"$'\n'
}

# Activity first: a reader that no longer sees the busy marker sees the time.
agmsg_worker_busy_clear() {
  agmsg_worker_touch "$1" || true
  rm -f "$(agmsg_worker_busy_path "$1" "$2")" 2>/dev/null || true
}

_agmsg_worker_mtime() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null
}

# A turn is running anywhere in the team.
_agmsg_worker_team_busy() {
  local f pid
  for f in "$SKILL_DIR/run/busy.$1."*; do
    [ -e "$f" ] || continue
    pid="${f##*.}"
    case "$pid" in ''|*[!0-9]*) return 0 ;; esac
    _agmsg_pid_alive_local "$pid" && return 0
    rm -f "$f"
  done
  return 1
}

# A worker with a live bridge has unread mail. Anything that cannot be read
# counts as unread. Names come from the team config, because a spawn record can
# be keyed by id.
_agmsg_worker_team_unread() {
  local team="$1" config json names agent rec pid out
  command -v storage_list_unread >/dev/null 2>&1 || return 0
  storage_store_exists "$team" || return 1
  config="$SKILL_DIR/teams/$team/config.json"
  json="$(sed "s/'/''/g" "$config" 2>/dev/null)" || return 0
  names="$(agmsg_sqlite_mem "SELECT key FROM json_each(json_extract('$json', '\$.agents'));" 2>/dev/null)" \
    || return 0
  while IFS= read -r agent; do
    [ -n "$agent" ] || continue
    rec="$(agmsg_spawn_path "$team" "$agent")" || return 0
    [ -f "$rec" ] || continue
    pid=""
    IFS=$'\t' read -r pid _ < "$rec" 2>/dev/null || true
    # Headless workers only: the orchestrator's pane has a record too, and mail
    # it has not read must not keep the workers alive.
    case "$pid" in
      pid:*) _agmsg_pid_alive_local "${pid#pid:}" || continue ;;
      *) continue ;;
    esac
    out="$(storage_list_unread "$team" "$agent" 2>/dev/null)" || return 0
    [ -z "$out" ] || return 0
  done <<< "$names"
  return 1
}

# For another session's recovery, which must not kill work in progress.
# 10 = free; 0 = unread mail, a running turn or activity within the settle time.
agmsg_worker_team_in_use() {
  local team="$1" last
  ! _agmsg_worker_team_unread "$team" || return 0
  ! _agmsg_worker_team_busy "$team" || return 0
  if last="$(_agmsg_worker_mtime "$(agmsg_worker_activity_path "$team")")"; then
    [ $(($(date +%s) - last)) -ge "$AGMSG_WORKER_SETTLE_S" ] || return 0
  fi
  return 10
}

_agmsg_worker_sibling_alive() {
  local sid="$1" rc=0
  [ -n "$sid" ] || return 1
  agmsg_instance_alive "$sid" || rc=$?
  [ "$rc" -ne 1 ]
}

# Echo the reason the team's workers must end, or nothing. Needs the team lock.
_agmsg_worker_exit_reason() {
  local team="$1" rec="$2" owner timeout last spawned now reason=""
  owner="$(agmsg_worker_owner_state "$team")"
  [ "$owner" != none ] || return 0
  timeout="$("$SKILL_DIR/scripts/config.sh" get spawn.idle_timeout 1800 2>/dev/null || echo 1800)"
  case "$timeout" in ''|*[!0-9]*) timeout=1800 ;; esac
  # A worker spawned without ensure must not inherit an older idle period.
  spawned="$(_agmsg_worker_mtime "$rec")" || spawned=0
  # Order matters: unread, then busy, then activity (a turn publishes busy
  # before it reads, and activity before it drops busy).
  ! _agmsg_worker_team_unread "$team" || return 0
  ! _agmsg_worker_team_busy "$team" || return 0
  if ! last="$(_agmsg_worker_mtime "$(agmsg_worker_activity_path "$team")")"; then
    agmsg_worker_touch "$team" || true
    return 0
  fi
  [ "$spawned" -le "$last" ] || last="$spawned"
  now="$(date +%s)"
  case "$owner" in
    dead*)
      if ! _agmsg_worker_sibling_alive "$(_agmsg_worker_team_sid "$team")" && [ $((now - last)) -ge "$AGMSG_WORKER_SETTLE_S" ]; then
        reason=owner-dead
      fi
      ;;
  esac
  if [ -z "$reason" ] && [ "$timeout" -gt 0 ] && [ $((now - last)) -ge "$timeout" ]; then
    reason=idle
  fi
  printf '%s' "$reason"
}

_agmsg_worker_mark_stopping() {
  local start
  start="$(agmsg_pid_start_token "$3" 2>/dev/null || true)"
  _agmsg_worker_publish "$(agmsg_worker_stopping_path "$1" "$2")" "$3"$'\t'"$start"$'\n'
}

# 0 = the worker must exit now; its spawn record is already removed and the
# stopping marker published, both under the team lifecycle lock that
# ensure-headless takes. 1 = keep running.
agmsg_worker_should_exit() {
  local team="$1" name="$2" pid="$3" rec line="" reason rc=1
  rec="$(agmsg_spawn_path "$team" "$name")"
  agmsg_team_lifecycle_lock_acquire "$team" 2 || return 1
  IFS= read -r line < "$rec" 2>/dev/null || true
  if [ "${line%%$'\t'*}" = "pid:$pid" ]; then
    reason="$(_agmsg_worker_exit_reason "$team" "$rec")"
    if [ -n "$reason" ] && _agmsg_worker_mark_stopping "$team" "$name" "$pid"; then
      # The spawn record goes last: while it exists the worker stays managed.
      if rm -f "$SKILL_DIR/run/watchdog.$team.$name.intent" \
           "$(agmsg_pending_teardown_path "$team" "$name")" \
         && rm -f "$rec"; then
        printf 'agmsg: worker exit team=%s worker=%s reason=%s\n' "$team" "$name" "$reason" >&2
        rc=0
      else
        rm -f "$(agmsg_worker_stopping_path "$team" "$name")"
      fi
    fi
  fi
  agmsg_team_lifecycle_lock_release "$team"
  return "$rc"
}

# A bridge about to honour a drain fence re-reads it under the lock, because
# ensure-headless removes a fence under the same lock.
# 0 = stop; 10 = the fence is gone, keep running; anything else = cannot decide,
# admit nothing and ask again.
agmsg_worker_fence_stop() {
  local team="$1" name="$2" pid="$3" stale rc=10
  stale="${AGMSG_DRAIN_LEASE_STALE_S:-}"
  [ -n "$stale" ] || stale="$("$SKILL_DIR/scripts/config.sh" get drain.lease_stale_s 120 2>/dev/null || echo 120)"
  case "$stale" in ''|0|*[!0-9]*) stale=120 ;; esac
  agmsg_team_lifecycle_lock_acquire "$team" 2 || return 2
  if agmsg_drain_fence_is_live "$(agmsg_drain_fence_path "$team")" "$team" "$stale"; then
    rc=1
    ! _agmsg_worker_mark_stopping "$team" "$name" "$pid" || rc=0
  fi
  agmsg_team_lifecycle_lock_release "$team"
  return "$rc"
}

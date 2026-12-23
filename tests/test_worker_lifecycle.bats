#!/usr/bin/env bats

# Lifecycle of headless session-team workers (ADR 0010).

load test_helper

TEAM=s-sess-LIFE

setup() {
  setup_test_env
  bash "$SCRIPTS/config.sh" set delivery.session_team true >/dev/null
  export SKILL_DIR="$TEST_SKILL_DIR"
  mkdir -p "$SKILL_DIR/run"
  export AGMSG_SESSION_TEAM_MARK=1
  AGMSG_JOIN_MARK_SESSION_TEAM=1 bash "$SCRIPTS/join.sh" "$TEAM" worker codex "$BATS_TEST_TMPDIR" >/dev/null
  sleep 60 &
  BRIDGE=$!
  printf 'pid:%s\t%s\tcodex\n' "$BRIDGE" "$BATS_TEST_TMPDIR" > "$SKILL_DIR/run/spawn.${TEAM}__worker"
}

teardown() {
  kill "$BRIDGE" 2>/dev/null || true
  teardown_test_env
}

# Runs the decision the way a bridge does.
should_exit() {
  bash "$SCRIPTS/internal/worker-should-exit.sh" "$TEAM" worker "$BRIDGE"
}

lib() {
  bash -c 'set -euo pipefail; S="$1"; shift; SKILL_DIR="${S%/scripts}"; SCRIPT_DIR="$S"
    source "$S/lib/storage.sh"; agmsg_storage_load
    for l in actas-lock team-lifecycle instance-id resolve-project session-team pending-teardown worker-lifecycle session-retention; do source "$S/lib/$l.sh"; done
    "$@"' _ "$SCRIPTS" "$@"
}

owner_line() { printf '%s\t%s\tsess-LIFE\n' "$1" "$(lib agmsg_pid_start_token "$1")" > "$SKILL_DIR/run/owner.$TEAM"; }

age_activity() { touch -t 202001010000 "$SKILL_DIR/run/activity.$TEAM" "$SKILL_DIR/run/spawn.${TEAM}__worker"; }

DEAD_START="ps:Mon Jan  1 00:00:00 2001"
dead_owner() { printf '999999\t%s\t%s\n' "$DEAD_START" "${1:-sess-LIFE}" > "$SKILL_DIR/run/owner.$TEAM"; }
quiet() { lib agmsg_worker_touch "$TEAM"; age_activity; }

@test "worker lifecycle: a team idle past the timeout exits and drops its spawn record" {
  printf 'unknown\n' > "$SKILL_DIR/run/owner.$TEAM"; quiet
  run should_exit
  [ "$status" -eq 0 ]
  [ ! -e "$SKILL_DIR/run/spawn.${TEAM}__worker" ]
  [ "$(cut -f1 "$SKILL_DIR/run/stopping.$TEAM.worker")" = "$BRIDGE" ]
}

@test "worker lifecycle: a team without owner evidence never exits" {
  quiet
  run should_exit; [ "$status" -ne 0 ]
}

@test "worker lifecycle: recent activity, a running turn, unread mail or timeout 0 keep the worker" {
  printf 'unknown\n' > "$SKILL_DIR/run/owner.$TEAM"
  lib agmsg_worker_touch "$TEAM"
  run should_exit; [ "$status" -ne 0 ]

  age_activity
  printf '%s\n' "$BRIDGE" > "$SKILL_DIR/run/busy.$TEAM.$BRIDGE"
  run should_exit; [ "$status" -ne 0 ]
  rm "$SKILL_DIR/run/busy.$TEAM.$BRIDGE"

  bash "$SCRIPTS/join.sh" "$TEAM" lead claude-code "$BATS_TEST_TMPDIR" >/dev/null
  bash "$SCRIPTS/send.sh" "$TEAM" lead worker hello >/dev/null
  run should_exit; [ "$status" -ne 0 ]
  bash "$SCRIPTS/inbox.sh" "$TEAM" worker >/dev/null

  bash "$SCRIPTS/config.sh" set spawn.idle_timeout 0 >/dev/null
  run should_exit; [ "$status" -ne 0 ]
  bash "$SCRIPTS/config.sh" set spawn.idle_timeout 1800 >/dev/null

  # Unread mail to a pane that is not a headless worker does not count.
  printf 'herdr:sock:w1:p1\t%s\tclaude-code\n' "$BATS_TEST_TMPDIR" > "$SKILL_DIR/run/spawn.${TEAM}__lead"
  bash "$SCRIPTS/send.sh" "$TEAM" worker lead hi >/dev/null
  run should_exit; [ "$status" -eq 0 ]
}

@test "worker lifecycle: a dead owner exits once quiet, a live, corrupt or live-sibling one does not" {
  owner_line "$$"; quiet
  bash "$SCRIPTS/config.sh" set spawn.idle_timeout 0 >/dev/null
  run should_exit; [ "$status" -ne 0 ]
  printf '%s\tps:gone\tsess-LIFE\n' "$$" > "$SKILL_DIR/run/owner.$TEAM"
  run should_exit; [ "$status" -ne 0 ]
  printf '%s\tproc:1\tsess-LIFE\n' "$$" > "$SKILL_DIR/run/owner.$TEAM"
  [ -r /proc/self/stat ] || { run should_exit; [ "$status" -ne 0 ]; }
  dead_owner
  printf 'sess-LIFE.%s\n' "$$" > "$SKILL_DIR/run/cc-instance.$$"
  run should_exit; [ "$status" -ne 0 ]
  rm "$SKILL_DIR/run/cc-instance.$$"
  lib agmsg_worker_touch "$TEAM"
  run should_exit; [ "$status" -ne 0 ]
  age_activity
  run should_exit
  [ "$status" -eq 0 ]
  [[ "$output" == *reason=owner-dead* ]]
}

@test "worker lifecycle: a predictable run/ name that is a symlink is replaced, not written through" {
  printf 'keep' > "$BATS_TEST_TMPDIR/victim"
  ln -s "$BATS_TEST_TMPDIR/victim" "$SKILL_DIR/run/activity.$TEAM"
  lib agmsg_worker_touch "$TEAM"
  [ "$(cat "$BATS_TEST_TMPDIR/victim")" = keep ]
  [ ! -L "$SKILL_DIR/run/activity.$TEAM" ]
}

@test "worker lifecycle: the owner that moved to another session no longer protects the old team" {
  owner_line "$$"
  [ "$(lib agmsg_worker_owner_state "$TEAM" | cut -d' ' -f1)" = alive ]
  sleep 1
  printf 'sess-OTHER.%s\n' "$$" > "$SKILL_DIR/run/cc-instance.$$"
  [ "$(lib agmsg_worker_owner_state "$TEAM")" = "superseded $$" ]
}

@test "worker lifecycle: a live or unknown owner keeps the team from being reaped" {
  rm "$SKILL_DIR/run/spawn.${TEAM}__worker"
  owner_line "$$"
  run lib agmsg_session_team_reap_dead "$TEAM"
  [[ "$output" == *skipped:owner-alive* ]]
  printf 'unknown\n' > "$SKILL_DIR/run/owner.$TEAM"
  run lib agmsg_session_team_reap_dead "$TEAM"
  [[ "$output" == *skipped:owner-unknown* ]]
  dead_owner
  run lib agmsg_session_team_reap_dead "$TEAM"
  [ "$status" -eq 0 ]
  [ ! -e "$SKILL_DIR/run/owner.$TEAM" ]
}

@test "worker lifecycle: a sid that is not this team's, or a broken start token, is unknown" {
  printf '999999\tps:Mon Jan  1 00:00:00 2001\tsess-OTHER\n' > "$SKILL_DIR/run/owner.$TEAM"
  [ "$(lib agmsg_worker_owner_state "$TEAM")" = unknown ]
  printf '999999\tps:Foo Bar X1:23:45 2026\tsess-LIFE\n' > "$SKILL_DIR/run/owner.$TEAM"
  [ "$(lib agmsg_worker_owner_state "$TEAM")" = unknown ]
  dead_owner
  [ "$(lib agmsg_worker_owner_state "$TEAM")" = "dead 999999" ]
}

@test "worker lifecycle: a fence stops the bridge only when the stopping marker is published" {
  fence() { bash "$SCRIPTS/internal/worker-should-exit.sh" "$TEAM" worker "$BRIDGE" fence; }
  run fence; [ "$status" -eq 10 ]
  printf 'nonce=n\nowner=o\nteam=%s\nlease_epoch=%s\n' "$TEAM" "$(date +%s)" \
    > "$(lib agmsg_drain_fence_path "$TEAM")"
  mkdir "$SKILL_DIR/run/stopping.$TEAM.worker"
  run fence; [ "$status" -eq 1 ]
  rmdir "$SKILL_DIR/run/stopping.$TEAM.worker"
  run fence; [ "$status" -eq 0 ]
}

@test "worker lifecycle: ensure-headless refuses an invalid worker name" {
  run bash "$SCRIPTS/ensure-headless.sh" codex "$BATS_TEST_TMPDIR" '../x'
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid agent name"* ]]
}

@test "worker lifecycle: unread mail to a worker whose name has a space keeps the team" {
  printf 'unknown\n' > "$SKILL_DIR/run/owner.$TEAM"
  AGMSG_JOIN_MARK_SESSION_TEAM=1 bash "$SCRIPTS/join.sh" "$TEAM" "review A" codex "$BATS_TEST_TMPDIR" >/dev/null
  printf 'pid:%s\t%s\tcodex\n' "$BRIDGE" "$BATS_TEST_TMPDIR" > "$(lib agmsg_spawn_path "$TEAM" "review A")"
  bash "$SCRIPTS/send.sh" "$TEAM" worker "review A" hello >/dev/null
  quiet
  touch -t 202001010000 "$(lib agmsg_spawn_path "$TEAM" "review A")"
  run should_exit; [ "$status" -ne 0 ]
  bash "$SCRIPTS/inbox.sh" "$TEAM" "review A" >/dev/null
  age_activity
  run should_exit; [ "$status" -eq 0 ]
}

@test "worker lifecycle: a direct spawn never takes a team from another live owner" {
  claim() { CLAUDE_CODE_SESSION_ID=sess-LIFE lib agmsg_worker_owner_claim "$TEAM"; }
  # watchdog respawn leaves the evidence alone
  dead_owner
  AGMSG_WATCHDOG_RESPAWN=1 claim
  [ "$(cut -f1 "$SKILL_DIR/run/owner.$TEAM")" = 999999 ]
  # a dead owner is replaced
  claim
  [ "$(cut -f1 "$SKILL_DIR/run/owner.$TEAM")" != 999999 ]
  # a different live owner makes it unknown, and unknown stays
  owner_line "$BRIDGE"
  claim
  [ "$(cat "$SKILL_DIR/run/owner.$TEAM")" = unknown ]
  claim
  [ "$(cat "$SKILL_DIR/run/owner.$TEAM")" = unknown ]
}

@test "worker lifecycle: out-of-range pid, empty sid and a broken instance marker never count as gone" {
  printf '99999999999\t%s\tsess-LIFE\n' "$DEAD_START" > "$SKILL_DIR/run/owner.$TEAM"
  [ "$(lib agmsg_worker_owner_state "$TEAM")" = unknown ]
  printf '999999\t%s\t\n' "$DEAD_START" > "$SKILL_DIR/run/owner.$TEAM"
  [ "$(lib agmsg_worker_owner_state "$TEAM")" = unknown ]
  owner_line "$BRIDGE"
  touch -t 202001010000 "$SKILL_DIR/run/owner.$TEAM"
  printf 'garbage\n' > "$SKILL_DIR/run/cc-instance.$BRIDGE"
  [[ "$(lib agmsg_worker_owner_state "$TEAM")" == "alive $BRIDGE "* ]]
}

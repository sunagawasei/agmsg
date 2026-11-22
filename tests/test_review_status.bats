#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  export SKILL_DIR="$TEST_SKILL_DIR"
  export AGMSG_ALLOW_CROSS_TEAM=1
  export AGMSG_SELF_NAME=off
  export CODEX_THREAD_ID=12345678-0000-4000-8000-0123456789ab
  unset CLAUDE_CODE_SESSION_ID
  mkdir -p "$HOME/codex"
  export CODEX_HOME="$(cd "$HOME/codex" && pwd -P)"
  loop=87654321-0000-4000-8000-0123456789ab
  mkdir -p "$TEST_SKILL_DIR/project"
  for seat in owner codex-review finding-triage; do
    bash "$SCRIPTS/join.sh" workflow "$seat" codex "$TEST_SKILL_DIR/project" >/dev/null
  done
  source "$SCRIPTS/lib/inflight.sh"
}

teardown() {
  teardown_test_env
}

send_packet() {
  bash "$SCRIPTS/send.sh" workflow "$1" "$2" "[agmsg-review:$loop:$3]" --force >/dev/null
}

state() {
  bash "$SCRIPTS/agmsg" review-status codex "${1:-$CODEX_THREAD_ID}" "${2:-$CODEX_HOME}" | jq -r '.state // "idle"'
}

reserve_turn() {
  local message worker="${1:-codex-review}"
  message="$(bash "$SCRIPTS/inbox.sh" workflow "$worker" --format ids)"
  message="${message%%$'\x1f'*}"
  stamp="$(agmsg_pid_start_token "$$")"
  printf 'owner\t%s\n' "$message" > "$TEST_SKILL_DIR/consumers"
  agmsg_inflight_write workflow "$worker" codex 1 "$$" "$stamp" "$TEST_SKILL_DIR/consumers"
  proof="$(agmsg_inflight_path workflow "$worker" 1 "$stamp")"
}

@test "a tagged work request tracks an arbitrary worker through its own reply" {
  bash "$SCRIPTS/join.sh" workflow research-worker codex "$TEST_SKILL_DIR/project" >/dev/null
  bash "$SCRIPTS/send.sh" workflow owner research-worker "$(printf '[research]\n[agmsg-work:%s:request]' "$loop")" --force
  [ "$(state)" = waiting ]
  reserve_turn research-worker
  agmsg_review_turn working "$proof"
  [ "$(state)" = working ]
  bash "$SCRIPTS/send.sh" workflow finding-triage owner "[agmsg-work:$loop:result]" --force
  [ "$(state)" = working ]
  bash "$SCRIPTS/send.sh" workflow research-worker finding-triage "[agmsg-work:$loop:result]" --force
  [ "$(state)" = working ]
  send_packet finding-triage owner result
  [ "$(state)" = working ]
  bash "$SCRIPTS/send.sh" workflow research-worker owner "[agmsg-work:$loop:result]" --force
  [ "$(state)" = result ]
  agmsg_inflight_settle workflow research-worker 1 "$stamp"
  [ "$(state)" = result ]
}

@test "SQLite tracked request and relay stay scoped to the sender session" {
  send_packet owner codex-review request
  [ "$(state)" = waiting ]
  [ "$(state 12345678-0000-4000-8000-0123456789ac)" = idle ]
  [ "$(state "$CODEX_THREAD_ID" "$HOME")" = idle ]
  reserve_turn
  [ "$(state)" = waiting ]
  agmsg_review_turn working "$proof"
  [ "$(state)" = working ]
  send_packet finding-triage owner result
  [ "$(state)" = working ]
  send_packet codex-review finding-triage relay
  [ "$(state)" = waiting ]
  send_packet finding-triage owner result
  [ "$(state)" = result ]
  agmsg_inflight_settle workflow codex-review 1 "$stamp"
  [ "$(state)" = result ]
}

@test "JSONL uses the same message ID for a tracked request and its turn proof" {
  export AGMSG_STORAGE_DRIVER=jsonl
  send_packet owner codex-review request
  reserve_turn
  agmsg_review_turn working "$proof"
  [ "$(state)" = working ]
  mv "$proof" "$proof.absent"
  [ "$(state)" = unknown ]
  sqlite3 "$TEST_SKILL_DIR/db/review-status.db" 'UPDATE review_step SET at=unixepoch()-3601;'
  [ "$(state)" = idle ]
  mv "$proof.absent" "$proof"
  [ "$(state)" = working ]
}

@test "an interrupted request cannot be shown as working or as a result" {
  send_packet owner codex-review request
  reserve_turn
  agmsg_review_turn working "$proof"
  agmsg_review_turn interrupted "$proof"
  send_packet finding-triage owner result
  [ "$(state)" = interrupted ]
}

@test "a newer queued review does not hide a verified active turn" {
  send_packet owner codex-review request
  reserve_turn
  agmsg_review_turn working "$proof"
  loop=87654321-0000-4000-8000-0123456789ac
  send_packet owner codex-review request
  [ "$(state)" = working ]
  agmsg_inflight_settle workflow codex-review 1 "$stamp"
  [ "$(state)" = waiting ]
}

@test "sandboxed senders still record relay and result after storage acknowledges" {
  send_packet owner codex-review request
  cat >> "$SCRIPTS/lib/instance-id.sh" <<'EOF'
agmsg_pid_start_token() { return 1; }
EOF
  cat >> "$SCRIPTS/lib/compat.sh" <<'EOF'
compat_uuid7() { return 1; }
EOF
  send_packet codex-review finding-triage relay
  [ "$(state)" = waiting ]
  bash "$SCRIPTS/agmsg" review-status codex "$CODEX_THREAD_ID" "$CODEX_HOME" |
    jq -e '.to == "finding-triage"'
  send_packet finding-triage owner result
  [ "$(state)" = result ]
}

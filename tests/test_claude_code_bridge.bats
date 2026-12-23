#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  unset AGMSG_CLAUDE_BRIDGE_BATCH_BYTES
  export SKILL_DIR="$TEST_SKILL_DIR"
  export RUN="$TEST_SKILL_DIR/run"
  export PROJ="$TEST_SKILL_DIR/project"
  export CAPTURE="$TEST_SKILL_DIR/claude-capture"
  export FAKE_BIN="$TEST_SKILL_DIR/bin"
  export FAKE_CLAUDE="$FAKE_BIN/claude"
  export FAKE_UUID="$FAKE_BIN/uuid"
  mkdir -p "$PROJ" "$CAPTURE" "$FAKE_BIN" "$RUN"

  bash "$SCRIPTS/join.sh" team worker claude-code "$PROJ" >/dev/null
  bash "$SCRIPTS/join.sh" team alice claude-code "$PROJ" >/dev/null
  bash "$SCRIPTS/join.sh" team bob claude-code "$PROJ" >/dev/null

  cat > "$FAKE_UUID" <<'STUB'
#!/usr/bin/env bash
count_file="$FAKE_CAPTURE/uuid-count"
n=$(cat "$count_file" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s\n' "$n" > "$count_file"
printf '00000000-0000-4000-8000-%012d\n' "$n"
STUB
  chmod +x "$FAKE_UUID"

  cat > "$FAKE_CLAUDE" <<'STUB'
#!/usr/bin/env bash
set -u
count_file="$FAKE_CAPTURE/call-count"
n=$(cat "$count_file" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s\n' "$n" > "$count_file"
args_file="$FAKE_CAPTURE/args.$n"
env_file="$FAKE_CAPTURE/env.$n"
prompt_file="$FAKE_CAPTURE/prompt.$n"
: > "$args_file"
for arg in "$@"; do printf 'ARG=%s\n' "$arg" >> "$args_file"; done
printf 'cwd=%s\nconfig=%s\nsid=%s\nclaudecode=%s\nchild=%s\npdn=%s\n' \
  "$PWD" "${CLAUDE_CONFIG_DIR:-<unset>}" \
  "${CLAUDE_CODE_SESSION_ID:-<unset>}" "${CLAUDECODE:-<unset>}" \
  "${CLAUDE_CODE_CHILD_SESSION:-<unset>}" "${CLAUDE_CODE_PROJECT_DIR_NAME:-<unset>}" > "$env_file"
cat > "$prompt_file"

mode=fresh
sid=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "--session-id" ]; then sid="$arg"; mode=fresh; fi
  if [ "$prev" = "--resume" ]; then sid="$arg"; mode=resume; fi
  prev="$arg"
done
printf 'mode=%s\nsession=%s\n' "$mode" "$sid" >> "$env_file"

if [ "${FAKE_CHECK_DB:-0}" = 1 ]; then
  unread=$(sqlite3 "$FAKE_DB" \
    "SELECT COUNT(*) FROM messages WHERE team='team' AND to_agent='worker' AND read_at IS NULL;" \
    | tr -d '\r')
  printf 'unread_at_cli=%s\n' "$unread" >> "$env_file"
fi

make_transcript() {
  munged=$(printf '%s' "$PWD" | LC_ALL=C sed 's/[^A-Za-z0-9-]/-/g')
  dir="${CLAUDE_CODE_PROJECT_DIR_NAME:-$munged}"
  mkdir -p "$CLAUDE_CONFIG_DIR/projects/$dir"
  printf '{"sessionId":"%s","cwd":"%s"}\n' "$sid" "$PWD" \
    >> "$CLAUDE_CONFIG_DIR/projects/$dir/$sid.jsonl"
}

send_outbound() {
  printf 'fake outbound call %s session %s' "$n" "$sid" \
    | bash "$FAKE_SCRIPTS/send.sh" team worker "${FAKE_TO:-alice}" --stdin >/dev/null
}

case "${FAKE_MODE:-success}" in
  resume-reject)
    if [ "$mode" = resume ]; then
      echo "Error: session $sid not found; resume rejected" >&2
      exit 7
    fi
    make_transcript
    send_outbound
    ;;
  exit7)
    [ "${FAKE_CREATE_TRANSCRIPT:-0}" = 1 ] && make_transcript
    echo "fake claude failure" >&2
    exit 7
    ;;
  no-outbound)
    make_transcript
    ;;
  missing-transcript)
    send_outbound
    ;;
  slow-success)
    if ! mkdir "$FAKE_CAPTURE/active" 2>/dev/null; then
      echo overlap >> "$FAKE_CAPTURE/overlap"
    fi
    printf '%s\n' "$$" > "$FAKE_CAPTURE/started.$n"
    waited=0
    while [ ! -e "$FAKE_CAPTURE/slow.release" ] && [ "$waited" -lt 100 ]; do
      sleep "$AGMSG_SPAWN_READY_POLL_INTERVAL"
      waited=$((waited + 1))
    done
    [ -e "$FAKE_CAPTURE/slow.release" ] || exit 10
    rmdir "$FAKE_CAPTURE/active" 2>/dev/null || true
    make_transcript
    send_outbound
    ;;
  barrier-success)
    : > "$FAKE_CAPTURE/barrier.started"
    printf '%s\n' "$$" > "$FAKE_CAPTURE/barrier.pid"
    waited=0
    while [ ! -e "$FAKE_CAPTURE/barrier.release" ] && [ "$waited" -lt 100 ]; do
      sleep "$AGMSG_SPAWN_READY_POLL_INTERVAL"
      waited=$((waited + 1))
    done
    [ -e "$FAKE_CAPTURE/barrier.release" ] || exit 10
    make_transcript
    send_outbound
    ;;
  hang)
    [ "${FAKE_HANG_REJECTION:-0}" = 1 ] \
      && echo "Error: session $sid not found; resume rejected" >&2
    trap 'echo parent-TERM >> "$FAKE_CAPTURE/signals"' TERM
    (
      trap 'echo child-TERM >> "$FAKE_CAPTURE/signals"' TERM
      while :; do sleep 1; done
    ) &
    child=$!
    printf '%s %s\n' "$$" "$child" > "$FAKE_CAPTURE/hang-pids"
    while :; do sleep 1; done
    ;;
  success)
    make_transcript
    send_outbound
    ;;
  *)
    echo "unknown fake mode" >&2
    exit 9
    ;;
esac

printf '{"type":"result","subtype":"success","session_id":"%s"}\n' "$sid"
exit 0
STUB
  chmod +x "$FAKE_CLAUDE"

  export AGMSG_CLAUDE_CMD="$FAKE_CLAUDE"
  export AGMSG_UUIDGEN_CMD="$FAKE_UUID"
  export FAKE_CAPTURE="$CAPTURE"
  export FAKE_SCRIPTS="$SCRIPTS"
  export FAKE_DB="$TEST_SKILL_DIR/db/messages.db"
  export FAKE_MODE=success
  export FAKE_CHECK_DB=0
  export FAKE_CREATE_TRANSCRIPT=0
  export FAKE_HANG_REJECTION=0
  export FAKE_TO=alice
  unset AGMSG_CLAUDE_BRIDGE_BATCH_BYTES
}

_inflight_record_exists() {
  shopt -s nullglob
  local hits=("$RUN"/inflight-record.*)
  [ "${#hits[@]}" -gt 0 ]
}

teardown() {
  teardown_test_env
}

bridge() {
  bash "$TYPES/claude-code/claude-code-bridge.sh" \
    --project "$PROJ" --team team --name worker \
    --identity-key test-key. \
    --once --watch-timeout 1 --interval 1 --turn-timeout 5 "$@"
}

send_to_worker() {
  local sender="$1" body="$2"
  printf '%s' "$body" \
    | bash "$SCRIPTS/send.sh" team "$sender" worker --stdin >/dev/null
}

db_scalar() {
  sqlite3 -cmd ".timeout 5000" "$FAKE_DB" "$1" | tr -d '\r'
}

event_id_for_body() {
  db_scalar "SELECT id FROM events WHERE type='message_sent' AND body LIKE '$1' LIMIT 1;"
}

legacy_id_for_body() {
  db_scalar "SELECT id FROM messages WHERE body LIKE '$1' LIMIT 1;"
}

worker_unread_is_zero() {
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE to_agent='worker' AND read_at IS NULL;")" -eq 0 ]
}

session_file() {
  printf '%s/claude-code-bridge.team.worker.session' "$RUN"
}

publish_drain_fence() {
  local now tmp="$RUN/drain.team.fence.tmp-test"
  now="$(date +%s)"
  printf 'nonce=test-drain\nowner=test-owner\nteam=team\nlease_epoch=%s\n' "$now" > "$tmp"
  mv "$tmp" "$RUN/drain.team.fence"
}

@test "claude-code bridge SIGTERM logs the received signal exactly once" {
  local bridge_pid log="$TEST_SKILL_DIR/signal.log"
  bash "$TYPES/claude-code/claude-code-bridge.sh" \
    --project "$PROJ" --team team --name worker --identity-key test-key. \
    --watch-timeout 30 --interval 1 --turn-timeout 5 > "$log" 2>&1 &
  bridge_pid=$!
  test_fixture_register_owned_pid "$bridge_pid"
  wait_for_file_contains "$log" 'claude-code-bridge: armed team/worker'

  kill -TERM "$bridge_pid"
  wait "$bridge_pid"

  [ "$(grep -c '^claude-code-bridge: received SIGTERM; shutting down$' "$log")" -eq 1 ]
}

@test "claude-code bridge exits from watch wait on USR2 without leaving a duplicate watch" {
  local bridge_pid marker log="$TEST_SKILL_DIR/watch-drain.log"
  bash "$TYPES/claude-code/claude-code-bridge.sh" \
    --project "$PROJ" --team team --name worker --identity-key test-key. \
    --watch-timeout 30 --interval 1 --turn-timeout 5 > "$log" 2>&1 &
  bridge_pid=$!
  test_fixture_register_owned_pid "$bridge_pid"
  wait_for_file "$RUN/claude-code-bridge.team.worker.meta"
  wait_for_file_contains "$log" 'claude-code-bridge: armed team/worker'
  grep -Fxq 'drain_capable=1' "$RUN/claude-code-bridge.team.worker.meta"

  publish_drain_fence
  kill -USR2 "$bridge_pid"
  marker="$RUN/draining.team__worker.$bridge_pid"
  wait_for_file "$marker"
  wait "$bridge_pid"

  [ "$(grep -c 'claude-code-bridge: armed team/worker' "$log")" -eq 1 ]
  grep -Fxq 'nonce=test-drain' "$marker"
  [ ! -e "$RUN/claude-code-bridge.team.worker.pid" ]
}

@test "claude-code bridge observes a fence on watch timeout without USR2" {
  local bridge_pid marker log="$TEST_SKILL_DIR/no-nudge-drain.log"
  bash "$TYPES/claude-code/claude-code-bridge.sh" \
    --project "$PROJ" --team team --name worker --identity-key test-key. \
    --watch-timeout 1 --interval 1 --turn-timeout 5 > "$log" 2>&1 &
  bridge_pid=$!
  test_fixture_register_owned_pid "$bridge_pid"
  wait_for_file_contains "$log" 'claude-code-bridge: armed team/worker'

  publish_drain_fence
  marker="$RUN/draining.team__worker.$bridge_pid"
  wait_for_file "$marker"
  wait "$bridge_pid"

  grep -Fxq 'nonce=test-drain' "$marker"
  [ "$(grep -c 'claude-code-bridge: armed team/worker' "$log")" -eq 1 ]
}

@test "claude-code bridge keeps the same active turn child through USR2 then drains" {
  local bridge_pid fake_pid marker log="$TEST_SKILL_DIR/active-drain.log"
  export FAKE_MODE=barrier-success
  send_to_worker alice "finish before drain"
  bash "$TYPES/claude-code/claude-code-bridge.sh" \
    --project "$PROJ" --team team --name worker --identity-key test-key. \
    --once --watch-timeout 5 --interval 1 --turn-timeout 20 > "$log" 2>&1 &
  bridge_pid=$!
  test_fixture_register_owned_pid "$bridge_pid"
  wait_for_file "$CAPTURE/barrier.started"
  fake_pid="$(cat "$CAPTURE/barrier.pid")"

  publish_drain_fence
  kill -USR2 "$bridge_pid"
  marker="$RUN/draining.team__worker.$bridge_pid"
  wait_for_file "$marker"
  sleep 0.2
  kill -0 "$bridge_pid" 2>/dev/null
  kill -0 "$fake_pid" 2>/dev/null

  : > "$CAPTURE/barrier.release"
  wait "$bridge_pid"
  run kill -0 "$fake_pid"
  [ "$status" -ne 0 ]
  grep -q 'completed turn on session' "$log"
  [ ! -e "$RUN/claude-code-bridge.team.worker.pid" ]
}

@test "claude-code bridge finishes an admission already reading when USR2 arrives" {
  local bridge_pid marker log="$TEST_SKILL_DIR/admitting-drain.log"
  mv "$SCRIPTS/inbox.sh" "$SCRIPTS/inbox.sh.real"
  cat > "$SCRIPTS/inbox.sh" <<'WRAPPER'
#!/usr/bin/env bash
set -e
"$(dirname "$0")/inbox.sh.real" "$@" > "$AGMSG_TEST_INBOX_RESULT"
: > "$AGMSG_TEST_INBOX_BLOCKED"
while [ ! -e "$AGMSG_TEST_INBOX_RELEASE" ]; do sleep 0.02; done
cat "$AGMSG_TEST_INBOX_RESULT"
WRAPPER
  chmod +x "$SCRIPTS/inbox.sh"
  export AGMSG_TEST_INBOX_RESULT="$TEST_SKILL_DIR/inbox.result"
  export AGMSG_TEST_INBOX_BLOCKED="$TEST_SKILL_DIR/inbox.blocked"
  export AGMSG_TEST_INBOX_RELEASE="$TEST_SKILL_DIR/inbox.release"
  send_to_worker alice "consumed admission must finish"

  bash "$TYPES/claude-code/claude-code-bridge.sh" \
    --project "$PROJ" --team team --name worker --identity-key test-key. \
    --once --watch-timeout 5 --interval 1 --turn-timeout 20 > "$log" 2>&1 &
  bridge_pid=$!
  test_fixture_register_owned_pid "$bridge_pid"
  wait_for_file "$AGMSG_TEST_INBOX_BLOCKED"
  # inbox.sh has completed its read, but exact mark-read is deliberately held
  # behind the wrapper. ADMITTING keeps this whole unit alive through USR2.
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE team='team' AND to_agent='worker' AND read_at IS NULL;")" -eq 1 ]

  publish_drain_fence
  kill -USR2 "$bridge_pid"
  marker="$RUN/draining.team__worker.$bridge_pid"
  sleep 0.2
  kill -0 "$bridge_pid" 2>/dev/null
  [ ! -e "$CAPTURE/call-count" ]

  : > "$AGMSG_TEST_INBOX_RELEASE"
  wait_for_file "$marker"
  wait "$bridge_pid"
  [ "$(cat "$CAPTURE/call-count")" -eq 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE team='team' AND to_agent='worker' AND read_at IS NULL;")" -eq 0 ]
  grep -q 'consumed admission must finish' "$CAPTURE/prompt.1"
  grep -q 'completed turn on session' "$log"
}

@test "claude-code bridge lifecycle, stdin, env, cwd, role, args, and mark timing" {
  printf 'STANDING ROLE\n' > "$RUN/claude-code-bridge.team.worker.role"
  send_to_worker alice "inspect this change"
  export FAKE_CHECK_DB=1

  run bridge \
    --model sonnet --effort high --settings '{"sandbox":"strict"}' \
    --add-dir "$TEST_SKILL_DIR/shared"
  [ "$status" -eq 0 ]

  armed=$(printf '%s\n' "$output" | grep -n 'claude-code-bridge: armed team/worker' | cut -d: -f1)
  wake=$(printf '%s\n' "$output" | grep -n 'claude-code-bridge: wakeup 1 for team/worker' | cut -d: -f1)
  started=$(printf '%s\n' "$output" | grep -n 'claude-code-bridge: started turn on session 00000000-0000-4000-8000-000000000001' | cut -d: -f1)
  [ "$armed" -lt "$wake" ]
  [ "$wake" -lt "$started" ]

  grep -Fxq 'ARG=-p' "$CAPTURE/args.1"
  grep -Fxq 'ARG=--output-format' "$CAPTURE/args.1"
  grep -Fxq 'ARG=json' "$CAPTURE/args.1"
  grep -Fxq 'ARG=--session-id' "$CAPTURE/args.1"
  grep -Fxq 'ARG=00000000-0000-4000-8000-000000000001' "$CAPTURE/args.1"
  grep -Fxq 'ARG=--model' "$CAPTURE/args.1"
  grep -Fxq 'ARG=sonnet' "$CAPTURE/args.1"
  grep -Fxq 'ARG=--effort' "$CAPTURE/args.1"
  grep -Fxq 'ARG=high' "$CAPTURE/args.1"
  grep -Fxq 'ARG={"sandbox":"strict"}' "$CAPTURE/args.1"
  grep -Fxq "ARG=$TEST_SKILL_DIR/shared" "$CAPTURE/args.1"

  grep -Fxq "cwd=$RUN/claude-code-team-worker-cwd" "$CAPTURE/env.1"
  grep -Fxq "config=$TEST_SKILL_DIR/db/claude-worker-home" "$CAPTURE/env.1"
  grep -Fxq 'sid=<unset>' "$CAPTURE/env.1"
  grep -Fxq 'claudecode=<unset>' "$CAPTURE/env.1"
  grep -Fxq 'child=<unset>' "$CAPTURE/env.1"
  grep -Fxq 'pdn=<unset>' "$CAPTURE/env.1"
  grep -Fxq 'unread_at_cli=0' "$CAPTURE/env.1"

  [ "$(sed -n '1p' "$CAPTURE/prompt.1")" = "STANDING ROLE" ]
  grep -q "Messages from 'alice':" "$CAPTURE/prompt.1"
  grep -q "inspect this change" "$CAPTURE/prompt.1"
  grep -q "$SCRIPTS/send.sh team worker <to> <message>" "$CAPTURE/prompt.1"
  [ "$(cat "$(session_file)")" = "00000000-0000-4000-8000-000000000001" ]
  [ -f "$RUN/claude-code-bridge.team.worker.log" ]
  [ ! -e "$RUN/claude-code-bridge.team.worker.pid" ]
  [ ! -e "$RUN/claude-code-bridge.team.worker.meta" ]
  [ ! -e "$RUN/claude-code-bridge.team.worker.role" ]
}

@test "claude-code bridge keeps its deliberate scratch project with an ambient interactive marker" {
  skip_on_windows "process argv faking via exec -a (#349)"
  local team='scratch-team' name='scratch-worker'
  local scratch="$RUN/claude-code-$team-$name-cwd"
  local marker_project="$PROJ" agent_pid
  mkdir -p "$scratch"
  AGMSG_RESOLVE_PROJECT=0 bash "$SCRIPTS/join.sh" \
    "$team" "$name" claude-code "$scratch" >/dev/null

  test_fixture_start_agent "2.1.199" --bg-spare
  agent_pid="$TEST_FIXTURE_PID"
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/resolve-project.sh"
  agmsg_write_project_marker "$agent_pid" "$marker_project"
  [ "$(AGMSG_AGENT_PID="$agent_pid" AGMSG_RESOLVE_PROJECT=1 \
    agmsg_resolve_project "$scratch" claude-code)" = "$marker_project" ]

  printf '%s' 'scratch canary' \
    | bash "$SCRIPTS/send.sh" "$team" alice "$name" --stdin --force >/dev/null
  export FAKE_MODE=no-outbound
  run env AGMSG_AGENT_PID="$agent_pid" AGMSG_RESOLVE_PROJECT=0 \
    bash "$TYPES/claude-code/claude-code-bridge.sh" \
      --project "$scratch" --team "$team" --name "$name" \
      --identity-key scratch-key. --once --watch-timeout 1 \
      --interval 1 --turn-timeout 5
  [ "$status" -eq 0 ]
  [[ "$output" == *"claude-code-bridge: wakeup 1 for $team/$name"* ]]
  grep -Fq 'scratch canary' "$CAPTURE/prompt.1"
  test_fixture_cleanup
}

@test "runtime disallowedTools values are forwarded and remain absent when probe policy omits them" {
  send_to_worker alice "review runtime"
  run bridge \
    --disallowedTools Edit,Write,NotebookEdit \
    --disallowedTools WebFetch
  [ "$status" -eq 0 ]
  [ "$(grep -Fxc 'ARG=--disallowedTools' "$CAPTURE/args.1")" -eq 2 ]
  grep -Fxq 'ARG=Edit,Write,NotebookEdit' "$CAPTURE/args.1"
  grep -Fxq 'ARG=WebFetch' "$CAPTURE/args.1"

  send_to_worker alice "probe-shaped omission"
  run bridge
  [ "$status" -eq 0 ]
  refute grep -Fq 'ARG=--disallowedTools' "$CAPTURE/args.2"
  ! grep -Fq 'ARG=Edit,Write,NotebookEdit' "$CAPTURE/args.2"
}

@test "confirmed session resumes on the next one-shot turn" {
  send_to_worker alice first
  run bridge
  [ "$status" -eq 0 ]

  send_to_worker alice second
  run bridge
  [ "$status" -eq 0 ]
  grep -Fxq 'ARG=--resume' "$CAPTURE/args.2"
  grep -Fxq 'ARG=00000000-0000-4000-8000-000000000001' "$CAPTURE/args.2"
  refute grep -Fxq 'ARG=--session-id' "$CAPTURE/args.2"
  [ "$(cat "$(session_file)")" = "00000000-0000-4000-8000-000000000001" ]
}

@test "exit zero with no outbound is failed per sender" {
  send_to_worker alice "from alice"
  send_to_worker bob "from bob"
  export FAKE_MODE=no-outbound

  run bridge
  [ "$status" -eq 0 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE team='team' AND from_agent='worker' AND body LIKE '[bridge-error] claude-code turn failed%wrote no agmsg outbound%';")" -eq 2 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE team='team' AND to_agent='worker' AND read_at IS NULL;")" -eq 0 ]
}

@test "watermark and outbound DB errors are distinct from no-outbound" {
  send_to_worker alice "preflight db failure"
  export AGMSG_CLAUDE_BRIDGE_DB_FAIL_AT=watermark
  run bridge
  [ "$status" -eq 0 ]
  [ ! -f "$CAPTURE/call-count" ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND body LIKE '%database error while capturing%';")" -eq 1 ]

  unset AGMSG_CLAUDE_BRIDGE_DB_FAIL_AT
  send_to_worker alice "postflight db failure"
  export AGMSG_CLAUDE_BRIDGE_DB_FAIL_AT=outbound
  export FAKE_MODE=no-outbound
  run bridge
  [ "$status" -eq 0 ]
  [ "$(cat "$CAPTURE/call-count")" -eq 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND body LIKE '%database error prevented outbound verification%';")" -eq 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND body LIKE '%wrote no agmsg outbound%';")" -eq 0 ]
}

@test "resume watermark error cannot reuse stale rejection output" {
  send_to_worker alice establish
  run bridge
  [ "$status" -eq 0 ]
  before="$(db_scalar "SELECT MAX(id) FROM messages;")"
  printf 'Error: stale session not found; resume rejected\n' \
    > "$RUN/claude-code-bridge.team.worker.stderr"

  send_to_worker alice "resume with unavailable DB"
  export AGMSG_CLAUDE_BRIDGE_DB_FAIL_AT=watermark
  run bridge
  [ "$status" -eq 0 ]

  [ "$(cat "$CAPTURE/call-count")" -eq 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE id > $before AND from_agent='worker' AND body LIKE '%database error while capturing%';")" -eq 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE id > $before AND from_agent='worker' AND body LIKE '%resume context%was rejected%';")" -eq 0 ]
}

@test "resume rejection notifies context loss before the fresh-turn watermark" {
  send_to_worker alice establish
  run bridge
  [ "$status" -eq 0 ]
  before="$(db_scalar "SELECT MAX(id) FROM messages;")"

  send_to_worker alice resume
  export FAKE_MODE=resume-reject
  run bridge
  [ "$status" -eq 0 ]

  grep -Fxq 'ARG=--resume' "$CAPTURE/args.2"
  grep -Fxq 'ARG=--session-id' "$CAPTURE/args.3"
  grep -Fxq 'ARG=00000000-0000-4000-8000-000000000002' "$CAPTURE/args.3"
  context_id="$(db_scalar "SELECT MIN(id) FROM messages WHERE id > $before AND from_agent='worker' AND body LIKE '%resume context%was rejected%';")"
  reply_id="$(db_scalar "SELECT MIN(id) FROM messages WHERE id > $before AND from_agent='worker' AND body LIKE 'fake outbound call 3%';")"
  [ -n "$context_id" ] && [ -n "$reply_id" ]
  [ "$context_id" -lt "$reply_id" ]
  [ "$(cat "$(session_file)")" = "00000000-0000-4000-8000-000000000002" ]
}

@test "nonzero fresh turn is not rerun and its candidate is reclassified next wake" {
  send_to_worker alice uncertain
  export FAKE_MODE=exit7
  export FAKE_CREATE_TRANSCRIPT=1
  run bridge
  [ "$status" -eq 0 ]
  [ "$(cat "$CAPTURE/call-count")" -eq 1 ]
  [ ! -e "$(session_file)" ]
  [ -f "$RUN/claude-code-bridge.team.worker.candidate" ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND body LIKE '%outcome is unknown%not rerun%';")" -eq 1 ]

  send_to_worker alice next
  export FAKE_MODE=success
  run bridge
  [ "$status" -eq 0 ]
  grep -Fxq 'ARG=--resume' "$CAPTURE/args.2"
  grep -Fxq 'ARG=00000000-0000-4000-8000-000000000001' "$CAPTURE/args.2"
  [ "$(cat "$(session_file)")" = "00000000-0000-4000-8000-000000000001" ]
  [ ! -e "$RUN/claude-code-bridge.team.worker.candidate" ]
}

@test "session is never persisted when exit zero has no transcript" {
  send_to_worker alice missing
  export FAKE_MODE=missing-transcript
  run bridge
  [ "$status" -eq 0 ]
  [ ! -e "$(session_file)" ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND body LIKE '%no transcript exists%';")" -eq 1 ]
}

@test "an ambient CLAUDE_CODE_PROJECT_DIR_NAME from the invoking shell does not divert transcript storage" {
  send_to_worker alice "inspect this change"
  export CLAUDE_CODE_PROJECT_DIR_NAME=containerregistry
  run bridge
  [ "$status" -eq 0 ]
  grep -Fxq 'pdn=<unset>' "$CAPTURE/env.1"
  [ "$(cat "$(session_file)")" = "00000000-0000-4000-8000-000000000001" ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND body LIKE '%no transcript exists%';")" -eq 0 ]
  [ ! -d "$TEST_SKILL_DIR/db/claude-worker-home/projects/containerregistry" ]
}

@test "one MiB stdin cap leaves overflow unread and delivers each exact id once" {
  {
    printf 'FIRST:'
    head -c 599994 /dev/zero | tr '\0' A
  } | bash "$SCRIPTS/send.sh" team alice worker --stdin >/dev/null
  {
    printf 'SECOND:'
    head -c 599993 /dev/zero | tr '\0' B
  } | bash "$SCRIPTS/send.sh" team alice worker --stdin >/dev/null

  run bridge
  [ "$status" -eq 0 ]
  [ "$(wc -c < "$CAPTURE/prompt.1" | tr -d ' ')" -le 1048576 ]
  grep -q 'FIRST:' "$CAPTURE/prompt.1"
  refute grep -q 'SECOND:' "$CAPTURE/prompt.1"
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE to_agent='worker' AND read_at IS NULL AND body LIKE 'SECOND:%';")" -eq 1 ]

  run bridge
  [ "$status" -eq 0 ]
  [ "$(wc -c < "$CAPTURE/prompt.2" | tr -d ' ')" -le 1048576 ]
  grep -q 'SECOND:' "$CAPTURE/prompt.2"
  refute grep -q 'FIRST:' "$CAPTURE/prompt.2"
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE to_agent='worker' AND read_at IS NULL;")" -eq 0 ]
  [ "$(cat "$CAPTURE/call-count")" -eq 2 ]
}

@test "an individually oversized row is compensated without starving the same-wake batch" {
  {
    printf 'POISON:'
    head -c 1099993 /dev/zero | tr '\0' P
  } | bash "$SCRIPTS/send.sh" team bob worker --stdin >/dev/null
  poison_id="$(legacy_id_for_body 'POISON:%')"
  poison_eid="$(event_id_for_body 'POISON:%')"
  {
    printf 'FITS:'
    head -c 549995 /dev/zero | tr '\0' F
  } | bash "$SCRIPTS/send.sh" team alice worker --stdin >/dev/null
  fits_id="$(legacy_id_for_body 'FITS:%')"
  {
    printf 'DEFER:'
    head -c 549994 /dev/zero | tr '\0' D
  } | bash "$SCRIPTS/send.sh" team bob worker --stdin >/dev/null
  defer_id="$(legacy_id_for_body 'DEFER:%')"
  export FAKE_CHECK_DB=1

  run bridge
  [ "$status" -eq 0 ]

  [ "$(cat "$CAPTURE/call-count")" -eq 1 ]
  grep -q 'FITS:' "$CAPTURE/prompt.1"
  refute grep -q 'POISON:' "$CAPTURE/prompt.1"
  refute grep -q 'DEFER:' "$CAPTURE/prompt.1"
  grep -Fxq 'unread_at_cli=1' "$CAPTURE/env.1"
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE id=$poison_id AND read_at IS NOT NULL;")" -eq 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE id=$fits_id AND read_at IS NOT NULL;")" -eq 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE id=$defer_id AND read_at IS NULL;")" -eq 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND to_agent='bob' AND body LIKE '[bridge-error]%message id $poison_eid%rendered prompt%1048576 bytes%';")" -eq 1 ]
  [ "$(printf '%s\n' "$output" | grep -c 'wakeup 1 for team/worker')" -eq 1 ]
  [ "$(printf '%s\n' "$output" | grep -c 'wakeup 2 for team/worker')" -eq 0 ]
}

@test "oversized role overhead terminally compensates rows without launching Claude" {
  head -c 2048 /dev/zero | tr '\0' R \
    > "$RUN/claude-code-bridge.team.worker.role"
  send_to_worker alice "small body"
  local message_legacy message_eid
  message_legacy="$(legacy_id_for_body 'small body')"
  message_eid="$(event_id_for_body 'small body')"
  export AGMSG_CLAUDE_BRIDGE_BATCH_BYTES=1024

  run bridge
  [ "$status" -eq 0 ]

  [ ! -e "$CAPTURE/call-count" ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE id=$message_legacy AND read_at IS NOT NULL;")" -eq 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND to_agent='alice' AND body LIKE '[bridge-error]%message id $message_eid%stdin batch cap of 1024 bytes%';")" -eq 1 ]
  [ "$(printf '%s\n' "$output" | grep -c 'wakeup 1 for team/worker')" -eq 1 ]
  [ "$(printf '%s\n' "$output" | grep -c 'started turn')" -eq 0 ]
}

@test "failed notice send queues the inflight outbox and retries at next startup without another turn" {
  send_to_worker alice broken
  export FAKE_MODE=exit7
  mv "$SCRIPTS/send.sh" "$SCRIPTS/send.sh.real"
  cat > "$SCRIPTS/send.sh" <<'STUB'
#!/usr/bin/env bash
if [ "${2:-}" = worker ]; then
  cat >/dev/null
  exit 9
fi
exec bash "$0.real" "$@"
STUB
  chmod +x "$SCRIPTS/send.sh"

  run bridge
  [ "$status" -eq 0 ]
  [ -d "$RUN/inflight-outbox.team=worker" ]
  [ ! -f "$RUN/claude-code-bridge.team.worker.outbound.json" ]
  [ "$(cat "$CAPTURE/call-count")" -eq 1 ]

  mv "$SCRIPTS/send.sh.real" "$SCRIPTS/send.sh"
  run bridge
  [ "$status" -eq 0 ]
  [ ! -e "$RUN/inflight-outbox.team=worker" ]
  [ "$(cat "$CAPTURE/call-count")" -eq 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND body LIKE '%outcome is unknown%';")" -eq 1 ]
}

@test "timeout sends TERM then KILL to the whole turn process group" {
  send_to_worker alice hang
  export FAKE_MODE=hang
  export AGMSG_CLAUDE_BRIDGE_TERM_GRACE=0.2
  run bash "$TYPES/claude-code/claude-code-bridge.sh" \
    --project "$PROJ" --team team --name worker --identity-key timeout. \
    --once --watch-timeout 1 --interval 1 --turn-timeout 1
  [ "$status" -eq 0 ]
  grep -q 'parent-TERM' "$CAPTURE/signals"
  grep -q 'child-TERM' "$CAPTURE/signals"
  read -r parent child < "$CAPTURE/hang-pids"
  wait_until 5 _pid_gone "$parent"
  wait_until 5 _pid_gone "$child"
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND body LIKE '%timed out%outcome is unknown%';")" -eq 1 ]
}

@test "timed-out resume is never retried even when stderr resembles rejection" {
  send_to_worker alice establish
  run bridge
  [ "$status" -eq 0 ]

  send_to_worker alice uncertain
  export FAKE_MODE=hang
  export FAKE_HANG_REJECTION=1
  export AGMSG_CLAUDE_BRIDGE_TERM_GRACE=0.1
  run bash "$TYPES/claude-code/claude-code-bridge.sh" \
    --project "$PROJ" --team team --name worker --identity-key timeout-resume. \
    --once --watch-timeout 1 --interval 1 --turn-timeout 1
  [ "$status" -eq 0 ]

  [ "$(cat "$CAPTURE/call-count")" -eq 2 ]
  [ ! -e "$CAPTURE/args.3" ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND body LIKE '%timed out%outcome is unknown%';")" -eq 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND body LIKE '%resume context%was rejected%';")" -eq 0 ]
}

@test "concurrent bridge launch runs one CLI and consumes the id once" {
  send_to_worker alice concurrent
  export FAKE_MODE=slow-success
  bridge > "$TEST_SKILL_DIR/bridge-one.out" 2>&1 3>&- &
  first_bridge=$!
  wait_for_file "$CAPTURE/started.1"

  run bridge
  [ "$status" -ne 0 ]
  [[ "$output" == *"already running"* ]]
  : > "$CAPTURE/slow.release"
  wait "$first_bridge"

  [ "$(cat "$CAPTURE/call-count")" -eq 1 ]
  [ ! -e "$CAPTURE/overlap" ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE to_agent='worker' AND read_at IS NULL;")" -eq 0 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND body LIKE 'fake outbound%';")" -eq 1 ]
}

# A holder that was killed leaves its lock directory behind. The instance lock
# is broken on the same terms as every other lock: a dead holder is, a live one
# and an older-format lock with a live owner are not.
bridge_lock() { printf '%s/claude-code-bridge.team.worker.lock' "$RUN"; }

dead_pid() { sleep 0 & local p=$!; wait "$p" 2>/dev/null || true; printf '%s' "$p"; }

@test "instance lock: a lock left by a killed bridge is taken over" {
  run bash -c '. "$1"; _agmsg_lock_scope_load; [ -n "$_AGMSG_LOCK_SCOPE" ]' _ "$SCRIPTS/lib/registry-lock.sh"
  [ "$status" -eq 0 ] || skip "this host cannot name its process table"
  run env L="$(bridge_lock)" LOCKLIB="$SCRIPTS/lib/registry-lock.sh" bash -c '
    . "$LOCKLIB"; _agmsg_lock_ident; _agmsg_lock_try "$L" "" 0 || exit 1; kill -9 $$'
  [ -f "$(bridge_lock)"/holder.* ]
  send_to_worker alice dead-holder
  export FAKE_MODE=success
  run bridge
  [ "$status" -eq 0 ]
  [ "$(cat "$CAPTURE/call-count")" -eq 1 ]
  [ ! -e "$(bridge_lock)" ]
}

@test "instance lock: a lock from before holder records is judged by the pid in its owner file" {
  mkdir "$(bridge_lock)"
  dead_pid > "$(bridge_lock)/owner"
  send_to_worker alice legacy-dead
  export FAKE_MODE=success
  run bridge
  [ "$status" -eq 0 ]
  [ "$(cat "$CAPTURE/call-count")" -eq 1 ]

  sleep 30 &
  live=$!
  mkdir "$(bridge_lock)"
  printf '%s\n' "$live" > "$(bridge_lock)/owner"
  run bridge
  kill "$live" 2>/dev/null || true
  [ "$status" -ne 0 ]
  [[ "$output" == *"already running"* ]]
  [ -f "$(bridge_lock)/owner" ]
}

@test "message arriving during a turn stays unread until the next exact snapshot" {
  send_to_worker alice early
  export FAKE_MODE=barrier-success
  bridge > "$TEST_SKILL_DIR/barrier-bridge.out" 2>&1 3>&- &
  bridge_pid=$!
  wait_for_file "$CAPTURE/barrier.started"
  send_to_worker bob late
  : > "$CAPTURE/barrier.release"
  wait "$bridge_pid"

  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE to_agent='worker' AND read_at IS NULL AND body='late';")" -eq 1 ]
  export FAKE_MODE=success
  run bridge
  [ "$status" -eq 0 ]
  grep -q "Messages from 'bob':" "$CAPTURE/prompt.2"
  grep -q 'late' "$CAPTURE/prompt.2"
  ! grep -q 'early' "$CAPTURE/prompt.2"
}

@test "actas ownership is re-evaluated before wake and prevents CLI delivery" {
  setup_live_owner "$RUN" other-sid
  bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code worker other-sid >/dev/null
  send_to_worker alice locked

  run bridge
  [ "$status" -ne 0 ]
  [[ "$output" == *"no available subscription"* ]]
  [ ! -e "$CAPTURE/call-count" ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE to_agent='worker' AND read_at IS NULL;")" -eq 1 ]
}

claude_work_request_is_running() {
  bash "$SCRIPTS/agmsg" review-status claude "$1" |
    jq -e '.state == "working" and .to == "worker"' >/dev/null
}

@test "Claude bridge marks a tagged request working for a non-review worker" {
  local sid=12345678-0000-4000-8000-0123456789ab
  local loop=87654321-0000-4000-8000-0123456789ab
  local team="s-$sid" bridge_pid
  bash "$SCRIPTS/join.sh" "$team" claude claude-code "$PROJ" >/dev/null
  bash "$SCRIPTS/join.sh" "$team" worker claude-code "$PROJ" >/dev/null
  CLAUDE_CODE_SESSION_ID="$sid" bash "$SCRIPTS/send.sh" "$team" claude worker \
    "[agmsg-work:$loop:request]" --force >/dev/null

  FAKE_MODE=barrier-success bash "$TYPES/claude-code/claude-code-bridge.sh" \
    --project "$PROJ" --team "$team" --name worker --identity-key test-key. \
    --once --watch-timeout 5 --interval 1 --turn-timeout 20 \
    > "$TEST_SKILL_DIR/work-request.log" 2>&1 3>&- &
  bridge_pid=$!
  test_fixture_register_owned_pid "$bridge_pid"
  wait_for_file "$CAPTURE/barrier.started"
  local result=0
  wait_until 3 claude_work_request_is_running "$sid" || result=$?
  : > "$CAPTURE/barrier.release"
  wait "$bridge_pid" || true
  [ "$result" -eq 0 ]
}

@test "successful turn settles inflight without a compensation notice" {
  send_to_worker alice hello
  run bridge
  [ "$status" -eq 0 ]
  shopt -s nullglob
  leftover=("$RUN"/inflight-record.*)
  [ "${#leftover[@]}" -eq 0 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE to_agent='alice' AND body LIKE '%bridge-error%';")" -eq 0 ]
}

_inflight_or_turn_started() {
  [ -f "$CAPTURE/hang-pids" ] && return 0
  _inflight_record_exists
}

@test "SIGKILL after mark-read is compensated by inflight reap without restoring unread" {
  send_to_worker alice doomed
  export FAKE_MODE=hang
  bridge > "$TEST_SKILL_DIR/hang-inflight.out" 2>&1 3>&- &
  local bpid=$!
  test_fixture_register_owned_pid "$bpid"
  wait_until 15 _inflight_or_turn_started
  wait_until 15 worker_unread_is_zero
  wait_for_file "$RUN/claude-code-bridge.team.worker.pid"
  local bridge_pid
  bridge_pid="$(cat "$RUN/claude-code-bridge.team.worker.pid")"
  kill -9 "$bridge_pid" "$bpid" 2>/dev/null || true
  wait "$bpid" 2>/dev/null || true
  wait_until 5 _pid_gone "$bridge_pid"
  if [ -f "$CAPTURE/hang-pids" ]; then
    read -r parent child < "$CAPTURE/hang-pids" || true
    kill -9 "$parent" "$child" 2>/dev/null || true
  fi
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/inflight.sh"
  agmsg_inflight_reap_dead
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE from_agent='worker' AND to_agent='alice' AND body LIKE '%turn interrupted%';")" -ge 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE to_agent='worker' AND read_at IS NULL;")" -eq 0 ]
  shopt -s nullglob
  leftover=("$RUN"/inflight-record.*)
  [ "${#leftover[@]}" -eq 0 ]
}

@test "unverified mark-read after a committed UPDATE keeps inflight and does not start a turn" {
  send_to_worker alice keep-me
  export AGMSG_CLAUDE_BRIDGE_DB_FAIL_AT=verify
  run bridge
  [ ! -e "$CAPTURE/call-count" ]
  shopt -s nullglob
  leftover=("$RUN"/inflight-record.*)
  [ "${#leftover[@]}" -eq 1 ]
  [ "$(db_scalar "SELECT COUNT(*) FROM messages WHERE to_agent='worker' AND read_at IS NULL;")" -eq 0 ]
}

@test "missing DB during mark-read verify keeps inflight instead of treating it as unmarked" {
  send_to_worker alice keep-me
  local mid
  mid="$(db_scalar "SELECT id FROM messages WHERE to_agent='worker' AND read_at IS NULL;")"
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  # shellcheck disable=SC1091
  source "$TYPES/claude-code/_delivery.sh"
  rm -f "$TEST_SKILL_DIR/db/messages.db"
  run agmsg_claude_code_mark_exact team worker "$mid"
  [ "$status" -eq 2 ]
}

@test "a second unverified mark-read publishes a new epoch instead of stalling" {
  send_to_worker alice keep-me
  export AGMSG_CLAUDE_BRIDGE_DB_FAIL_AT=verify
  run bridge
  send_to_worker alice keep-me-2
  run bridge
  [ ! -e "$CAPTURE/call-count" ]
  shopt -s nullglob
  leftover=("$RUN"/inflight-record.*)
  [ "${#leftover[@]}" -eq 2 ]
}

# The lifecycle decision through the real bridge (ADR 0010): the watch times
# out, and the next arm is preceded by the check.
start_lifecycle_bridge() {
  mkdir -p "$RUN"
  printf 'unknown\n' > "$RUN/owner.team"
  : > "$RUN/activity.team"
  touch -t 202001010000 "$RUN/activity.team"
  bash "$TYPES/claude-code/claude-code-bridge.sh" \
    --project "$PROJ" --team team --name worker --identity-key test-key. \
    --watch-timeout 2 --interval 1 --turn-timeout 5 > "$TEST_SKILL_DIR/life.log" 2>&1 &
  LIFE_PID=$!
  test_fixture_register_owned_pid "$LIFE_PID"
  REC="$(SKILL_DIR="$TEST_SKILL_DIR" bash -c 'source "$1/lib/storage.sh"; source "$1/lib/actas-lock.sh"; agmsg_spawn_path team worker' _ "$SCRIPTS")"
  printf 'pid:%s\t%s\tclaude-code\n' "$LIFE_PID" "$PROJ" > "$REC"
  touch -t 202001010000 "$REC"
}

@test "claude-code bridge exits by itself once its team is idle" {
  start_lifecycle_bridge
  wait "$LIFE_PID"
  grep -q 'reason=idle' "$TEST_SKILL_DIR/life.log"
  [ ! -e "$REC" ]
}

#!/usr/bin/env bats

load test_helper

socket_is_ready() {
  [ -S "$1" ]
}

file_is_nonempty() {
  [ -s "$1" ]
}

setup() {
  setup_test_env
  export PROJ="$TEST_SKILL_DIR/proj"
  mkdir -p "$PROJ"
  bash "$SCRIPTS/join.sh" team alice codex "$PROJ" >/dev/null
  bash "$SCRIPTS/join.sh" team bob codex "$PROJ" >/dev/null
}

teardown() {
  rm -rf "$PROJ"
  teardown_test_env
}

write_bridge_timeout_runner() {
  local runner="$TEST_SKILL_DIR/run-with-timeout.js"
  cat >"$runner" <<'EOF'
const { spawn } = require("child_process");

const timeoutMs = Number(process.argv[2]);
const command = process.argv[3];
const args = process.argv.slice(4);
let timedOut = false;
let exited = false;
let stdout = "";
let stderr = "";

const child = spawn(command, args, { env: process.env, stdio: ["ignore", "pipe", "pipe"] });
child.stdout.on("data", (chunk) => { stdout += chunk; });
child.stderr.on("data", (chunk) => { stderr += chunk; });
child.on("error", (error) => {
  process.stderr.write(error.message);
  process.exit(127);
});

const timer = setTimeout(() => {
  timedOut = true;
  child.kill("SIGTERM");
  setTimeout(() => {
    if (!exited) child.kill("SIGKILL");
  }, 250).unref();
}, timeoutMs);

child.on("close", (code) => {
  exited = true;
  clearTimeout(timer);
  process.stdout.write(stdout);
  process.stderr.write(stderr);
  process.exit(timedOut ? 124 : (code ?? 1));
});
EOF
  printf '%s\n' "$runner"
}

@test "codex-bridge: help exits successfully" {
  run node "$TYPES/codex/codex-bridge.js" --help
  [ "$status" -eq 0 ]
  [[ "$output" =~ "Codex app-server bridge" ]]
}

# --- the log names who wrote each line (#784) ---------------------------
#     The launcher appends this process's stderr to a per-identity log that has
#     more than one writer by construction, and lines were reported spliced
#     mid-word. Three things reach that file from the bridge and only one is a
#     log record: diagnostics (ours, whole lines), the child app-server's own
#     stderr (arbitrary chunks), and agent message deltas (partial by name).
#     These pin what can be pinned from a POSIX machine: a diagnostic says who
#     wrote it, it never continues someone else's half-line, and stdout is left
#     alone.
#
#     `grep -q` rather than `[[ ]]` in the non-last positions: on bash 3.2,
#     which is what macOS CI runs, a false `[[ ]]` there reports ok.

@test "codex-bridge: every diagnostic line carries the pid that wrote it" {
  # stderr only, so a prefix leaking into stdout cannot be mistaken for this
  # passing. `2>&1 >/dev/null` in that order keeps stderr and drops stdout.
  run bash -c 'node "$1" 2>&1 >/dev/null' _ "$TYPES/codex/codex-bridge.js"
  [ "$status" -eq 1 ]
  # `[<digits>] ` and then the message, on one line — the prefix is what makes
  # a spliced line show two pids instead of reading as a single line.
  printf '%s\n' "$output" | grep -qE '^\[[0-9]+\] codex-bridge: --project is required$'
}

@test "codex-bridge: a diagnostic never continues the half-line streamed output left open" {
  # THE SHAPE #784 REPORTED, REACHED INSIDE ONE PROCESS. An agent message delta
  # is partial by name, so it ends mid-word; before the funnel, the diagnostic
  # that followed it landed on the same physical line and the record was
  # unreadable without any second writer and without any platform question.
  run bash -c 'node -e "
    const { writeErr, logLine } = require(process.argv[1]);
    writeErr(\"delta-ending-mid\");
    logLine(\"codex-bridge: the diagnostic after it\");
  " "$1" 2>&1 >/dev/null' _ "$TYPES/codex/codex-bridge.js"
  [ "$status" -eq 0 ]
  # The streamed bytes are unchanged and on their own line...
  printf '%s\n' "$output" | grep -qx 'delta-ending-mid'
  # ...and the diagnostic starts a line of its own, prefix first.
  printf '%s\n' "$output" | grep -qE '^\[[0-9]+\] codex-bridge: the diagnostic after it$'
  # `refute`, not `!`: a bare `! cmd` does not trip errexit on either bash.
  refute grep -q 'delta-ending-midcodex-bridge' <<<"$output"
}

@test "codex-bridge: only one place writes to stderr, so the funnel cannot be bypassed" {
  # The property above is only true while every write goes through `writeErr`.
  # A future `process.stderr.write` added elsewhere would silently reopen the
  # hole this test exists to close, so the count is pinned rather than the
  # behaviour of the writers that exist today.
  # Comment lines are stripped first: this file explains the funnel by naming
  # `process.stderr.write` in prose, and counting those would make the check
  # measure the commentary rather than the calls.
  run bash -c "grep -v '^[[:space:]]*\(//\|\*\)' \"\$1\" | grep -c 'process\.stderr\.write'" _ "$TYPES/codex/codex-bridge.js"
  [ "$status" -eq 0 ]
  [ "$output" = "1" ]
}

@test "codex-bridge: a multi-byte character split across child stderr chunks survives byte-for-byte" {
  # THROUGH THE PRODUCTION WIRING, not by calling the funnel directly: what is
  # being pinned is that the child's stderr reaches the log undecoded, and only
  # the real `child.stderr` handler can show that.
  #
  # The app-server writes a 3-byte character with the split INSIDE it, in two
  # `data` events. Decoding each chunk on arrival — which an earlier revision of
  # this change did — turns both halves into replacement characters and destroys
  # the child's diagnostic. That is data loss the direct Buffer write it
  # replaced did not have.
  local fake="$TEST_SKILL_DIR/fake-split-utf8.js"
  cat >"$fake" <<'EOF'
const full = Buffer.from("日本語\n", "utf8");
process.stderr.write(full.subarray(0, 4));       // ends mid-character
setTimeout(() => {
  process.stderr.write(full.subarray(4));
  setTimeout(() => process.exit(0), 20);
}, 20);
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run bash -c 'node "$1" --project "$2" --team team --name alice --timeout 1 --interval 1 --max-wakes 1 2>&1 >/dev/null' _ "$TYPES/codex/codex-bridge.js" "$PROJ"
  printf '%s\n' "$output" | grep -q '日本語'
  # `refute`, not `!`: a bare `! cmd` does not trip errexit on either bash.
  refute grep -q $'\ufffd' <<<"$output"
}

@test "codex-bridge: stdout is NOT prefixed — it is an interface, not a diagnostic" {
  # `--resolve-only`, the thread-id list and `usage()` are read by people and
  # asserted by other tests here. Prefixing them would change a contract, so
  # this fails if the prefix ever spreads to stdout.
  run node "$TYPES/codex/codex-bridge.js" --help
  [ "$status" -eq 0 ]
  printf '%s\n' "${lines[0]}" | grep -q '^Usage:'
  [[ ! "$output" =~ \[[0-9]+\]\  ]]
}

@test "codex-bridge: toPosixPath maps Windows drive paths to POSIX paths" {
  run node -e 'const { toPosixPath } = require(process.argv[1]); const expected = "/c/Users/me/OneDrive/codex-work"; if (toPosixPath(String.raw`C:\Users\me\OneDrive\codex-work`) !== expected) process.exit(1); if (toPosixPath("C:/Users/me/OneDrive/codex-work") !== expected) process.exit(1);' "$TYPES/codex/codex-bridge.js"
  [ "$status" -eq 0 ]
}

@test "codex-bridge: toPosixPath leaves POSIX paths unchanged" {
  run node -e 'const { toPosixPath } = require(process.argv[1]); if (toPosixPath("/c/Users/me/OneDrive/codex-work") !== "/c/Users/me/OneDrive/codex-work") process.exit(1); if (toPosixPath("/home/me/x") !== "/home/me/x") process.exit(1);' "$TYPES/codex/codex-bridge.js"
  [ "$status" -eq 0 ]
}

@test "codex-bridge: toPosixPath maps UNC paths to POSIX paths" {
  run node -e 'const { toPosixPath } = require(process.argv[1]); if (toPosixPath(String.raw`\\host\share\proj`) !== "//host/share/proj") process.exit(1);' "$TYPES/codex/codex-bridge.js"
  [ "$status" -eq 0 ]
}

@test "codex-bridge: toPosixPath preserves a literal backslash in a POSIX path" {
  # On POSIX hosts a backslash is a valid filename character; a driveless path
  # must be returned byte-for-byte so a genuine registration is not mangled.
  run node -e 'const { toPosixPath } = require(process.argv[1]); const p = String.raw`/tmp/proj\withslash`; if (toPosixPath(p) !== p) process.exit(1);' "$TYPES/codex/codex-bridge.js"
  [ "$status" -eq 0 ]
}

@test "codex-bridge: drain keeps an assumed-end turn active until an authoritative terminal event" {
  run node - "$TYPES/codex/codex-bridge.js" "$PROJ" <<'NODE'
const { CodexBridge } = require(process.argv[2]);
const project = process.argv[3];
const bridge = new CodexBridge({
  project,
  type: "codex",
  requestTimeoutMs: 0,
  turnTimeout: 0,
  maxWakes: 0,
}, [{ team: "team", name: "alice" }]);
bridge.turnActive = true;
bridge.threadIdle = false;
bridge.authoritativeIdle = false;
bridge.readDrainFence = () => ({ nonce: "test-nonce" });
bridge.publishDrainingMarker = () => {};
let authoritativeChecks = 0;
(async () => {
  await bridge.onTurnEnded({ authoritative: false });
  if (!bridge.turnActive || bridge.threadIdle || bridge.authoritativeIdle) process.exit(1);
  bridge.handleDrainCheckpoint = async () => { authoritativeChecks += 1; return true; };
  await bridge.onTurnEnded({ authoritative: true });
  if (bridge.turnActive || !bridge.threadIdle || !bridge.authoritativeIdle) process.exit(2);
  if (authoritativeChecks !== 1) process.exit(3);
})().catch(() => process.exit(4));
NODE
  [ "$status" -eq 0 ]
}

@test "codex-bridge: a valid fence at admission leaves the inline inbox unread" {
  local fence="$TEST_SKILL_DIR/run/drain.unit-drain-team.fence" now
  now="$(date +%s)"
  printf 'nonce=unit-nonce\nowner=unit-owner\nteam=unit-drain-team\nlease_epoch=%s\n' "$now" > "$fence"
  run node - "$TYPES/codex/codex-bridge.js" "$PROJ" <<'NODE'
const { CodexBridge } = require(process.argv[2]);
const project = process.argv[3];
const bridge = new CodexBridge({
  project,
  type: "codex",
  requestTimeoutMs: 0,
  turnTimeout: 0,
  maxWakes: 0,
  inlineInbox: true,
}, [{ team: "unit-drain-team", name: "unit-worker" }]);
bridge.pendingWake = true;
bridge.turnActive = false;
bridge.threadIdle = true;
// Model an earlier local watchdog estimate: a valid fence must block admission
// but cannot self-exit until a server terminal event makes idle authoritative.
bridge.authoritativeIdle = false;
let reads = 0;
bridge.readInboxForPrompt = () => { reads += 1; return "must not be read"; };
bridge.publishDrainingMarker = () => {};
(async () => {
  await bridge.tryStartTurn();
  bridge.clearDrainRecheck();
  if (reads !== 0 || !bridge.pendingWake) process.exit(1);
})().catch(() => process.exit(2));
NODE
  [ "$status" -eq 0 ]
}

@test "codex-bridge: fence check and synchronous consume have no event-loop gap" {
  run node - "$TYPES/codex/codex-bridge.js" "$PROJ" <<'NODE'
const { CodexBridge } = require(process.argv[2]);
const project = process.argv[3];
const bridge = new CodexBridge({
  project,
  type: "codex",
  requestTimeoutMs: 0,
  turnTimeout: 0,
  maxWakes: 0,
  inlineInbox: true,
}, [{ team: "team", name: "alice" }]);
bridge.pendingWake = true;
bridge.threadId = "thread-1";
let microtaskRan = false;
bridge.handleDrainCheckpointSync = () => {
  queueMicrotask(() => { microtaskRan = true; });
  return false;
};
const epochBefore = bridge.turnEpoch;
bridge.readInboxForPrompt = () => {
  if (microtaskRan) throw new Error("event loop yielded between fence check and consume");
  // Mirrors the real contract: readInboxForPrompt advances turnEpoch itself
  // and stages { bySender, pairs } -- pairs is the identities whose
  // consumption verified this epoch (see codex-bridge.js).
  bridge.turnEpoch += 1;
  bridge.pendingConsumption = { bySender: new Map([["sender", [1]]]), pairs: [{ team: "team", name: "alice" }] };
  return "message";
};
bridge.buildPrompt = () => "message";
bridge.flushOutbound = () => {};
bridge.client.request = () => Promise.resolve({});
(async () => {
  await bridge.tryStartTurn();
  bridge.clearTurnWatchdog();
  if (!bridge.turnActive || bridge.pendingWake) process.exit(1);
  if (bridge.turnEpoch !== epochBefore + 1) process.exit(3);
  if (!bridge.turnSnapshots.has(bridge.activeTurnEpoch)) process.exit(4);
})().catch(() => process.exit(2));
NODE
  [ "$status" -eq 0 ]
}

@test "codex-bridge: resolve-only prints the selected identity" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  run node "$TYPES/codex/codex-bridge.js" --project "$PROJ" --team team --name alice --resolve-only
  [ "$status" -eq 0 ]
  [ "$output" = $'team\talice' ]
}

@test "codex-bridge: resolve-only rejects multiple identities without a role pair" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  run node "$TYPES/codex/codex-bridge.js" --project "$PROJ" --resolve-only
  [ "$status" -eq 1 ]
  [[ "$output" =~ "launch one bridge per --pair" ]]
}

@test "codex-bridge: explicit --pair keeps a single identity" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  run node "$TYPES/codex/codex-bridge.js" --project "$PROJ" --pair $'team\tbob' --resolve-only
  [ "$status" -eq 0 ]
  [ "$output" = $'team\tbob' ]
}

@test "codex-bridge: rejects unsupported app-server endpoints" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  run node "$TYPES/codex/codex-bridge.js" --project "$PROJ" --team team --name alice --app-server http://127.0.0.1:9999
  [ "$status" -eq 1 ]
  [[ "$output" =~ "supports only unix://PATH or ws://host:port" ]]
}

@test "codex-bridge: connects to unix app-server sockets over websocket" {
  run node -e 'const net = require("net"); const crypto = require("crypto"); if (!net || !crypto) process.exit(1);'
  if [ "$status" -ne 0 ]; then
    skip "node net/crypto modules are not available in this sandbox"
  fi
  run node -e 'const fs = require("fs"); const net = require("net"); const sock = process.argv[1]; try { fs.unlinkSync(sock); } catch (_) {} const server = net.createServer(); server.on("error", () => process.exit(2)); server.listen(sock, () => server.close(() => { try { fs.unlinkSync(sock); } catch (_) {} process.exit(0); }));' "$TEST_SKILL_DIR/probe.sock"
  if [ "$status" -ne 0 ]; then
    skip "unix socket listen is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-ws-app-server.js"
  local sock="$TEST_SKILL_DIR/fake-ws-app-server.sock"
  local log="$TEST_SKILL_DIR/fake-ws-app-server.log"
  cat >"$fake" <<'EOF'
const crypto = require("crypto");
const fs = require("fs");
const net = require("net");

const sock = process.argv[2];
const log = process.argv[3];
try { fs.unlinkSync(sock); } catch (_) {}

function sendFrame(socket, value) {
  const payload = Buffer.from(JSON.stringify(value), "utf8");
  let header;
  if (payload.length < 126) {
    header = Buffer.from([0x81, payload.length]);
  } else {
    header = Buffer.alloc(4);
    header[0] = 0x81;
    header[1] = 126;
    header.writeUInt16BE(payload.length, 2);
  }
  socket.write(Buffer.concat([header, payload]));
}

function handleMessage(socket, message) {
  fs.appendFileSync(log, `${message.method}\n`);
  if (message.method === "process/spawn") fs.appendFileSync(log, `${JSON.stringify(message.params.command)}\n`);
  if (message.method === "initialize") {
    sendFrame(socket, { jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    sendFrame(socket, {
      jsonrpc: "2.0",
      id: message.id,
      result: { thread: { id: message.params.threadId, status: { type: "idle" } } },
    });
  } else if (message.method === "process/spawn") {
    sendFrame(socket, { jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      sendFrame(socket, {
        jsonrpc: "2.0",
        method: "process/exited",
        params: {
          processHandle: message.params.processHandle,
          exitCode: 0,
          stdout: "status=pending count=1 max_id=1\n",
          stderr: "",
        },
      });
    }, 10);
  } else if (message.method === "turn/start") {
    sendFrame(socket, { jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      sendFrame(socket, {
        jsonrpc: "2.0",
        method: "turn/completed",
        params: { threadId: message.params.threadId, turn: { id: "turn-1" } },
      });
    }, 10);
  }
}

function parseFrames(socket, state, chunk) {
  state.buffer = Buffer.concat([state.buffer, chunk]);
  while (state.buffer.length >= 2) {
    const opcode = state.buffer[0] & 0x0f;
    let length = state.buffer[1] & 0x7f;
    let offset = 2;
    if (length === 126) {
      if (state.buffer.length < offset + 2) return;
      length = state.buffer.readUInt16BE(offset);
      offset += 2;
    } else if (length === 127) {
      if (state.buffer.length < offset + 8) return;
      length = state.buffer.readUInt32BE(offset + 4);
      offset += 8;
    }
    const masked = (state.buffer[1] & 0x80) !== 0;
    const maskOffset = offset;
    if (masked) offset += 4;
    if (state.buffer.length < offset + length) return;
    let payload = state.buffer.slice(offset, offset + length);
    if (masked) {
      const mask = state.buffer.slice(maskOffset, maskOffset + 4);
      payload = Buffer.from(payload.map((byte, index) => byte ^ mask[index % 4]));
    }
    state.buffer = state.buffer.slice(offset + length);
    if (opcode === 0x1) handleMessage(socket, JSON.parse(payload.toString("utf8")));
  }
}

const server = net.createServer((socket) => {
  const state = { buffer: Buffer.alloc(0), upgraded: false, header: Buffer.alloc(0) };
  socket.on("data", (chunk) => {
    if (!state.upgraded) {
      state.header = Buffer.concat([state.header, chunk]);
      const end = state.header.indexOf("\r\n\r\n");
      if (end === -1) return;
      const header = state.header.slice(0, end).toString("utf8");
      const rest = state.header.slice(end + 4);
      const key = (header.match(/Sec-WebSocket-Key: (.*)\r\n/i) || [])[1].trim();
      const accept = crypto.createHash("sha1").update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64");
      socket.write([
        "HTTP/1.1 101 Switching Protocols",
        "Upgrade: websocket",
        "Connection: Upgrade",
        `Sec-WebSocket-Accept: ${accept}`,
        "",
        "",
      ].join("\r\n"));
      state.upgraded = true;
      if (rest.length > 0) parseFrames(socket, state, rest);
      return;
    }
    parseFrames(socket, state, chunk);
  });
  socket.on("close", () => server.close(() => process.exit(0)));
});

server.listen(sock);
EOF

  node "$fake" "$sock" "$log" 3>&- &
  local server_pid="$!"
  wait_until 5 socket_is_ready "$sock"

  run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-existing \
    --app-server "unix://$sock" --timeout 1 --interval 1 --max-wakes 1 \
    --owner codex-session.12345

  kill "$server_pid" 2>/dev/null || true

  [ "$status" -eq 0 ]
  [[ "$output" =~ "resumed thread thread-existing" ]]
  [[ "$output" =~ "started turn" ]]
  grep -q "initialize" "$log"
  grep -q "thread/resume" "$log"
  grep -q "process/spawn" "$log"
  grep -q "codex-session.12345" "$log"
  grep -q "turn/start" "$log"
}

@test "codex-bridge: connects to ws://host:port app-server endpoints" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  run node -e 'const net = require("net"); const crypto = require("crypto"); if (!net || !crypto) process.exit(1);'
  if [ "$status" -ne 0 ]; then
    skip "node net/crypto modules are not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-ws-tcp-app-server.js"
  local portfile="$TEST_SKILL_DIR/fake-ws-tcp.port"
  local log="$TEST_SKILL_DIR/fake-ws-tcp-app-server.log"
  rm -f "$portfile"
  cat >"$fake" <<'EOF'
const crypto = require("crypto");
const fs = require("fs");
const net = require("net");

const portfile = process.argv[2];
const log = process.argv[3];

function sendFrame(socket, value) {
  const payload = Buffer.from(JSON.stringify(value), "utf8");
  let header;
  if (payload.length < 126) {
    header = Buffer.from([0x81, payload.length]);
  } else {
    header = Buffer.alloc(4);
    header[0] = 0x81;
    header[1] = 126;
    header.writeUInt16BE(payload.length, 2);
  }
  socket.write(Buffer.concat([header, payload]));
}

function handleMessage(socket, message) {
  fs.appendFileSync(log, `${message.method}\n`);
  if (message.method === "initialize") {
    sendFrame(socket, { jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    sendFrame(socket, {
      jsonrpc: "2.0",
      id: message.id,
      result: { thread: { id: message.params.threadId, status: { type: "idle" } } },
    });
  } else if (message.method === "process/spawn") {
    sendFrame(socket, { jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      sendFrame(socket, {
        jsonrpc: "2.0",
        method: "process/exited",
        params: { processHandle: message.params.processHandle, exitCode: 0, stdout: "status=pending count=1 max_id=1\n", stderr: "" },
      });
    }, 10);
  } else if (message.method === "turn/start") {
    sendFrame(socket, { jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      sendFrame(socket, { jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "turn-1" } } });
    }, 10);
  }
}

function parseFrames(socket, state, chunk) {
  state.buffer = Buffer.concat([state.buffer, chunk]);
  while (state.buffer.length >= 2) {
    const opcode = state.buffer[0] & 0x0f;
    let length = state.buffer[1] & 0x7f;
    let offset = 2;
    if (length === 126) {
      if (state.buffer.length < offset + 2) return;
      length = state.buffer.readUInt16BE(offset);
      offset += 2;
    }
    const masked = (state.buffer[1] & 0x80) !== 0;
    const maskOffset = offset;
    if (masked) offset += 4;
    if (state.buffer.length < offset + length) return;
    let payload = state.buffer.slice(offset, offset + length);
    if (masked) {
      const mask = state.buffer.slice(maskOffset, maskOffset + 4);
      payload = Buffer.from(payload.map((byte, index) => byte ^ mask[index % 4]));
    }
    state.buffer = state.buffer.slice(offset + length);
    if (opcode === 0x1) handleMessage(socket, JSON.parse(payload.toString("utf8")));
  }
}

const server = net.createServer((socket) => {
  const state = { buffer: Buffer.alloc(0), upgraded: false, header: Buffer.alloc(0) };
  socket.on("data", (chunk) => {
    if (!state.upgraded) {
      state.header = Buffer.concat([state.header, chunk]);
      const end = state.header.indexOf("\r\n\r\n");
      if (end === -1) return;
      const header = state.header.slice(0, end).toString("utf8");
      const rest = state.header.slice(end + 4);
      const key = (header.match(/Sec-WebSocket-Key: (.*)\r\n/i) || [])[1].trim();
      const accept = crypto.createHash("sha1").update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64");
      socket.write(["HTTP/1.1 101 Switching Protocols", "Upgrade: websocket", "Connection: Upgrade", `Sec-WebSocket-Accept: ${accept}`, "", ""].join("\r\n"));
      state.upgraded = true;
      if (rest.length > 0) parseFrames(socket, state, rest);
      return;
    }
    parseFrames(socket, state, chunk);
  });
  socket.on("close", () => server.close(() => process.exit(0)));
});

server.listen(0, "127.0.0.1", () => {
  fs.writeFileSync(portfile, String(server.address().port));
});
EOF

  node "$fake" "$portfile" "$log" 3>&- &
  local server_pid="$!"
  wait_until 5 file_is_nonempty "$portfile"
  local port
  port="$(cat "$portfile")"

  run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-existing \
    --app-server "ws://127.0.0.1:$port" --timeout 1 --interval 1 --max-wakes 1

  kill "$server_pid" 2>/dev/null || true

  [ "$status" -eq 0 ]
  [[ "$output" =~ "resumed thread thread-existing" ]]
  grep -q "initialize" "$log"
  grep -q "thread/resume" "$log"
}

@test "codex-bridge: times out when a websocket upgrade never completes" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  run node -e 'const net = require("net"); if (!net) process.exit(1);'
  if [ "$status" -ne 0 ]; then
    skip "node net module is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-ws-handshake-stall.js"
  local portfile="$TEST_SKILL_DIR/fake-ws-handshake-stall.port"
  local log="$TEST_SKILL_DIR/fake-ws-handshake-stall.log"
  rm -f "$portfile"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const net = require("net");

const portfile = process.argv[2];
const log = process.argv[3];

const server = net.createServer((socket) => {
  fs.appendFileSync(log, "accepted\n");
  socket.on("data", () => {
    fs.appendFileSync(log, "received-handshake\n");
  });
  socket.on("close", () => server.close(() => process.exit(0)));
});

server.listen(0, "127.0.0.1", () => {
  fs.writeFileSync(portfile, String(server.address().port));
});
EOF

  node "$fake" "$portfile" "$log" 3>&- &
  local server_pid="$!"
  wait_until 5 file_is_nonempty "$portfile"
  local port
  port="$(cat "$portfile")"
  local runner
  runner="$(write_bridge_timeout_runner)"

  run node "$runner" 3000 node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-existing \
    --app-server "ws://127.0.0.1:$port" --connect-timeout-ms 100 --request-timeout-ms 1000 \
    --timeout 1 --interval 1

  kill "$server_pid" 2>/dev/null || true

  [ "$status" -eq 1 ]
  [[ "$output" =~ "websocket handshake timed out" ]]
  grep -q "accepted" "$log"
  grep -q "received-handshake" "$log"
}

@test "codex-bridge: times out when an app-server request never responds" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  run node -e 'const net = require("net"); const crypto = require("crypto"); if (!net || !crypto) process.exit(1);'
  if [ "$status" -ne 0 ]; then
    skip "node net/crypto modules are not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-ws-request-stall.js"
  local portfile="$TEST_SKILL_DIR/fake-ws-request-stall.port"
  local log="$TEST_SKILL_DIR/fake-ws-request-stall.log"
  rm -f "$portfile"
  cat >"$fake" <<'EOF'
const crypto = require("crypto");
const fs = require("fs");
const net = require("net");

const portfile = process.argv[2];
const log = process.argv[3];

const server = net.createServer((socket) => {
  const state = { upgraded: false, header: Buffer.alloc(0) };
  socket.on("data", (chunk) => {
    if (!state.upgraded) {
      state.header = Buffer.concat([state.header, chunk]);
      const end = state.header.indexOf("\r\n\r\n");
      if (end === -1) return;
      const header = state.header.slice(0, end).toString("utf8");
      const key = (header.match(/Sec-WebSocket-Key: (.*)\r\n/i) || [])[1].trim();
      const accept = crypto.createHash("sha1").update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64");
      socket.write(["HTTP/1.1 101 Switching Protocols", "Upgrade: websocket", "Connection: Upgrade", `Sec-WebSocket-Accept: ${accept}`, "", ""].join("\r\n"));
      fs.appendFileSync(log, "upgraded\n");
      state.upgraded = true;
      return;
    }
    fs.appendFileSync(log, "ignored-frame\n");
  });
  socket.on("close", () => server.close(() => process.exit(0)));
});

server.listen(0, "127.0.0.1", () => {
  fs.writeFileSync(portfile, String(server.address().port));
});
EOF

  node "$fake" "$portfile" "$log" 3>&- &
  local server_pid="$!"
  wait_until 5 file_is_nonempty "$portfile"
  local port
  port="$(cat "$portfile")"
  local runner
  runner="$(write_bridge_timeout_runner)"

  run node "$runner" 3000 node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-existing \
    --app-server "ws://127.0.0.1:$port" --connect-timeout-ms 1000 --request-timeout-ms 100 \
    --timeout 1 --interval 1

  kill "$server_pid" 2>/dev/null || true

  [ "$status" -eq 1 ]
  [[ "$output" =~ "app-server request 'initialize' timed out" ]]
  grep -q "upgraded" "$log"
  grep -q "ignored-frame" "$log"
}

@test "codex-bridge: times out when a stdio app-server request never responds" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-stdio-request-stall.js"
  local log="$TEST_SKILL_DIR/fake-stdio-request-stall.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");

const log = process.argv[2];
const rl = readline.createInterface({ input: process.stdin });

rl.on("line", (line) => {
  const message = JSON.parse(line);
  fs.appendFileSync(log, `${message.method}\n`);
  // Deliberately keep the process alive and never answer initialize.
});
EOF

  local runner
  runner="$(write_bridge_timeout_runner)"

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log" run node "$runner" 3000 node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-existing \
    --request-timeout-ms 500 --timeout 1 --interval 1

  [ "$status" -eq 1 ]
  [[ "$output" =~ "app-server request 'initialize' timed out" ]]
  grep -q "initialize" "$log"
}

@test "codex-bridge: refuses when the same identity already has a live bridge" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  echo "$$" > "$TEST_SKILL_DIR/run/codex-bridge.team.alice.pid"

  run node "$TYPES/codex/codex-bridge.js" --project "$PROJ" --team team --name alice
  [ "$status" -eq 1 ]
  [[ "$output" =~ "bridge already running" ]]
}

@test "codex-bridge: accepts its PID when the launcher records it before startup (#442)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  local wrapper="$TEST_SKILL_DIR/run-with-preseeded-pid.sh"
  cat > "$wrapper" <<'EOF'
#!/usr/bin/env bash
pidfile="$1"
shift
printf '%s\n' "$$" > "$pidfile"
exec "$@"
EOF
  chmod +x "$wrapper"

  AGMSG_CODEX_APP_SERVER_CMD="exit 1" run "$wrapper" \
    "$TEST_SKILL_DIR/run/codex-bridge.team.alice.pid" \
    node "$TYPES/codex/codex-bridge.js" --project "$PROJ" --team team --name alice

  [ "$status" -ne 0 ]
  [[ ! "$output" =~ "bridge already running" ]]
}

# --- single-instance identity (#12): a live pid is not necessarily our bridge ---

# Start a bridge that idles in app-server startup, publish its lease, and leave the
# project/pairs/host values a matching lease must carry in LEASE_PROJECT/PAIRS/HOST.
capture_lease_values() {
  local probe_pid lease i
  AGMSG_CODEX_APP_SERVER_CMD="sleep 300" node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --request-timeout-ms 60000 \
    >/dev/null 2>&1 &
  probe_pid=$!
  lease="$TEST_SKILL_DIR/run/codex-bridge-lease.$probe_pid"
  for i in $(seq 1 100); do
    [ -s "$lease" ] && break
    sleep 0.1
  done
  [ -s "$lease" ] || { kill "$probe_pid" 2>/dev/null; return 1; }
  LEASE_PROJECT="$(sed -n 's/^project=//p' "$lease")"
  LEASE_PAIRS="$(sed -n 's/^pairs=//p' "$lease")"
  LEASE_HOST="$(sed -n 's/^host=//p' "$lease")"
  kill "$probe_pid" 2>/dev/null || true
  wait "$probe_pid" 2>/dev/null || true
  rm -f "$TEST_SKILL_DIR/run/codex-bridge.team.alice".* "$lease"
}

# "<src> <token>" for pid, by the same method codex-bridge.js startToken() uses.
current_start_token() {
  local pid="$1" stat tok
  if [ -r "/proc/$pid/stat" ]; then
    stat="$(cat "/proc/$pid/stat")"
    set -- ${stat##*)}
    # $1 is stat field 3 (state), so starttime (field 22) is $20.
    printf 'proc %s' "${20}"
    return 0
  fi
  tok="$(ps -o lstart= -p "$pid")"
  tok="${tok#"${tok%%[![:space:]]*}"}"
  tok="${tok%"${tok##*[![:space:]]}"}"
  printf 'ps %s' "$tok"
}

# A start token that differs from pid's real one but is well-formed for its src.
other_start_token() {
  case "$1" in
    proc) printf '1' ;;
    *) printf 'Thu Jan  1 00:00:01 1970' ;;
  esac
}

# write_lease_file <pid> <src> <start> [mutation]
write_lease_file() {
  local pid="$1" src="$2" start="$3" mutation="${4:-}"
  local file="$TEST_SKILL_DIR/run/codex-bridge-lease.$pid"
  local v=1 proj="$LEASE_PROJECT" pairs="$LEASE_PAIRS" host="$LEASE_HOST" lpid="$pid" lsrc="$src"
  local body trailer=$'\n'
  case "$mutation" in
    wrong-v) v=2 ;;
    short-project) proj="${proj%?}" ;;
    upper-project) proj="$(printf '%s' "$proj" | tr 'a-f' 'A-F')" ;;
    foreign-project) proj="$(printf '%040d' 0)" ;;
    foreign-pairs) pairs="$(printf '%040d' 0)" ;;
    foreign-host) host="not-this-host.invalid" ;;
    pid-mismatch) lpid=$((pid + 1)) ;;
    pid-garbage) lpid="12x" ;;
    unknown-src) lsrc=bogus ;;
    no-trailing-newline) trailer="" ;;
  esac
  body="v=$v
project=$proj
pairs=$pairs
host=$host
pid=$lpid
start=$start
startsrc=$lsrc"
  case "$mutation" in
    missing-host) body="$(printf '%s\n' "$body" | grep -v '^host=')" ;;
    duplicate-key) body="$body
start=$start" ;;
    unknown-key) body="$body
extra=1" ;;
    blank-trailing) trailer=$'\n\n' ;;
    crlf) body="$(printf '%s\n' "$body" | sed 's/$/\r/')"; body="${body%$'\n'}" ;;
    garbage-start) body="$(printf '%s\n' "$body" | sed 's/^start=.*/start=not-a-token/')" ;;
  esac
  printf '%s%s' "$body" "$trailer" > "$file"
}

# Occupant of the pidfile: a live, non-bridge process.
start_occupant() {
  sleep 300 &
  OCCUPANT=$!
}

run_bridge_over_pidfile() {
  mkdir -p "$TEST_SKILL_DIR/run"
  echo "$1" > "$TEST_SKILL_DIR/run/codex-bridge.team.alice.pid"
  AGMSG_CODEX_APP_SERVER_CMD="exit 1" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice
}

refused() {
  [[ "$output" =~ "bridge already running" || "$output" =~ "cannot verify existing bridge pid" ]]
}

@test "codex-bridge: refuses a live pid whose lease start token still matches (#12)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  capture_lease_values
  start_occupant
  read -r src tok <<<"$(current_start_token "$OCCUPANT")"
  write_lease_file "$OCCUPANT" "$src" "$tok"
  run_bridge_over_pidfile "$OCCUPANT"
  kill "$OCCUPANT" 2>/dev/null || true
  [ "$status" -eq 1 ]
  [[ "$output" =~ "bridge already running" ]]
  [ "$(cat "$TEST_SKILL_DIR/run/codex-bridge.team.alice.pid")" = "$OCCUPANT" ]
}

@test "codex-bridge: replaces the record when the pid was recycled by a non-bridge process (#12)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  capture_lease_values
  start_occupant
  read -r src tok <<<"$(current_start_token "$OCCUPANT")"
  write_lease_file "$OCCUPANT" "$src" "$(other_start_token "$src")"
  run_bridge_over_pidfile "$OCCUPANT"
  kill "$OCCUPANT" 2>/dev/null || true
  [[ ! "$output" =~ "bridge already running" ]]
  [[ ! "$output" =~ "cannot verify existing bridge pid" ]]
}

@test "codex-bridge: a mismatched token on a codex-bridge command line is still refused (#12)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  capture_lease_values
  bash -c 'sleep 300; : codex-bridge.js' &
  OCCUPANT=$!
  sleep 0.3
  read -r src tok <<<"$(current_start_token "$OCCUPANT")"
  write_lease_file "$OCCUPANT" "$src" "$(other_start_token "$src")"
  run_bridge_over_pidfile "$OCCUPANT"
  kill "$OCCUPANT" 2>/dev/null || true
  [ "$status" -eq 1 ]
  [[ "$output" =~ "bridge already running" ]]
}

@test "codex-bridge: a lease from another start-token source is refused (#12)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  capture_lease_values
  start_occupant
  read -r src tok <<<"$(current_start_token "$OCCUPANT")"
  if [ "$src" = proc ]; then other=ps; start="Thu Jan  1 00:00:01 1970"; else other=proc; start=1; fi
  write_lease_file "$OCCUPANT" "$other" "$start"
  run_bridge_over_pidfile "$OCCUPANT"
  kill "$OCCUPANT" 2>/dev/null || true
  [ "$status" -eq 1 ]
  [[ "$output" =~ "bridge already running" ]]
}

@test "codex-bridge: a missing lease keeps refusing a live pid (#12)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  start_occupant
  run_bridge_over_pidfile "$OCCUPANT"
  kill "$OCCUPANT" 2>/dev/null || true
  [ "$status" -eq 1 ]
  [[ "$output" =~ "bridge already running" ]]
}

@test "codex-bridge: a pid it may not signal is refused without a lease (#12)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  [ "$(id -u)" -ne 0 ] || skip "root can signal pid 1"
  run_bridge_over_pidfile 1
  [ "$status" -eq 1 ]
  [[ "$output" =~ "cannot verify existing bridge pid 1" ]]
}

@test "codex-bridge: lease acceptance matches the launcher's _read_lease (#12)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  capture_lease_values
  eval "$(sed -n '/^_read_lease() {/,/^}/p' "$TYPES/codex/codex-bridge-launcher.sh")"
  start_occupant
  read -r src tok <<<"$(current_start_token "$OCCUPANT")"
  local mutation accepted_by_launcher proceeded failures=""
  for mutation in "" no-trailing-newline blank-trailing missing-host duplicate-key unknown-key \
      wrong-v short-project upper-project pid-garbage unknown-src crlf garbage-start; do
    write_lease_file "$OCCUPANT" "$src" "$(other_start_token "$src")" "$mutation"
    if _read_lease "$TEST_SKILL_DIR/run/codex-bridge-lease.$OCCUPANT"; then accepted_by_launcher=1; else accepted_by_launcher=0; fi
    run_bridge_over_pidfile "$OCCUPANT"
    if refused; then proceeded=0; else proceeded=1; fi
    [ "$accepted_by_launcher" = "$proceeded" ] || failures="$failures [${mutation:-valid}: launcher=$accepted_by_launcher node-proceeded=$proceeded]"
  done
  kill "$OCCUPANT" 2>/dev/null || true
  [ -z "$failures" ] || { echo "parity broke:$failures"; return 1; }
}

@test "codex-bridge: a lease for another role, host, or pid is never proof of recycling (#12)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  capture_lease_values
  start_occupant
  read -r src tok <<<"$(current_start_token "$OCCUPANT")"
  local mutation
  for mutation in foreign-pairs foreign-host pid-mismatch; do
    write_lease_file "$OCCUPANT" "$src" "$(other_start_token "$src")" "$mutation"
    run_bridge_over_pidfile "$OCCUPANT"
    refused || { kill "$OCCUPANT" 2>/dev/null || true; echo "$mutation was not refused"; return 1; }
  done
  kill "$OCCUPANT" 2>/dev/null || true
}

@test "codex-bridge: a recycled pid is reclaimed whichever project the old lease named (#12)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  capture_lease_values
  start_occupant
  read -r src tok <<<"$(current_start_token "$OCCUPANT")"
  write_lease_file "$OCCUPANT" "$src" "$(other_start_token "$src")" foreign-project
  run_bridge_over_pidfile "$OCCUPANT"
  kill "$OCCUPANT" 2>/dev/null || true
  [[ ! "$output" =~ "bridge already running" ]]
  [[ ! "$output" =~ "cannot verify existing bridge pid" ]]
}

@test "codex-bridge: reclaiming a recycled pid leaves a metafile that names another pid (#12)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  capture_lease_values
  start_occupant
  read -r src tok <<<"$(current_start_token "$OCCUPANT")"
  write_lease_file "$OCCUPANT" "$src" "$(other_start_token "$src")"
  printf 'pid=999999\nproject=%s\n' "$PROJ" > "$TEST_SKILL_DIR/run/codex-bridge.team.alice.meta"
  # Exit as soon as the bridge would re-claim the pidfile after its first link
  # attempt hit the stale record, so only the stale cleanup has touched them.
  local spy="$TEST_SKILL_DIR/stop-at-records.js"
  cat >"$spy" <<'EOF'
const fs = require("fs");
const realWrite = fs.writeFileSync;
fs.writeFileSync = function (file, ...rest) {
  if (/codex-bridge\.team\.alice\.meta$/.test(String(file))) process.exit(0);
  return realWrite.call(this, file, ...rest);
};
const realLink = fs.linkSync;
let links = 0;
fs.linkSync = function (src, dest) {
  if (/codex-bridge\.team\.alice\.pid$/.test(String(dest)) && ++links > 1) process.exit(0);
  return realLink.call(this, src, dest);
};
EOF
  NODE_OPTIONS="--require $spy" run_bridge_over_pidfile "$OCCUPANT"
  kill "$OCCUPANT" 2>/dev/null || true
  [ ! -e "$TEST_SKILL_DIR/run/codex-bridge.team.alice.pid" ]
  grep -q '^pid=999999$' "$TEST_SKILL_DIR/run/codex-bridge.team.alice.meta"
}

@test "codex-bridge: an unreadable command line never proves a pid was recycled (#12)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  [ ! -r /proc/self/stat ] || skip "cmdline is read from /proc here, not ps"
  mkdir -p "$TEST_SKILL_DIR/run" "$TEST_SKILL_DIR/fake-ps"
  local real_ps
  real_ps="$(command -v ps)"
  cat >"$TEST_SKILL_DIR/fake-ps/ps" <<EOF
#!/bin/sh
case "\$*" in *command=*) exit 1 ;; esac
exec "$real_ps" "\$@"
EOF
  chmod +x "$TEST_SKILL_DIR/fake-ps/ps"
  capture_lease_values
  start_occupant
  read -r src tok <<<"$(current_start_token "$OCCUPANT")"
  write_lease_file "$OCCUPANT" "$src" "$(other_start_token "$src")"
  PATH="$TEST_SKILL_DIR/fake-ps:$PATH" run_bridge_over_pidfile "$OCCUPANT"
  kill "$OCCUPANT" 2>/dev/null || true
  [ "$status" -eq 1 ]
  [[ "$output" =~ "bridge already running" ]]
}

@test "codex-bridge: the lease is published before the pidfile can name the bridge (#12)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  local spy="$TEST_SKILL_DIR/fs-order-spy.js" events="$TEST_SKILL_DIR/fs-events.log"
  cat >"$spy" <<'EOF'
const fs = require("fs");
const log = process.env.FS_EVENTS_LOG;
const append = fs.appendFileSync;
const wrap = (name, label) => {
  const real = fs[name];
  fs[name] = function (...args) {
    const target = String(args[args.length > 1 && (name === "renameSync" || name === "linkSync") ? 1 : 0]);
    if (/codex-bridge(-lease)?\./.test(target) && !target.endsWith(".tmp")) {
      append(log, `${label} ${target}\n`);
    }
    return real.apply(this, args);
  };
};
wrap("writeFileSync", "write");
wrap("renameSync", "rename");
wrap("linkSync", "link");
EOF
  FS_EVENTS_LOG="$events" NODE_OPTIONS="--require $spy" \
    AGMSG_CODEX_APP_SERVER_CMD="sleep 300" node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --request-timeout-ms 60000 \
    >"$TEST_SKILL_DIR/spy-bridge.log" 2>&1 &
  local bridge=$! i
  for i in $(seq 1 100); do
    grep -q "^link .*codex-bridge\.team\.alice\.pid$" "$events" 2>/dev/null && break
    sleep 0.05
  done
  kill "$bridge" 2>/dev/null || true
  wait "$bridge" 2>/dev/null || true
  local lease_line pid_line
  lease_line="$(grep -n "^rename .*codex-bridge-lease\." "$events" | head -1 | cut -d: -f1)"
  pid_line="$(grep -n "^link .*codex-bridge\.team\.alice\.pid$" "$events" | head -1 | cut -d: -f1)"
  [ -n "$lease_line" ] || { cat "$TEST_SKILL_DIR/spy-bridge.log"; return 1; }
  [ -n "$pid_line" ]
  [ "$lease_line" -lt "$pid_line" ]
}

# --- pidfile claim is atomic (#57) ---

# Two bridges for one identity, both held after the early liveness check and
# before the pidfile claim; A claims first, then B is released and must refuse.
run_gated_claim_race() {
  local gate_a="$TEST_SKILL_DIR/gate-a" gate_b="$TEST_SKILL_DIR/gate-b" i
  local pidfile="$TEST_SKILL_DIR/run/codex-bridge.team.alice.pid"
  AGMSG_TEST_CODEX_BRIDGE_CLAIM_GATE="$gate_a" AGMSG_CODEX_APP_SERVER_CMD="sleep 300"     node "$TYPES/codex/codex-bridge.js" --project "$PROJ" --team team --name alice     --request-timeout-ms 60000 >"$TEST_SKILL_DIR/bridge-a.log" 2>&1 &
  BRIDGE_A=$!
  AGMSG_TEST_CODEX_BRIDGE_CLAIM_GATE="$gate_b" AGMSG_CODEX_APP_SERVER_CMD="sleep 300"     node "$TYPES/codex/codex-bridge.js" --project "$PROJ" --team team --name alice     --request-timeout-ms 60000 >"$TEST_SKILL_DIR/bridge-b.log" 2>&1 &
  BRIDGE_B=$!
  for i in $(seq 1 200); do
    [ -e "$gate_a.ready" ] && [ -e "$gate_b.ready" ] && break
    sleep 0.05
  done
  [ -e "$gate_a.ready" ] && [ -e "$gate_b.ready" ]
  touch "$gate_a.go"
  for i in $(seq 1 200); do
    [ "$(cat "$pidfile" 2>/dev/null)" = "$BRIDGE_A" ] && break
    sleep 0.05
  done
  [ "$(cat "$pidfile")" = "$BRIDGE_A" ]
  touch "$gate_b.go"
  for i in $(seq 1 200); do
    kill -0 "$BRIDGE_B" 2>/dev/null || break
    sleep 0.05
  done
  BRIDGE_B_STATUS=0
  wait "$BRIDGE_B" || BRIDGE_B_STATUS=$?
}

@test "codex-bridge: a second bridge past the early check cannot take the pidfile from the first (#57)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  run_gated_claim_race
  local pidfile_now
  pidfile_now="$(cat "$TEST_SKILL_DIR/run/codex-bridge.team.alice.pid")"
  kill "$BRIDGE_A" 2>/dev/null || true
  wait "$BRIDGE_A" 2>/dev/null || true
  [ "$BRIDGE_B_STATUS" -eq 1 ]
  grep -q "bridge already running" "$TEST_SKILL_DIR/bridge-b.log"
  [ "$pidfile_now" = "$BRIDGE_A" ]
}

@test "codex-bridge: two bridges reclaiming the same stale pidfile leave exactly one owner (#57)" {
  skip_on_windows "codex bridge identity resolution on Windows (#182)"
  mkdir -p "$TEST_SKILL_DIR/run"
  sh -c 'exit 0' &
  local dead=$!
  wait "$dead"
  echo "$dead" > "$TEST_SKILL_DIR/run/codex-bridge.team.alice.pid"
  run_gated_claim_race
  local pidfile_now
  pidfile_now="$(cat "$TEST_SKILL_DIR/run/codex-bridge.team.alice.pid")"
  kill "$BRIDGE_A" 2>/dev/null || true
  wait "$BRIDGE_A" 2>/dev/null || true
  [ "$BRIDGE_B_STATUS" -eq 1 ]
  grep -q "bridge already running" "$TEST_SKILL_DIR/bridge-b.log"
  [ "$pidfile_now" = "$BRIDGE_A" ]
}

@test "codex-bridge: starts a turn when app-server reports watch-once pending" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-app-server.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: { thread: { id: "thread-1", status: { type: "idle" } } },
    });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "process/exited",
        params: {
          processHandle: message.params.processHandle,
          exitCode: 0,
          stdout: "status=pending count=1 max_id=1\n",
          stderr: "",
        },
      });
    }, 10);
  } else if (message.method === "turn/start") {
    if (!message.params.input[0].text.includes("agmsg has unread messages")) {
      send({ jsonrpc: "2.0", id: message.id, error: { message: "missing wakeup prompt" } });
      return;
    }
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "turn/completed",
        params: { threadId: message.params.threadId, turn: { id: "turn-1" } },
      });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 1

  [ "$status" -eq 0 ]
  [[ "$output" =~ "wakeup 1" ]]
}

@test "codex-bridge: resumes an existing thread before arming" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-app-server-resume.js"
  local log="$TEST_SKILL_DIR/fake-app-server-resume.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const log = process.argv[2];
const rl = readline.createInterface({ input: process.stdin });

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  fs.appendFileSync(log, `${message.method}\n`);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: { thread: { id: message.params.threadId, status: { type: "idle" } } },
    });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => process.exit(0), 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-existing --timeout 20

  [ "$status" -eq 0 ]
  grep -q "thread/resume" "$log"
  ! grep -q "thread/start" "$log"
}

@test "codex-bridge: falls back to idle instead of dying when thread/resume itself fails (#276)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # Codex 0.142+'s --remote sessions may not create a rollout, so the
  # thread/resume request itself can fail outright (not merely return a
  # mismatched thread). turn/start only needs threadId, so the bridge should
  # keep running in idle state instead of die()ing.
  local fake="$TEST_SKILL_DIR/fake-app-server-resume-fails.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    send({ jsonrpc: "2.0", id: message.id, error: { message: "no rollout for this thread" } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "process/exited",
        params: { processHandle: message.params.processHandle, exitCode: 0, stdout: "status=pending count=1 max_id=1\n", stderr: "" },
      });
    }, 10);
  } else if (message.method === "turn/start") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "turn-1" } } });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-no-rollout \
    --timeout 1 --interval 1 --max-wakes 1

  [ "$status" -eq 0 ]
  [[ "$output" =~ "thread/resume failed" ]]
  [[ "$output" =~ "proceeding without resume" ]]
  [[ "$output" =~ "started turn" ]]
}

@test "codex-bridge: still dies when thread/resume succeeds but returns the wrong thread id (#276)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # This is a DISTINCT failure mode from the request itself erroring -- the
  # request succeeded but the app-server handed back a different thread. The
  # #276 fallback must not swallow it: the try/catch added there wraps only
  # the request, not this validation.
  local fake="$TEST_SKILL_DIR/fake-app-server-resume-wrong-id.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "some-other-thread", status: { type: "idle" } } } });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-expected --timeout 20

  [ "$status" -ne 0 ]
  [[ "$output" =~ "did not return the requested thread id" ]]
  [[ "$output" != *"proceeding without resume"* ]]
}

@test "codex-bridge: --thread loaded discovers the live thread via thread/loaded/list" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-app-server-loaded.js"
  local log="$TEST_SKILL_DIR/fake-app-server-loaded.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const log = process.argv[2];
const rl = readline.createInterface({ input: process.stdin });

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  fs.appendFileSync(log, `${message.method}\n`);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/loaded/list") {
    send({ jsonrpc: "2.0", id: message.id, result: { data: ["thread-live-42"] } });
  } else if (message.method === "thread/resume") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: { thread: { id: message.params.threadId, status: { type: "idle" } } },
    });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => process.exit(0), 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread loaded --loaded-timeout 5000 --timeout 20

  [ "$status" -eq 0 ]
  grep -q "thread/loaded/list" "$log"
  grep -q "thread/resume" "$log"
  ! grep -q "thread/start" "$log"
}

@test "codex-bridge: --thread loaded errors when no thread is loaded in time" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-app-server-empty-loaded.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/loaded/list") {
    send({ jsonrpc: "2.0", id: message.id, result: { data: [] } });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread loaded --loaded-timeout 1500 --timeout 20

  [ "$status" -ne 0 ]
  [[ "$output" =~ "no loaded codex thread" ]]
}

@test "codex-bridge: inline-inbox includes unread message text in turn input" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  bash "$SCRIPTS/send.sh" team bob alice "inline body reaches prompt" >/dev/null

  local fake="$TEST_SKILL_DIR/fake-app-server-inline.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: { thread: { id: "thread-1", status: { type: "idle" } } },
    });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "process/exited",
        params: {
          processHandle: message.params.processHandle,
          exitCode: 0,
          stdout: "status=pending count=1 max_id=1\n",
          stderr: "",
        },
      });
    }, 10);
  } else if (message.method === "turn/start") {
    if (!message.params.input[0].text.includes("inline body reaches prompt")) {
      send({ jsonrpc: "2.0", id: message.id, error: { message: "missing inline inbox body" } });
      return;
    }
    const expectedRoots = [
      process.env.PROJ,
      `${process.env.TEST_SKILL_DIR}/custom-store`,
      `${process.env.TEST_SKILL_DIR}/teams`,
      `${process.env.TEST_SKILL_DIR}/run`,
    ];
    if (JSON.stringify(message.params.runtimeWorkspaceRoots) !== JSON.stringify(expectedRoots)) {
      send({ jsonrpc: "2.0", id: message.id, error: { message: "wrong runtime workspace roots" } });
      return;
    }
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "turn/completed",
        params: { threadId: message.params.threadId, turn: { id: "turn-1" } },
      });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" \
    --workspace-root "$TEST_SKILL_DIR/custom-store" \
    --workspace-root "$TEST_SKILL_DIR/teams" \
    --workspace-root "$TEST_SKILL_DIR/run" \
    --workspace-root "$PROJ" \
    --team team --name alice --timeout 1 --interval 1 --max-wakes 1 --inline-inbox

  [ "$status" -eq 0 ]
  [[ "$output" =~ "started turn" ]]
  # completed turn → no compensation notice back to the sender
  run bash "$SCRIPTS/inbox.sh" team bob
  [[ "$output" != *"[bridge-error]"* ]]
}

# Fake app-server whose turn/start is ACKed and then FAILS (turn/failed with an
# error payload) — drives the dead-letter compensation path. Shared by the
# turn/failed tests below.
write_turn_failed_fake() {
  local fake="$TEST_SKILL_DIR/fake-app-server-turnfail.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: { thread: { id: "thread-1", status: { type: "idle" } } },
    });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "process/exited",
        params: {
          processHandle: message.params.processHandle,
          exitCode: 0,
          stdout: "status=pending count=1 max_id=1\n",
          stderr: "",
        },
      });
    }, 10);
  } else if (message.method === "turn/start") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "turn/failed",
        params: { threadId: message.params.threadId, turn: { error: { message: "model exploded" } } },
      });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF
  printf '%s\n' "$fake"
}

write_turn_completed_error_fake() {
  local fake="$TEST_SKILL_DIR/fake-app-server-turn-completed-error.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: { thread: { id: "thread-1", status: { type: "idle" } } },
    });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "process/exited",
        params: {
          processHandle: message.params.processHandle,
          exitCode: 0,
          stdout: "status=pending count=1 max_id=1\n",
          stderr: "",
        },
      });
    }, 10);
  } else if (message.method === "turn/start") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "turn/completed",
        params: { threadId: message.params.threadId, turn: { error: { message: "model exploded" } } },
      });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF
  printf '%s\n' "$fake"
}

write_final_message_fake() {
  # Completes a turn after an agentMessage item; with FAKE_SEND_CMD set it first
  # runs that command, standing in for the worker calling send.sh itself.
  local fake="$TEST_SKILL_DIR/fake-app-server-final-message.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const { spawnSync } = require("child_process");
const rl = readline.createInterface({ input: process.stdin });

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "thread-1", status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "process/exited",
        params: { processHandle: message.params.processHandle, exitCode: 0, stdout: "status=pending count=1 max_id=1\n", stderr: "" },
      });
    }, 10);
  } else if (message.method === "turn/start") {
    send({ jsonrpc: "2.0", method: "turn/started", params: { threadId: message.params.threadId, turn: { id: "turn-1" } } });
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    // history timestamps have 1s resolution; wait so the reply lands after the turn start second
    setTimeout(() => {
      if (process.env.FAKE_SEND_CMD) spawnSync("/bin/sh", ["-c", process.env.FAKE_SEND_CMD]);
      send({
        jsonrpc: "2.0",
        method: "item/completed",
        params: {
          threadId: message.params.threadId,
          turnId: "turn-1",
          completedAtMs: 0,
          item: { type: "agentMessage", id: "item-1", text: "final answer text", phase: "final_answer" },
        },
      });
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "turn-1" } } });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF
  printf '%s\n' "$fake"
}

@test "codex-bridge: inline-inbox relays the final message when the worker sent no reply" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  bash "$SCRIPTS/send.sh" team bob alice "question" >/dev/null
  local fake
  fake="$(write_final_message_fake)"
  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 1 --inline-inbox

  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/inbox.sh" team bob
  [[ "$output" == *"[bridge-relay]"* ]]
  [[ "$output" == *"final answer text"* ]]
}

@test "codex-bridge: inline-inbox does not relay when the worker already replied" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  bash "$SCRIPTS/send.sh" team bob alice "question" >/dev/null
  local fake
  fake="$(write_final_message_fake)"
  FAKE_SEND_CMD="bash $SCRIPTS/send.sh team alice bob 'real reply'" \
  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 1 --inline-inbox

  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/inbox.sh" team bob
  [[ "$output" == *"real reply"* ]]
  refute grep -q "bridge-relay" <<<"$output"
}

@test "codex-bridge: inline-inbox turn/failed notifies the sender instead of losing the message" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  bash "$SCRIPTS/send.sh" team bob alice "doomed body" >/dev/null
  # capture the message id before the bridge consumes it
  run bash "$SCRIPTS/inbox.sh" team alice --format ids
  local mid="${output%%$'\x1f'*}"
  [ -n "$mid" ]

  local fake
  fake="$(write_turn_failed_fake)"
  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 1 --inline-inbox

  [ "$status" -eq 0 ]
  [[ "$output" =~ "turn failed" ]]
  # bob got the compensation notice naming the consumed ids and the reason
  run bash "$SCRIPTS/inbox.sh" team bob
  [[ "$output" == *"[bridge-error] codex turn failed (ids $mid)"* ]]
  [[ "$output" == *"model exploded"* ]]
  [[ "$output" == *"resend to retry"* ]]
  # durable in-flight is settled after the authoritative failure
  shopt -s nullglob
  leftover=("$TEST_SKILL_DIR"/run/inflight-record.*)
  [ "${#leftover[@]}" -eq 0 ]
  # the message stays consumed — no unread-retry loop (the cursor incident)
  run bash "$SCRIPTS/inbox.sh" team alice --format ids
  [ -z "$output" ]
}

@test "codex-bridge: turn/completed with turn.error compensates instead of settling as success" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  bash "$SCRIPTS/send.sh" team bob alice "doomed body" >/dev/null
  run bash "$SCRIPTS/inbox.sh" team alice --format ids
  local mid="${output%%$'\x1f'*}"
  [ -n "$mid" ]

  local fake
  fake="$(write_turn_completed_error_fake)"
  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 1 --inline-inbox

  [ "$status" -eq 0 ]
  [[ "$output" =~ "turn failed" ]]
  run bash "$SCRIPTS/inbox.sh" team bob
  [[ "$output" == *"[bridge-error] codex turn failed (ids $mid)"* ]]
  [[ "$output" == *"model exploded"* ]]
  shopt -s nullglob
  leftover=("$TEST_SKILL_DIR"/run/inflight-record.*)
  [ "${#leftover[@]}" -eq 0 ]
  run bash "$SCRIPTS/inbox.sh" team alice --format ids
  [ -z "$output" ]
}

@test "codex-bridge: two turns each ending via id-matching turn/started+turn/completed settle cleanly, no orphan" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # Regression for commit 280887cc dropping the success-path settle: without
  # it, turn 1's consumption snapshot never leaves turnSnapshots, and turn 2's
  # tryStartTurn() finds it there and treats it as an orphan — a spurious
  # "[bridge-error] codex turn outcome unknown" to bob even though turn 1
  # completed cleanly.
  local fake="$TEST_SKILL_DIR/fake-app-server-two-clean-turns.js"
  local log="$TEST_SKILL_DIR/fake-app-server-two-clean-turns.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const { spawnSync } = require("child_process");
const log = process.argv[2];
const scripts = process.argv[3];
const rl = readline.createInterface({ input: process.stdin });
let turns = 0;
let spawns = 0;
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  fs.appendFileSync(log, `${message.method}\n`);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: message.params.threadId, status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    spawns += 1;
    // The second wake's message is created only once the watch re-arms after
    // turn 1 fully ended -- the two turns never overlap.
    if (spawns === 2) {
      spawnSync("bash", [`${scripts}/send.sh`, "team", "bob", "alice", "second turn probe"], { encoding: "utf8" });
    }
    const id = spawns === 1 ? 5 : 6;
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: `status=pending count=1 max_id=${id}\n`, stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    turns += 1;
    const turnId = `clean-turn-${turns}`;
    send({ jsonrpc: "2.0", method: "turn/started", params: { threadId: message.params.threadId, turn: { id: turnId } } });
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: turnId } } });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  bash "$SCRIPTS/send.sh" team bob alice "first turn probe" >/dev/null

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log $SCRIPTS" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-clean \
    --timeout 1 --interval 1 --turn-timeout 30 --max-wakes 2 --inline-inbox

  # `grep -q` rather than `[[ ]]` in the non-last positions: on bash 3.2,
  # which is what macOS CI runs, a false `[[ ]]` there reports ok.
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -Fq "wakeup 1"
  printf '%s\n' "$output" | grep -Fq "wakeup 2"
  [ "$(grep -c "^turn/start" "$log")" -eq 2 ]
  [ "$(printf '%s\n' "$output" | grep -Fc "turn completed on thread")" -eq 2 ]
  [ "$(printf '%s\n' "$output" | grep -Fc "orphaned snapshot")" -eq 0 ]
  shopt -s nullglob
  leftover=("$TEST_SKILL_DIR"/run/inflight-record.*)
  [ "${#leftover[@]}" -eq 0 ]
  run bash "$SCRIPTS/inbox.sh" team bob
  [[ "$output" != *"[bridge-error]"* ]]
}

@test "codex-bridge: a stale id-less turn/completed mid-start does not settle the new turn's snapshot, which the eventual turn/failed still notifies" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # A live-observed shape distinct from the duplicate-turn-injection test: the
  # NEW turn's own turn/started binds its id while turn/start is still
  # unanswered, then an UNRELATED, id-less turn/completed (no attribution
  # possible while our own start is in flight) lands before the ACK. That
  # stale event must settle nothing -- the new turn's snapshot/record must
  # still be there when the turn later genuinely fails, so its sender still
  # gets a failure notice instead of the message silently vanishing.
  local fake="$TEST_SKILL_DIR/fake-app-server-stale-idless-completed.js"
  local log="$TEST_SKILL_DIR/fake-app-server-stale-idless-completed.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const log = process.argv[2];
const rl = readline.createInterface({ input: process.stdin });
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  fs.appendFileSync(log, `${message.method}\n`);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: message.params.threadId, status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: "status=pending count=1 max_id=5\n", stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    // This turn's own turn/started binds "stale-t3" first, then an
    // unrelated stale completion (no id at all) lands while the ACK is
    // still outstanding.
    send({ jsonrpc: "2.0", method: "turn/started", params: { threadId: message.params.threadId, turn: { id: "stale-t3" } } });
    send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId } });
    setTimeout(() => {
      send({ jsonrpc: "2.0", id: message.id, result: {} });
      setTimeout(() => {
        send({ jsonrpc: "2.0", method: "turn/failed", params: { threadId: message.params.threadId, turn: { id: "stale-t3", error: { message: "boom" } } } });
      }, 10);
    }, 60);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  bash "$SCRIPTS/send.sh" team bob alice "doomed after stale completion" >/dev/null
  run bash "$SCRIPTS/inbox.sh" team alice --format ids
  local mid="${output%%$'\x1f'*}"
  [ -n "$mid" ]
  local runner
  runner=$(write_bridge_timeout_runner)

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log" run node "$runner" 5000 node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-stale-completed \
    --timeout 1 --interval 1 --turn-timeout 30 --max-wakes 1 --inline-inbox

  [ "$status" -eq 0 ]
  # The stale event was seen and logged as unattributable, not settled.
  printf '%s\n' "$output" | grep -Fq "turn/completed with no turn id while a turn/start request is in flight"
  [[ "$output" =~ "turn failed" ]]
  run bash "$SCRIPTS/inbox.sh" team bob
  [[ "$output" == *"[bridge-error] codex turn failed (ids $mid)"* ]]
  [[ "$output" == *"boom"* ]]
  shopt -s nullglob
  leftover=("$TEST_SKILL_DIR"/run/inflight-record.*)
  [ "${#leftover[@]}" -eq 0 ]
}

@test "Codex bridge marks a tagged request working for a non-review worker" {
  local loop=87654321-0000-4000-8000-0123456789ab
  export CODEX_THREAD_ID=12345678-0000-4000-8000-0123456789ab
  export CODEX_HOME="$TEST_SKILL_DIR/collaboration-codex"
  mkdir -p "$CODEX_HOME"
  CODEX_HOME="$(cd "$CODEX_HOME" && pwd -P)"
  bash "$SCRIPTS/send.sh" team bob alice "[agmsg-work:$loop:request]" --force >/dev/null

  run node - "$TYPES/codex/codex-bridge.js" "$PROJ" "$SCRIPTS/agmsg" <<'NODE'
const assert = require("node:assert/strict");
const { execFileSync } = require("node:child_process");
const { CodexBridge } = require(process.argv[2]);
const bridge = new CodexBridge({
  project: process.argv[3],
  type: "codex",
  requestTimeoutMs: 0,
  turnTimeout: 0,
  maxWakes: 0,
  inlineInbox: true,
}, [{ team: "team", name: "alice" }]);
bridge.threadId = "research-thread";
bridge.threadIdle = true;
bridge.pendingWake = true;
bridge.client = { request: async (method) => assert.equal(method, "turn/start") };

(async () => {
  await bridge.tryStartTurn();
  const status = JSON.parse(execFileSync("bash", [
    process.argv[4], "review-status", "codex", process.env.CODEX_THREAD_ID, process.env.CODEX_HOME,
  ], { encoding: "utf8" }));
  assert.equal(status.state, "working");
  assert.equal(status.to, "alice");
})().catch((error) => { console.error(error); process.exitCode = 1; });
NODE
  [ "$status" -eq 0 ]
}

@test "codex-bridge: settling a completed turn drops only the identities whose consumption actually verified" {
  bash "$SCRIPTS/join.sh" team carol codex "$PROJ" >/dev/null
  bash "$SCRIPTS/send.sh" team bob alice "alice consumed ok" >/dev/null
  bash "$SCRIPTS/send.sh" team bob carol "carol verification fails" >/dev/null
  run node - "$TYPES/codex/codex-bridge.js" "$PROJ" <<'NODE'
const fs = require("fs");
const path = require("path");
const { CodexBridge } = require(process.argv[2]);
const project = process.argv[3];
const skillDir = path.resolve(path.dirname(process.argv[2]), "..", "..", "..", "..");
const runDir = path.join(skillDir, "run");
const records = () => fs.readdirSync(runDir).filter((name) => name.startsWith("inflight-record."));

const bridge = new CodexBridge({
  project,
  type: "codex",
  requestTimeoutMs: 0,
  turnTimeout: 0,
  maxWakes: 0,
  inlineInbox: true,
}, [{ team: "team", name: "alice" }, { team: "team", name: "carol" }]);
const orig = bridge.inflightCli.bind(bridge);
bridge.inflightCli = (...args) => {
  // carol's unread-count verification always fails; alice's is untouched.
  if (args[0] === "unread-count" && args[2] === "carol") {
    return { error: null, status: 1, stdout: "", stderr: "" };
  }
  return orig(...args);
};

const text = bridge.readInboxForPrompt();
if (text.trim() === "") process.exit(1);
const consumption = bridge.pendingConsumption;
if (!consumption) process.exit(2);
const settledPairs = consumption.pairs.map((p) => `${p.team}/${p.name}`).sort().join(",");
if (settledPairs !== "team/alice") process.exit(3); // carol excluded: her verification failed
if (records().length !== 2) process.exit(4); // both records still durable pre-settle

// Mirror tryStartTurn()'s epoch registration, then a real id-matching
// turn/started + turn/completed for that epoch.
bridge.activeTurnEpoch = bridge.turnEpoch;
bridge.turnSnapshots.set(bridge.turnEpoch, consumption);
bridge.pendingConsumption = null;
bridge.startInFlight = false;
bridge.threadId = "thread-t4";
bridge.onTurnEnded = async () => {}; // isolate the settle step from the rest of turn-end
bridge.bindTurnId("t4-1");

(async () => {
  await bridge.onTurnCompleted({ threadId: bridge.threadId, turn: { id: "t4-1" } });
  const remaining = records();
  if (remaining.length !== 1) process.exit(5); // alice settled, carol's kept
  if (!remaining[0].includes("carol")) process.exit(6);
  process.stdout.write("ok\n");
})().catch((e) => { console.error((e && e.stack) || e); process.exit(7); });
NODE
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok"* ]]
}

@test "codex-bridge: turn/completed during a drain fence ends the turn authoritatively and proceeds to the checkpoint" {
  # The dual of the drain test above with a REAL terminal event instead of an
  # assumed/watchdog end: turn/completed must never be held behind the fence
  # (that is what the assumed-end path is for) -- goal 3's authoritative:true
  # is what tells onTurnEnded this is not a local guess.
  run node - "$TYPES/codex/codex-bridge.js" "$PROJ" <<'NODE'
const { CodexBridge } = require(process.argv[2]);
const project = process.argv[3];
const bridge = new CodexBridge({
  project,
  type: "codex",
  requestTimeoutMs: 0,
  turnTimeout: 0,
  maxWakes: 0,
}, [{ team: "team", name: "alice" }]);
bridge.threadId = "thread-drain-completed";
bridge.turnActive = true;
bridge.threadIdle = false;
bridge.authoritativeIdle = false;
bridge.startInFlight = false;
bridge.turnEpoch = 1;
bridge.activeTurnEpoch = 1;
bridge.bindTurnId("drain-completed-1");
// A drain fence is standing when the turn's real completion arrives.
bridge.readDrainFence = () => ({ nonce: "test-nonce" });
bridge.publishDrainingMarker = () => { throw new Error("must not hold turn/completed behind the fence"); };
let checkpointCalls = 0;
bridge.handleDrainCheckpoint = async () => { checkpointCalls += 1; return true; };
(async () => {
  await bridge.onTurnCompleted({ threadId: bridge.threadId, turn: { id: "drain-completed-1" } });
  if (bridge.turnActive || !bridge.threadIdle || !bridge.authoritativeIdle) process.exit(1);
  if (checkpointCalls !== 1) process.exit(2);
})().catch((e) => { console.error((e && e.stack) || e); process.exit(3); });
NODE
  [ "$status" -eq 0 ]
}

@test "codex-bridge: an old turn's late or foreign turn/completed during a drain fence does not end the turn running now" {
  # Cases (c) and (d): an id turn/started never bound (unattributable), and
  # an id bound to an OLDER epoch the active turn has since superseded (a
  # late completion for a turn that already ended). Neither may be
  # authoritative for the turn running now -- ending it on either would cut
  # a real in-progress turn short and race a drain to checkpoint/shutdown on
  # a stale/foreign signal.
  run node - "$TYPES/codex/codex-bridge.js" "$PROJ" <<'NODE'
const { CodexBridge } = require(process.argv[2]);
const project = process.argv[3];
const bridge = new CodexBridge({
  project,
  type: "codex",
  requestTimeoutMs: 0,
  turnTimeout: 0,
  maxWakes: 0,
}, [{ team: "team", name: "alice" }]);
bridge.threadId = "thread-old-completed";
bridge.startInFlight = false;
bridge.turnActive = true;
bridge.threadIdle = false;
bridge.authoritativeIdle = false;
// Turn 1 ("old-1") already ended and was superseded; turn 2 is the one
// actually running now (activeTurnEpoch=2), with a drain fence standing.
bridge.turnEpoch = 2;
bridge.activeTurnEpoch = 2;
bridge.turnIdToEpoch.set("old-1", 1);
bridge.readDrainFence = () => ({ nonce: "test-nonce" });
bridge.publishDrainingMarker = () => {};
let checkpointCalls = 0;
bridge.handleDrainCheckpoint = async () => { checkpointCalls += 1; return true; };
(async () => {
  // (d): a bound id, but for an epoch the active turn has superseded.
  await bridge.onTurnCompleted({ threadId: bridge.threadId, turn: { id: "old-1" } });
  if (!bridge.turnActive || bridge.threadIdle || bridge.authoritativeIdle) process.exit(1);
  if (checkpointCalls !== 0) process.exit(2);
  // (c): an id turn/started never bound at all.
  await bridge.onTurnCompleted({ threadId: bridge.threadId, turn: { id: "never-bound" } });
  if (!bridge.turnActive || bridge.threadIdle || bridge.authoritativeIdle) process.exit(3);
  if (checkpointCalls !== 0) process.exit(4);
})().catch((e) => { console.error((e && e.stack) || e); process.exit(5); });
NODE
  [ "$status" -eq 0 ]
}

@test "codex-bridge: an id-less completion while no start is in flight settles the active epoch and ends the turn authoritatively" {
  # Case (b): no id at all, and startInFlight is false -- the pre-id/legacy
  # shape. Must both settle (drop the snapshot, clear the durable record)
  # AND end the turn authoritatively, unlike the late/foreign (c)/(d) cases
  # above.
  bash "$SCRIPTS/send.sh" team bob alice "id-less completion probe" >/dev/null
  run node - "$TYPES/codex/codex-bridge.js" "$PROJ" <<'NODE'
const fs = require("fs");
const path = require("path");
const { CodexBridge } = require(process.argv[2]);
const project = process.argv[3];
const skillDir = path.resolve(path.dirname(process.argv[2]), "..", "..", "..", "..");
const runDir = path.join(skillDir, "run");
const records = () => fs.readdirSync(runDir).filter((name) => name.startsWith("inflight-record."));

const bridge = new CodexBridge({
  project,
  type: "codex",
  requestTimeoutMs: 0,
  turnTimeout: 0,
  maxWakes: 0,
  inlineInbox: true,
}, [{ team: "team", name: "alice" }]);

const text = bridge.readInboxForPrompt();
if (text.trim() === "") process.exit(1);
const consumption = bridge.pendingConsumption;
if (!consumption) process.exit(2);
if (records().length !== 1) process.exit(3);

// Mirror tryStartTurn()'s epoch registration for a turn with no server-side
// id at all.
bridge.activeTurnEpoch = bridge.turnEpoch;
bridge.turnSnapshots.set(bridge.turnEpoch, consumption);
bridge.pendingConsumption = null;
bridge.startInFlight = false;
bridge.threadId = "thread-idless";
bridge.turnActive = true;
bridge.threadIdle = false;
bridge.authoritativeIdle = false;
bridge.armWatch = async () => {}; // isolate settle/end from the real watch loop

(async () => {
  await bridge.onTurnCompleted({ threadId: bridge.threadId });
  if (bridge.turnActive || !bridge.threadIdle || !bridge.authoritativeIdle) process.exit(4);
  if (bridge.turnSnapshots.has(bridge.activeTurnEpoch)) process.exit(5);
  if (records().length !== 0) process.exit(6);
  process.stdout.write("ok\n");
})().catch((e) => { console.error((e && e.stack) || e); process.exit(7); });
NODE
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok"* ]]
}

@test "codex-bridge: unverified unread-count keeps inflight and does not reuse the epoch" {
  bash "$SCRIPTS/send.sh" team bob alice "first consumed" >/dev/null
  run node - "$TYPES/codex/codex-bridge.js" "$PROJ" <<'NODE'
const fs = require("fs");
const path = require("path");
const { CodexBridge } = require(process.argv[2]);
const project = process.argv[3];
const skillDir = path.resolve(path.dirname(process.argv[2]), "..", "..", "..", "..");
const runDir = path.join(skillDir, "run");
const inflight = () => fs.readdirSync(runDir).filter((name) => name.startsWith("inflight-record."));
const bridge = new CodexBridge({
  project,
  type: "codex",
  requestTimeoutMs: 0,
  turnTimeout: 0,
  maxWakes: 0,
  inlineInbox: true,
}, [{ team: "team", name: "alice" }]);
const orig = bridge.inflightCli.bind(bridge);
bridge.inflightCli = (...args) => {
  if (args[0] === "unread-count") {
    return { error: null, status: 1, stdout: "", stderr: "" };
  }
  return orig(...args);
};
const first = bridge.readInboxForPrompt();
if (first.trim() !== "") process.exit(1);
if (inflight().length !== 1) process.exit(2);
if (bridge.turnEpoch !== 1) process.exit(3);
if (!bridge.publishInflight({ team: "team", name: "alice" }, bridge.turnEpoch + 1, new Map([["bob", ["99"]]]))) {
  process.exit(4);
}
if (inflight().length !== 2) process.exit(5);
process.stdout.write("ok\n");
NODE
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok"* ]]
}

@test "codex-bridge: a turn-failed notice that cannot be sent is spooled and delivered on the next run" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  bash "$SCRIPTS/send.sh" team bob alice "doomed" >/dev/null
  local fake
  fake="$(write_turn_failed_fake)"

  # Break the send path (as a persistent outage would) AFTER the inbound message
  # is already stored, then let the turn fail.
  cp "$SCRIPTS/send.sh" "$SCRIPTS/send.sh.orig"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$SCRIPTS/send.sh"
  chmod +x "$SCRIPTS/send.sh"
  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 1 --inline-inbox
  [ "$status" -eq 0 ]
  [[ "$output" == *"inflight compensated"* ]]
  [ -d "$TEST_SKILL_DIR/run/inflight-outbox.team=alice" ]
  [ ! -f "$TEST_SKILL_DIR/run/codex-bridge.team.alice.outbound.json" ]
  # A confirmed despawn must not drop the inflight outbox (gc_bridge_state
  # still deletes the old JSON spool).
  rm -f "$TEST_SKILL_DIR/run/"*"-bridge.team.alice.outbound."* 2>/dev/null || true
  [ -d "$TEST_SKILL_DIR/run/inflight-outbox.team=alice" ]
  shopt -s nullglob
  queued=("$TEST_SKILL_DIR/run/inflight-outbox.team=alice"/*.to)
  [ "${#queued[@]}" -ge 1 ]

  # Send path recovers; a fresh bridge run flushes the inflight outbox at startup.
  mv "$SCRIPTS/send.sh.orig" "$SCRIPTS/send.sh"
  chmod +x "$SCRIPTS/send.sh"
  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 1 --inline-inbox
  # The retry run flushes at startup, then may stop on a stale wake (the original
  # request was already consumed). Delivery is what this test asserts.
  [[ "$output" == *"inflight outbox delivered"* ]]
  run bash "$SCRIPTS/inbox.sh" team bob
  [[ "$output" == *"[bridge-error] codex turn failed"* ]]
  [ ! -e "$TEST_SKILL_DIR/run/inflight-outbox.team=alice" ]
}

# Fake app-server driving the LATE turn/failed race: turn1 gets turn/started
# (id t1) and a second-wave message from carol is injected while turn1 is still
# active; turn1 then ends WITHOUT a terminal event (mode=idle/nostarted2 →
# thread idle, mode=watchdog → nothing, the bridge's --turn-timeout fires).
# turn2 starts (consuming carol's message; its turn/started carries id t2 —
# except mode=nostarted2, which never sends it) and only THEN does turn1's
# turn/failed arrive. The bridge must not attribute t1's failure to turn2's
# snapshot — not even when turn2's epoch has no bound id yet.
write_late_failed_fake() {
  local mode="$1"
  local fake="$TEST_SKILL_DIR/fake-app-server-late-failed-$mode.js"
  cat >"$fake" <<'EOF'
const { spawnSync } = require("child_process");
const readline = require("readline");
const scripts = process.argv[2];
const mode = process.argv[3];
const rl = readline.createInterface({ input: process.stdin });
let spawns = 0;
let turns = 0;

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: { thread: { id: "thread-1", status: { type: "idle" } } },
    });
  } else if (message.method === "process/spawn") {
    spawns += 1;
    const maxId = spawns;   // fresh unread max_id per wake (not stale)
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "process/exited",
        params: {
          processHandle: message.params.processHandle,
          exitCode: 0,
          stdout: `status=pending count=1 max_id=${maxId}\n`,
          stderr: "",
        },
      });
    }, 10);
  } else if (message.method === "turn/start") {
    turns += 1;
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    if (turns === 1) {
      send({ jsonrpc: "2.0", method: "turn/started", params: { threadId: message.params.threadId, turn: { id: "t1" } } });
      // second-wave message lands while turn1 is active (fetched by turn2)
      spawnSync("bash", [`${scripts}/send.sh`, "team", "carol", "alice", "second wave"], { encoding: "utf8" });
      if (mode === "idle" || mode === "nostarted2") {
        // turn1 ends via idle only — no turn/completed, no turn/failed yet
        setTimeout(() => {
          send({ jsonrpc: "2.0", method: "thread/status/changed", params: { threadId: message.params.threadId, status: { type: "idle" } } });
        }, 30);
      }
      // mode=watchdog: emit nothing — the bridge's --turn-timeout ends the turn
    } else {
      // mode=nostarted2: turn2's turn/started never arrives, so its epoch is
      // still UNBOUND when turn1's late failure lands (the re-bind hole)
      if (mode !== "nostarted2") {
        send({ jsonrpc: "2.0", method: "turn/started", params: { threadId: message.params.threadId, turn: { id: "t2" } } });
      }
      // turn1's failure arrives LATE, while turn2 is in flight
      setTimeout(() => {
        send({ jsonrpc: "2.0", method: "turn/failed", params: { threadId: message.params.threadId, turn: { id: "t1", error: { message: "late boom" } } } });
      }, 20);
      setTimeout(() => {
        send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "t2" } } });
      }, 60);
    }
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF
  printf '%s\n' "$fake"
}

@test "codex-bridge: a late turn/failed never settles the next turn's snapshot (idle gap)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  bash "$SCRIPTS/join.sh" team carol codex "$PROJ" >/dev/null
  bash "$SCRIPTS/send.sh" team bob alice "first wave" >/dev/null
  run bash "$SCRIPTS/inbox.sh" team alice --format ids
  local midA="${output%%$'\x1f'*}"
  [ -n "$midA" ]

  local fake
  fake="$(write_late_failed_fake idle)"
  AGMSG_CODEX_APP_SERVER_CMD="node $fake $SCRIPTS idle" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 2 --inline-inbox
  [ "$status" -eq 0 ]
  # turn1's snapshot was orphan-drained at turn2 start; the late t1 failure
  # then found nothing to settle — and touched nothing else
  [[ "$output" == *"orphaned snapshot"* ]]
  [[ "$output" == *"no pending snapshot"* ]]
  # bob (turn1's sender) got exactly the orphan notice for HIS ids — not the
  # late failure's reason
  run bash "$SCRIPTS/inbox.sh" team bob
  [[ "$output" == *"outcome unknown (ids $midA)"* ]]
  [[ "$output" != *"late boom"* ]]
  # carol (turn2's sender) got no compensation notice — her snapshot was not
  # mis-consumed by turn1's late failure
  run bash "$SCRIPTS/inbox.sh" team carol
  [[ "$output" != *"[bridge-error]"* ]]
}

@test "codex-bridge: a late turn/failed after a watchdog turn end does not cross turns" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  bash "$SCRIPTS/join.sh" team carol codex "$PROJ" >/dev/null
  bash "$SCRIPTS/send.sh" team bob alice "first wave" >/dev/null
  run bash "$SCRIPTS/inbox.sh" team alice --format ids
  local midA="${output%%$'\x1f'*}"
  [ -n "$midA" ]

  local fake
  fake="$(write_late_failed_fake watchdog)"
  AGMSG_CODEX_APP_SERVER_CMD="node $fake $SCRIPTS watchdog" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --turn-timeout 1 --max-wakes 2 --inline-inbox
  [ "$status" -eq 0 ]
  [[ "$output" == *"no turn activity within 1s; assuming the turn ended and resuming"* ]]   # idle watchdog ended turn1
  [[ "$output" == *"orphaned snapshot"* ]]
  [[ "$output" == *"no pending snapshot"* ]]
  run bash "$SCRIPTS/inbox.sh" team bob
  [[ "$output" == *"outcome unknown (ids $midA)"* ]]
  [[ "$output" != *"late boom"* ]]
  run bash "$SCRIPTS/inbox.sh" team carol
  [[ "$output" != *"[bridge-error]"* ]]
}

@test "codex-bridge: a late turn/failed never re-binds to a new turn with no turn/started yet" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  bash "$SCRIPTS/join.sh" team carol codex "$PROJ" >/dev/null
  bash "$SCRIPTS/send.sh" team bob alice "first wave" >/dev/null
  run bash "$SCRIPTS/inbox.sh" team alice --format ids
  local midA="${output%%$'\x1f'*}"
  [ -n "$midA" ]

  local fake
  fake="$(write_late_failed_fake nostarted2)"
  AGMSG_CODEX_APP_SERVER_CMD="node $fake $SCRIPTS nostarted2" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 2 --inline-inbox
  [ "$status" -eq 0 ]
  # t1's binding was removed by the orphan-drain; with turn2's epoch still
  # unbound, the late t1 failure must resolve to "unknown turn" — never
  # re-bind to turn2
  [[ "$output" == *"orphaned snapshot"* ]]
  [[ "$output" == *"turn t1 has no pending snapshot"* ]]
  run bash "$SCRIPTS/inbox.sh" team bob
  [[ "$output" == *"outcome unknown (ids $midA)"* ]]
  [[ "$output" != *"late boom"* ]]
  # carol (turn2's sender): no failed notice, her snapshot was not consumed —
  # pre-fix, the terminal-event late-bind would have eaten it right here
  run bash "$SCRIPTS/inbox.sh" team carol
  [[ "$output" != *"[bridge-error]"* ]]
}

@test "codex-bridge: a corrupt outbound spool is quarantined, never silently overwritten" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  bash "$SCRIPTS/send.sh" team bob alice "doomed" >/dev/null
  local fake
  fake="$(write_turn_failed_fake)"
  local spool="$TEST_SKILL_DIR/run/codex-bridge.team.alice.outbound.json"
  mkdir -p "$TEST_SKILL_DIR/run"
  printf '{"to":"bob","body":' > "$spool"      # truncated JSON from a crashed writer

  # send path down → the new failure notice must be queued, but the corrupt
  # spool must be preserved (quarantined), not clobbered by queueOutbound.
  cp "$SCRIPTS/send.sh" "$SCRIPTS/send.sh.orig"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$SCRIPTS/send.sh"
  chmod +x "$SCRIPTS/send.sh"
  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 1 --inline-inbox
  mv "$SCRIPTS/send.sh.orig" "$SCRIPTS/send.sh"
  chmod +x "$SCRIPTS/send.sh"

  [ "$status" -eq 0 ]
  [[ "$output" == *"quarantined"* ]]
  # the corrupt payload survives for manual recovery
  ls "$spool".corrupt-* >/dev/null
  grep -q '"body":' "$spool".corrupt-*
  # the new failure notice goes to the inflight outbox, not the corrupt spool
  [ ! -e "$spool" ]
  ls "$TEST_SKILL_DIR/run/inflight-outbox.team=alice"/*.to >/dev/null
}

@test "codex-bridge: --role-file prepends the standing role to the turn input" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local rf="$TEST_SKILL_DIR/role-codex.md"
  printf '%s\n' "You are the reviewer. unique-codex-role-marker." > "$rf"
  bash "$SCRIPTS/send.sh" team bob alice "some body" >/dev/null

  local fake="$TEST_SKILL_DIR/fake-app-server-role.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "thread-1", status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: "status=pending count=1 max_id=1\n", stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    if (!message.params.input[0].text.includes("unique-codex-role-marker")) {
      send({ jsonrpc: "2.0", id: message.id, error: { message: "missing role marker" } });
      return;
    }
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "turn-1" } } });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 1 --inline-inbox --role-file "$rf"

  [ "$status" -eq 0 ]
  [[ "$output" =~ "started turn" ]]
}

@test "codex-bridge: stops instead of looping on the same unread max_id" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-app-server-loop.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });
let spawns = 0;

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: { thread: { id: "thread-1", status: { type: "idle" } } },
    });
  } else if (message.method === "process/spawn") {
    spawns += 1;
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "process/exited",
        params: {
          processHandle: message.params.processHandle,
          exitCode: 0,
          stdout: `status=pending count=1 max_id=7\nspawn=${spawns}\n`,
          stderr: "",
        },
      });
    }, 10);
  } else if (message.method === "turn/start") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({
        jsonrpc: "2.0",
        method: "turn/completed",
        params: { threadId: message.params.threadId, turn: { id: "turn-1" } },
      });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1

  [ "$status" -eq 1 ]
  [[ "$output" =~ "wakeup 1" ]]
  [[ "$output" =~ "stopping to avoid a repeated wakeup loop" ]]
}

@test "codex-bridge: watch-once failures use staged backoff and ten-minute continuous threshold" {
  local probe="$TEST_SKILL_DIR/watch-backoff-probe.js"
  cat >"$probe" <<'EOF'
const bridge = require(process.argv[2]);
let now = 0;
const logs = [];
const controller = new bridge.WatchFailureBackoff({ now: () => now, log: (line) => logs.push(line) });
const delays = [];
for (let i = 0; i < 7; i += 1) delays.push(controller.failure().delayMs);
if (JSON.stringify(delays) !== JSON.stringify([1000, 5000, 25000, 60000, 60000, 60000, 60000])) process.exit(1);
if (logs.length !== 4 || !logs[3].includes("60s")) process.exit(2);
if (controller.failure().stop) process.exit(3);

controller.success();
now = 1000;
if (controller.failure().delayMs !== 1000 || logs.length !== 5) process.exit(4);

controller.success();
now = 5000;
if (controller.failure().stop) process.exit(5);
now = 5000 + bridge.WATCH_FAILURE_STOP_MS - 1;
if (controller.failure().stop) process.exit(6);
now += 1;
if (!controller.failure().stop) process.exit(7);
EOF
  run node "$probe" "$TYPES/codex/codex-bridge.js"
  [ "$status" -eq 0 ]
}

@test "codex-bridge: exit 124 stays visible but cannot accumulate a fatal watch episode" {
  local fake="$TEST_SKILL_DIR/fake-app-server-held-open.js"
  cat >"$fake" <<'EOF'
setInterval(() => {}, 1000);
EOF

  local probe="$TEST_SKILL_DIR/watch-124-episode-probe.js"
  cat >"$probe" <<'EOF'
const bridgeModule = require(process.argv[2]);
const assert = require("assert");

let now = 0;
const bridge = new bridgeModule.CodexBridge({
  project: process.argv[3],
  type: "codex",
  timeout: 300,
  interval: 2,
  requestTimeoutMs: 0,
  pairs: [],
}, [{ team: "team", name: "alice" }]);
bridge.watchFailureBackoff = new bridgeModule.WatchFailureBackoff({ now: () => now });
const rearmDelays = [];
bridge.scheduleWatchRearm = (delayMs) => rearmDelays.push(delayMs);
let armed = 0;
bridge.armWatch = async () => { armed += 1; };
bridge.client.start();

async function watchExited(exitCode) {
  bridge.watchHandle = "watch";
  await bridge.onProcessExited({ processHandle: "watch", exitCode, stdout: "", stderr: "" });
}

(async () => {
  bridge.turnActive = true;
  bridge.threadIdle = false;
  await bridge.onTurnEnded();
  assert.strictEqual(armed, 1);
  assert.strictEqual(bridge.turnActive, false);
  assert.strictEqual(bridge.threadIdle, true);

  await watchExited(1);
  assert.strictEqual(bridge.watchFailureBackoff.startedAt, 0);
  rearmDelays.length = 0;
  now = bridgeModule.WATCH_FAILURE_STOP_MS;
  for (let i = 0; i < 3; i += 1) await watchExited(124);
  assert.strictEqual(bridge.watchTimeoutKillCount, 3);
  assert.strictEqual(bridge.watchFailureBackoff.startedAt, null);
  assert.deepStrictEqual(rearmDelays, [1000, 1000, 1000]);
  assert.strictEqual(bridge.stopping, false);
  assert.strictEqual(bridge.turnActive, false);
  assert.strictEqual(bridge.threadIdle, true);
  assert.ok(bridge.client.child && !bridge.client.child.killed);

  rearmDelays.length = 0;
  now = 0;
  await watchExited(1);
  now = bridgeModule.WATCH_FAILURE_STOP_MS - 1;
  await watchExited(1);
  assert.strictEqual(bridge.stopping, false);
  assert.strictEqual(bridge.client.child.killed, false);

  const childStopped = new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("stdio app-server did not stop")), 2000);
    bridge.client.child.once("exit", () => {
      clearTimeout(timer);
      resolve();
    });
  });
  const realExit = process.exit;
  let requestedExit = null;
  process.exit = (code) => { requestedExit = code; };
  now += 1;
  try {
    await watchExited(1);
  } finally {
    process.exit = realExit;
  }
  assert.strictEqual(requestedExit, 1);
  assert.strictEqual(bridge.stopping, true);
  assert.strictEqual(bridge.client.child.killed, true);
  await childStopped;
})().catch((error) => {
  bridge.client.stop();
  console.error(error);
  process.exit(17);
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="exec node $fake" \
    run node "$probe" "$TYPES/codex/codex-bridge.js" "$PROJ"

  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c 'watch-once failed with exit 124')" -eq 3 ]
  [[ "$output" == *"count=1"* ]]
  [[ "$output" == *"count=2"* ]]
  [[ "$output" == *"count=3"* ]]
  [[ "$output" == *"stopping after 10 minutes of continuous watch-once failure"* ]]
}

@test "codex-bridge: watch-once timeout exit does not count toward failure limit" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-app-server-watch-timeout-then-wake.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });
let spawns = 0;

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "thread-1", status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    spawns += 1;
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      if (spawns === 1) {
        send({
          jsonrpc: "2.0",
          method: "process/exited",
          params: { processHandle: message.params.processHandle, exitCode: 2, stdout: "", stderr: "" },
        });
        return;
      }
      send({
        jsonrpc: "2.0",
        method: "process/exited",
        params: {
          processHandle: message.params.processHandle,
          exitCode: 0,
          stdout: "status=pending count=1 max_id=1\n",
          stderr: "",
        },
      });
    }, 10);
  } else if (message.method === "turn/start") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "turn-1" } } });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 \
    --request-timeout-ms 1000 --watch-failure-limit 1 --max-wakes 1

  [ "$status" -eq 0 ]
  [[ "$output" =~ "wakeup 1" ]]
  [[ "$output" != *"stopping after"* ]]
}

@test "codex-bridge: re-arm spawn request timeout exits without a phantom watch" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-app-server-rearm-spawn-stall.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });
let spawns = 0;

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "thread-1", status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    spawns += 1;
    if (spawns === 1) {
      send({ jsonrpc: "2.0", id: message.id, result: {} });
      setTimeout(() => {
        send({
          jsonrpc: "2.0",
          method: "process/exited",
          params: { processHandle: message.params.processHandle, exitCode: 2, stdout: "", stderr: "" },
        });
      }, 10);
    }
    // The second process/spawn deliberately never receives a response.
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  local runner
  runner="$(write_bridge_timeout_runner)"

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$runner" 3000 node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 \
    --request-timeout-ms 500 --watch-failure-limit 1

  [ "$status" -eq 1 ]
  [[ "$output" =~ "process/exited handler failed: app-server request 'process/spawn' timed out" ]]
}

@test "codex-bridge: delayed re-arm after sub-limit watch failure times out fatally" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-app-server-delayed-rearm-stall.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });
let spawns = 0;

function send(value) {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "thread-1", status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    spawns += 1;
    if (spawns === 1) {
      send({ jsonrpc: "2.0", id: message.id, result: {} });
      setTimeout(() => {
        send({
          jsonrpc: "2.0",
          method: "process/exited",
          params: {
            processHandle: message.params.processHandle,
            exitCode: 1,
            stdout: "",
            stderr: "fake transient watch failure",
          },
        });
      }, 10);
    }
    // The delayed re-arm process/spawn deliberately never receives a response.
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  local runner
  runner="$(write_bridge_timeout_runner)"

  # The first watch-once failure below reschedules a re-arm through the
  # production 5s failure backoff before the second process/spawn (the one
  # that never answers) is even sent; AGMSG_TEST_CODEX_BRIDGE_WATCH_REARM_MS
  # shortens that wait, which this test does not otherwise care about, since
  # it is timing out the SECOND spawn's own request-timeout-ms, not the delay
  # before it.
  AGMSG_CODEX_APP_SERVER_CMD="node $fake" AGMSG_TEST_CODEX_BRIDGE_WATCH_REARM_MS=50 \
    run node "$runner" 10000 node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 \
    --request-timeout-ms 3000 --watch-failure-limit 2

  [ "$status" -eq 1 ]
  [[ "$output" =~ "watch-once failed with exit 1: fake transient watch failure" ]]
  [[ "$output" =~ "process/exited handler failed: app-server request 'process/spawn' timed out" ]]
  [[ "$output" != *"stopping after 2 consecutive watch-once failure"* ]]
}

# --- re-arm regression (#41): real app-server may never send turn/completed ---

@test "codex-bridge: re-arms after a turn via the watchdog when no turn/completed arrives" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # Fake app-server that ACKs turn/start but NEVER sends turn/completed or idle.
  # Each watch-once spawn reports a fresh (incrementing) max_id so the wake is
  # not treated as stale. Without re-arm, the bridge would stop after wakeup 1.
  local fake="$TEST_SKILL_DIR/fake-app-server-norearm.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });
let maxId = 0;
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "thread-1", status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    maxId += 1;
    const id = maxId;
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: `status=pending count=1 max_id=${id}\n`, stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    // ACK only — deliberately emit no turn/completed and no idle status.
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --turn-timeout 1 --max-wakes 2

  [ "$status" -eq 0 ]
  [[ "$output" =~ "wakeup 1" ]]
  [[ "$output" =~ "wakeup 2" ]]   # proves the watch-once was re-armed without turn/completed
}

@test "codex-bridge: re-arms after a turn when the app-server reports idle (not turn/completed)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-app-server-idle.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });
let maxId = 0;
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "thread-1", status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    maxId += 1;
    const id = maxId;
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: `status=pending count=1 max_id=${id}\n`, stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    // Report idle instead of turn/completed — the bridge must treat idle as the
    // end of the turn and re-arm.
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "thread/status/changed", params: { threadId: message.params.threadId, status: { type: "idle" } } });
    }, 20);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --turn-timeout 30 --max-wakes 2

  [ "$status" -eq 0 ]
  [[ "$output" =~ "wakeup 1" ]]
  [[ "$output" =~ "wakeup 2" ]]
}

@test "codex-bridge: an actively-streaming turn is not cut off by the idle watchdog past turn-timeout" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # turn-timeout is 1s, but this fake keeps the turn "active" by sending
  # item/agentMessage/delta every 300ms for 1.5s (5x the nominal timeout)
  # before finally completing. If the watchdog were a fixed ceiling from turn
  # start (the pre-fix behavior), it would fire well before turn/completed
  # and the bridge would report the turn as ended via the timeout message
  # instead of a real completion — the regression this test guards against.
  local fake="$TEST_SKILL_DIR/fake-app-server-streaming.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });
let maxId = 0;
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "thread-1", status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    maxId += 1;
    const id = maxId;
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: `status=pending count=1 max_id=${id}\n`, stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    const threadId = message.params.threadId;
    for (let i = 1; i <= 5; i += 1) {
      setTimeout(() => {
        send({ jsonrpc: "2.0", method: "item/agentMessage/delta", params: { threadId, delta: `chunk-${i} ` } });
      }, i * 300);
    }
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId, turn: {} } });
    }, 1600);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --turn-timeout 1 --max-wakes 2

  [ "$status" -eq 0 ]
  [[ "$output" =~ "wakeup 1" ]]
  [[ "$output" =~ "chunk-5" ]]                       # the full stream was delivered, not cut short
  [[ "$output" =~ "turn completed on thread" ]]      # ended via real completion...
  [[ "$output" != *"no turn activity within"* ]]     # ...never via the idle watchdog
  [[ "$output" =~ "wakeup 2" ]]
}

@test "codex-bridge: non-message turn activity (reasoning/tool-call progress) also re-arms the idle watchdog" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # Same shape as the streaming test above, but sends ONLY notification types
  # the bridge has no dedicated handler for (a plausible reasoning-delta and
  # a tool-call-progress notification) -- never item/agentMessage/delta. If
  # re-arming only covered that one specific method (an earlier, incomplete
  # version of this fix), this turn would still get cut off by the watchdog
  # despite being visibly active the whole time.
  local fake="$TEST_SKILL_DIR/fake-app-server-nonmessage-activity.js"
  cat >"$fake" <<'EOF'
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });
let maxId = 0;
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "thread-1", status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    maxId += 1;
    const id = maxId;
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: `status=pending count=1 max_id=${id}\n`, stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    const threadId = message.params.threadId;
    setTimeout(() => send({ jsonrpc: "2.0", method: "item/reasoning/textDelta", params: { threadId, delta: "thinking..." } }), 300);
    setTimeout(() => send({ jsonrpc: "2.0", method: "item/commandExecution/outputDelta", params: { threadId, delta: "$ ls\n" } }), 900);
    setTimeout(() => send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId, turn: {} } }), 1600);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --turn-timeout 1 --max-wakes 2

  [ "$status" -eq 0 ]
  [[ "$output" =~ "wakeup 1" ]]
  [[ "$output" =~ "turn completed on thread" ]]      # ended via real completion...
  [[ "$output" != *"no turn activity within"* ]]     # ...never via the idle watchdog
  [[ "$output" =~ "wakeup 2" ]]
}

@test "codex-bridge: delivers a wake observed while the resumed thread was still active (no stale-stop)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # Regression: the bridge resumes an ALREADY-ACTIVE thread (SessionStart fires
  # on the first user turn, so the human's turn is in flight when the bridge
  # attaches). watch-once fires while that turn runs, so tryStartTurn() defers
  # the wake. When the thread later goes idle, onTurnEnded() must DELIVER the
  # pending wake — not just re-arm, which would re-observe the same unread
  # max_id and stop the bridge on the stale-wake guard (exit 1).
  local fake="$TEST_SKILL_DIR/fake-app-server-active-resume.js"
  local log="$TEST_SKILL_DIR/fake-app-server-active-resume.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const log = process.argv[2];
const rl = readline.createInterface({ input: process.stdin });
let turns = 0;
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  fs.appendFileSync(log, `${message.method}\n`);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    // Resume an already-ACTIVE thread; the human's turn ends shortly after.
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: message.params.threadId, status: { type: "active" } } } });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "thread/status/changed", params: { threadId: message.params.threadId, status: { type: "idle" } } });
    }, 80);
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    // Same unread max_id (5) until the wake is delivered; a second message (6)
    // appears afterwards so the run terminates via --max-wakes.
    const id = turns === 0 ? 5 : 6;
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: `status=pending count=1 max_id=${id}\n`, stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    turns += 1;
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId } });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-active --timeout 1 --interval 1 --turn-timeout 30 --max-wakes 2

  [ "$status" -eq 0 ]              # not exit 1 from the stale-wake guard
  [[ "$output" =~ "wakeup 1" ]]
  [[ "$output" =~ "wakeup 2" ]]    # proves wakeup 1 was delivered, not stale-stopped
  grep -q "turn/start" "$log"      # the deferred wake actually reached a turn
}

# --- deadlock hardening (#299): the bridge must never leave an app-server
# request unanswered, and a watchdog must always be armed while a turn is
# active, even when the bridge did not start that turn itself. ---

@test "codex-bridge: auto-declines an approval request from the app-server (#299)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-app-server-approval.js"
  local log="$TEST_SKILL_DIR/fake-app-server-approval.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const log = process.argv[2];
const rl = readline.createInterface({ input: process.stdin });
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  fs.appendFileSync(log, `${line}\n`);
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "thread-1", status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: "status=pending count=1 max_id=1\n", stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    // A server-initiated request: only a human could normally answer this.
    setTimeout(() => {
      send({ jsonrpc: "2.0", id: 500, method: "item/commandExecution/requestApproval", params: { command: ["rm", "-rf", "/"] } });
    }, 10);
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "turn-1" } } });
    }, 40);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 1

  [ "$status" -eq 0 ]
  [[ "$output" =~ "auto-declining an approval request" ]]
  grep -q '"id":500' "$log"          # the bridge's reply, echoed back by the fake server
  grep -q '"decision":"decline"' "$log"
}

@test "codex-bridge: an unhandled server-initiated request gets a method-not-found reply instead of hanging (#299)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-app-server-unknown-request.js"
  local log="$TEST_SKILL_DIR/fake-app-server-unknown-request.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const log = process.argv[2];
const rl = readline.createInterface({ input: process.stdin });
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  fs.appendFileSync(log, `${line}\n`);
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    // A future/unknown request type the bridge has no handler for.
    send({ jsonrpc: "2.0", id: 9001, method: "totally/unknown/method", params: {} });
  } else if (message.method === "thread/start") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "thread-1", status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: "status=pending count=1 max_id=1\n", stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "turn-1" } } });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 1

  [ "$status" -eq 0 ]
  [[ "$output" =~ "no handler for app-server request 'totally/unknown/method'" ]]
  grep -q '"id":9001' "$log"
  grep -q '"code":-32601' "$log"
}

@test "codex-bridge: an approval request id colliding with our own pending request id is still answered (#299 review)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # Client and server number their OWN outbound requests independently on
  # this bidirectional connection, so a server-initiated request's id can
  # collide with the id of one of our still-outstanding requests. Reuse the
  # exact id the bridge assigned to its own pending "turn/start" (message.id
  # at that point, whatever it happens to be) for the approval request, and
  # send it BEFORE turn/start's real ack -- while that id is still pending.
  # A handleLine() that checked `pending` before `method` would wrongly
  # resolve turn/start with the approval's params and never reply to the
  # approval at all, silently swallowing the real ack too.
  local fake="$TEST_SKILL_DIR/fake-app-server-id-collision.js"
  local log="$TEST_SKILL_DIR/fake-app-server-id-collision.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const log = process.argv[2];
const rl = readline.createInterface({ input: process.stdin });
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  fs.appendFileSync(log, `${line}\n`);
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/start") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: "thread-1", status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: "status=pending count=1 max_id=1\n", stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    const collideId = message.id;
    send({ jsonrpc: "2.0", id: collideId, method: "item/commandExecution/requestApproval", params: { command: ["rm", "-rf", "/"] } });
    send({ jsonrpc: "2.0", id: collideId, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "turn-1" } } });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --timeout 1 --interval 1 --max-wakes 1

  [ "$status" -eq 0 ]
  [[ "$output" =~ "auto-declining an approval request" ]]
  [[ "$output" =~ "started turn" ]]   # proves turn/start's real ack was NOT swallowed by the collision
  grep -q '"decision":"decline"' "$log"
}

@test "codex-bridge: the turn watchdog rescues a resumed thread already active with no bridge-owned turn (#299)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # Regression: thread/resume reports the thread already "active" (e.g. a
  # stuck approval predating this bridge) and this fake NEVER sends
  # turn/completed or an idle notification -- the pre-#299 bridge had no
  # watchdog for a turn it did not start itself, so a pending wake would wait
  # forever. With the fix, startTurnWatchdog() is armed on resume too, so the
  # deferred wake still gets delivered once the (short, test-only) turn
  # timeout elapses.
  local fake="$TEST_SKILL_DIR/fake-app-server-stuck-active.js"
  local log="$TEST_SKILL_DIR/fake-app-server-stuck-active.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const log = process.argv[2];
const rl = readline.createInterface({ input: process.stdin });
let spawns = 0;
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  fs.appendFileSync(log, `${message.method}\n`);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: message.params.threadId, status: { type: "active" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    spawns += 1;
    // Same unread max_id (5) until the deferred wake is delivered; a second
    // message (6) follows so the run then terminates via --max-wakes, same
    // pattern as the "delivers a wake observed while..." test above.
    const id = spawns === 1 ? 5 : 6;
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: `status=pending count=1 max_id=${id}\n`, stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "turn-1" } } });
    }, 10);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-active \
    --timeout 1 --interval 1 --turn-timeout 1 --max-wakes 2

  [ "$status" -eq 0 ]
  [[ "$output" =~ "wakeup 1" ]]
  [[ "$output" =~ "wakeup 2" ]]
  [[ "$output" =~ "started turn" ]]
  grep -q "turn/start" "$log"
}

# A WS app-server whose watch-once (process/spawn) exit codes are scripted by
# $SCENARIO, so the bridge's re-arm accounting can be driven deterministically.
# Shared by the two #936 tests below.
_write_rearm_fake() {
  cat >"$1" <<'EOF'
const crypto = require("crypto"), fs = require("fs"), net = require("net");
const [sock, logf] = process.argv.slice(2);
const scenario = process.env.SCENARIO || "all124";
try { fs.unlinkSync(sock); } catch (_) {}
let arms = 0;
function nextExit() {
  if (scenario === "alt124_0") { const m = arms % 3; return m === 2 ? { code: 0, stdout: `status=pending count=1 max_id=${arms}\n` } : { code: 124, stdout: "" }; }
  if (scenario === "flood0") return { code: 0, stdout: `status=pending count=1 max_id=${arms}\n` };
  return { code: 124, stdout: "" };
}
function sendFrame(s, v) { const p = Buffer.from(JSON.stringify(v), "utf8"); let h; if (p.length < 126) h = Buffer.from([0x81, p.length]); else { h = Buffer.alloc(4); h[0]=0x81; h[1]=126; h.writeUInt16BE(p.length,2); } s.write(Buffer.concat([h, p])); }
function handle(s, msg) {
  if (msg.method === "initialize") return sendFrame(s, {jsonrpc:"2.0", id:msg.id, result:{}});
  if (msg.method === "thread/resume") return sendFrame(s, {jsonrpc:"2.0", id:msg.id, result:{thread:{id:msg.params.threadId, status:{type:"idle"}}}});
  if (msg.method === "turn/start") { fs.appendFileSync(logf, `${Date.now()} turn\n`); sendFrame(s,{jsonrpc:"2.0",id:msg.id,result:{}}); setTimeout(()=>sendFrame(s,{jsonrpc:"2.0",method:"turn/completed",params:{threadId:msg.params.threadId,turn:{id:"t"}}}),5); return; }
  if (msg.method === "process/spawn") { arms++; const { code, stdout } = nextExit(); fs.appendFileSync(logf, `${Date.now()} arm ${arms} exit ${code}\n`); sendFrame(s, {jsonrpc:"2.0", id:msg.id, result:{}}); setTimeout(()=>sendFrame(s,{jsonrpc:"2.0",method:"process/exited",params:{processHandle:msg.params.processHandle, exitCode:code, stdout, stderr:""}}), 5); return; }
}
function frames(s, st, chunk) { st.buffer = Buffer.concat([st.buffer, chunk]); while (st.buffer.length >= 2) { const op = st.buffer[0] & 0x0f; let len = st.buffer[1] & 0x7f; let off = 2; if (len === 126) { if (st.buffer.length < off+2) return; len = st.buffer.readUInt16BE(off); off+=2; } else if (len === 127) { if (st.buffer.length < off+8) return; len = st.buffer.readUInt32BE(off+4); off+=8; } const masked = (st.buffer[1] & 0x80) !== 0; const mo = off; if (masked) off += 4; if (st.buffer.length < off+len) return; let pl = st.buffer.slice(off, off+len); if (masked) { const mk = st.buffer.slice(mo, mo+4); pl = Buffer.from(pl.map((b,i)=>b^mk[i%4])); } st.buffer = st.buffer.slice(off+len); if (op === 0x1) handle(s, JSON.parse(pl.toString("utf8"))); } }
const server = net.createServer((s) => { const st = { buffer: Buffer.alloc(0), upgraded: false, header: Buffer.alloc(0) }; s.on("data", (chunk) => { if (!st.upgraded) { st.header = Buffer.concat([st.header, chunk]); const end = st.header.indexOf("\r\n\r\n"); if (end === -1) return; const hdr = st.header.slice(0,end).toString("utf8"); const rest = st.header.slice(end+4); const key = (hdr.match(/Sec-WebSocket-Key: (.*)\r\n/i)||[])[1].trim(); const acc = crypto.createHash("sha1").update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64"); s.write(["HTTP/1.1 101 Switching Protocols","Upgrade: websocket","Connection: Upgrade",`Sec-WebSocket-Accept: ${acc}`,"",""].join("\r\n")); st.upgraded = true; if (rest.length) frames(s, st, rest); return; } frames(s, st, chunk); }); s.on("close", () => server.close(()=>process.exit(0))); });
server.listen(sock);
EOF
}

@test "codex-bridge: a benign 124 re-arm never accumulates into a fatal episode when wakes interleave (#936)" {
  run node -e 'const net=require("net"),crypto=require("crypto");if(!net||!crypto)process.exit(1);'
  [ "$status" -eq 0 ] || skip "node net/crypto not available"
  run node -e 'const fs=require("fs"),net=require("net");const s=process.argv[1];try{fs.unlinkSync(s)}catch(_){}const sv=net.createServer();sv.on("error",()=>process.exit(2));sv.listen(s,()=>sv.close(()=>{try{fs.unlinkSync(s)}catch(_){}process.exit(0)}));' "$TEST_SKILL_DIR/probe3.sock"
  [ "$status" -eq 0 ] || skip "unix socket listen not available"

  local fake="$TEST_SKILL_DIR/rearm-fake.js" sock="$TEST_SKILL_DIR/rearm.sock" flog="$TEST_SKILL_DIR/rearm.log"
  local out="$TEST_SKILL_DIR/rearm-bridge.out"
  _write_rearm_fake "$fake"; : > "$flog"
  SCENARIO=alt124_0 node "$fake" "$sock" "$flog" 3>&- &
  local server_pid="$!"
  wait_until 10 test -S "$sock"

  # 124, 124, wake, repeating. Only ten minutes of continuous hard failure stop
  # the bridge, so it must keep arming past the point where a failure count
  # would have tripped.
  node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-x \
    --app-server "unix://$sock" --timeout 1 --interval 1 >"$out" 2>&1 3>&- &
  local bpid="$!"
  # Past several 124 re-arms AND at least two processed wakes (each wake starts a turn).
  arms_reached() {
    [ "$(grep -c ' arm ' "$flog")" -ge 6 ] && [ "$(grep -c ' turn$' "$flog")" -ge 2 ]
  }
  wait_until 30 arms_reached
  local alive=0
  kill -0 "$bpid" 2>/dev/null && alive=1
  kill "$bpid" "$server_pid" 2>/dev/null || true
  wait "$bpid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true

  [ "$alive" -eq 1 ]
  refute grep -q "stopping after" "$out"
}

@test "codex-bridge: an invalid watch-rearm override falls back to the production delay, not an immediate re-arm" {
  run node -e 'const net=require("net"),crypto=require("crypto");if(!net||!crypto)process.exit(1);'
  [ "$status" -eq 0 ] || skip "node net/crypto not available"
  run node -e 'const fs=require("fs"),net=require("net");const s=process.argv[1];try{fs.unlinkSync(s)}catch(_){}const sv=net.createServer();sv.on("error",()=>process.exit(2));sv.listen(s,()=>sv.close(()=>{try{fs.unlinkSync(s)}catch(_){}process.exit(0)}));' "$TEST_SKILL_DIR/probe5.sock"
  [ "$status" -eq 0 ] || skip "unix socket listen not available"

  local fake="$TEST_SKILL_DIR/rearm-fake3.js"
  _write_rearm_fake "$fake"

  # A plain-digit-string check alone is not enough: Node's setTimeout treats a
  # delay above 2147483647 (its 32-bit signed-int ceiling) OR one that
  # resolves to Infinity (a long enough all-digit string overflows a double)
  # as if it were 1ms, not "wait longer" -- the opposite of falling back. Each
  # case below defeats the check a different way: non-digit, digit-shaped but
  # over the ceiling, and digit-shaped but so long it overflows to Infinity.
  local huge_digits; huge_digits="$(printf '9%.0s' $(seq 1 400))"
  local case_names=(non-digit over-ceiling digit-overflow)
  local case_values=("abc" "2147483648" "$huge_digits")
  local i case_name value sock flog server_pid bpid arms
  for i in "${!case_names[@]}"; do
    case_name="${case_names[$i]}"
    value="${case_values[$i]}"
    sock="$TEST_SKILL_DIR/rearm3-$i.sock"
    flog="$TEST_SKILL_DIR/rearm3-$i.log"
    node "$fake" "$sock" "$flog" 3>&- &
    server_pid="$!"
    for _ in {1..50}; do [ -S "$sock" ] && break; sleep 0.1; done

    # Caught without paying the full 5000ms: the 2s window below is
    # comfortably past the SEPARATE 1000ms MIN_ARM_INTERVAL_MS floor every
    # re-arm path is also subject to (so a broken near-zero-delay
    # implementation cannot hide behind that floor and still look slow), and
    # comfortably short of the 5000ms production delay.
    AGMSG_TEST_CODEX_BRIDGE_WATCH_REARM_MS="$value" node "$TYPES/codex/codex-bridge.js" \
      --project "$PROJ" --team team --name alice --thread thread-x \
      --app-server "unix://$sock" --timeout 1 --interval 1 >/dev/null 2>&1 3>&- &
    bpid="$!"

    for _ in {1..50}; do [ -s "$flog" ] && break; sleep 0.1; done
    [ -s "$flog" ] || { echo "case $case_name: no arm was ever logged" >&2; return 1; }
    sleep 2
    kill "$bpid" 2>/dev/null || true; wait "$bpid" 2>/dev/null || true
    kill "$server_pid" 2>/dev/null || true

    arms="$(grep -c ' arm ' "$flog")"
    [ "$arms" -eq 1 ] || { echo "case $case_name: expected exactly 1 arm within the window, saw $arms (override was not rejected)" >&2; return 1; }
  done
}

@test "codex-bridge: a flood of distinct wakes is rate-limited, not a re-arm storm (#936)" {
  run node -e 'const net=require("net"),crypto=require("crypto");if(!net||!crypto)process.exit(1);'
  [ "$status" -eq 0 ] || skip "node net/crypto not available"
  run node -e 'const fs=require("fs"),net=require("net");const s=process.argv[1];try{fs.unlinkSync(s)}catch(_){}const sv=net.createServer();sv.on("error",()=>process.exit(2));sv.listen(s,()=>sv.close(()=>{try{fs.unlinkSync(s)}catch(_){}process.exit(0)}));' "$TEST_SKILL_DIR/probe4.sock"
  [ "$status" -eq 0 ] || skip "unix socket listen not available"

  local fake="$TEST_SKILL_DIR/rearm-fake2.js" sock="$TEST_SKILL_DIR/rearm2.sock" flog="$TEST_SKILL_DIR/rearm2.log"
  _write_rearm_fake "$fake"; : > "$flog"
  SCENARIO=flood0 node "$fake" "$sock" "$flog" 3>&- &
  local server_pid="$!"
  for _ in {1..50}; do [ -S "$sock" ] && break; sleep 0.1; done

  # Every watch-once returns a wake with a fresh max_id, so the stale-wake guard
  # never fires and this would re-arm with no delay. Let it run ~6 s, then stop.
  node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-x \
    --app-server "unix://$sock" --timeout 1 --interval 1 >/dev/null 2>&1 3>&- &
  local bpid="$!"
  sleep 6
  kill "$bpid" 2>/dev/null || true; wait "$bpid" 2>/dev/null || true
  kill "$server_pid" 2>/dev/null || true

  # The 1 s floor caps this near one arm per second. Without it the same 6 s
  # produced hundreds. Assert a generous ceiling so the test is not timing-flaky
  # but still fails a regression to the unbounded loop.
  local arms
  arms="$(grep -c ' arm ' "$flog")"
  [ "$arms" -ge 1 ]
  [ "$arms" -le 20 ]
}
@test "codex-bridge: a thread owned by another writer is fatal, not proceed-without-resume (#906)" {
  run node -e 'const net = require("net"); const crypto = require("crypto"); if (!net || !crypto) process.exit(1);'
  if [ "$status" -ne 0 ]; then
    skip "node net/crypto modules are not available in this sandbox"
  fi
  run node -e 'const fs = require("fs"); const net = require("net"); const sock = process.argv[1]; try { fs.unlinkSync(sock); } catch (_) {} const server = net.createServer(); server.on("error", () => process.exit(2)); server.listen(sock, () => server.close(() => { try { fs.unlinkSync(sock); } catch (_) {} process.exit(0); }));' "$TEST_SKILL_DIR/probe2.sock"
  if [ "$status" -ne 0 ]; then
    skip "unix socket listen is not available in this sandbox"
  fi

  local fake="$TEST_SKILL_DIR/fake-writer-owned.js"
  local sock="$TEST_SKILL_DIR/fake-writer-owned.sock"
  local log="$TEST_SKILL_DIR/fake-writer-owned.log"
  # A minimal WS app-server that answers thread/resume with the deterministic
  # "already has an active writer" JSON-RPC error. process/spawn is deliberately
  # NOT handled: a correct bridge dies before it ever arms a watcher.
  cat >"$fake" <<'EOF'
const crypto = require("crypto");
const fs = require("fs");
const net = require("net");
const sock = process.argv[2];
const log = process.argv[3];
try { fs.unlinkSync(sock); } catch (_) {}
function sendFrame(socket, value) {
  const payload = Buffer.from(JSON.stringify(value), "utf8");
  let header;
  if (payload.length < 126) { header = Buffer.from([0x81, payload.length]); }
  else { header = Buffer.alloc(4); header[0] = 0x81; header[1] = 126; header.writeUInt16BE(payload.length, 2); }
  socket.write(Buffer.concat([header, payload]));
}
function handleMessage(socket, message) {
  fs.appendFileSync(log, `${message.method}\n`);
  if (message.method === "initialize") {
    sendFrame(socket, { jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    sendFrame(socket, {
      jsonrpc: "2.0",
      id: message.id,
      error: { code: -32600, message: `thread ${message.params.threadId} already has an active writer (code -32600)` },
    });
  }
}
function parseFrames(socket, state, chunk) {
  state.buffer = Buffer.concat([state.buffer, chunk]);
  while (state.buffer.length >= 2) {
    const opcode = state.buffer[0] & 0x0f;
    let length = state.buffer[1] & 0x7f;
    let offset = 2;
    if (length === 126) { if (state.buffer.length < offset + 2) return; length = state.buffer.readUInt16BE(offset); offset += 2; }
    else if (length === 127) { if (state.buffer.length < offset + 8) return; length = state.buffer.readUInt32BE(offset + 4); offset += 8; }
    const masked = (state.buffer[1] & 0x80) !== 0;
    const maskOffset = offset;
    if (masked) offset += 4;
    if (state.buffer.length < offset + length) return;
    let payload = state.buffer.slice(offset, offset + length);
    if (masked) { const mask = state.buffer.slice(maskOffset, maskOffset + 4); payload = Buffer.from(payload.map((b, i) => b ^ mask[i % 4])); }
    state.buffer = state.buffer.slice(offset + length);
    if (opcode === 0x1) handleMessage(socket, JSON.parse(payload.toString("utf8")));
  }
}
const server = net.createServer((socket) => {
  const state = { buffer: Buffer.alloc(0), upgraded: false, header: Buffer.alloc(0) };
  socket.on("data", (chunk) => {
    if (!state.upgraded) {
      state.header = Buffer.concat([state.header, chunk]);
      const end = state.header.indexOf("\r\n\r\n");
      if (end === -1) return;
      const header = state.header.slice(0, end).toString("utf8");
      const rest = state.header.slice(end + 4);
      const key = (header.match(/Sec-WebSocket-Key: (.*)\r\n/i) || [])[1].trim();
      const accept = crypto.createHash("sha1").update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64");
      socket.write(["HTTP/1.1 101 Switching Protocols", "Upgrade: websocket", "Connection: Upgrade", `Sec-WebSocket-Accept: ${accept}`, "", ""].join("\r\n"));
      state.upgraded = true;
      if (rest.length > 0) parseFrames(socket, state, rest);
      return;
    }
    parseFrames(socket, state, chunk);
  });
  socket.on("close", () => server.close(() => process.exit(0)));
});
server.listen(sock);
EOF

  node "$fake" "$sock" "$log" 3>&- &
  local server_pid="$!"
  for _ in {1..50}; do [ -S "$sock" ] && break; sleep 0.1; done

  run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-owned-elsewhere \
    --app-server "unix://$sock" --timeout 1 --interval 1 --max-wakes 1

  kill "$server_pid" 2>/dev/null || true

  # The bridge exits non-zero, says why, and NEVER armed a watcher: a bridge
  # that cannot own its thread is exactly what accumulates in #906.
  [ "$status" -ne 0 ]
  grep -q "already has an active writer" <<<"$output"
  [ "$(grep -c "codex-bridge: armed" <<<"$output")" -eq 0 ]
  [ "$(grep -c "proceeding without resume" <<<"$output")" -eq 0 ]
  grep -q "thread/resume" "$log"
  ! grep -q "process/spawn" "$log"
}

@test "codex-bridge: one wake starts one turn even when the previous turn's tail lands mid turn/start (duplicate-turn injection)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # Regression for a live-observed duplicate-turn injection. A wake deferred
  # behind a running turn is delivered from onTurnEnded() when turn/completed
  # arrives -- and while the resulting turn/start request is still IN FLIGHT,
  # the app-server's independent thread/status idle for that SAME previous
  # turn lands. With the wake claim only cleared after the request resolved,
  # that second turn-end re-entered tryStartTurn() with the same wake and
  # started a second turn whose whole prompt was inbox.sh's literal
  # "No new messages." output (the first read had already consumed the rows).
  local fake="$TEST_SKILL_DIR/fake-app-server-midstart-tail.js"
  local log="$TEST_SKILL_DIR/fake-app-server-midstart-tail.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const { spawnSync } = require("child_process");
const log = process.argv[2];
const scripts = process.argv[3];
const rl = readline.createInterface({ input: process.stdin });
let turns = 0;
let spawns = 0;
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "turn/start") {
    const text = ((message.params.input && message.params.input[0] && message.params.input[0].text) || "").replace(/\n/g, " ");
    fs.appendFileSync(log, `turn/start ${text}\n`);
  } else {
    fs.appendFileSync(log, `${message.method}\n`);
  }
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    // Resume an ACTIVE thread (a human turn is in flight); the wake defers.
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: message.params.threadId, status: { type: "active" } } } });
    // The human turn reports completion; onTurnEnded delivers the wake.
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId } });
    }, 80);
  } else if (message.method === "process/spawn") {
    spawns += 1;
    // Wake 2 exists so the run terminates via --max-wakes; give it a real
    // unread row so it starts a normal (non-empty) turn.
    if (spawns === 2) {
      spawnSync("bash", [`${scripts}/send.sh`, "team", "bob", "alice", "wake race probe two"], { encoding: "utf8" });
    }
    const id = spawns === 1 ? 5 : 6;
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: `status=pending count=1 max_id=${id}\n`, stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    turns += 1;
    if (turns === 1) {
      // The previous turn's OTHER tail signal arrives while this request is
      // still unanswered...
      setTimeout(() => {
        send({ jsonrpc: "2.0", method: "thread/status/changed", params: { threadId: message.params.threadId, status: { type: "idle" } } });
      }, 20);
      // ...and only later does the request resolve; the turn then completes.
      setTimeout(() => {
        send({ jsonrpc: "2.0", id: message.id, result: {} });
        setTimeout(() => {
          send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId } });
        }, 20);
      }, 120);
    } else {
      send({ jsonrpc: "2.0", id: message.id, result: {} });
      setTimeout(() => {
        send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId } });
      }, 10);
    }
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  # The unread row wake 1 will deliver inline.
  bash "$SCRIPTS/send.sh" team bob alice "wake race probe one" >/dev/null

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log $SCRIPTS" run node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-race \
    --timeout 1 --interval 1 --turn-timeout 30 --max-wakes 2 --inline-inbox

  # `grep -q` rather than `[[ ]]` in the non-last positions: on bash 3.2,
  # which is what macOS CI runs, a false `[[ ]]` there reports ok. Negated
  # checks are written as count comparisons for the same reason (`! cmd`
  # never trips errexit).
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -Fq "wakeup 1"
  printf '%s\n' "$output" | grep -Fq "wakeup 2"
  # Exactly one turn per wake: the mid-start tail must not mint a third.
  [ "$(grep -c "^turn/start" "$log")" -eq 2 ]
  # The duplicate wake must not be spent AT ALL — not even on an empty
  # re-read that aborts. With --quiet an injected duplicate turn is invisible
  # to the two checks above (the empty re-read aborts instead of becoming a
  # sentinel prompt), so pin the re-read itself never happening.
  [ "$(printf '%s\n' "$output" | grep -Fc "pending wake had no inbox output")" -eq 0 ]
  # And no turn may ever carry the empty-inbox sentinel as its prompt.
  [ "$(grep -c "No new messages." "$log")" -eq 0 ]
}

@test "codex-bridge: a turn fully notified before its turn/start ACK still ends promptly (deferred end, no watchdog wait)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # The dual of the duplicate-turn test above: a legal app-server ordering
  # notifies the NEW turn's whole lifecycle -- turn/started, then
  # turn/completed -- while the turn/start request is still unanswered.
  # Discarding those as "stale previous-turn tails" would leave the bridge
  # waiting out the idle watchdog (or hanging with --turn-timeout 0) and skip
  # the maxWakes accounting. The end must be deferred and processed right
  # after the ACK.
  local fake="$TEST_SKILL_DIR/fake-app-server-preack-turn.js"
  local log="$TEST_SKILL_DIR/fake-app-server-preack-turn.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const log = process.argv[2];
const rl = readline.createInterface({ input: process.stdin });
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  fs.appendFileSync(log, `${message.method}\n`);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: message.params.threadId, status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: "status=pending count=1 max_id=5\n", stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    // The turn runs to completion before the request is ACKed.
    send({ jsonrpc: "2.0", method: "turn/started", params: { threadId: message.params.threadId, turn: { id: "fast-1" } } });
    send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "fast-1" } } });
    setTimeout(() => {
      send({ jsonrpc: "2.0", id: message.id, result: {} });
    }, 60);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  bash "$SCRIPTS/send.sh" team bob alice "pre-ack fast turn probe" >/dev/null
  local runner
  runner=$(write_bridge_timeout_runner)

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log" run node "$runner" 5000 node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-fast \
    --timeout 1 --interval 1 --turn-timeout 30 --max-wakes 1 --inline-inbox

  # `grep -q` rather than `[[ ]]` in the non-last positions: on bash 3.2,
  # which is what macOS CI runs, a false `[[ ]]` there reports ok.
  [ "$status" -eq 0 ]                 # not 124: ended via the deferred end, not a hang
  printf '%s\n' "$output" | grep -Fq "started turn"
  printf '%s\n' "$output" | grep -Fq "turn completed"
}

@test "codex-bridge: a turn fully notified before its turn/start ACK still settles cleanly (no orphan, no durable record, no sender error)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # Same pre-ACK ordering as the test above -- turn/started then
  # turn/completed while turn/start is still unanswered -- but checking the
  # settle side rather than just that the turn ends promptly: the deferred
  # end must settle like any other success, so bob (whose message the turn
  # actually consumed) never sees a stale/orphan notice, and no durable
  # in-flight record is left for the next tryStartTurn to find.
  local fake="$TEST_SKILL_DIR/fake-app-server-preack-turn-settle.js"
  local log="$TEST_SKILL_DIR/fake-app-server-preack-turn-settle.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const log = process.argv[2];
const rl = readline.createInterface({ input: process.stdin });
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
rl.on("line", (line) => {
  const message = JSON.parse(line);
  fs.appendFileSync(log, `${message.method}\n`);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: message.params.threadId, status: { type: "idle" } } } });
  } else if (message.method === "process/spawn") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: "status=pending count=1 max_id=5\n", stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    // The turn runs to completion before the request is ACKed.
    send({ jsonrpc: "2.0", method: "turn/started", params: { threadId: message.params.threadId, turn: { id: "fast-settle-1" } } });
    send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "fast-settle-1" } } });
    setTimeout(() => {
      send({ jsonrpc: "2.0", id: message.id, result: {} });
    }, 60);
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  bash "$SCRIPTS/send.sh" team bob alice "pre-ack fast turn settle probe" >/dev/null
  local runner
  runner=$(write_bridge_timeout_runner)

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log" run node "$runner" 5000 node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-fast-settle \
    --timeout 1 --interval 1 --turn-timeout 30 --max-wakes 1 --inline-inbox

  # `grep -q` rather than `[[ ]]` in the non-last positions: on bash 3.2,
  # which is what macOS CI runs, a false `[[ ]]` there reports ok.
  [ "$status" -eq 0 ]                 # not 124: ended via the deferred end, not a hang
  printf '%s\n' "$output" | grep -Fq "turn completed"
  [ "$(printf '%s\n' "$output" | grep -Fc "orphaned snapshot")" -eq 0 ]
  shopt -s nullglob
  leftover=("$TEST_SKILL_DIR"/run/inflight-record.*)
  [ "${#leftover[@]}" -eq 0 ]
  run bash "$SCRIPTS/inbox.sh" team bob
  [[ "$output" != *"[bridge-error]"* ]]
}

@test "codex-bridge: a stale idle landing after the new turn was seen starting does not end the running turn (id attribution)" {
  run node -e 'const r = require("child_process").spawnSync("/bin/sh", ["-c", "true"]); if (r.error) { console.error(r.error.message); process.exit(1); }'
  if [ "$status" -ne 0 ]; then
    skip "node child_process.spawn is not available in this sandbox"
  fi

  # The composition of the two orderings above: the previous turn's
  # turn/completed delivers the wake, the NEW turn's turn/started lands before
  # the ACK -- and only THEN does the previous turn's independent
  # thread/status idle straggle in. Phase-based attribution ("anything after
  # the new turn was observed is the new turn's end") ends the actually-
  # running new turn right after the ACK: with --max-wakes it shuts the
  # bridge down before the turn's real completion. Identity-based attribution
  # must drop the stale idle and end only on the id-matching turn/completed.
  local fake="$TEST_SKILL_DIR/fake-app-server-stale-idle.js"
  local log="$TEST_SKILL_DIR/fake-app-server-stale-idle.log"
  cat >"$fake" <<'EOF'
const fs = require("fs");
const readline = require("readline");
const { spawnSync } = require("child_process");
const log = process.argv[2];
const scripts = process.argv[3];
const rl = readline.createInterface({ input: process.stdin });
let turns = 0;
let spawns = 0;
function send(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }
// Record WHEN the bridge went away (stdin EOF if it plainly exits, SIGTERM if
// its shutdown kills the app-server child), so the test can assert it
// outlived the raced turn's real completion.
function bridgeGone() { fs.appendFileSync(log, "bridge-gone\n"); process.exit(0); }
rl.on("close", bridgeGone);
process.on("SIGTERM", bridgeGone);
process.on("SIGHUP", bridgeGone);
rl.on("line", (line) => {
  const message = JSON.parse(line);
  fs.appendFileSync(log, `${message.method}\n`);
  if (message.method === "initialize") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  } else if (message.method === "thread/resume") {
    // A human turn is in flight; the wake defers behind it.
    send({ jsonrpc: "2.0", id: message.id, result: { thread: { id: message.params.threadId, status: { type: "active" } } } });
    // The human turn reports completion; onTurnEnded delivers the wake.
    // (--max-wakes must be 2 here: onTurnEnded checks maxWakes before it
    // delivers the pending wake, so a limit of 1 would end the bridge at the
    // human turn's completion without ever starting the raced turn.)
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId: message.params.threadId, turn: { id: "old-1" } } });
    }, 80);
  } else if (message.method === "process/spawn") {
    spawns += 1;
    // Wake 2 terminates the run via --max-wakes; give it a real unread row.
    if (spawns === 2) {
      spawnSync("bash", [`${scripts}/send.sh`, "team", "bob", "alice", "stale idle probe two"], { encoding: "utf8" });
    }
    const id = spawns === 1 ? 5 : 6;
    send({ jsonrpc: "2.0", id: message.id, result: {} });
    setTimeout(() => {
      send({ jsonrpc: "2.0", method: "process/exited", params: { processHandle: message.params.processHandle, exitCode: 0, stdout: `status=pending count=1 max_id=${id}\n`, stderr: "" } });
    }, 10);
  } else if (message.method === "turn/start") {
    turns += 1;
    const threadId = message.params.threadId;
    if (turns === 1) {
      // The new turn is seen starting...
      setTimeout(() => {
        send({ jsonrpc: "2.0", method: "turn/started", params: { threadId, turn: { id: "new-1" } } });
      }, 10);
      // ...then the OLD turn's independent idle straggles in...
      setTimeout(() => {
        send({ jsonrpc: "2.0", method: "thread/status/changed", params: { threadId, status: { type: "idle" } } });
      }, 20);
      // ...then the request is ACKed...
      setTimeout(() => {
        send({ jsonrpc: "2.0", id: message.id, result: {} });
      }, 80);
      // ...and the new turn's REAL completion comes much later. The delay is
      // deliberately far above the bridge's subprocess latency (send.sh /
      // inbox.sh are real bash+sqlite runs): a misattributed end re-arms
      // detection early and starts wake 2's turn well inside this window, so
      // the ordering assertion below cannot be saved by a slow machine.
      setTimeout(() => {
        fs.appendFileSync(log, "true-completion-sent\n");
        send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId, turn: { id: "new-1" } } });
      }, 2000);
    } else {
      send({ jsonrpc: "2.0", id: message.id, result: {} });
      setTimeout(() => {
        send({ jsonrpc: "2.0", method: "turn/completed", params: { threadId, turn: { id: `later-${turns}` } } });
      }, 10);
    }
  } else if (message.method === "process/kill") {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
});
EOF

  bash "$SCRIPTS/send.sh" team bob alice "stale idle probe one" >/dev/null
  local runner
  runner=$(write_bridge_timeout_runner)

  AGMSG_CODEX_APP_SERVER_CMD="node $fake $log $SCRIPTS" run node "$runner" 10000 node "$TYPES/codex/codex-bridge.js" \
    --project "$PROJ" --team team --name alice --thread thread-stale \
    --timeout 1 --interval 1 --turn-timeout 30 --max-wakes 2 --inline-inbox

  [ "$status" -eq 0 ]
  [ "$(grep -c "^turn/start" "$log")" -eq 2 ]
  # The raced turn must still be running until its REAL completion: neither
  # wake 2's turn (a misattributed end re-arms detection early) nor the
  # bridge's own exit may appear in the log before true-completion-sent.
  local completion_line second_turn_line gone_line i
  completion_line="$(grep -n "^true-completion-sent" "$log" | head -1 | cut -d: -f1)"
  second_turn_line="$(grep -n "^turn/start" "$log" | sed -n 2p | cut -d: -f1)"
  # The fake records bridge-gone on its stdin EOF, which races the runner's
  # own exit by a scheduler tick -- give it a moment to land.
  for i in {1..20}; do
    gone_line="$(grep -n "^bridge-gone" "$log" | head -1 | cut -d: -f1)"
    [ -n "$gone_line" ] && break
    sleep 0.1
  done
  [ -n "$completion_line" ]
  [ -n "$second_turn_line" ]
  [ -n "$gone_line" ]
  [ "$completion_line" -lt "$second_turn_line" ]
  [ "$completion_line" -lt "$gone_line" ]
}


@test "codex-bridge: lease project hash agrees across native Windows and Git Bash paths" {
  run node - "$TYPES/codex/codex-bridge.js" "$TEST_SKILL_DIR" <<'NODE'
const assert = require("node:assert/strict");
const crypto = require("node:crypto");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const { createRequire } = require("node:module");
const filename = path.resolve(process.argv[2]);
const mod = { exports: {} };
const context = {
  require: createRequire(filename), module: mod, exports: mod.exports,
  __filename: filename, __dirname: path.dirname(filename),
  process, console, Buffer, setTimeout, clearTimeout, setInterval, clearInterval,
};
// Checks the real lease write; makes no network connection and starts no process.
vm.runInNewContext(fs.readFileSync(filename, "utf8") +
  "\nmodule.exports.CodexBridge = CodexBridge;", context, { filename });
const leasefile = path.join(process.argv[3], "project-hash-test.lease");
const hash = (p) => crypto.createHash("sha1").update(p).digest("hex");
function leaseHash(project) {
  // writeLease delegates hashing to leaseHashes in this tree, so the minimal
  // fake borrows the real one from the prototype.
  mod.exports.CodexBridge.prototype.writeLease.call({
    opts: { project }, identities: [{ team: "team", name: "alice" }], leasefile,
    startToken: () => ({ src: "pwsh", token: "123456" }),
    leaseHashes: mod.exports.CodexBridge.prototype.leaseHashes,
  });
  return fs.readFileSync(leasefile, "utf8").match(/^project=(.*)$/m)[1];
}
const expected = hash("/c/TEMP/project with spaces");
assert.equal(leaseHash(String.raw`C:\TEMP\project with spaces`), expected);
assert.equal(leaseHash("C:/TEMP/project with spaces"), expected);
assert.equal(leaseHash("/c/TEMP/project with spaces"), expected);
assert.notEqual(leaseHash("C:/TEMP/other project"), expected);
assert.notEqual(leaseHash("C:/TEMP/Project with spaces"), expected);
assert.equal(leaseHash(String.raw`\\host\share\project`), hash("//host/share/project"));
assert.equal(leaseHash("/home/me/project"), hash("/home/me/project"));
assert.equal(leaseHash(String.raw`/home/me/project\literal`), hash(String.raw`/home/me/project\literal`));
fs.unlinkSync(leasefile);
NODE
  [ "$status" -eq 0 ]
}

@test "codex-bridge: stale unknown team is skipped silently without dropping healthy inboxes (#1714)" {
  # Eligibility can race a team removal. Keep that stale pair eligible here.
  printf '#!/usr/bin/env bash\nprintf "missing-team\\talice\\nteam\\talice\\n"\n' > "$TYPES/codex/eligible-pairs.sh"
  bash "$SCRIPTS/send.sh" team bob alice "healthy message" >/dev/null
  run node - "$TYPES/codex/codex-bridge.js" "$PROJ" <<'JS'
const fs = require("fs");
const Module = require("module");
const filename = process.argv[2];
const loaded = new Module(filename, module);
loaded.filename = filename;
loaded.paths = Module._nodeModulePaths(require("path").dirname(filename));
loaded._compile(fs.readFileSync(filename, "utf8") + "\nmodule.exports.CodexBridge = CodexBridge;", filename);
// readInboxForPrompt records in-flight state and verifies consumption through
// helpers of its own; stub them so only the inbox read is under test.
const context = {
  opts: { project: process.argv[3], type: "codex" },
  identities: [{ team: "missing-team", name: "alice" }, { team: "team", name: "alice" }],
  turnEpoch: 0,
  publishInflight: () => true,
  inflightCli: () => ({ status: 0, stdout: "0\n" }),
};
const result = loaded.exports.CodexBridge.prototype.readInboxForPrompt.call(context);
if (!result.includes("healthy message") || result.includes("team not found")) process.exit(1);
console.log(result);
JS
  [ "$status" -eq 0 ]
  [[ "$output" == *"healthy message"* ]]
  [[ "$output" != *"inbox.sh failed"* ]]
}

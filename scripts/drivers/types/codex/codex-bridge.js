#!/usr/bin/env node
"use strict";

const { spawn, spawnSync } = require("child_process");
const crypto = require("crypto");
const fs = require("fs");
const net = require("net");
const os = require("os");
const path = require("path");
const readline = require("readline");

const SCRIPT_DIR = __dirname;                              // .../scripts/drivers/types/codex (codex siblings live here)
const SKILL_DIR = path.resolve(SCRIPT_DIR, "..", "..", "..", "..");    // skill root
const SCRIPTS_DIR = path.join(SKILL_DIR, "scripts");       // type-independent engine scripts (identities/inbox/send)
const RUN_DIR = path.join(SKILL_DIR, "run");

// Git Bash on Windows cannot exec a .sh path directly — spawnSync of the script
// fails with EFTYPE. Invoke the helper scripts through bash on every platform.
// bash is always present in agmsg's runtime (the bridge is launched from a bash
// context); honour the same overrides delivery.sh's windows_wrap uses.
const BASH_BIN = process.env.GIT_BASH || process.env.AGMSG_BASH || "bash";

// A ceiling on how often watch-once may be re-armed, across every re-arm path
// (a clean deadline, a wake and its turn, an idle transition). watch-once's own
// deadline paces the healthy case at one arm per --timeout, so this is only ever
// felt by a degenerate loop: a stream of DISTINCT wakes re-arms with no delay
// otherwise -- 2094 arms in 56 s measured against the real bridge (#936) -- and
// every arm forks watch-once's library sourcing, which is the fork pressure the
// #906 incident saturated a per-user pid limit with. A rate, not a poll cadence.
const MIN_ARM_INTERVAL_MS = 1000;

// Delay before re-arming watch-once after a FAILED run (a clean deadline exit
// re-arms immediately; this is the failure-path backoff only). Production
// default 5000ms, unchanged. AGMSG_TEST_CODEX_BRIDGE_WATCH_REARM_MS lets a
// test that drives several failure/re-arm cycles to prove a failure-count
// behavior (not this delay's length) skip paying 5s per cycle. Anything but a
// plain positive integer falls back to the production default rather than
// being trusted, the same reasoning as remote.sh's
// AGMSG_TEST_SYNC_START_READY_CEILING (#1252): an empty or malformed value
// must not silently change real re-arm timing.
//
// Digit check by literal character comparison, not a regex character class --
// same reasoning as remote.sh's _remote_ceiling_is_plain_digits: keeps the
// check's own alphabet fixed regardless of engine/locale quirks, rather than
// trusting whatever a class like \d resolves to.
function _isPlainDigitString(s) {
  const digits = "0123456789";
  if (typeof s !== "string" || s.length === 0) return false;
  for (let i = 0; i < s.length; i += 1) {
    const c = s[i];
    let found = false;
    for (let j = 0; j < digits.length; j += 1) {
      if (c === digits[j]) { found = true; break; }
    }
    if (!found) return false;
  }
  return true;
}
// Node's setTimeout treats a delay above this 32-bit signed-int ceiling (and
// one that resolves to Infinity, which a long-enough all-digit string does)
// as if it were 1ms, not "wait longer" -- a plain-digit-string check alone
// passes both, so it is not enough on its own: it has to also stay inside the
// range setTimeout itself honors, or a huge override does the opposite of
// falling back to the production delay.
const MAX_SET_TIMEOUT_MS = 2147483647;
function _resolveWatchRearmMs() {
  const raw = process.env.AGMSG_TEST_CODEX_BRIDGE_WATCH_REARM_MS;
  if (raw === undefined || !_isPlainDigitString(raw)) return 5000;
  const n = Number(raw);
  return Number.isFinite(n) && n >= 1 && n <= MAX_SET_TIMEOUT_MS ? n : 5000;
}
const WATCH_REARM_MS = _resolveWatchRearmMs();

function encodeRunKey(value) {
  return Array.from(Buffer.from(String(value), "utf8"), (byte) => {
    const char = String.fromCharCode(byte);
    return /[A-Za-z0-9._-]/.test(char) ? char : `%${byte.toString(16).toUpperCase().padStart(2, "0")}`;
  }).join("");
}

function drainLeaseStaleSeconds() {
  const envValue = Number(process.env.AGMSG_DRAIN_LEASE_STALE_S || "");
  if (Number.isInteger(envValue) && envValue > 0) return envValue;
  const result = spawnSync(BASH_BIN, [path.join(SCRIPTS_DIR, "config.sh"), "get", "drain.lease_stale_s", "120"], {
    encoding: "utf8",
  });
  const configured = Number(String(result.stdout || "").trim());
  return Number.isInteger(configured) && configured > 0 ? configured : 120;
}

function usage() {
  console.log(`Usage: codex-bridge.js --project <path> [--type codex] [--team <team>] [--name <agent>]

Codex app-server bridge for agmsg pseudo-monitoring.

Options:
  --project <path>        Project path to monitor.
  --workspace-root <path> Additional writable root to retain on bridge turns.
                          Repeat for multiple roots.
  --type <agent_type>     Agent type for identity resolution (default: codex).
  --team <team>           Limit wakeups to one team.
  --name <agent>          Limit wakeups to one agent name.
  --timeout <sec>         watch-once timeout before re-arming (default: 300).
  --interval <sec>        watch-once poll interval (default: 5).
  --owner <id>            actas owner token used to retain this session's locks.
  --max-wakes <n>         Stop after n wakeups, useful for tests.
  --stale-wake-limit <n>  Stop after n repeated unchanged wakeups (default: 1).
  --connect-timeout-ms <ms>
                          Max wait for direct app-server connect/upgrade (default: 10000).
  --request-timeout-ms <ms>
                          Max wait for each app-server request (default: 30000).
  --watch-failure-limit <n>
                          Deprecated compatibility option; staged retry/backoff is always used.
  --app-server <url>      Connect through an existing app-server endpoint.
                          Supports unix://PATH or ws://host:port over WebSocket.
  --thread <id|current|loaded>
                          Resume an existing app-server thread. "current" uses
                          CODEX_THREAD_ID; "loaded" discovers the live TUI thread
                          via thread/loaded/list (codex 0.141+, see #170).
  --loaded-timeout <ms>   Max wait for a loaded thread to appear (default: 30000).
  --turn-timeout <sec>    Idle watchdog: assume a turn ended after this many
                          seconds with no app-server activity for it at all
                          (default: 60; 0 disables). Re-armed on any
                          reasoning/tool-call/message notification, so an
                          actively-working turn is never cut off regardless
                          of total duration — only true silence trips it.
  --inline-inbox          Read inbox in the bridge and include message text in the turn input.
  --resolve-only          Print resolved team/name and exit.
  --print-loaded-threads  Print the app-server's loaded thread ids (one per
                          line) and exit. Needs --app-server. Used by
                          codex-record-session.sh to seat a role without
                          guessing from rollout files (#579).
  --help                  Show this help.

Set AGMSG_CODEX_APP_SERVER_CMD to override the app-server command for tests.`);
}

// EVERY DIAGNOSTIC LINE NAMES THE PROCESS THAT WROTE IT, AND REACHES THE FILE
// IN ONE WRITE.
//
// The launcher appends this process's stderr to a per-identity log
// (`codex-bridge-launcher.sh`: `>>"$log" 2>&1`), and that file has more than
// one writer by construction: the bridge that is running, plus every launch
// attempt that finds it already there, says so, and exits. Two such lines were
// reported spliced mid-word, and other logs were reported losing their line
// beginnings (#784).
//
// This does not claim to prevent that, and it is deliberately not written as
// if it did. What it does:
//
//   ONE WRITE PER LINE. The newline is part of the same `write` as the text,
//   so a line is never split into two writes by this side. Whether two
//   processes' writes can still interleave is a property of the platform's
//   append, not of this code — and the report is from Windows/Git Bash, where
//   that is exactly the open question.
//
//   THE WRITER IS NAMED. A spliced line now carries two pids, and a line that
//   lost its beginning no longer starts with `[<pid>] `. Corruption that
//   cannot be prevented from here can at least stop being invisible: the log
//   is the only evidence for the other reports on that platform, and one that
//   is quietly wrong is worse than one that is obviously wrong.
//
// stdout is deliberately NOT prefixed. `usage()`, the thread-id list and
// `--resolve-only` are read by people and asserted by tests; a prefix there
// would change an interface, not a diagnostic.
//
// THREE THINGS REACH STDERR FROM THIS FILE, and only one of them is a log
// record. Derived by grepping every write rather than by listing the ones that
// came to mind — the first version of this change named only the first and was
// wrong about the other two (raised in review):
//
//   1. DIAGNOSTICS — `console.error`, forty-odd sites. Whole lines, ours.
//      These are the log records: prefixed, one write each.
//   2. CHILD DIAGNOSTICS — the app-server's own stderr, forwarded in whatever
//      chunks it arrives in. Not ours to frame: a chunk is not a line, and
//      buffering it would delay someone's only view of a child that is hanging.
//   3. STREAMED AGENT OUTPUT — `agent/message/delta`, partial BY NAME. There is
//      no newline to wait for; that is what makes it a delta.
//
// 2 and 3 are passed through unchanged and are NOT log records. What they must
// not do is make a log record unreadable, and before this they could: a delta
// that ends mid-word, followed immediately by a diagnostic, produces one
// physical line containing both — the exact shape reported in #784, reachable
// INSIDE ONE PROCESS with no concurrent writer and no platform question.
//
// So everything goes through one funnel that remembers whether the last byte
// was a newline, and a diagnostic starts a fresh line when it was not.
const LOG_PREFIX = `[${process.pid}] `;

let atLineStart = true;

// The funnel. Streamed content passes through byte-for-byte; all it does is
// keep the flag honest.
//
// A BUFFER IS WRITTEN AS A BUFFER. The first version of this decoded every
// chunk with `toString()`, which is wrong at exactly the boundary this code
// exists for: a multi-byte character split across two `data` events decodes to
// a replacement character in each half, and the child's diagnostic arrives
// corrupted — a regression the direct `process.stderr.write(chunk)` it replaced
// did not have (raised in review). "byte-for-byte" has to be true of the code,
// not only of the comment.
//
// The newline flag comes from the last BYTE for a Buffer and the last CHARACTER
// for a string. Those agree: `\n` is 0x0a and is never part of a multi-byte
// UTF-8 sequence.
function writeErr(text) {
  if (text === undefined || text === null || text.length === 0) return;
  // One call, string or Buffer alike: `process.stderr.write` takes both, and
  // keeping it to one is what lets a test assert that nothing writes to stderr
  // outside this function.
  process.stderr.write(text);
  atLineStart = typeof text === "string" ? text.endsWith("\n") : text[text.length - 1] === 0x0a;
}

function logLine(...args) {
  const line = `${LOG_PREFIX}${require("util").format(...args)}\n`;
  // The leading newline is the whole point: without it this diagnostic would
  // continue whatever half-line a delta or a child chunk left open.
  writeErr(atLineStart ? line : `\n${line}`);
}

// Rebound rather than applied at the forty-odd call sites: a helper that has
// to be remembered is one a later line will forget, and the point of this
// change is that EVERY diagnostic carries the pid.
console.error = logLine;

function die(message) {
  console.error(`codex-bridge: ${message}`);
  process.exit(1);
}

// Convert a native Windows path into the MSYS/Git-Bash POSIX form that agmsg
// registration data is keyed by (Git Bash stores e.g. `/c/Users/me/proj`).
// A drive-letter path `C:\...`/`C:/...` becomes `/c/...` and its backslashes
// become forward slashes; a UNC path `\\host\share` becomes `//host/share`.
// Only inputs carrying a Windows drive-letter or UNC prefix are rewritten, so
// an already-POSIX path is returned byte-for-byte unchanged - including a POSIX
// path that legitimately contains a backslash in a filename, which must not be
// mangled on macOS/Linux.
function toPosixPath(p) {
  if (typeof p !== "string" || p.length === 0) return p;
  if (/^\\\\/.test(p)) return p.replace(/\\/g, "/"); // UNC: \\host\share -> //host/share
  const match = /^([A-Za-z]):[\\/]/.exec(p);
  if (!match) return p; // already POSIX (no drive letter): leave exactly as-is
  return `/${match[1].toLowerCase()}${p.slice(2).replace(/\\/g, "/")}`;
}

function parseArgs(argv) {
  const opts = {
    type: "codex",
    timeout: Number(process.env.AGMSG_WATCH_ONCE_TIMEOUT || 300),
    interval: Number(process.env.AGMSG_WATCH_ONCE_INTERVAL || 5),
    maxWakes: 0,
    staleWakeLimit: Number(process.env.AGMSG_CODEX_BRIDGE_STALE_WAKE_LIMIT || 1),
    connectTimeoutMs: Number(process.env.AGMSG_CODEX_BRIDGE_CONNECT_TIMEOUT_MS || 10000),
    requestTimeoutMs: Number(process.env.AGMSG_CODEX_BRIDGE_REQUEST_TIMEOUT_MS || 30000),
    watchFailureLimit: Number(process.env.AGMSG_CODEX_BRIDGE_WATCH_FAILURE_LIMIT || 3),
    inlineInbox: false,
    pairs: [],
    workspaceRoots: [],
    turnTimeout: Number(process.env.AGMSG_CODEX_BRIDGE_TURN_TIMEOUT || 60),
    ownerId: process.env.AGMSG_CODEX_OWNER_ID || "",
  };

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--help" || arg === "-h") {
      opts.help = true;
    } else if (arg === "--resolve-only") {
      opts.resolveOnly = true;
    } else if (arg === "--print-loaded-threads") {
      opts.printLoadedThreads = true;
    } else if (arg === "--project") {
      opts.project = argv[++i];
    } else if (arg === "--workspace-root") {
      opts.workspaceRoots.push(argv[++i]);
    } else if (arg === "--type") {
      opts.type = argv[++i];
    } else if (arg === "--team") {
      opts.team = argv[++i];
    } else if (arg === "--name") {
      opts.name = argv[++i];
    } else if (arg === "--owner") {
      opts.owner = argv[++i];
    } else if (arg === "--pair") {
      const [team, name] = (argv[++i] || "").split("\t");
      if (!team || !name) die("--pair must be team<TAB>agent");
      opts.pairs.push({ team, name });
    } else if (arg === "--timeout") {
      opts.timeout = Number(argv[++i]);
    } else if (arg === "--interval") {
      opts.interval = Number(argv[++i]);
    } else if (arg === "--owner") {
      opts.ownerId = argv[++i];
    } else if (arg === "--max-wakes") {
      opts.maxWakes = Number(argv[++i]);
    } else if (arg === "--stale-wake-limit") {
      opts.staleWakeLimit = Number(argv[++i]);
    } else if (arg === "--connect-timeout-ms") {
      opts.connectTimeoutMs = Number(argv[++i]);
    } else if (arg === "--request-timeout-ms") {
      opts.requestTimeoutMs = Number(argv[++i]);
    } else if (arg === "--watch-failure-limit") {
      opts.watchFailureLimit = Number(argv[++i]);
    } else if (arg === "--turn-timeout") {
      opts.turnTimeout = Number(argv[++i]);
    } else if (arg === "--app-server") {
      opts.appServer = argv[++i];
    } else if (arg === "--thread") {
      opts.threadId = argv[++i];
    } else if (arg === "--loaded-timeout") {
      opts.loadedTimeout = Number(argv[++i]);
    } else if (arg === "--role-file") {
      opts.roleFile = argv[++i];
    } else if (arg === "--identity-key") {
      i++; // opaque dup-detection marker (spawn-side only); ignored by the bridge
    } else if (arg === "--inline-inbox") {
      opts.inlineInbox = true;
    } else {
      die(`unknown option: ${arg}`);
    }
  }

  if (opts.help) return opts;
  // The loaded-thread probe neither watches an inbox nor resolves an identity,
  // so every option below is meaningless to it. --project in particular is the
  // one thing its caller cannot supply usefully: a project is how you find a
  // ROLE, and the probe exists precisely because no role is seated yet.
  if (opts.printLoadedThreads) {
    if (!opts.appServer) die("--print-loaded-threads requires --app-server");
    return opts;
  }
  if (!opts.project) die("--project is required");
  if (opts.workspaceRoots.some((root) => !root)) die("--workspace-root requires a path");
  opts.workspaceRoots = [...new Set([opts.project, ...opts.workspaceRoots])];
  if (!Number.isFinite(opts.timeout) || opts.timeout <= 0) die("--timeout must be a positive number");
  if (!Number.isFinite(opts.interval) || opts.interval <= 0) die("--interval must be a positive number");
  if (!Number.isFinite(opts.maxWakes) || opts.maxWakes < 0) die("--max-wakes must be a non-negative number");
  if (!Number.isFinite(opts.staleWakeLimit) || opts.staleWakeLimit < 0) {
    die("--stale-wake-limit must be a non-negative number");
  }
  if (!Number.isFinite(opts.connectTimeoutMs) || opts.connectTimeoutMs < 0) {
    die("--connect-timeout-ms must be a non-negative number");
  }
  if (!Number.isFinite(opts.requestTimeoutMs) || opts.requestTimeoutMs < 0) {
    die("--request-timeout-ms must be a non-negative number");
  }
  if (!Number.isFinite(opts.watchFailureLimit) || opts.watchFailureLimit < 0) {
    die("--watch-failure-limit must be a non-negative number");
  }
  if (!Number.isFinite(opts.turnTimeout) || opts.turnTimeout < 0) {
    die("--turn-timeout must be a non-negative number");
  }
  if (opts.threadId === "current") {
    opts.threadId = process.env.CODEX_THREAD_ID || "";
    if (!opts.threadId) die("--thread current requires CODEX_THREAD_ID");
  }
  opts.project = path.resolve(opts.project);
  if (!fs.existsSync(opts.project) || !fs.statSync(opts.project).isDirectory()) {
    die(`project path is not a directory: ${opts.project}`);
  }
  return opts;
}

const WATCH_FAILURE_DELAYS_MS = [1000, 5000, 25000, 60000];
const WATCH_FAILURE_STOP_MS = 10 * 60 * 1000;
const WATCH_TIMEOUT_REARM_DELAY_MS = 1000;

function monotonicNowMs() {
  return Number(process.hrtime.bigint() / 1000000n);
}

// Tracks one continuous watch-once failure episode. The clock is injected so
// tests can exercise the ten-minute boundary without sleeping; production uses
// process.hrtime, which cannot wedge when wall time moves backward.
class WatchFailureBackoff {
  constructor({ now = monotonicNowMs, log = () => {} } = {}) {
    this.now = now;
    this.log = log;
    this.startedAt = null;
    this.stage = 0;
    this.loggedStage = -1;
  }

  success() {
    this.startedAt = null;
    this.stage = 0;
    this.loggedStage = -1;
  }

  failure() {
    const current = this.now();
    if (this.startedAt === null) this.startedAt = current;
    const elapsedMs = Math.max(0, current - this.startedAt);
    if (elapsedMs >= WATCH_FAILURE_STOP_MS) {
      return { stop: true, elapsedMs, delayMs: 0, stage: this.stage };
    }

    const stage = Math.min(this.stage, WATCH_FAILURE_DELAYS_MS.length - 1);
    const delayMs = WATCH_FAILURE_DELAYS_MS[stage];
    if (stage !== this.loggedStage) {
      this.log(`codex-bridge: watch-once backoff stage ${stage + 1}: retrying in ${delayMs / 1000}s`);
      this.loggedStage = stage;
    }
    this.stage = Math.min(stage + 1, WATCH_FAILURE_DELAYS_MS.length - 1);
    return { stop: false, elapsedMs, delayMs, stage };
  }
}

function runScript(script, args) {
  const result = spawnSync(BASH_BIN, [path.join(SCRIPTS_DIR, script), ...args], {
    cwd: SKILL_DIR,
    encoding: "utf8",
  });
  if (result.error) die(`${script} failed: ${result.error.message}`);
  return result;
}

function resolveIdentities(opts) {
  const result = runScript("identities.sh", [toPosixPath(opts.project), opts.type]);
  if (result.status !== 0) {
    die(`identity resolution failed: ${(result.stderr || result.stdout).trim()}`);
  }

  const pairs = result.stdout
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean)
    .map((line) => {
      const parts = line.split(/\s+/);
      return { team: parts[0], name: parts[1] };
    })
    .filter((pair) => pair.team && pair.name)
    .filter((pair) => !opts.team || pair.team === opts.team)
    .filter((pair) => !opts.name || pair.name === opts.name)
    .filter((pair) => opts.pairs.length === 0 || opts.pairs.some((wanted) => wanted.team === pair.team && wanted.name === pair.name));

  const deduped = [];
  const seen = new Set();
  for (const pair of pairs) {
    const key = `${pair.team}\t${pair.name}`;
    if (!seen.has(key)) {
      seen.add(key);
      deduped.push(pair);
    }
  }

  if (deduped.length === 0) die("no matching codex identity; run actas or pass --team/--name");
  if (deduped.length > 1) die("multiple identities match; launch one bridge per --pair");
  return deduped;
}

class AppServerClient {
  constructor(command, cwd, opts = {}) {
    this.command = command;
    this.cwd = cwd;
    this.requestTimeoutMs = opts.requestTimeoutMs || 0;
    this.nextId = 1;
    this.pending = new Map();
    this.handlers = new Map();
    this.requestHandlers = new Map();
    this.child = null;
    // Set by CodexBridge to learn about ANY thread-scoped activity, even for
    // methods with no registered handler below -- e.g. reasoning/tool-call
    // progress notifications the bridge doesn't otherwise care about, but
    // which still prove a turn is alive. See onThreadActivity() call site.
    this.onThreadActivity = null;
  }

  start() {
    const [bin, ...args] = this.command;
    this.child = spawn(bin, args, {
      cwd: this.cwd,
      stdio: ["pipe", "pipe", "pipe"],
    });

    this.child.on("error", (error) => {
      for (const { reject } of this.pending.values()) {
        reject(error);
      }
      this.pending.clear();
      console.error(`codex-bridge: failed to start app-server: ${error.message}`);
    });

    this.child.on("exit", (code, signal) => {
      for (const { reject } of this.pending.values()) {
        reject(new Error(`app-server exited (${code || signal})`));
      }
      this.pending.clear();
    });

    this.child.stderr.on("data", (chunk) => {
      // Through the funnel so a chunk that does not end in a newline cannot
      // leave the next diagnostic continuing the child's half-line. The Buffer
      // is passed on undecoded: see `writeErr`.
      writeErr(chunk);
    });

    const lines = readline.createInterface({ input: this.child.stdout });
    lines.on("line", (line) => this.handleLine(line));
  }

  on(method, handler) {
    this.handlers.set(method, handler);
  }

  // Register a handler for a REQUEST the app-server sends us (a message with
  // both `method` and `id`, expecting a reply) -- as opposed to `on()`, which
  // only ever sees notifications (no `id`). Approval/elicitation prompts are
  // requests: see dispatchRequest() and #299.
  onRequest(method, handler) {
    this.requestHandlers.set(method, handler);
  }

  handleLine(line) {
    if (!line.trim()) return;
    let message;
    try {
      message = JSON.parse(line);
    } catch (error) {
      console.error(`codex-bridge: ignoring non-json app-server line: ${line}`);
      return;
    }

    // A message carrying `method` is always a request or notification FROM
    // the app-server -- check this BEFORE looking at `pending`. Client and
    // server number their own outbound requests independently on this
    // bidirectional connection, so a server-initiated request's `id` can
    // collide with the id of one of OUR still-outstanding requests (e.g. our
    // pending "turn/start" and an incoming approval request both landing on
    // id 4). Checking `pending` first would then wrongly resolve our own
    // request with the approval's params and swallow the approval -- the
    // exact #299 deadlock this fix exists to close. `method` presence is
    // what a JSON-RPC response never has, so it is the correct discriminator.
    if (message.method) {
      // Fires for every thread-scoped notification/request, including the
      // many the bridge has no specific handler for (reasoning deltas, tool
      // -call/command-output progress, etc.) -- unlike the handlers Map
      // below, which silently drops anything it has no registered method
      // for. This is the ONLY generic signal that a turn is still doing
      // something; without it, a turn that spends most of its time in
      // exactly those unhandled notification types looks idle to the turn
      // watchdog even while it is actively working. See onThreadActivity().
      if (this.onThreadActivity && message.params && message.params.threadId) {
        this.onThreadActivity(message.params.threadId);
      }
      if (Object.prototype.hasOwnProperty.call(message, "id")) {
        this.dispatchRequest(message.id, message.method, message.params || {});
      } else if (this.handlers.has(message.method)) {
        this.dispatch(message.method, message.params || {});
      }
      return;
    }

    if (Object.prototype.hasOwnProperty.call(message, "id")) {
      const pending = this.pending.get(message.id);
      if (!pending) return;
      this.pending.delete(message.id);
      if (message.error) {
        const rpcError = new Error(message.error.message || JSON.stringify(message.error));
        // Carry the JSON-RPC error code through, not just its text. ensureThread
        // decides on the message ("already has an active writer"), so the code is
        // not what gates that today; it is kept for diagnostics and any future
        // caller that wants the numeric reason without parsing the text (#906).
        if (typeof message.error.code === "number") rpcError.code = message.error.code;
        pending.reject(rpcError);
      } else {
        pending.resolve(message.result);
      }
    }
  }

  dispatchRequest(id, method, params) {
    const handler = this.requestHandlers.get(method);
    if (!handler) {
      console.error(`codex-bridge: no handler for app-server request '${method}'; replying with method-not-found`);
      this.respondError(id, -32601, `Method not found: ${method}`);
      return;
    }
    Promise.resolve()
      .then(() => handler(params))
      .then((result) => this.respond(id, result === undefined ? null : result))
      .catch((error) => {
        console.error(`codex-bridge: ${method} request handler failed: ${error.message}`);
        this.respondError(id, -32000, error.message || String(error));
      });
  }

  respond(id, result) {
    this.child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, result })}\n`);
  }

  respondError(id, code, message) {
    this.child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, error: { code, message } })}\n`);
  }

  request(method, params) {
    const id = this.nextId++;
    const payload = { jsonrpc: "2.0", id, method, params };
    return new Promise((resolve, reject) => {
      let timer = null;
      const clear = () => {
        if (timer) {
          clearTimeout(timer);
          timer = null;
        }
      };
      const pending = {
        resolve: (value) => {
          clear();
          resolve(value);
        },
        reject: (error) => {
          clear();
          reject(error);
        },
      };
      if (this.requestTimeoutMs > 0) {
        timer = setTimeout(() => {
          if (!this.pending.delete(id)) return;
          reject(new Error(`app-server request '${method}' timed out after ${this.requestTimeoutMs}ms`));
        }, this.requestTimeoutMs);
        if (timer.unref) timer.unref();
      }
      this.pending.set(id, pending);
      this.child.stdin.write(`${JSON.stringify(payload)}\n`, (error) => {
        if (error) {
          this.pending.delete(id);
          pending.reject(error);
        }
      });
    });
  }

  notify(method, params = {}) {
    this.child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", method, params })}\n`);
  }

  dispatch(method, params) {
    try {
      Promise.resolve(this.handlers.get(method)(params)).catch((error) => {
        console.error(`codex-bridge: ${method} handler failed: ${error.message}`);
      });
    } catch (error) {
      console.error(`codex-bridge: ${method} handler failed: ${error.message}`);
    }
  }

  stop() {
    if (this.child && !this.child.killed) {
      this.child.kill("SIGTERM");
    }
  }
}

// WebSocket app-server client. The handshake and framing are transport-agnostic;
// only the connection target differs: a unix socket path ({ path }) for
// `--app-server unix://…`, or a TCP host/port ({ host, port }) for
// `--app-server ws://host:port` (codex 0.141+ accepts only ws:// for `--remote`,
// see #170).
class WebSocketAppServerClient {
  constructor(connectOptions, label, opts = {}) {
    this.connectOptions = connectOptions;
    this.label = label || "app-server";
    this.connectTimeoutMs = opts.connectTimeoutMs || 0;
    this.requestTimeoutMs = opts.requestTimeoutMs || 0;
    this.nextId = 1;
    this.pending = new Map();
    this.handlers = new Map();
    this.requestHandlers = new Map();
    // Set by CodexBridge to learn about ANY thread-scoped activity, even for
    // methods with no registered handler below. See the identical property
    // and its call site in AppServerClient.handleLine().
    this.onThreadActivity = null;
    this.socket = null;
    this.buffer = Buffer.alloc(0);
    this.connected = false;
    this.handshakeComplete = false;
    this.handshakeBuffer = Buffer.alloc(0);
    this.startPromise = null;
    // Set when WE close the socket (shutdown); distinguishes an intentional stop
    // from the app-server going away under us.
    this.intentionalStop = false;
  }

  start() {
    this.startPromise = new Promise((resolve, reject) => {
      let settled = false;
      let timer = null;
      const finish = (error) => {
        if (settled) return;
        settled = true;
        if (timer) {
          clearTimeout(timer);
          timer = null;
        }
        if (error) {
          reject(error);
        } else {
          resolve();
        }
      };
      const key = crypto.randomBytes(16).toString("base64");
      this.expectedAccept = crypto
        .createHash("sha1")
        .update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)
        .digest("base64");

      if (this.connectTimeoutMs > 0) {
        timer = setTimeout(() => {
          const error = new Error(
            `app-server websocket handshake timed out after ${this.connectTimeoutMs}ms (${this.label})`,
          );
          this.rejectAll(error);
          finish(error);
          this.stop();
        }, this.connectTimeoutMs);
        if (timer.unref) timer.unref();
      }

      this.socket = net.createConnection(this.connectOptions);
      this.socket.on("connect", () => {
        this.socket.write(
          [
            "GET / HTTP/1.1",
            "Host: localhost",
            "Upgrade: websocket",
            "Connection: Upgrade",
            `Sec-WebSocket-Key: ${key}`,
            "Sec-WebSocket-Version: 13",
            "",
            "",
          ].join("\r\n"),
        );
      });
      this.socket.on("data", (chunk) => this.handleData(chunk, () => finish(), finish));
      this.socket.on("error", (error) => {
        this.rejectAll(error);
        finish(error);
      });
      this.socket.on("close", () => {
        const error = new Error(`app-server connection closed (${this.label})`);
        this.rejectAll(error);
        if (!this.handshakeComplete) {
          finish(error);
          return;
        }
        // The app-server went away after we were connected (e.g. it was killed
        // and recreated on a codex upgrade). A bridge that lingers here keeps a
        // live pidfile, so the launcher reuses this now-dead bridge and never
        // starts a fresh one against the new app-server — delivery silently
        // stops. Exit instead; the launcher then relaunches a fresh bridge bound
        // to the current app-server. Skipped when WE closed the socket.
        if (!this.intentionalStop) {
          console.error(`codex-bridge: ${error.message}; exiting so a fresh bridge can attach`);
          process.exit(1);
        }
      });
    });
  }

  async ready() {
    if (this.startPromise) await this.startPromise;
  }

  on(method, handler) {
    this.handlers.set(method, handler);
  }

  // Register a handler for a REQUEST the app-server sends us (a message with
  // both `method` and `id`, expecting a reply) -- as opposed to `on()`, which
  // only ever sees notifications (no `id`). Approval/elicitation prompts are
  // requests: see dispatchRequest() and #299.
  onRequest(method, handler) {
    this.requestHandlers.set(method, handler);
  }

  handleData(chunk, resolveStart, rejectStart) {
    if (!this.handshakeComplete) {
      this.handshakeBuffer = Buffer.concat([this.handshakeBuffer, chunk]);
      const headerEnd = this.handshakeBuffer.indexOf("\r\n\r\n");
      if (headerEnd === -1) return;
      const header = this.handshakeBuffer.slice(0, headerEnd).toString("utf8");
      const rest = this.handshakeBuffer.slice(headerEnd + 4);
      this.handshakeBuffer = Buffer.alloc(0);
      try {
        this.validateHandshake(header);
      } catch (error) {
        rejectStart(error);
        this.stop();
        return;
      }
      this.handshakeComplete = true;
      this.connected = true;
      resolveStart();
      if (rest.length > 0) this.handleWebSocketBytes(rest);
      return;
    }
    this.handleWebSocketBytes(chunk);
  }

  validateHandshake(header) {
    const lines = header.split(/\r\n/);
    if (!/^HTTP\/1\.1 101\b/.test(lines[0] || "")) {
      throw new Error(`app-server websocket upgrade failed: ${lines[0] || "no status"}`);
    }
    const headers = new Map();
    for (const line of lines.slice(1)) {
      const index = line.indexOf(":");
      if (index === -1) continue;
      headers.set(line.slice(0, index).toLowerCase(), line.slice(index + 1).trim());
    }
    if (headers.get("sec-websocket-accept") !== this.expectedAccept) {
      throw new Error("app-server websocket upgrade returned an invalid accept key");
    }
  }

  handleWebSocketBytes(chunk) {
    this.buffer = Buffer.concat([this.buffer, chunk]);
    while (this.buffer.length >= 2) {
      const first = this.buffer[0];
      const second = this.buffer[1];
      const opcode = first & 0x0f;
      const masked = (second & 0x80) !== 0;
      let length = second & 0x7f;
      let offset = 2;
      if (length === 126) {
        if (this.buffer.length < offset + 2) return;
        length = this.buffer.readUInt16BE(offset);
        offset += 2;
      } else if (length === 127) {
        if (this.buffer.length < offset + 8) return;
        const high = this.buffer.readUInt32BE(offset);
        const low = this.buffer.readUInt32BE(offset + 4);
        if (high !== 0) {
          this.stop();
          this.rejectAll(new Error("app-server websocket frame is too large"));
          return;
        }
        length = low;
        offset += 8;
      }
      const maskOffset = offset;
      if (masked) offset += 4;
      if (this.buffer.length < offset + length) return;

      let payload = this.buffer.slice(offset, offset + length);
      if (masked) {
        const mask = this.buffer.slice(maskOffset, maskOffset + 4);
        payload = Buffer.from(payload.map((byte, index) => byte ^ mask[index % 4]));
      }
      this.buffer = this.buffer.slice(offset + length);

      if (opcode === 0x1) {
        this.handleLine(payload.toString("utf8"));
      } else if (opcode === 0x8) {
        this.stop();
        return;
      } else if (opcode === 0x9) {
        this.sendFrame(0x0a, payload);
      }
    }
  }

  handleLine(line) {
    if (!line.trim()) return;
    let message;
    try {
      message = JSON.parse(line);
    } catch (_) {
      console.error(`codex-bridge: ignoring non-json app-server message: ${line}`);
      return;
    }
    // A message carrying `method` is always a request or notification FROM
    // the app-server -- check this BEFORE looking at `pending`. Client and
    // server number their own outbound requests independently on this
    // bidirectional connection, so a server-initiated request's `id` can
    // collide with the id of one of OUR still-outstanding requests. Checking
    // `pending` first would then wrongly resolve our own request with the
    // approval's params and swallow the approval -- the exact #299 deadlock
    // this fix exists to close. `method` presence is what a JSON-RPC response
    // never has, so it is the correct discriminator.
    if (message.method) {
      // Fires for every thread-scoped notification/request, including the
      // many the bridge has no specific handler for (reasoning deltas, tool
      // -call/command-output progress, etc.) -- unlike the handlers Map
      // below, which silently drops anything it has no registered method
      // for. This is the ONLY generic signal that a turn is still doing
      // something; without it, a turn that spends most of its time in
      // exactly those unhandled notification types looks idle to the turn
      // watchdog even while it is actively working. See onThreadActivity().
      if (this.onThreadActivity && message.params && message.params.threadId) {
        this.onThreadActivity(message.params.threadId);
      }
      if (Object.prototype.hasOwnProperty.call(message, "id")) {
        this.dispatchRequest(message.id, message.method, message.params || {});
      } else if (this.handlers.has(message.method)) {
        this.dispatch(message.method, message.params || {});
      }
      return;
    }

    if (Object.prototype.hasOwnProperty.call(message, "id")) {
      const pending = this.pending.get(message.id);
      if (!pending) return;
      this.pending.delete(message.id);
      if (message.error) {
        const rpcError = new Error(message.error.message || JSON.stringify(message.error));
        // Carry the JSON-RPC error code through, not just its text. ensureThread
        // decides on the message ("already has an active writer"), so the code is
        // not what gates that today; it is kept for diagnostics and any future
        // caller that wants the numeric reason without parsing the text (#906).
        if (typeof message.error.code === "number") rpcError.code = message.error.code;
        pending.reject(rpcError);
      } else {
        pending.resolve(message.result);
      }
    }
  }

  dispatchRequest(id, method, params) {
    const handler = this.requestHandlers.get(method);
    if (!handler) {
      console.error(`codex-bridge: no handler for app-server request '${method}'; replying with method-not-found`);
      this.respondError(id, -32601, `Method not found: ${method}`);
      return;
    }
    Promise.resolve()
      .then(() => handler(params))
      .then((result) => this.respond(id, result === undefined ? null : result))
      .catch((error) => {
        console.error(`codex-bridge: ${method} request handler failed: ${error.message}`);
        this.respondError(id, -32000, error.message || String(error));
      });
  }

  respond(id, result) {
    this.sendJson({ jsonrpc: "2.0", id, result });
  }

  respondError(id, code, message) {
    this.sendJson({ jsonrpc: "2.0", id, error: { code, message } });
  }

  request(method, params) {
    const id = this.nextId++;
    const payload = { jsonrpc: "2.0", id, method, params };
    return new Promise((resolve, reject) => {
      let timer = null;
      const clear = () => {
        if (timer) {
          clearTimeout(timer);
          timer = null;
        }
      };
      const pending = {
        resolve: (value) => {
          clear();
          resolve(value);
        },
        reject: (error) => {
          clear();
          reject(error);
        },
      };
      if (this.requestTimeoutMs > 0) {
        timer = setTimeout(() => {
          if (!this.pending.delete(id)) return;
          reject(new Error(`app-server request '${method}' timed out after ${this.requestTimeoutMs}ms`));
        }, this.requestTimeoutMs);
        if (timer.unref) timer.unref();
      }
      this.pending.set(id, pending);
      this.sendJson(payload, (error) => {
        if (error) {
          this.pending.delete(id);
          pending.reject(error);
        }
      });
    });
  }

  notify(method, params = {}) {
    this.sendJson({ jsonrpc: "2.0", method, params });
  }

  dispatch(method, params) {
    try {
      Promise.resolve(this.handlers.get(method)(params)).catch((error) => {
        console.error(`codex-bridge: ${method} handler failed: ${error.message}`);
      });
    } catch (error) {
      console.error(`codex-bridge: ${method} handler failed: ${error.message}`);
    }
  }

  sendJson(value, callback = () => {}) {
    if (!this.connected) {
      callback(new Error("app-server websocket is not connected"));
      return;
    }
    this.sendFrame(0x1, Buffer.from(JSON.stringify(value), "utf8"), callback);
  }

  sendFrame(opcode, payload, callback = () => {}) {
    const length = payload.length;
    let headerLength = 2;
    if (length >= 126 && length <= 0xffff) headerLength += 2;
    if (length > 0xffff) headerLength += 8;
    const mask = crypto.randomBytes(4);
    const frame = Buffer.alloc(headerLength + 4 + length);
    frame[0] = 0x80 | opcode;
    if (length < 126) {
      frame[1] = 0x80 | length;
    } else if (length <= 0xffff) {
      frame[1] = 0x80 | 126;
      frame.writeUInt16BE(length, 2);
    } else {
      frame[1] = 0x80 | 127;
      frame.writeUInt32BE(0, 2);
      frame.writeUInt32BE(length, 6);
    }
    mask.copy(frame, headerLength);
    for (let i = 0; i < length; i += 1) {
      frame[headerLength + 4 + i] = payload[i] ^ mask[i % 4];
    }
    this.socket.write(frame, callback);
  }

  rejectAll(error) {
    for (const { reject } of this.pending.values()) {
      reject(error);
    }
    this.pending.clear();
  }

  stop() {
    this.intentionalStop = true;
    this.connected = false;
    if (this.socket && !this.socket.destroyed) {
      this.socket.destroy();
    }
  }
}

class CodexBridge {
  constructor(opts, identities) {
    this.opts = opts;
    this.identities = identities;
    this.identity = identities[0];
    this.client = createAppServerClient(opts);
    this.threadId = opts.threadId || null;
    this.threadIdle = true;
    this.turnActive = false;
    this.turnTimer = null;
    this.authoritativeIdle = true;
    this.pendingWake = false;
    this.startInFlight = false;
    this.inFlightTurnId = null;
    this.inFlightTurnEnded = false;
    this.watchHandle = null;
    this.wakeCount = 0;
    this.lastWakeMaxId = "";
    this.staleWakeCount = 0;
    this.watchFailureBackoff = new WatchFailureBackoff({
      log: (message) => console.error(message),
    });
    this.watchTimeoutKillCount = 0;
    this.watchRearmTimer = null;
    this.lastArmAt = 0;
    this.inlineInboxText = "";
    // inline-inbox consumption tracking. turn/start's RESPONSE carries no turn id
    // in this protocol (result: {}), so each started turn gets a local, monotonic
    // "epoch" and the server's turn id is bound to that epoch lazily — from
    // turn/started, or from the first id-carrying terminal event that arrives
    // while its turn is still the active one (see resolveTurnEpoch). A terminal
    // event whose id maps to no epoch settles NOTHING (logged instead), so a
    // late turn/failed can never consume a newer turn's snapshot.
    this.turnEpoch = 0;             // last locally started turn
    this.activeTurnEpoch = 0;       // epoch of the most recently started turn
    // epoch -> { bySender: Map(sender -> [message ids]), pairs: [{team,name}] }.
    // `pairs` is only the identities whose consumption for that epoch actually
    // verified (mark-read + unread-count both passed, see readInboxForPrompt) —
    // settleInflightEpoch must tell ONLY those to drop their durable record; an
    // identity whose verification failed keeps its record, exactly as if the
    // turn had never run for it.
    this.turnSnapshots = new Map();
    this.turnIdToEpoch = new Map(); // server turn id -> epoch
    this.pendingConsumption = null; // staged by readInboxForPrompt, claimed by tryStartTurn
    this.stopping = false;
    const key = identities.length === 1
      ? `${identities[0].team}.${identities[0].name}`
      : crypto.createHash("sha1").update(identities.map((p) => `${p.team}\t${p.name}`).join("\n")).digest("hex");
    this.pidfile = path.join(RUN_DIR, `codex-bridge.${key}.pid`);
    this.metafile = path.join(RUN_DIR, `codex-bridge.${key}.meta`);
    this.drainFence = path.join(RUN_DIR, `drain.${encodeRunKey(this.identity.team)}.fence`);
    this.drainMarker = path.join(
      RUN_DIR,
      `draining.${encodeRunKey(this.identity.team)}__${encodeRunKey(this.identity.name)}.${process.pid}`,
    );
    this.drainLeaseStaleSeconds = drainLeaseStaleSeconds();
    // Failure notices whose send failed, persisted so they survive a restart and
    // are retried before each new turn (cursor-bridge's outbound-first rule).
    // Keep the spool keyed by the worker name even though bridge PID state is
    // role-scoped: it has one consumer and must never be shared across workers.
    this.outboundFile = path.join(
      RUN_DIR,
      `codex-bridge.${this.identity.team}.${this.identity.name}.outbound.json`,
    );
    // A per-PID identity lease the launcher reaper reads to tell an orphan of THIS
    // (project, role) from any other bridge, without reconstructing argv from ps
    // (#943). Keyed by pid so duplicates are each enumerable; content is hashes,
    // so no raw project/role value with a separator can be misread.
    this.leasefile = path.join(RUN_DIR, `codex-bridge-lease.${process.pid}`);
    this.leaseStart = "";
    this.leaseStartSrc = "";
  }

  inflightCli(...args) {
    return spawnSync(BASH_BIN, [path.join(SCRIPTS_DIR, "inflight.sh"), ...args], {
      encoding: "utf8",
      env: this.inflightEnv || process.env,
    });
  }

  pidStartToken() {
    if (this._pidStartToken) return this._pidStartToken;
    const result = this.inflightCli("start-token", String(process.pid));
    const token = String(result.stdout || "").trim();
    if (!result.error && result.status === 0 && token) this._pidStartToken = token;
    return this._pidStartToken;
  }

  publishInflight(pair, epoch, bySender) {
    const token = this.pidStartToken();
    if (!token || !bySender.size) return false;
    fs.mkdirSync(RUN_DIR, { recursive: true });
    const tmp = path.join(
      RUN_DIR,
      `.inflight-consumers.${process.pid}.${epoch}.${crypto.randomBytes(4).toString("hex")}`,
    );
    const lines = [];
    for (const [sender, ids] of bySender) {
      lines.push(`${sender}\t${ids.join(",")}`);
    }
    try {
      fs.writeFileSync(tmp, `${lines.join("\n")}\n`);
      const result = this.inflightCli(
        "write",
        pair.team,
        pair.name,
        "codex",
        String(epoch),
        String(process.pid),
        token,
        tmp,
      );
      if (result.error || result.status !== 0) {
        console.error(
          `codex-bridge: in-flight publish failed for ${pair.team}/${pair.name}: ${(result.stderr || "").trim()}`,
        );
        return false;
      }
      return true;
    } catch (error) {
      console.error(`codex-bridge: in-flight publish failed for ${pair.team}/${pair.name}: ${error.message}`);
      return false;
    } finally {
      try { fs.unlinkSync(tmp); } catch (_) { /* ignore */ }
    }
  }

  // Only `pairs` — the identities whose consumption for this epoch actually
  // verified — are settled; an identity whose mark-read/unread-count check
  // failed for this epoch is not in `pairs` and keeps its durable record.
  settleInflightEpoch(epoch, pairs) {
    if (!epoch || !pairs || !pairs.length) return;
    const token = this.pidStartToken();
    if (!token) return;
    for (const pair of pairs) {
      this.inflightCli("settle", pair.team, pair.name, String(epoch), token);
    }
  }

  // Failure compensation: send.sh --force plus the spawn-free inflight outbox.
  // The durable record is deleted only after every notice is sent or queued.
  // Do not call settleInflightEpoch on this path.
  compensateInflightEpoch(epoch, prefix, notice) {
    if (!epoch) return;
    const token = this.pidStartToken();
    if (!token) return;
    this.inflightEnv = {
      ...process.env,
      AGMSG_INFLIGHT_PREFIX: prefix || "turn interrupted",
      AGMSG_INFLIGHT_NOTICE: notice || "the worker ended before the turn settled",
    };
    try {
      for (const pair of this.identities) {
        const result = this.inflightCli("compensate", pair.team, pair.name, String(epoch), token);
        const err = String((result && result.stderr) || "").trim();
        if (err) console.error(err);
      }
    } finally {
      this.inflightEnv = null;
    }
  }

  flushInflightOutbox() {
    for (const pair of this.identities) {
      const result = this.inflightCli("flush-outbox", pair.team, pair.name);
      const err = String((result && result.stderr) || "").trim();
      if (err) console.error(err);
      else if (result && result.status) {
        console.error(`codex-bridge: inflight outbox flush ${pair.team}/${pair.name} status=${result.status}`);
      }
    }
  }


  async run() {
    fs.mkdirSync(RUN_DIR, { recursive: true });
    this.ensureSingleInstance();
    this.installSignals();
    // Publish drain_capable only after SIGUSR2 is safe to receive. Otherwise a
    // teardown worker can observe capability and hit the signal's default action
    // during this startup window.
    this.writeMeta();
    // Deliver failure notices a previous bridge run spooled (send.sh was failing
    // when it stopped) before doing anything else. The inflight outbox is the
    // durable path; the JSON spool is only leftover pre-T1 state.
    this.flushOutbound();
    this.flushInflightOutbox();
    // Any thread-scoped app-server activity for OUR active turn re-arms the
    // idle watchdog -- reasoning, tool-call/command progress, agent-message
    // deltas, all of it, not just one specific notification type. See
    // startTurnWatchdog()'s comment for why a fixed-from-start ceiling was
    // wrong here.
    this.client.onThreadActivity = (threadId) => {
      if (threadId !== this.threadId) return;
      if (this.turnActive) this.startTurnWatchdog();
      else if (this.busyHeldTimer) this.holdBusy();
    };
    this.client.on("process/exited", this.clientHandler("process/exited", (params) => this.onProcessExited(params)));
    this.client.on("error", this.clientHandler("error", (params) => this.onServerError(params)));
    this.client.on("item/completed", this.clientHandler("item/completed", (params) => this.onItemCompleted(params)));
    this.client.on("item/agentMessage/delta", this.clientHandler("item/agentMessage/delta", (params) => this.onAgentMessageDelta(params)));
    this.client.on("thread/status/changed", this.clientHandler("thread/status/changed", (params) => this.onThreadStatus(params)));
    this.client.on("turn/started", this.clientHandler("turn/started", (params) => {
      // The app-server holds threads beyond ours; another thread's turn must
      // not flip our state (and, below, must not be mistaken for the turn we
      // are starting).
      if (params && params.threadId && params.threadId !== this.threadId) return;
      // The app-server may notify the turn tryStartTurn() is starting BEFORE
      // it ACKs the turn/start request. Capture its IDENTITY: only an end
      // signal carrying this same turn id may be attributed to the new turn
      // while the request is in flight (see onTurnCompleted).
      if (this.startInFlight) {
        this.inFlightTurnId = (params && params.turn && params.turn.id) || null;
      }
      this.markBusy(true);
      this.turnActive = true;
      this.threadIdle = false;
      this.authoritativeIdle = false;
      this.drainHeldAssumedEnd = false;
      this.clearBusyHold();
      this.bindTurnId(params && params.turn && params.turn.id);
      // This turn was not started by tryStartTurn() -- e.g. a TUI-driven turn
      // on a thread the bridge shares -- so nothing else will arm a watchdog
      // for it. Without one, a turn that never reports completion (the app
      // -server does not reliably send turn/completed, see #41) leaves
      // turnActive stuck true and every later wake deferred forever. See #299.
      this.startTurnWatchdog();
    }));
    this.client.on("turn/completed", this.clientHandler("turn/completed", (params) => this.onTurnCompleted(params)));
    this.client.on("turn/failed", this.clientHandler("turn/failed", (params) => this.onTurnFailed(params)));

    // A headless bridge must never leave a prompt only a human can answer
    // unanswered -- an unanswered approval/elicitation request wedges the
    // thread in "waitingOnApproval" forever, with no watchdog able to save it
    // (see #299). Auto-decline everything: a denied command/patch/permission
    // still lets the turn finish normally instead of hanging.
    this.client.onRequest("item/commandExecution/requestApproval", () => this.denyApproval());
    this.client.onRequest("item/fileChange/requestApproval", () => this.denyApproval());
    this.client.onRequest("item/permissions/requestApproval", () => this.denyPermissions());
    this.client.onRequest("mcpServer/elicitation/request", () => this.denyElicitation());
    // Legacy (pre-v2) app-server protocol names, kept as a safety net.
    this.client.onRequest("execCommandApproval", () => this.denyLegacyApproval());
    this.client.onRequest("applyPatchApproval", () => this.denyLegacyApproval());

    this.client.start();
    await this.client.ready?.();
    await this.initialize();
    await this.ensureThread();
    if (await this.handleDrainCheckpoint()) return;
    await this.armWatch();
    // After armWatch, not before: the seat is a claim that this role is being
    // delivered to, and until the watch is armed that is not yet true.
    this.recordSeat();
  }

  // Write the seat from the thread the bridge actually armed on (#579). Seating
  // before this point can only ever be inference -- the app-server is the one
  // that knows which thread this session got, and it does not know it until the
  // resume above succeeded. So whatever seeded the seat earlier, the value it
  // guessed is replaced here by one the app-server confirmed.
  //
  // Best-effort by design: a failure to record costs the NEXT session a resume,
  // not this one, which is already armed and delivering. Never let it take the
  // bridge down.
  recordSeat() {
    if (!this.threadId || this.threadId === "loaded") return;
    for (const pair of this.identities) {
      try {
        spawnSync(BASH_BIN, [
          path.join(SCRIPT_DIR, "codex-record-session.sh"),
          pair.team, pair.name, toPosixPath(this.opts.project),
        ], { cwd: SKILL_DIR, encoding: "utf8", env: { ...process.env, CODEX_THREAD_ID: this.threadId } });
      } catch (error) {
        console.error(`codex-bridge: could not record seat for ${pair.team}/${pair.name}: ${error.message}`);
      }
    }
  }

  clientHandler(method, handler) {
    return (params) => {
      try {
        Promise.resolve(handler(params)).catch((error) => this.failClientHandler(method, error));
      } catch (error) {
        this.failClientHandler(method, error);
      }
    };
  }

  failClientHandler(method, error) {
    console.error(`codex-bridge: ${method} handler failed: ${error.message}`);
    this.shutdown().finally(() => process.exit(1));
  }

  writeMeta() {
    // Lease before pidfile: once a peer can see our pid in the pidfile, lease.<pid>
    // must already carry our start token, not a crashed predecessor's.
    this.writeLease();
    this.claimPidfile();
    fs.writeFileSync(
      this.metafile,
      [
        `pid=${process.pid}`,
        `project=${this.opts.project}`,
        `identities=${this.identities.map((p) => `${p.team}/${p.name}`).join(",")}`,
        `type=${this.opts.type}`,
        "drain_capable=1",
      ].join("\n") + "\n",
    );
    this.writeLease();
  }

  // The reaper's authority. It is published atomically (temp + rename) so a
  // reader never sees a half-written file, and BEFORE any thread/network work,
  // so a bridge is reapable the instant it exists. project and pairs are stored
  // as SHA-1 hashes -- the launcher hashes its own PROJECT and sorted pair set
  // the same way and compares hex, so no separator inside a project path or role
  // can make one identity read as another (the whole class of bugs argv parsing
  // hit). host and the process start time are what let the reaper reject a
  // recycled pid or another machine before it kills anything.
  // This process's start token, at the best precision the platform offers and by
  // the SAME method _reap_orphan_bridges (codex-bridge-launcher.sh) recomputes it
  // for a live pid, so the two agree:
  //   Linux -> /proc/<pid>/stat field 22 (starttime in clock ticks): lossless, so
  //            a recycled pid is always distinguishable from the one we leased.
  //   else  -> `ps -o lstart=` (second precision): a pid reused within the SAME
  //            second is the documented residual on such platforms; no external
  //            observer can do better there (etime/mtime are second-grained too),
  //            and the only victim would be a same-(project,pair) bridge in the
  //            sub-ms window before it overwrites this pid's lease, self-corrected
  //            by the launcher respawning it.
  //   win32 -> Process.StartTime.Ticks, read through PowerShell. Windows has no
  //            /proc, and MSYS's `ps` rejects -o outright, so both POSIX sources
  //            yield an empty token and no lease can be published at all.
  //            ONE source, not a preference list: WMIC is deprecated and already
  //            absent from some Windows 11 installs, and letting each side choose
  //            between WMIC and PowerShell independently would let this writer and
  //            _start_token (codex-bridge-launcher.sh) record differently-
  //            FORMATTED tokens for the same process. powershell.exe and pwsh
  //            return identical Ticks, so falling back between those two binaries
  //            is safe: the src label names the format, not the executable.
  startToken(pid = process.pid) {
    if (process.platform === "win32") {
      for (const bin of ["powershell.exe", "pwsh"]) {
        const r = spawnSync(
          bin,
          [
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            `(Get-Process -Id ${pid}).StartTime.Ticks`,
          ],
          { encoding: "utf8" },
        );
        const ticks = (r.status === 0 ? (r.stdout || "") : "").trim();
        if (/^\d+$/.test(ticks)) return { src: "pwsh", token: ticks };
      }
      return { src: "pwsh", token: "" };
    }
    try {
      const stat = fs.readFileSync(`/proc/${pid}/stat`, "utf8");
      const after = stat.slice(stat.lastIndexOf(")") + 1).trim().split(/\s+/);
      const ticks = after[19];
      if (/^\d+$/.test(ticks || "")) return { src: "proc", token: ticks };
    } catch (_) { /* no /proc (macOS/BSD) or unreadable */ }
    const ps = spawnSync("ps", ["-o", "lstart=", "-p", String(pid)], { encoding: "utf8" });
    const token = (ps.status === 0 ? (ps.stdout || "") : "").trim();
    return { src: "ps", token };
  }

  leaseHashes() {
    const projectHash = crypto.createHash("sha1").update(toPosixPath(this.opts.project)).digest("hex");
    // Canonicalize the pair SET before hashing: hash each "team\tname" pair, then
    // sort the hex hashes (pure ASCII, so a byte sort in the launcher and a JS
    // code-unit sort here agree even for non-ASCII names) and hash the joined
    // list. codex-bridge-launcher.sh computes BRIDGE_PAIRS_HASH identically.
    const pairsHash = crypto.createHash("sha1")
      .update(
        this.identities
          .map((pair) => crypto.createHash("sha1").update(`${pair.team}\t${pair.name}`).digest("hex"))
          .sort()
          .join("\n"),
      )
      .digest("hex");
    return { projectHash, pairsHash };
  }

  writeLease() {
    const { src, token } = this.startToken();
    // Fail CLOSED at the source. A bridge that cannot publish a well-formed,
    // enumerable lease must not go on to arm its network/thread -- that is exactly
    // the authority-less orphan #906 is about. Each failure below throws, and run()
    // publishes the lease before client.start(), so the throw aborts startup rather
    // than leaving a live-but-unreapable bridge.
    if (!token) throw new Error("cannot determine process start token for identity lease");
    const host = os.hostname();
    if (!host) throw new Error("cannot determine hostname for identity lease");
    const { projectHash, pairsHash } = this.leaseHashes();
    this.leaseStart = token;
    this.leaseStartSrc = src;
    const body = [
      "v=1",
      `project=${projectHash}`,
      `pairs=${pairsHash}`,
      `host=${host}`,
      `pid=${process.pid}`,
      `start=${token}`,
      `startsrc=${src}`,
    ].join("\n") + "\n";
    const tmp = `${this.leasefile}.tmp`;
    // writeFileSync / renameSync throw on failure -> fatal, by design (see above).
    // rename is atomic, so a reader never sees a half-written lease.
    fs.writeFileSync(tmp, body, { mode: 0o600 });
    fs.renameSync(tmp, this.leasefile);
  }

  // Remove only OUR lease: read it back and unlink only when both the pid and the
  // start token still name this process, so a lease a recycled pid's new owner
  // may have written to the same path is never deleted from under it.
  cleanupLease() {
    try {
      if (!fs.existsSync(this.leasefile)) return;
      const text = fs.readFileSync(this.leasefile, "utf8");
      const pid = (text.match(/^pid=(.*)$/mu) || [])[1];
      const start = (text.match(/^start=(.*)$/mu) || [])[1];
      if (pid === String(process.pid) && start === this.leaseStart) {
        fs.unlinkSync(this.leasefile);
      }
    } catch (_) { /* best effort */ }
  }

  installSignals() {
    const stop = (signal) => {
      console.error(`codex-bridge: received ${signal}; shutting down`);
      this.shutdown().finally(() => process.exit(0));
    };
    process.on("SIGINT", stop);
    process.on("SIGTERM", stop);
    try {
      process.on("SIGUSR2", () => {
        // SIGUSR2 is only a nudge. Git Bash/Windows may not deliver it; the same
        // fence is checked on the next watch/admission path, so correctness does
        // not depend on signal delivery.
        this.handleDrainCheckpoint().catch((error) =>
          console.error(`codex-bridge: drain signal handling failed: ${error.message}`),
        );
      });
    } catch (_) {
      // Unsupported signal name on this platform; watch checkpoints still drain.
    }
    process.on("exit", () => {
      this.client.stop();
      this.cleanupMeta();
      this.cleanupLease();
    });
  }

  async initialize() {
    await this.client.request("initialize", {
      clientInfo: {
        name: process.env.AGMSG_CODEX_CLIENT_NAME || "agmsg-codex-bridge",
        title: "agmsg Codex bridge",
        version: readVersion(),
      },
      capabilities: {
        experimentalApi: true,
        requestAttestation: false,
        optOutNotificationMethods: [],
      },
    });
    this.client.notify("initialized");
  }

  async resolveLoadedThread() {
    // codex 0.141+ does not export CODEX_THREAD_ID to hooks and writes no rollout
    // for --remote sessions, so the thread id cannot be resolved out-of-band.
    // Ask the app-server which thread the live TUI has loaded instead. See #170.
    const deadline = Date.now() + (this.opts.loadedTimeout || 30000);
    for (;;) {
      const response = await this.client.request("thread/loaded/list", {});
      const ids = response && Array.isArray(response.data) ? response.data : [];
      if (ids.length > 0) {
        if (ids.length > 1) {
          console.error(
            `codex-bridge: ${ids.length} threads loaded; attaching to the first (${ids[0]})`,
          );
        }
        return ids[0];
      }
      if (Date.now() >= deadline) {
        die("no loaded codex thread found via thread/loaded/list");
      }
      await new Promise((resolve) => setTimeout(resolve, 1000));
    }
  }

  async ensureThread() {
    if (this.threadId === "loaded") {
      this.threadId = await this.resolveLoadedThread();
      console.error(`codex-bridge: discovered loaded thread ${this.threadId}`);
    }
    if (this.threadId) {
      let response;
      try {
        response = await this.client.request("thread/resume", {
          threadId: this.threadId,
          cwd: this.opts.project,
          runtimeWorkspaceRoots: this.opts.workspaceRoots,
          excludeTurns: true,
        });
      } catch (err) {
        // Codex 0.142+'s --remote sessions may not create a rollout, which
        // makes the thread/resume request itself fail outright. turn/start
        // only needs threadId, so keep the bridge alive by falling back to
        // the idle state instead of dying. This catch covers only the
        // request -- the "did not return the requested thread id" check
        // below is a distinct failure (a resume that succeeded but returned
        // the wrong thread) and should still die() as before, not be
        // silently swallowed by this fallback.
        // Two failures reach this catch and they need opposite handling. The
        // benign one below -- a Codex 0.142+ --remote session that never created
        // a rollout -- is what it was written for: turn/start needs only the
        // threadId, so the bridge stays alive idle.
        //
        // "already has an active writer" is the other, and it is deterministic:
        // another writer -- a co-resident Codex Desktop, or a second bridge --
        // owns this thread, and resume cannot succeed while that holds. A bridge
        // that proceeds anyway still arms watchers and holds ~10 threads, so
        // duplicates accumulate until a per-user pid limit is saturated (#906).
        // Match the message, not the JSON-RPC code alone (-32600 is the generic
        // "invalid request", carried here now for diagnostics): the message is
        // the condition, and a rewording that kept the code would not be this.
        // Exit non-zero so a bridge that cannot own its thread does not linger.
        if (/already has an active writer/iu.test(err && err.message ? err.message : "")) {
          die(`thread/resume failed: ${err.message}`);
        }
        console.error(`codex-bridge: thread/resume failed (${err.message}); proceeding without resume`);
        this.threadIdle = true;
        this.turnActive = false;
        this.authoritativeIdle = true;
        return;
      }
      if (!response.thread || response.thread.id !== this.threadId) {
        die("thread/resume did not return the requested thread id");
      }
      const type = response.thread.status && response.thread.status.type;
      this.threadIdle = type !== "active";
      this.turnActive = type === "active";
      this.authoritativeIdle = type !== "active";
      // The thread can already be active on resume (e.g. a stuck approval
      // predating this bridge, or a co-resident TUI turn) with no bridge-owned
      // turn/start to hang a watchdog off of. Arm one here too so a pending
      // wake never waits on it forever. See #299.
      if (this.turnActive) this.startTurnWatchdog();
      console.error(`codex-bridge: resumed thread ${this.threadId}`);
      return;
    }
    const response = await this.client.request("thread/start", {
      cwd: this.opts.project,
      runtimeWorkspaceRoots: this.opts.workspaceRoots,
      ephemeral: false,
    });
    this.threadId = response.thread && response.thread.id;
    if (!this.threadId) die("thread/start did not return a thread id");
    console.error(`codex-bridge: started thread ${this.threadId}`);
  }

  async armWatch() {
    this.clearWatchRearmTimer();
    if (this.stopping || this.watchHandle) return;
    // The rate ceiling, on the one path every re-arm goes through. If the last
    // arm was too recent, defer this one to fill the interval rather than spawn
    // now; the watchHandle guard above and clearWatchRearmTimer keep a single
    // pending arm. Nothing is dropped -- a deferred arm still runs.
    const wait = MIN_ARM_INTERVAL_MS - (Date.now() - this.lastArmAt);
    if (wait > 0) {
      this.watchRearmTimer = setTimeout(() => {
        this.watchRearmTimer = null;
        this.armWatch().catch((error) => this.failClientHandler("process/exited", error));
      }, wait);
      return;
    }
    this.lastArmAt = Date.now();
    // Checked before every arm, so a failing watch cannot skip it.
    if (!this.turnActive && this.lifecycleCheck("exit") === 0) {
      await this.shutdown();
      process.exit(0);
    }
    const handle = `agmsg-watch-${Date.now()}-${Math.random().toString(36).slice(2)}`;
    this.watchHandle = handle;
    const command = [
      BASH_BIN,
      path.join(SCRIPT_DIR, "watch-once.sh"),
      // watch-once.sh resolves the subscription set through the same exact
      // project-key lookup as identities.sh, so it needs the POSIX form of the
      // project path. The spawn cwd below stays native for the app-server.
      toPosixPath(this.opts.project),
      this.opts.type,
      "--timeout",
      String(this.opts.timeout),
      "--interval",
      String(this.opts.interval),
    ];
    if (this.opts.ownerId) command.push("--owner", this.opts.ownerId);
    for (const pair of this.identities) command.push("--pair", `${pair.team}\t${pair.name}`);
    try {
      await this.client.request("process/spawn", {
        command,
        processHandle: handle,
        cwd: this.opts.project,
        outputBytesCap: 8192,
        timeoutMs: (this.opts.timeout + this.opts.interval + 10) * 1000,
      });
    } catch (error) {
      if (this.watchHandle === handle) this.watchHandle = null;
      throw error;
    }
    console.error(`codex-bridge: armed ${this.identity.team}/${this.identity.name}`);
  }

  async onProcessExited(params) {
    if (params.processHandle !== this.watchHandle) return;
    this.watchHandle = null;

    // A missing SIGUSR2 (notably under Git Bash/Windows) merely delays fence
    // observation until this deterministic watch completion checkpoint.
    if (await this.handleDrainCheckpoint()) return;

    if (params.exitCode === 0) {
      // Decay, not reset. A wake is progress, but a wake arriving amid failures
      // does not prove the host recovered -- it proves one message moved. The
      // old reset-to-0 let a fail/fail/wake churn hold the counter below the
      // limit forever, so a bridge that never stopped delivering also never
      // stopped failing (#936 (b)). Forgiving ONE failure per delivery lets a
      // genuinely-recovered bridge (mostly wakes) fall to 0 while a churn still
      // climbs to the cap. A clean deadline (exit 2 below) is the stronger
      // signal -- a full timeout ran end to end -- and still resets outright.
      this.watchFailureCount = Math.max(0, this.watchFailureCount - 1);
      const maxId = parseMaxId(params.stdout);
      if (this.isStaleWake(maxId)) {
        await this.shutdown();
        process.exit(1);
      }
      this.pendingWake = true;
      this.wakeCount += 1;
      console.error(`codex-bridge: wakeup ${this.wakeCount} for ${this.identity.team}/${this.identity.name}`);
      await this.tryStartTurn();
      return;
    }

    if (params.exitCode === 2) {
      this.watchFailureBackoff.success();
      await this.armWatch();
      return;
    }

    if (params.exitCode === 124) {
      this.watchFailureBackoff.success();
      this.watchTimeoutKillCount += 1;
      console.error(
        `codex-bridge: watch-once failed with exit 124 (benign app-server timeout; count=${this.watchTimeoutKillCount}); re-arming in ${WATCH_TIMEOUT_REARM_DELAY_MS / 1000}s`,
      );
      // The app-server normally reports 124 only at the outer watch deadline.
      // Keep a floor here so an unexpectedly fast 124 cannot create a tight
      // process/spawn loop, without letting it accumulate a fatal episode.
      this.scheduleWatchRearm(WATCH_TIMEOUT_REARM_DELAY_MS);
      return;
    }

    const detail = [params.stderr, params.stdout].filter(Boolean).join("\n").trim();
    console.error(`codex-bridge: watch-once failed with exit ${params.exitCode}${detail ? `: ${detail}` : ""}`);
    const retry = this.watchFailureBackoff.failure();
    if (retry.stop) {
      console.error("codex-bridge: stopping after 10 minutes of continuous watch-once failure");
      await this.shutdown();
      process.exit(1);
    }
    this.scheduleWatchRearm(retry.delayMs);
  }

  // Owner gone, team idle or fence still valid: the decision and its bookkeeping
  // live in bash so both bridge types share them (ADR 0010).
  lifecycleCheck(mode) {
    const result = spawnSync(BASH_BIN, [
      path.join(SCRIPTS_DIR, "internal", "worker-should-exit.sh"),
      this.identity.team, this.identity.name, String(process.pid), mode,
    ], { stdio: ["ignore", "ignore", "inherit"], env: this.inflightEnv || process.env, timeout: 30000 });
    return result.status;
  }

  // Tells the other workers of the team that a turn is running here.
  markBusy(busy) {
    try {
      const marker = path.join(RUN_DIR, `busy.${this.identity.team}.${process.pid}`);
      if (busy) this.publishRunFile(marker, `${process.pid}\n`);
      // Activity first: a reader that no longer sees busy sees the time.
      this.publishRunFile(path.join(RUN_DIR, `activity.${this.identity.team}`), "");
      if (!busy) fs.rmSync(marker, { force: true });
    } catch (error) {
      console.error(`codex-bridge: cannot record activity: ${error.message}`);
    }
  }

  releaseBusy() {
    this.clearBusyHold();
    this.markBusy(false);
  }

  // Keeps the marker for an unconfirmed turn, but not forever: bounded by the
  // idle timeout since its last activity.
  holdBusy() {
    this.clearBusyHold();
    if (this.busyLimitMs === undefined) {
      const result = spawnSync(BASH_BIN, [path.join(SCRIPTS_DIR, "config.sh"), "get", "spawn.idle_timeout", "1800"],
        { encoding: "utf8", env: this.inflightEnv || process.env, timeout: 30000 });
      this.busyLimitMs = (Number(String(result.stdout || "").trim()) || 1800) * 1000;
    }
    this.busyHeldTimer = setTimeout(() => {
      this.busyHeldTimer = null;
      if (!this.turnActive && !this.startInFlight) this.releaseBusy();
    }, Math.min(this.busyLimitMs, 2 ** 31 - 1));
    if (this.busyHeldTimer.unref) this.busyHeldTimer.unref();
  }

  clearBusyHold() {
    if (!this.busyHeldTimer) return;
    clearTimeout(this.busyHeldTimer);
    this.busyHeldTimer = null;
  }

  // Never writes through a predictable name, which could be a symlink.
  publishRunFile(target, content) {
    const tmp = path.join(RUN_DIR, `.wl.${process.pid}.${Math.random().toString(36).slice(2)}`);
    fs.writeFileSync(tmp, content, { flag: "wx" });
    try { fs.renameSync(tmp, target); } catch (error) { fs.rmSync(tmp, { force: true }); throw error; }
  }

  scheduleWatchRearm(delayMs = 5000) {
    if (this.stopping || this.watchHandle || this.watchRearmTimer) return;
    this.watchRearmTimer = setTimeout(() => {
      this.watchRearmTimer = null;
      this.armWatch().catch((error) => this.failClientHandler("process/exited", error));
    }, WATCH_REARM_MS);
  }

  clearWatchRearmTimer() {
    if (!this.watchRearmTimer) return;
    clearTimeout(this.watchRearmTimer);
    this.watchRearmTimer = null;
  }

  onThreadStatus(params) {
    if (params.threadId !== this.threadId) return;
    const type = params.status && params.status.type;
    if (type === "active") {
      this.clearBusyHold();
      this.markBusy(true);
      this.turnActive = true;
      this.threadIdle = false;
      this.authoritativeIdle = false;
      this.drainHeldAssumedEnd = false;
      // See the identical comment on the "turn/started" handler in run() --
      // this transition can also happen without tryStartTurn() ever calling
      // startTurnWatchdog() itself. See #299.
      this.startTurnWatchdog();
      return;
    }
    if (type === "idle") {
      // While a turn/start request is in flight, that start owns the state;
      // a stale idle from the previous turn must not flip threadIdle under
      // it. onTurnEnded() below decides (and defers) via the same ownership.
      if (!this.startInFlight) this.threadIdle = true;
      // The real app-server signals idle but may never send turn/completed;
      // treat idle as the end of the turn so detection resumes. See #41.
      this.onTurnEnded({ authoritative: true }).catch((error) =>
        console.error(`codex-bridge: resume on idle failed: ${error.message}`),
      );
    }
  }

  // Bind a server turn id to the most recently started local epoch. First
  // binding wins: an epoch gets at most one id, an id maps to one epoch.
  bindTurnId(turnId) {
    if (!turnId || this.turnIdToEpoch.has(turnId)) return;
    if (this.activeTurnEpoch && !this.epochHasBoundId(this.activeTurnEpoch)) {
      this.turnIdToEpoch.set(turnId, this.activeTurnEpoch);
    }
  }

  epochHasBoundId(epoch) {
    for (const bound of this.turnIdToEpoch.values()) {
      if (bound === epoch) return true;
    }
    return false;
  }

  // Which local epoch does a terminal event refer to? An id is trusted ONLY if
  // turn/started bound it (bindTurnId); an id-carrying event whose id is not
  // bound resolves to 0 = unknown, and the CALLER MUST log and settle nothing.
  // Deliberately NO late-binding off terminal events: an orphan-drain removes a
  // turn's binding, so a late terminal event for that turn would otherwise
  // re-bind its id to the CURRENT turn (whose own turn/started may not have
  // arrived yet) and consume the wrong snapshot. The cost of this rule: a turn
  // whose turn/started never arrives is never settled by its completion and
  // falls to the orphan-drain (outcome-unknown notice) — safe-side by design.
  // Events with no id at all attribute to the most recently started turn (the
  // pre-id behavior; unavoidable ambiguity without ids).
  resolveTurnEpoch(params) {
    const turnId = (params && ((params.turn && params.turn.id) || params.turnId)) || "";
    if (turnId) {
      if (this.turnIdToEpoch.has(turnId)) return { epoch: this.turnIdToEpoch.get(turnId), turnId };
      return { epoch: 0, turnId };
    }
    return { epoch: this.activeTurnEpoch, turnId: "" };
  }

  // Drop an epoch's snapshot and any id binding that points at it.
  dropTurnEpoch(epoch) {
    this.turnSnapshots.delete(epoch);
    for (const [turnId, bound] of this.turnIdToEpoch) {
      if (bound === epoch) this.turnIdToEpoch.delete(turnId);
    }
  }

  // Settle: the turn handled its consumed messages successfully, so the
  // epoch's snapshot is dropped and its verified identities' durable records
  // are cleared. A missing epoch/snapshot (already settled, or orphan
  // -drained by a later tryStartTurn) settles nothing — see resolveTurnEpoch.
  settleTurnEpoch(epoch) {
    if (!epoch) return;
    const snapshot = this.turnSnapshots.get(epoch);
    if (!snapshot) return;
    this.dropTurnEpoch(epoch);
    this.relayUnrepliedTurn(snapshot);
    this.settleInflightEpoch(epoch, snapshot.pairs);
  }

  // A worker that finishes a turn without calling send.sh leaves its answer only
  // in this bridge's log, and the sender never gets an agmsgd notice. Check per
  // consumed sender whether the worker sent anything since the turn started, and
  // relay the turn's final agent message when it did not.
  relayUnrepliedTurn(snapshot) {
    if (!snapshot || !snapshot.sendersByPair) return;
    for (const pair of snapshot.pairs) {
      const senders = snapshot.sendersByPair.get(`${pair.team}\t${pair.name}`) || [];
      for (const sender of senders) {
        if (this.workerSentSince(pair, sender, snapshot.startedAt)) continue;
        const text = (snapshot.finalText || "").trim();
        const body = text
          ? `[bridge-relay] ${pair.name} finished the turn without sending a reply; its final message follows.\n\n${text}`
          : `[bridge-notice] ${pair.name} finished the turn without sending a reply and produced no final message. Resend to retry.`;
        console.error(`codex-bridge: ${pair.name} sent no reply to ${sender}; relaying ${text ? "its final message" : "a notice"}`);
        if (!this.sendAgmsg(sender, body, pair)) this.queueOutbound(sender, body, pair);
      }
    }
  }

  // history.sh prints "  <mark> [<ts>] <from> → <to>: <body>" headers; body
  // continuation lines are indented deeper, so the header pattern is unambiguous.
  // A history read that fails counts as "sent" so a broken read never double-sends.
  workerSentSince(pair, sender, startedAt) {
    const result = spawnSync(
      BASH_BIN,
      [path.join(SCRIPTS_DIR, "history.sh"), pair.team, pair.name, "200"],
      { cwd: this.opts.project, encoding: "utf8" },
    );
    if (result.error || result.status !== 0) return true;
    const header = /^ {2}\S \[([^\]]+)\] (\S+) \u2192 (\S+?):/;
    for (const line of String(result.stdout || "").split(/\r?\n/)) {
      const m = header.exec(line);
      if (m && m[2] === pair.name && m[3] === sender && m[1] >= startedAt) return true;
    }
    return false;
  }

  async onTurnCompleted(params = {}) {
    if (params.threadId && params.threadId !== this.threadId) return;
    if (params.turn && params.turn.error) {
      await this.onTurnFailed(params);
      return;
    }
    console.error(`codex-bridge: turn completed on thread ${this.threadId}`);
    // Settle BEFORE the #889 gate below: an id match is unambiguous even
    // while our own turn/start request is unanswered (a belated completion
    // for an OLDER, already-bound turn), so (c)/(e) act on it regardless of
    // startInFlight. Only the no-id case (d) needs that gate — with no id,
    // resolveTurnEpoch attributes to activeTurnEpoch, which may actually be
    // the turn we are STARTING and whose identity is unconfirmed until
    // turn/started (or the ACK) arrives.
    const { epoch, turnId } = this.resolveTurnEpoch(params);
    if (turnId) {
      if (epoch) {
        this.settleTurnEpoch(epoch);
      } else {
        console.error(`codex-bridge: turn/completed for unknown turn ${turnId}; no snapshot to settle`);
      }
    } else if (!this.startInFlight) {
      this.settleTurnEpoch(epoch);
    } else {
      console.error("codex-bridge: turn/completed with no turn id while a turn/start request is in flight; nothing to settle");
    }
    // Attribution while our turn/start request is unanswered. The previous
    // turn's tail and the NEW turn's own completion are both legal here, and
    // a phase flag cannot tell them apart (a stale tail can land AFTER the
    // new turn was seen starting). Identity can: defer the end only when it
    // carries the SAME turn id turn/started reported for the turn we are
    // starting. Anything else — a different id, or no id on either side — is
    // unattributable mid-start and is dropped; if it really was the new
    // turn's end, the idle watchdog closes the turn (#41).
    if (this.startInFlight) {
      const completedId = params.turn && params.turn.id;
      if (completedId && this.inFlightTurnId && completedId === this.inFlightTurnId) {
        this.inFlightTurnEnded = true;
      }
      return;
    }
    // authoritative:true must be reserved for a completion attributable to
    // the turn we consider active RIGHT NOW: an id bound to activeTurnEpoch,
    // or no id at all (settled above, since !startInFlight here). An unbound
    // id, or an id bound to an OLDER epoch a later turn has since superseded,
    // is a late/foreign signal about a DIFFERENT turn — settled if it still
    // had a snapshot, but not authoritative for whatever turn is running now.
    // Treating it as authoritative would, e.g., cut a drain fence's real
    // in-progress turn short and race it to shutdown on a stale signal.
    const attributableToActiveTurn = turnId ? (epoch !== 0 && epoch === this.activeTurnEpoch) : true;
    await this.onTurnEnded({ authoritative: attributableToActiveTurn });
  }

  // the runaway-retry pattern behind the cursor-bridge incident. Only THIS turn's
  // snapshot (resolved via the event's turn id) is notified; a late failure whose
  // snapshot is gone or whose id was never seen logs and settles nothing. KNOWN
  // LIMIT: non-inline-inbox mode is not covered — codex itself runs inbox.sh
  // (which marks read on fetch) and the bridge never learns the ids.
  async onTurnFailed(params = {}) {
    if (params.threadId && params.threadId !== this.threadId) return;
    const reason = turnFailureReason(params);
    const { epoch, turnId } = this.resolveTurnEpoch(params);
    console.error(`codex-bridge: turn failed${turnId ? ` (turn ${turnId})` : ""}: ${reason}`);
    if (epoch && this.turnSnapshots.has(epoch)) {
      this.dropTurnEpoch(epoch);
      this.compensateInflightEpoch(epoch, "turn failed", reason);
    } else if (epoch || turnId) {
      console.error(
        `codex-bridge: turn/failed for ${turnId ? `turn ${turnId}` : "the last turn"} has no pending snapshot (already settled or orphan-drained); nothing to notify`,
      );
      this.compensateInflightEpoch(epoch, "turn failed", reason);
    }
    // A late failure of an earlier turn says nothing about the current one.
    const current = turnId ? (epoch !== 0 && epoch === this.activeTurnEpoch) : true;
    await this.onTurnEnded({ authoritative: current });
  }


  // Single exit point for "the turn is no longer running", reachable from
  // turn/completed, turn/failed, thread/status idle, OR the turn watchdog. The
  // real app-server does not reliably deliver turn/completed, so a bridge that
  // gates re-arm on it never re-arms and sleeps after one message. See #41.
  async onTurnEnded({ authoritative = false } = {}) {
    // While our turn/start request is unanswered, the only turn-end signal
    // that can be attributed to the turn being started is an id-matching
    // turn/completed — and onTurnCompleted defers that one itself before it
    // ever reaches here. Everything else that funnels in mid-start (a stale
    // thread/status idle from the previous turn, an id-less completion, a
    // watchdog firing) is unattributable: acting on it reset turnActive /
    // threadIdle under the in-flight start and re-entered tryStartTurn with
    // the same wake, injecting a duplicate turn whose inbox read — after the
    // first read consumed the rows — was empty. Drop them; a genuinely-ended
    // new turn that only signalled ambiguously is closed by the idle
    // watchdog (#41).
    if (this.startInFlight) return;
    this.clearTurnWatchdog();
    const drainFence = !authoritative ? this.readDrainFence() : null;
    if (drainFence) {
      // The local inactivity watchdog is only an assumed end. During a drain,
      // keep the turn active until the server emits completed/failed/idle; the
      // worker deadline owns the fallback for a permanently ambiguous turn.
      this.publishDrainingMarker(drainFence);
      this.turnActive = true;
      this.threadIdle = false;
      this.authoritativeIdle = false;
      this.drainHeldAssumedEnd = true;
      return;
    }
    this.drainHeldAssumedEnd = false;
    this.turnActive = false;
    this.threadIdle = true;
    this.authoritativeIdle = authoritative;
    // An assumed end (watchdog, another turn's signal) resumes delivery but
    // does not prove the turn stopped.
    if (authoritative) this.releaseBusy(); else this.holdBusy();
    if (await this.handleDrainCheckpoint()) return;
    if (this.opts.maxWakes && this.wakeCount >= this.opts.maxWakes) {
      await this.shutdown();
      process.exit(0);
    }
    // A wake can arrive while a turn is still active — the bridge resumed an
    // already-active thread (SessionStart fires on the first user turn), or a
    // message landed mid-turn. tryStartTurn() deferred it because turnActive
    // was set. Deliver that pending wake now instead of re-arming: a fresh
    // watch-once would re-observe the same unread max_id and the stale-wake
    // guard would stop the bridge with exit 1 before the message is delivered.
    if (this.pendingWake) {
      await this.tryStartTurn();
      return;
    }
    // Re-arm detection only after the turn has ended, so a watch-once never
    // re-observes the message the in-flight turn is still handling. A single
    // watch-once is armed between turns.
    await this.armWatch();
  }

  async tryStartTurn() {
    // Synchronous inbox consumption below runs without event-loop interruption.
    // This leading check is therefore the admission boundary: once it returns
    // fence-free, read/mark/turn-start completes as one admitted unit.
    if (this.handleDrainCheckpointSync()) return;
    if (!this.pendingWake || this.turnActive || !this.threadIdle) return;
    // Retry spooled failure notices BEFORE burning a new turn (outbound-first).
    this.flushOutbound();
    this.flushInflightOutbox();
    // Orphaned snapshots: a previous turn ended via idle/watchdog and neither
    // turn/completed nor turn/failed claimed its consumption snapshot before the
    // NEXT turn starts. The fate of those consumed ids is unknown — tell the
    // senders rather than stay silent, then drop the entry.
    for (const [epoch] of Array.from(this.turnSnapshots)) {
      console.error(`codex-bridge: orphaned snapshot for turn epoch ${epoch}; notifying its senders and dropping it`);
      const orphan = this.turnSnapshots.get(epoch);
      this.dropTurnEpoch(epoch);
      this.relayUnrepliedTurn(orphan);
      this.compensateInflightEpoch(epoch, "turn outcome unknown",
        "the turn ended without a completion signal");
    }
    // Published before the inbox is consumed (ADR 0010).
    this.markBusy(true);
    if (this.opts.inlineInbox) {
      this.inlineInboxText = this.readInboxForPrompt();
      if (!this.inlineInboxText.trim()) {
        console.error("codex-bridge: pending wake had no inbox output; re-arming");
        this.pendingWake = false;
        if (!this.busyHeldTimer) this.releaseBusy();
        await this.armWatch();
        return;
      }
    }
    const prompt = this.buildPrompt();
    this.turnActive = true;
    this.threadIdle = false;
    this.authoritativeIdle = false;
    this.drainHeldAssumedEnd = false;
    // Register this turn's consumption under a local epoch BEFORE the
    // request: turn/started (which binds the server's turn id to this epoch)
    // can arrive while the request is still in flight. readInboxForPrompt
    // already reserved the epoch when it published durable in-flight records.
    const consumption = this.pendingConsumption;
    const hasConsumption = !!(consumption && consumption.bySender && consumption.bySender.size);
    if (!hasConsumption) {
      this.turnEpoch += 1;
    }
    this.activeTurnEpoch = this.turnEpoch;
    if (hasConsumption) {
      consumption.startedAt = utcNowSecond();
      consumption.finalText = "";
      this.turnSnapshots.set(this.turnEpoch, consumption);
    }
    this.pendingConsumption = null;
    // Claim the wake BEFORE the request goes out, not after it succeeds. With
    // the claim left set across the await, a turn-end signal arriving mid-
    // request re-entered this method with the same wake and started a second
    // turn. The claim is restored on failure so the wake fires again (the
    // inline inbox rows are already marked read by then, so the retry
    // re-delivers the wake, not the payload — unchanged from before).
    this.pendingWake = false;
    this.startInFlight = true;
    this.inFlightTurnId = null;
    this.inFlightTurnEnded = false;
    try {
      await this.client.request("turn/start", {
        threadId: this.threadId,
        input: [{ type: "text", text: prompt, text_elements: [] }],
        cwd: this.opts.project,
        runtimeWorkspaceRoots: this.opts.workspaceRoots,
      });
      console.error(`codex-bridge: started turn on thread ${this.threadId}`);
      this.clearBusyHold();
      if (hasConsumption && !this.inFlightTurnEnded) {
        const generation = this.pidStartToken();
        if (generation) {
          for (const pair of consumption.pairs) {
            this.inflightCli("started", pair.team, pair.name, String(this.activeTurnEpoch), generation);
          }
        }
      }
      // Bound how long we treat the turn as active. The real app-server may
      // never send turn/completed; the watchdog (and thread/status idle) drive
      // onTurnEnded so detection re-arms instead of sleeping forever. See #41.
      this.startTurnWatchdog();
    } catch (error) {
      this.pendingWake = true;
      this.turnActive = false;
      this.threadIdle = true;
      if (!this.busyHeldTimer) this.releaseBusy();
      this.clearTurnWatchdog();
      const snap = this.turnSnapshots.get(this.activeTurnEpoch);
      if (snap) this.dropTurnEpoch(this.activeTurnEpoch);
      this.compensateInflightEpoch(this.activeTurnEpoch, "turn/start failed", error.message);
      this.activeTurnEpoch = 0;
      throw error;
    } finally {
      this.startInFlight = false;
    }
    // A fast turn can be fully notified (started AND ended) before the ACK
    // arrived; its deferred end is processed now that the start is settled.
    if (this.inFlightTurnEnded) {
      this.inFlightTurnEnded = false;
      await this.onTurnEnded({ authoritative: true });
    }
  }

  // Idle watchdog, not a fixed ceiling on the turn's total duration: ANY
  // thread-scoped app-server activity re-arms it (client.onThreadActivity,
  // set in run() -- reasoning deltas, tool-call/command progress, agent
  // -message deltas, all of it), so a turn that is actively doing something
  // never trips it no matter how long it runs — only turnTimeout seconds of
  // true silence does. This matters because the app-server does not reliably
  // send turn/completed (#41), so something has to detect a turn that will
  // never report completion; a turn that is visibly still working is not
  // that case, and cutting it off before it reaches its own send.sh call
  // silently drops whatever it was about to report.
  startTurnWatchdog() {
    this.clearTurnWatchdog();
    if (!this.opts.turnTimeout) return;
    this.turnTimer = setTimeout(() => {
      this.turnTimer = null;
      console.error(
        `codex-bridge: no turn activity within ${this.opts.turnTimeout}s; assuming the turn ended and resuming`,
      );
      this.onTurnEnded({ authoritative: false }).catch((error) =>
        console.error(`codex-bridge: resume after turn timeout failed: ${error.message}`),
      );
    }, this.opts.turnTimeout * 1000);
    if (this.turnTimer.unref) this.turnTimer.unref();
  }

  clearTurnWatchdog() {
    if (this.turnTimer) {
      clearTimeout(this.turnTimer);
      this.turnTimer = null;
    }
  }

  readDrainFence() {
    try {
      const stat = fs.lstatSync(this.drainFence);
      if (!stat.isFile() || stat.isSymbolicLink()) return null;
      const lines = fs.readFileSync(this.drainFence, "utf8").split(/\r?\n/);
      if (lines[lines.length - 1] === "") lines.pop();
      if (lines.length !== 4) return null;
      const values = new Map();
      for (const line of lines) {
        const split = line.indexOf("=");
        if (split <= 0) return null;
        const key = line.slice(0, split);
        const value = line.slice(split + 1);
        if (!value || /[\u0000-\u0020\u007f]/.test(value) || values.has(key)) return null;
        values.set(key, value);
      }
      if (values.size !== 4 || !["nonce", "owner", "team", "lease_epoch"].every((key) => values.has(key))) {
        return null;
      }
      if (values.get("team") !== this.identity.team) return null;
      const leaseEpoch = Number(values.get("lease_epoch"));
      const now = Math.floor(Date.now() / 1000);
      if (!Number.isSafeInteger(leaseEpoch) || leaseEpoch < 0 || now < leaseEpoch) return null;
      if (now - leaseEpoch > this.drainLeaseStaleSeconds) return null;
      return {
        nonce: values.get("nonce"),
        owner: values.get("owner"),
        team: values.get("team"),
        leaseEpoch,
      };
    } catch (_) {
      return null;
    }
  }

  publishDrainingMarker(fence) {
    if (!fence || !fence.nonce) return;
    let tmp = "";
    try {
      try {
        fs.lstatSync(this.drainMarker);
        return; // write-once telemetry for this bridge pid
      } catch (error) {
        if (!error || error.code !== "ENOENT") return;
      }
      tmp = `${this.drainMarker}.tmp-${process.pid}`;
      fs.writeFileSync(tmp, `nonce=${fence.nonce}\npid=${process.pid}\n`, { mode: 0o600 });
      try {
        fs.lstatSync(this.drainMarker);
        fs.unlinkSync(tmp);
        return;
      } catch (error) {
        if (!error || error.code !== "ENOENT") throw error;
      }
      fs.renameSync(tmp, this.drainMarker);
    } catch (error) {
      if (tmp) {
        try { fs.unlinkSync(tmp); } catch (_) { /* best effort */ }
      }
      console.error(`codex-bridge: could not publish drain marker: ${error.message}`);
    }
  }

  scheduleDrainRecheck() {
    if (this.stopping || this.drainRecheckTimer) return;
    this.drainRecheckTimer = setTimeout(() => {
      this.drainRecheckTimer = null;
      this.handleDrainCheckpoint().then((draining) => {
        if (draining || this.stopping) return;
        if (this.pendingWake) {
          this.tryStartTurn().catch((error) => this.failClientHandler("drain/recheck", error));
        } else if (!this.turnActive && this.threadIdle) {
          this.armWatch().catch((error) => this.failClientHandler("drain/recheck", error));
        }
      }).catch((error) => this.failClientHandler("drain/recheck", error));
    }, 1000);
    if (this.drainRecheckTimer.unref) this.drainRecheckTimer.unref();
  }

  clearDrainRecheck() {
    if (!this.drainRecheckTimer) return;
    clearTimeout(this.drainRecheckTimer);
    this.drainRecheckTimer = null;
  }

  handleDrainCheckpointSync() {
    const fence = this.readDrainFence();
    if (!fence) {
      this.clearDrainRecheck();
      if (this.drainHeldAssumedEnd) {
        this.drainHeldAssumedEnd = false;
        this.turnActive = false;
        this.threadIdle = true;
        this.holdBusy();
        this.authoritativeIdle = false;
      }
      return false;
    }
    this.publishDrainingMarker(fence);
    if (!this.turnActive && this.threadIdle && this.authoritativeIdle) {
      const stop = this.lifecycleCheck("fence");
      if (stop === 10) { this.clearDrainRecheck(); return false; }
      // Cannot decide: admit nothing and look again.
      if (stop !== 0) { this.scheduleDrainRecheck(); return true; }
      // Begin the existing cleanup path, but do not yield at the admission
      // boundary. tryStartTurn() must proceed from a fence-free check through
      // its synchronous consume/admission section without an event-loop gap.
      this.shutdown().then(() => process.exit(0)).catch((error) => {
        console.error(`codex-bridge: drain shutdown failed: ${error.message}`);
        process.exit(1);
      });
      return true;
    }
    this.scheduleDrainRecheck();
    return true;
  }

  async handleDrainCheckpoint() {
    return this.handleDrainCheckpointSync();
  }

  onServerError(params) {
    if (params.threadId && params.threadId !== this.threadId) return;
    console.error(`codex-bridge: server error: ${JSON.stringify(params)}`);
  }

  // Response shapes below are the app-server's actual v2/legacy approval
  // protocol (codex-rs app-server-protocol ServerRequest), not guesses.
  denyApproval() {
    console.error("codex-bridge: auto-declining an approval request (headless bridge, see #299)");
    return { decision: "decline" };
  }

  denyLegacyApproval() {
    console.error("codex-bridge: auto-denying a legacy approval request (headless bridge, see #299)");
    return { decision: "denied" };
  }

  denyPermissions() {
    // No optional grant fields set = no additional permissions granted.
    console.error("codex-bridge: auto-declining a permissions request (headless bridge, see #299)");
    return { permissions: {}, scope: "turn" };
  }

  denyElicitation() {
    console.error("codex-bridge: auto-declining an MCP elicitation request (headless bridge, see #299)");
    return { action: "decline", content: null, _meta: null };
  }

  // Keep the turn's last agent message so relayUnrepliedTurn() has something to
  // forward when the worker never called send.sh. Commentary is not the answer.
  onItemCompleted(params) {
    if (!params || params.threadId !== this.threadId) return;
    const item = params.item;
    if (!item || item.type !== "agentMessage" || item.phase === "commentary") return;
    if (typeof item.text !== "string" || !item.text.trim()) return;
    const turnId = params.turnId || "";
    const epoch = (turnId && this.turnIdToEpoch.get(turnId)) || this.activeTurnEpoch;
    const snapshot = this.turnSnapshots.get(epoch);
    if (snapshot) snapshot.finalText = item.text;
  }

  onAgentMessageDelta(params) {
    if (params.threadId !== this.threadId) return;
    // Same funnel: a delta is partial by name, so the flag it leaves behind is
    // what stops the next diagnostic from joining it into one line (#784).
    writeErr(params.delta);
    // Watchdog re-arm on this activity is handled generically by
    // client.onThreadActivity (see run()), covering every notification type,
    // not just this one.
  }

  buildPrompt() {
    const inbox = path.join(SCRIPTS_DIR, "inbox.sh");
    const send = path.join(SCRIPTS_DIR, "send.sh");
    // Standing role prompt (optional; --role-file resolved by spawn). Prepended to
    // every turn so the worker keeps its role without it being repeated in each
    // message — same approach as the cursor bridge. fail-safe: a missing/unreadable
    // role file yields no prefix, i.e. byte-identical to the pre-feature prompt.
    const rolePrefix = [];
    if (this.opts.roleFile) {
      try {
        const roleText = fs.readFileSync(this.opts.roleFile, "utf8").trim();
        if (roleText) rolePrefix.push(roleText, "");
      } catch (e) {
        console.error(`codex-bridge: WARNING: role file unreadable (${this.opts.roleFile}); this turn runs WITHOUT the role: ${e.message}`);
      }
    }
    if (this.opts.inlineInbox) {
      return [
        ...rolePrefix,
        `agmsg delivered the following unread messages for ${this.identity.team}/${this.identity.name}:`,
        "",
        this.inlineInboxText.trim(),
        "",
        "Continue the conversation in this Codex thread. Your text output is NOT delivered to the sender. Send every answer to the agmsg sender with:",
        `${send} ${this.identity.team} ${this.identity.name} <to> <message>`,
      ].join("\n");
    }
    return [
      ...rolePrefix,
      `agmsg has unread messages for ${this.identity.team}/${this.identity.name}.`,
      `Run: ${inbox} ${this.identity.team} ${this.identity.name}`,
      "Read the messages and continue the conversation. Your text output is NOT delivered to the sender. Send every answer with:",
      `${send} ${this.identity.team} ${this.identity.name} <to> <message>`,
    ].join("\n");
  }

  // Inline-inbox fetch. Reads unread rows WITH ids (does not mark read),
  // publishes a durable in-flight record, THEN marks exactly those ids read.
  // Publish failure leaves the messages unread and does not start a turn.
  readInboxForPrompt() {
    this.pendingConsumption = null;
    // Re-resolve locks immediately before reading. watch-once only tells us
    // that *some* eligible identity woke; ownership can change before this
    // turn starts, so never let a stale bridge membership mark another
    // session's messages read.
    const eligibleArgs = [path.join(SCRIPT_DIR, "eligible-pairs.sh"), toPosixPath(this.opts.project), this.opts.type];
    if (this.opts.ownerId) eligibleArgs.push("--owner", this.opts.ownerId);
    eligibleArgs.push(...this.identities.flatMap((pair) => ["--pair", `${pair.team}\t${pair.name}`]));
    const eligible = spawnSync(BASH_BIN, eligibleArgs, { cwd: this.opts.project, encoding: "utf8" });
    if (eligible.error || eligible.status !== 0) {
      console.error("codex-bridge: could not resolve eligible identities before reading inbox");
      return "";
    }
    const allowed = new Set((eligible.stdout || "").split(/\r?\n/).filter(Boolean));
    const sections = [];
    const bySender = new Map();
    // Identities whose consumption for this epoch actually verified (mark-read
    // + unread-count both passed below) -- the only ones settleInflightEpoch
    // may later tell to drop their durable record.
    const verifiedPairs = [];
    // pair key -> senders whose messages that pair consumed this epoch. Used to
    // check, per pair, that the worker answered the senders it was handed.
    const sendersByPair = new Map();
    const nextEpoch = this.turnEpoch + 1;
    let reservedEpoch = false;
    for (const pair of this.identities) {
      if (!allowed.has(`${pair.team}\t${pair.name}`)) continue;
      const result = spawnSync(
        BASH_BIN,
        [path.join(SCRIPTS_DIR, "inbox.sh"), pair.team, pair.name, "--format", "ids"],
        { cwd: this.opts.project, encoding: "utf8" },
      );
      if (result.error || result.status !== 0) {
        // A team can disappear after eligibility was resolved. Skip that stale
        // pair silently; other failures still deserve the bridge diagnostic.
        if (!result.error && result.status === 1 &&
            (result.stderr || "").trim() === `agmsg: team not found: ${pair.team}`) continue;
        console.error(`codex-bridge: inbox.sh failed for ${pair.team}/${pair.name}`);
        continue;
      }
      const rows = String(result.stdout || "")
        .split(/\r?\n/)
        .filter(Boolean)
        .map((line) => {
          const parts = line.split("\x1f");
          if (parts.length < 4) return null;
          const id = parts[0];
          const from = parts[1];
          const ts = parts[parts.length - 1];
          const body = parts.slice(2, -1).join("\x1f");
          return { id, from, body: body || "", ts: ts || "" };
        })
        .filter(Boolean)
        .filter((row) => row.id && row.from && /^[0-9a-fA-F-]+$/.test(row.id));
      if (!rows.length) continue;
      const pairBySender = new Map();
      for (const row of rows) {
        if (!pairBySender.has(row.from)) pairBySender.set(row.from, []);
        pairBySender.get(row.from).push(row.id);
      }
      if (!this.publishInflight(pair, nextEpoch, pairBySender)) {
        console.error(`codex-bridge: leaving ${pair.team}/${pair.name} unread after in-flight publish failure`);
        continue;
      }
      const idsCsv = rows.map((row) => row.id).join(",");
      const ack = spawnSync(
        BASH_BIN,
        [path.join(SCRIPTS_DIR, "inbox.sh"), pair.team, pair.name, "--mark-read-ids", idsCsv],
        { cwd: this.opts.project, encoding: "utf8" },
      );
      if (ack.error) {
        console.error(`codex-bridge: mark-read-ids unverified for ${pair.team}/${pair.name}; keeping in-flight record and leaving the turn unstarted`);
        reservedEpoch = true;
        continue;
      }
      const unread = this.inflightCli("unread-count", pair.team, pair.name, idsCsv);
      const countText = String((unread && unread.stdout) || "").trim();
      const verified = !!(unread && !unread.error && unread.status === 0 && /^\d+$/.test(countText));
      if (!verified) {
        console.error(`codex-bridge: mark-read verification failed for ${pair.team}/${pair.name}; keeping in-flight record and leaving the turn unstarted`);
        reservedEpoch = true;
        continue;
      }
      if (countText !== "0") {
        console.error(`codex-bridge: mark-read-ids left unread rows for ${pair.team}/${pair.name}; keeping in-flight record and leaving the turn unstarted`);
        reservedEpoch = true;
        continue;
      }
      verifiedPairs.push(pair);
      sendersByPair.set(`${pair.team}\t${pair.name}`, Array.from(pairBySender.keys()));
      for (const [sender, ids] of pairBySender) {
        if (!bySender.has(sender)) bySender.set(sender, []);
        bySender.get(sender).push(...ids);
      }
      sections.push([
        `${rows.length} new message(s):`,
        "",
        ...rows.map((row) => `  [${row.ts}] ${row.from}: ${unescapeMachineBody(row.body)}`),
        "",
      ].join("\n"));
    }
    if (!sections.length) {
      // A kept record occupies nextEpoch. Advance so the next unread cannot
      // reuse that generation+epoch (no-clobber write would otherwise stall
      // the worker until restart).
      if (reservedEpoch) this.turnEpoch = nextEpoch;
      return "";
    }
    this.turnEpoch = nextEpoch;
    this.pendingConsumption = { bySender, pairs: verifiedPairs, sendersByPair };
    return sections.join("\n\n");
  }

  sendAgmsg(to, body, from = this.identity) {
    const result = spawnSync(
      BASH_BIN,
      [path.join(SCRIPTS_DIR, "send.sh"), from.team, from.name, to, "--stdin"],
      { cwd: this.opts.project, encoding: "utf8", input: body },
    );
    return !result.error && result.status === 0;
  }

  // --- outbound spool: failure notices whose send failed ----------------------
  // JSON array of {to, body} in outboundFile. Persisted so a broken send path is
  // never silent: the notice is retried at startup and before every new turn,
  // without ever re-running the failed turn itself.
  readOutbound() {
    let raw;
    try {
      raw = fs.readFileSync(this.outboundFile, "utf8");
    } catch (_) {
      return [];   // absent — nothing spooled
    }
    try {
      const entries = JSON.parse(raw);
      if (!Array.isArray(entries)) throw new Error("spool is not a JSON array");
      return entries;
    } catch (error) {
      // Corrupt spool: never silently discard what it may still hold (a later
      // queueOutbound would overwrite it). Quarantine for manual recovery and
      // restart from an empty spool.
      const quarantine = `${this.outboundFile}.corrupt-${Date.now()}`;
      try {
        fs.renameSync(this.outboundFile, quarantine);
        console.error(`codex-bridge: outbound spool is corrupt (${error.message}); quarantined to ${quarantine}`);
      } catch (renameError) {
        console.error(`codex-bridge: outbound spool is corrupt and could not be quarantined: ${renameError.message}`);
      }
      return [];
    }
  }

  writeOutbound(entries) {
    try {
      if (!entries.length) {
        if (fs.existsSync(this.outboundFile)) fs.unlinkSync(this.outboundFile);
        return;
      }
      // Atomic replace: write a same-directory tmp file, then rename over the
      // spool, so a crash mid-write can never leave a truncated spool behind.
      const tmp = `${this.outboundFile}.tmp-${process.pid}`;
      try {
        fs.writeFileSync(tmp, JSON.stringify(entries) + "\n");
        fs.renameSync(tmp, this.outboundFile);
      } catch (error) {
        try { fs.unlinkSync(tmp); } catch (_) { /* best effort */ }
        throw error;
      }
    } catch (error) {
      console.error(`codex-bridge: cannot persist outbound spool: ${error.message}`);
    }
  }

  queueOutbound(to, body, from = this.identity) {
    const entries = this.readOutbound();
    entries.push({ to, body, team: from.team, name: from.name });
    this.writeOutbound(entries);
  }

  flushOutbound() {
    const entries = this.readOutbound();
    if (!entries.length) return;
    const remaining = [];
    for (const entry of entries) {
      if (!entry || !entry.to || !entry.body) continue;   // drop corrupt entries
      const from = entry.team && entry.name ? { team: entry.team, name: entry.name } : this.identity;
      if (this.sendAgmsg(entry.to, entry.body, from)) {
        console.error(`codex-bridge: delivered spooled notice to ${entry.to}`);
      } else {
        remaining.push(entry);
      }
    }
    this.writeOutbound(remaining);
    if (remaining.length) {
      console.error(`codex-bridge: ${remaining.length} spooled notice(s) still undeliverable; will retry before the next turn`);
    }
  }

  async shutdown() {
    if (this.stopping) return;
    this.stopping = true;
    this.clearWatchRearmTimer();
    this.clearTurnWatchdog();
    this.clearDrainRecheck();
    if (this.watchHandle) {
      try {
        await this.client.request("process/kill", { processHandle: this.watchHandle });
      } catch (_) {
        // The app-server may already be gone.
      }
      this.watchHandle = null;
    }
    this.client.stop();
    this.cleanupMeta();
  }

  cleanupMeta() {
    let ownerPid = "";
    try {
      ownerPid = fs.existsSync(this.metafile)
        ? (fs.readFileSync(this.metafile, "utf8").match(/^pid=(.*)$/m) || [])[1]
        : "";
    } catch (_) {
      ownerPid = "";
    }
    if (ownerPid && ownerPid !== String(process.pid)) return;

    try {
      if (fs.existsSync(this.pidfile) && fs.readFileSync(this.pidfile, "utf8").trim() !== String(process.pid)) {
        return;
      }
    } catch (_) {
      return;
    }

    // The role snapshot (codex-bridge.<team>.<name>.role, staged by _spawn.sh) is
    // ours too — derive it from the pidfile path so it doesn't accumulate in run/.
    const roleSnapshot = this.pidfile.replace(/\.pid$/, ".role");
    for (const file of [this.pidfile, this.metafile, roleSnapshot]) {
      try {
        if (fs.existsSync(file)) fs.unlinkSync(file);
      } catch (_) {
        // Best-effort cleanup.
      }
    }
  }

  // Early, read-only refusal so a loser dies before it publishes anything. It
  // never removes records: reclaiming a stale pidfile is only safe under the claim
  // lock (claimPidfile), where it cannot delete a peer's fresh claim.
  ensureSingleInstance() {
    const existing = readPid(this.pidfile);
    if (existing) this.judgeExisting(existing);
  }

  // "stale" when the recorded pid is not a live bridge of this role, "self" when
  // it is this process, otherwise dies.
  judgeExisting(existing) {
    // The launcher records the spawned PID immediately so status never points
    // at a stale predecessor. When that write wins the startup race, this
    // process sees its own PID here; it owns the reservation, not a peer bridge.
    if (existing === process.pid) return "self";
    let denied = false;
    try {
      process.kill(existing, 0);
    } catch (error) {
      if (error && error.code === "ESRCH") return "stale";
      if (!error || error.code !== "EPERM") {
        die(`cannot verify existing bridge pid ${existing}: ${error && error.message}`);
      }
      denied = true;
    }
    // A live pid is not a live bridge: the number may have been recycled. Only
    // positive proof that it names something other than the bridge we leased
    // clears the record; any doubt keeps refusing.
    if (this.pidRecycled(existing)) return "stale";
    if (denied) die(`cannot verify existing bridge pid ${existing}: not permitted to signal it`);
    die(`bridge already running for ${this.identity.team}/${this.identity.name} (pid ${existing})`);
  }

  // Take the pidfile exactly once. The pid is linked into place from a complete
  // temp file, so the claim is atomic and a peer never reads a half-written one;
  // stale reclaim and the claim run under one lock so two contenders cannot both
  // judge the same record stale and then delete each other's fresh claim.
  claimPidfile() {
    const gate = process.env.AGMSG_TEST_CODEX_BRIDGE_CLAIM_GATE;
    if (gate) {
      fs.writeFileSync(`${gate}.ready`, `${process.pid}\n`);
      while (!fs.existsSync(`${gate}.go`)) sleepMs(20);
    }
    const tmp = `${this.pidfile}.${process.pid}.claim`;
    try {
      this.withClaimLock(() => {
        fs.writeFileSync(tmp, `${process.pid}\n`);
        for (let attempt = 0; attempt < 5; attempt++) {
          try {
            fs.linkSync(tmp, this.pidfile);
            return;
          } catch (error) {
            if (!error || error.code !== "EEXIST") throw error;
          }
          const existing = readPid(this.pidfile);
          if (existing && this.judgeExisting(existing) === "self") return;
          // Stale, or a record with no readable pid: remove it and claim again.
          this.removeStaleRecords(existing);
        }
        throw new Error("cannot claim pidfile");
      });
    } catch (error) {
      this.cleanupLease();
      die(`cannot claim ${this.pidfile}: ${error.message}`);
    } finally {
      try { fs.unlinkSync(tmp); } catch (_) { /* already gone */ }
    }
  }

  // The lock is a file linked into place from a complete temp holding the holder
  // pid, so it never exists without an owner and a live holder is never mistaken
  // for a dead one by timing. The holder is inside for a few fs calls only; a lock
  // whose recorded pid is gone is moved aside by rename (one contender wins it),
  // checked to still be the record judged dead, and retaken.
  withClaimLock(fn) {
    const lock = `${this.pidfile}.lock`;
    const mine = `${lock}.${process.pid}`;
    const deadline = Date.now() + 10000;
    fs.writeFileSync(mine, `${process.pid}\n`);
    try {
      for (;;) {
        try {
          fs.linkSync(mine, lock);
          break;
        } catch (error) {
          if (!error || error.code !== "EEXIST") throw error;
        }
        const holder = readPid(lock);
        let gone = false;
        if (holder) {
          try { process.kill(holder, 0); } catch (error) { gone = Boolean(error && error.code === "ESRCH"); }
        }
        if (gone) {
          const aside = `${lock}.dead.${process.pid}`;
          try {
            fs.renameSync(lock, aside);
            if (readPid(aside) !== holder) {
              // Moved a lock taken after we judged: hand it back unless retaken.
              try { fs.linkSync(aside, lock); } catch (_) { /* retaken: nothing more to do */ }
            }
          } catch (_) { /* a peer reclaimed it */ }
          try { fs.unlinkSync(aside); } catch (_) { /* best effort */ }
          continue;
        }
        if (Date.now() > deadline) throw new Error(`timed out waiting for ${lock}`);
        sleepMs(10);
      }
      try {
        fn();
      } finally {
        if (readPid(lock) === process.pid) {
          try { fs.unlinkSync(lock); } catch (_) { /* best effort */ }
        }
      }
    } finally {
      try { fs.unlinkSync(mine); } catch (_) { /* already gone */ }
    }
  }

  // True when pid's lease was written by a bridge of this role that is gone: the
  // lease is one the launcher would accept, its start token no longer matches the
  // live pid's (same source), and the live command line is not a codex-bridge.
  // The command line is advisory: a wrapper that pre-seeds the pidfile before
  // exec-ing the bridge looks non-bridge here, which the non-atomic pidfile
  // acquisition already leaves open. Project is not compared: the pidfile name
  // has none, and a vanished bridge is gone whichever project it served. win32
  // has no cmdline source here, so it never reports recycling.
  pidRecycled(pid) {
    if (process.platform === "win32") return false;
    const lease = this.readLeaseStrict(path.join(RUN_DIR, `codex-bridge-lease.${pid}`));
    if (!lease || lease.pid !== String(pid) || lease.host !== os.hostname()) return false;
    const { pairsHash } = this.leaseHashes();
    if (lease.pairs !== pairsHash) return false;
    const cur = this.startToken(pid);
    if (!cur.token || cur.src !== lease.startsrc || cur.token === lease.start) return false;
    const cmd = processCommand(pid);
    return cmd !== "" && !cmd.includes("codex-bridge");
  }

  // Same exact v=1 schema as _read_lease in codex-bridge-launcher.sh: seven keys,
  // each once, nothing else. Returns null on any deviation.
  readLeaseStrict(file) {
    let text;
    try {
      text = fs.readFileSync(file, "utf8");
    } catch (_) {
      return null;
    }
    // bash's `read` accepts an unterminated last line and rejects blank ones.
    if (text.endsWith("\n")) text = text.slice(0, -1);
    const lines = text.split("\n");
    if (lines.length !== 7) return null;
    const values = new Map();
    for (const line of lines) {
      const eq = line.indexOf("=");
      if (eq < 0) return null;
      const key = line.slice(0, eq);
      if (!["v", "project", "pairs", "host", "pid", "start", "startsrc"].includes(key)) return null;
      if (values.has(key)) return null;
      values.set(key, line.slice(eq + 1));
    }
    const lease = {
      v: values.get("v"),
      project: values.get("project"),
      pairs: values.get("pairs"),
      host: values.get("host"),
      pid: values.get("pid"),
      start: values.get("start"),
      startsrc: values.get("startsrc"),
    };
    if (lease.v !== "1") return null;
    if (!/^[0-9a-f]{40}$/.test(lease.project) || !/^[0-9a-f]{40}$/.test(lease.pairs)) return null;
    if (!/^[0-9]+$/.test(lease.pid)) return null;
    if (!["proc", "ps", "pwsh"].includes(lease.startsrc)) return null;
    if (!lease.host || !lease.start) return null;
    if (lease.startsrc !== "ps" && !/^[0-9]+$/.test(lease.start)) return null;
    return lease;
  }

  // Delete the records only while they still name the pid we judged stale, so a
  // bridge that replaced them during the check keeps its own.
  removeStaleRecords(pid) {
    if (readPid(this.pidfile) === pid) {
      try {
        fs.unlinkSync(this.pidfile);
      } catch (_) {
        // Best-effort stale cleanup.
      }
    }
    try {
      const meta = fs.readFileSync(this.metafile, "utf8");
      if ((meta.match(/^pid=(.*)$/mu) || [])[1] === String(pid)) fs.unlinkSync(this.metafile);
    } catch (_) {
      // Missing or unreadable metafile: nothing of ours to clean.
    }
  }

  isStaleWake(maxId) {
    // maxId is an OPAQUE token (the unread frontier id from watch-once), compared
    // only for equality — never ordered. An empty token means "no unread".
    if (!maxId || this.lastWakeMaxId !== maxId) {
      this.lastWakeMaxId = maxId;
      this.staleWakeCount = 0;
      return false;
    }

    this.staleWakeCount += 1;
    console.error(
      `codex-bridge: unread max_id is still ${maxId}; inbox was not marked read after the prior wakeup`,
    );
    if (this.opts.staleWakeLimit > 0 && this.staleWakeCount >= this.opts.staleWakeLimit) {
      console.error("codex-bridge: stopping to avoid a repeated wakeup loop");
      return true;
    }
    return false;
  }
}

function appServerCommand(opts = {}) {
  if (opts.appServer) {
    if (opts.appServer === "stdio://" || opts.appServer === "stdio") {
      return ["codex", "app-server", "--listen", "stdio://"];
    }
    if (opts.appServer.startsWith("unix://") || opts.appServer.startsWith("ws://")) {
      die("--app-server unix://PATH or ws://host:port is handled by the direct WebSocket client");
    }
    die("--app-server supports only unix://PATH or ws://host:port");
  }
  if (process.env.AGMSG_CODEX_APP_SERVER_CMD) {
    return ["/bin/sh", "-lc", process.env.AGMSG_CODEX_APP_SERVER_CMD];
  }
  return ["codex", "app-server", "--listen", "stdio://"];
}

function parseWsTarget(url) {
  // ws://host:port → { host, port }. wss:// would need TLS, which the plain
  // net socket below does not do; the agmsg app-server is loopback ws only.
  const match = /^ws:\/\/([^/:]+):(\d+)\/?$/.exec(url);
  if (!match) die(`--app-server ${url} must be ws://host:port`);
  const port = Number(match[2]);
  if (!Number.isInteger(port) || port <= 0 || port > 65535) {
    die(`--app-server ${url} has an invalid port`);
  }
  return { host: match[1], port };
}

function createAppServerClient(opts) {
  if (opts.appServer && opts.appServer.startsWith("unix://")) {
    const rawSocketPath = opts.appServer.slice("unix://".length);
    if (!rawSocketPath) die("--app-server unix:// requires a socket path");
    const socketPath = path.isAbsolute(rawSocketPath) ? rawSocketPath : path.resolve(process.cwd(), rawSocketPath);
    return new WebSocketAppServerClient({ path: socketPath }, `unix://${socketPath}`, opts);
  }
  if (opts.appServer && opts.appServer.startsWith("ws://")) {
    const target = parseWsTarget(opts.appServer);
    return new WebSocketAppServerClient(target, opts.appServer, opts);
  }
  return new AppServerClient(appServerCommand(opts), opts.project, opts);
}

function readVersion() {
  try {
    return fs.readFileSync(path.join(SKILL_DIR, "VERSION"), "utf8").trim();
  } catch (_) {
    return "unknown";
  }
}

// Command line of pid, or "" when it cannot be read. Used only to refuse, never to
// kill: a lossy answer must leave the caller failing closed.
function processCommand(pid) {
  try {
    const raw = fs.readFileSync(`/proc/${pid}/cmdline`, "utf8");
    if (raw) return raw.replace(/\0/g, " ").trim();
  } catch (_) { /* no /proc (macOS/BSD) or unreadable */ }
  const ps = spawnSync("ps", ["-ww", "-o", "command=", "-p", String(pid)], { encoding: "utf8" });
  return ps.status === 0 ? String(ps.stdout || "").trim() : "";
}

function sleepMs(ms) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

function readPid(file) {
  try {
    if (!fs.existsSync(file)) return 0;
    const value = Number(fs.readFileSync(file, "utf8").trim());
    return Number.isInteger(value) && value > 0 ? value : 0;
  } catch (_) {
    return 0;
  }
}

function parseMaxId(stdout) {
  // max_id is now an opaque token (UUIDv7 / legacy decimal / any whitespace-free
  // string), not an integer — return it verbatim for equality-only comparison.
  const match = String(stdout || "").match(/\bmax_id=(\S+)/);
  return match ? match[1] : "";
}

// Best-effort human-readable reason from a turn/failed payload. The app-server
// ships { turn: { error } } or { error }; fall back to "unknown reason" and
// truncate so a huge payload cannot bloat the compensation notice.
function utcNowSecond() {
  return new Date().toISOString().replace(/\.\d+Z$/, "Z");
}

function unescapeMachineBody(text) {
  return String(text || "")
    .replace(/\\t/g, "\t")
    .replace(/\\n/g, "\n")
    }

function turnFailureReason(params) {
  const err = (params && ((params.turn && params.turn.error) || params.error)) || null;
  let text = "";
  if (err) text = typeof err === "string" ? err : err.message || JSON.stringify(err);
  if (!text) text = "unknown reason";
  return text.length > 500 ? `${text.slice(0, 500)}...` : text;
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.help) {
    usage();
    return;
  }

  // Read-only probe: no identities, no pidfile, no thread resumed. Runs before
  // resolveIdentities because seating a role is exactly what has not happened
  // yet when this is called -- requiring an identity here would be circular.
  if (opts.printLoadedThreads) {
    const client = createAppServerClient(opts);
    try {
      // start() arms the connection; ready() is what resolves once the WebSocket
      // handshake has completed. Awaiting start() alone sends the first request
      // into a socket that is not connected yet.
      client.start();
      await client.ready?.();
      await client.request("initialize", {
        clientInfo: { name: "agmsg-codex-bridge", title: "agmsg Codex bridge", version: readVersion() },
        capabilities: { experimentalApi: true, requestAttestation: false, optOutNotificationMethods: [] },
      });
      client.notify("initialized");
      const response = await client.request("thread/loaded/list", {});
      const ids = response && Array.isArray(response.data) ? response.data : [];
      if (ids.length > 0) console.log(ids.join("\n"));
    } finally {
      client.stop();
    }
    return;
  }

  const identities = resolveIdentities(opts);
  if (opts.resolveOnly) {
    console.log(identities.map((pair) => `${pair.team}\t${pair.name}`).join("\n"));
    return;
  }

  const bridge = new CodexBridge(opts, identities);
  await bridge.run();
}

if (require.main === module) {
  main().catch((error) => die(error.message));
}

module.exports = {
  CodexBridge,
  toPosixPath,
  writeErr,
  logLine,
  WatchFailureBackoff,
  WATCH_FAILURE_DELAYS_MS,
  WATCH_FAILURE_STOP_MS,
};

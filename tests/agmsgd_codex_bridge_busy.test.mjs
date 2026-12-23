import test from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";

const { CodexBridge } = createRequire(import.meta.url)("../scripts/drivers/types/codex/codex-bridge.js");

// State transitions only: everything that touches disk or the app-server is stubbed.
function bridge() {
  const b = Object.create(CodexBridge.prototype);
  Object.assign(b, {
    opts: {}, threadId: "t", activeTurnEpoch: 2, turnEpoch: 2, startInFlight: false,
    turnActive: true, pendingWake: false, busyLimitMs: 20, busy: true,
    turnIdToEpoch: new Map([["old", 1], ["new", 2]]), turnSnapshots: new Map(),
  });
  b.markBusy = (value) => { b.busy = value; };
  b.clearTurnWatchdog = () => {};
  b.readDrainFence = () => null;
  b.handleDrainCheckpoint = async () => false;
  b.armWatch = async () => {};
  b.compensateInflightEpoch = () => {};
  return b;
}

test("an assumed end keeps the busy marker only up to the limit", async () => {
  const b = bridge();
  await b.onTurnEnded({ authoritative: false });
  assert.equal(b.busy, true);
  await new Promise((resolve) => setTimeout(resolve, 60));
  assert.equal(b.busy, false);
});

test("a late failure of an earlier turn keeps the current turn busy", async () => {
  const b = bridge();
  b.busyLimitMs = 100000;
  await b.onTurnFailed({ threadId: "t", turnId: "old" });
  assert.equal(b.busy, true);
  await b.onTurnFailed({ threadId: "t", turnId: "new" });
  assert.equal(b.busy, false);
  assert.ok(!b.busyHeldTimer);
});

test("a resumed turn outlives the timer of its assumed end", async () => {
  const b = bridge();
  b.startTurnWatchdog = () => {};
  await b.onTurnEnded({ authoritative: false });
  b.onThreadStatus({ threadId: "t", status: { type: "active" } });
  await new Promise((resolve) => setTimeout(resolve, 60));
  assert.equal(b.busy, true);
});

test("a hold expiring during a turn start keeps the marker and forgets the timer", async () => {
  const b = bridge();
  await b.onTurnEnded({ authoritative: false });
  b.startInFlight = true;
  await new Promise((resolve) => setTimeout(resolve, 60));
  assert.equal(b.busy, true);
  assert.equal(b.busyHeldTimer, null);
});

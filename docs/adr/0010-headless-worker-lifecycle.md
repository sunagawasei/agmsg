# ADR 0010: Headless session-team workers end themselves

**Status:** proposed
**Date:** 2026-12-23
**Deciders:** @fujibee

## Context

Teardown of a session team relies on the SessionEnd hook. A checkout without
agmsg hooks (for example a linked git worktree) never runs it, so its headless
workers stay forever. Each idle worker costs CPU through its app-server and its
watch-once polling. Without a hook there is also no cc-instance record, so a
live session and a dead one look the same.

## Decision

`ensure-headless` (and a headless spawn into the caller's own session team)
records, under the team lifecycle lock, who uses the team (`run/owner.<team>`:
pid, start time and session id, or `unknown`) and when (`run/activity.<team>`).
It also removes a drain fence left by an earlier owner. Before every watch arm a
bridge asks `internal/worker-should-exit.sh`. It exits when no worker with a live
bridge has unread mail, no turn is running, and either the recorded owner is
positively dead (no live session of the same id, quiet for 60 seconds) or the
team has been quiet for `spawn.idle_timeout` seconds (default 1800, `0`
disables). The watch period (300 seconds) delays both. A team without owner
evidence never exits this way. The decision is taken under the same lock; the
spawn record is removed and `run/stopping.<team>.<name>` makes `ensure-headless`
wait before starting a successor. Reaping, pending teardown and SessionEnd keep
a team whose owner is alive or unknown.
Pending teardown does not despawn a live worker while the team has unread mail,
a running turn or activity in the last 60 seconds. The codex bridge keeps its
busy marker after an assumed turn end until the server confirms it, for at most
`spawn.idle_timeout` (1800 seconds when that is `0`).

## Alternatives considered

- **Require hooks in every worktree.** A missed hook silently leaks again.
- **A central reaper in agmsgd.** agmsgd is optional.
- **Treat a missing cc-instance as dead.** It reaps live sessions without hooks.

## Consequences

- Positive: forgotten workers stop within the idle timeout.
- Negative: history and registrations of a team with an unknown owner are never
  reaped automatically, and its workers stop only by the idle timeout (never
  with `spawn.idle_timeout=0`).
- Negative: a turn silent for longer than that bound cannot be told apart from
  a lost completion signal, so it may be stopped. A lost signal can also delay
  the idle exit to about twice the timeout.
- Neutral: callers must run `ensure-headless` for every worker they are about to
  use; a worker that exited is respawned only then.

## References

- [ADR 0007](0007-session-team-immediate-reap.md)

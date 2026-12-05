---
status: proposed
date: 2026-12-05
---
# Use a private custodian for POSIX supervision

## Context

`SIGCHLD` inheritance and PID reuse threaten custody.
Cleanup and terminal effects require finite, linear bounds.

## Decision

Use a driver-custodian-supervisor-command chain.
The driver sends no numeric signal.
The custodian normalizes and blocks `SIGCHLD` before forking a supervisor, then signals and reaps only its unreaped direct child.
Hold the custodian for the driver's default-action reap.
A complete frame starts a fresh monotonic handoff deadline.
A partial frame retains the semantic deadline.
Accept late `T` and `K`, then send `A` when handoff expires.
Publish once after bounded cleanup.
Bound Linux operations, preserve typed `errno`, and consume lifecycle authorization.

## Alternatives

Driver signals risk PID reuse.
Cooperation alone can't bound an unresponsive supervisor.

## Consequences

Each task adds process/socket overhead.
External reaping fails closed with `ECHILD`.

## Confirmation

Confirm with [driver read](../../t/unit/posix-custodian-read-errors.t), [session read](../../t/unit/posix-session-read-errors.t), [terminal](../../t/unit/posix-terminal.t), and [cleanup](../../t/unit/linux-child-cleanup.t).
Bind the proof to `finish`, `_reap_supervisor`, `_reap_supervisor_after_read_error`, `_guard_session`, `_guard_terminal_release`, `_stop_session_supervisor`, `_reap_adopted`, and `_advance_lifecycle`.
Prove `DriverSignal = empty` and `CustodianSignal(pid)` only for an unreaped direct child.
Counterexamples cover PID reuse, large snapshots, state reuse, terminal exceptions, late requests, stalled handoff, reap spin, and lost `errno`.
Revisit when process handles become available.

---
status: proposed
date: 2026-12-05
---
# Use a private custodian for POSIX supervision

## Context

PID reuse can retarget signals.
Inherited `SIGCHLD` actions can consume children.
Cleanup and terminal effects need finite, linear bounds.

## Decision

Run each task as driver, private custodian, session supervisor, and command.
The driver never sends a numeric process signal.
The custodian defaults and blocks `SIGCHLD`.
The session supervisor unblocks it.
The custodian signals and reaps only its confirmed direct child.
Hold the custodian until the driver's default-action reap.
Publish one terminal frame after bounded cleanup.
Check one deadline around every Linux observation and child operation.
Carry observation `errno` in a typed outcome.
Consume lifecycle authorization at each effect.

## Alternatives

Driver signals risk PID reuse.
Cooperative stopping alone can't bound an unresponsive supervisor.

## Consequences

Each active task adds one process and one socket.
External custodian reaping fails closed with `ECHILD`.

## Confirmation

Confirm with [custodian tests](../../t/unit/posix-custodian.t), [terminal tests](../../t/unit/posix-terminal.t), and [cleanup tests](../../t/unit/linux-child-cleanup.t).
The source-bound proof must establish `DriverSignal = empty` and `CustodianSignal(pid)` only for an unreaped direct child.
Counterexamples cover PID reuse, large snapshots, state reuse, terminal exceptions, and lost `errno`.
Revisit when portable stable process handles become available.

---
status: proposed
date: 2026-12-05
---
# Use a private custodian for POSIX supervision

## Context

Signal-handler inheritance, PID reuse, and missing results threaten ownership.
Cleanup requires finite linear bounds.

## Decision

Use a driver-custodian-supervisor-command chain.
The driver sends no process signal.
Before forking, the custodian blocks the child-exit signal, owns one direct child, and remains until driver reap.
The custodian alone owns the startup protocol deadline after readiness.
The supervisor waits for the start record or channel closure without a timeout.
After exact stop or reap, publish a typed failure before release and exit.
A clean custodian exit never substitutes for a terminal result.
Frames share one monotonic handoff deadline.
Accept late termination requests before aborting an expired handoff.
Bound Linux operations and preserve typed `errno`.

## Alternatives

Driver signals risk PID reuse.
Cooperation can't bound an unresponsive supervisor.

## Consequences

Tasks add process overhead, and external reaping fails closed with `ECHILD`.

## Confirmation

Confirm with [driver read](../../t/unit/posix-custodian-read-errors.t), [session read](../../t/unit/posix-session-read-errors.t), [terminal](../../t/unit/posix-terminal.t), and [cleanup](../../t/unit/linux-child-cleanup.t).
Bind proofs to startup ownership, typed failure publication, exact reap, and release order.
Counterexamples cover PID reuse, duplicate deadlines, dropped results, exceptions, and lost `errno`.
Revisit when process handles can replace PID authority.

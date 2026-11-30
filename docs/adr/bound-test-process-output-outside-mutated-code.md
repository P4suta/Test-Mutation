---
status: proposed
date: 2026-12-01
---

# Bound test process output outside mutated code

## Context

Self-mutation can corrupt process supervision.

## Decision

Keep capture policy under `t/lib`, outside mutable code.
Share one byte budget and monotonic deadline across streams and cleanup.
Block workers until the parent confirms supervisor and worker custody.
Treat POSIX process groups as owned signal targets, not complete descendant containment.
On Linux, register the supervisor as a subreaper before worker creation.
Stop and reap the exact worker, then enumerated adopted children until `ECHILD`, before publishing status.
On macOS, run process-spawning campaigns in a private Linux PID namespace.
Mount source read only and deny network, privileges, host PIDs, and Docker control.
On Windows, assign creation to a non-breakaway Job Object and wait for complete Job drainage.
Retain native storage unless bounded quiescence is confirmed.

## Alternatives

Process-group cleanup misses descendants that create another session.
Containerizing Linux duplicates custody and increases CI cost.

## Consequences

macOS campaign tasks require Docker Desktop.
Reconsider Linux isolation if subreaper checks fail on a supported architecture.

## Confirmation

Test overflow, timeout, interruption, detached sessions, isolation, and native cleanup.
Bind worker release, custody, descendant exhaustion, and release safety to source in Lean.
Check a detached-session counterexample to process-group containment.

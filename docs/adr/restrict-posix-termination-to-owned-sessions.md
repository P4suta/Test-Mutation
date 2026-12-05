---
status: proposed
date: 2026-11-29
---
# Restrict POSIX termination to owned sessions

## Context

A reaped PID can identify another process.
Inherited control endpoints can prevent supervisor EOF.
Terminal publication can precede process cleanup.

## Decision

Start each POSIX task under a dedicated session supervisor.
Partition driver, supervisor, and command endpoints before command start.
Send `READY` after session and Linux custody setup.
Close transferred driver endpoints before sending `START` within a monotonic deadline.
Do not fork the command before `START`.
Place every POSIX command in a validated group and signal it before reaping its leader.
Publish one terminal frame after exact direct-child reaping and verified Linux drainage through `ECHILD`.
Retain the same Linux subreaper across finite retry epochs.
Report non-Linux descendant custody as unavailable.
Keep one selector with identity-based handle ownership.
Retain each workspace until its lease verifies release.

## Alternatives

Post-reap group signals risk PID reuse.

## Consequences

Permanent Linux observation failure retains custody until the isolation deadline.

## Confirmation

Test endpoint partitioning, startup bounds, fragmented frames, exact reaping, cleanup retries, and selector ownership.
Bind startup order, signal targets, terminal cardinality, and retry bounds to Lean counterexamples.
Revisit when supported systems provide stable task handles.

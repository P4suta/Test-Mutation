---
status: proposed
date: 2026-12-01
---

# Bound test process output outside mutated code

## Context

Mutated supervision can corrupt output, timeouts, and cleanup.

## Decision

Keep capture policy under `t/lib`.
Share one byte budget and monotonic deadline across streams and cleanup.
Latch `signal_when` requests until an undefined observation rearms delivery.
Start workers only after the parent confirms supervisor custody.
Use POSIX groups only as owned targets, not descendant containment.
On Linux, make the supervisor a subreaper before workers start.
Reap the worker and adopted children through `ECHILD` before publishing status.
Run macOS campaigns in a private Linux PID namespace.
Mount source read-only and deny network, privileges, host PIDs, and Docker control.
Forward only named campaign controls through Docker's environment copying.
On Windows, use a non-breakaway Job Object and wait for drainage.
Keep native storage until bounded quiescence.

## Alternatives

Groups miss descendants in new sessions.
Linux containers add custody and CI cost.

## Consequences

macOS campaigns require Docker Desktop.
Reconsider Linux isolation if supported architectures can't verify subreaping.

## Confirmation

Test overflow, timeout, interruption, detached sessions, isolation, and native cleanup.
Reject omitted campaign controls and shell-expanded environment values.
Bind latching, rearming, custody, drainage, and release safety to source in Lean.
Reject detached-session and stable-request counterexamples.

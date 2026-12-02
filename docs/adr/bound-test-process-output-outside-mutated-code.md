---
status: proposed
date: 2026-12-01
---

# Bound test process output outside mutated code

## Context

Mutated supervision can corrupt output, timeouts, and cleanup.

## Decision

Keep capture policy under `t/lib`.
Share one byte budget across stdout and stderr.
Use one monotonic deadline for custody startup and capture.
Start cleanup's deadline when cleanup begins.
On Windows, start it after Job stop returns.
Latch `signal_when` requests until `undef` rearms delivery.
Confirm supervisor custody before starting workers.
Use POSIX groups only as owned targets, not descendant containment.
Make the Linux supervisor a subreaper.
Reap workers and adopted children through `ECHILD` before status.
Run macOS campaigns in a private Linux PID namespace.
Mount source read-only.
Deny network, privileges, host PIDs, and Docker control.
Forward only named campaign environment.
Use a non-breakaway Windows Job Object and wait for drainage.
Keep native storage through bounded quiescence.

## Alternatives

Groups miss new-session descendants.
Containers add custody and CI cost.

## Consequences

macOS campaigns require Docker Desktop.
Revisit isolation when supported systems verify subreaping.

## Confirmation

Test overflow, timeout, interruption, detached sessions, isolation, and native cleanup.
Reject omitted campaign controls and shell-expanded environment values.
Bind latching, rearming, custody, drainage, and release safety to source in Lean.
Reject detached-session and stable-request counterexamples.

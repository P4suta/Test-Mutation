---
status: proposed
date: 2026-12-01
---

# Bound test process output outside mutated code

## Context

Mutated supervision can corrupt output, timeouts, and cleanup.

## Decision

Keep capture policy under `t/lib`.
Share stdout and stderr's byte budget.
Use one monotonic custody-and-capture deadline.
Start cleanup's deadline at cleanup, after Windows Job stop.
Latch `signal_when` requests until `undef` rearms delivery.
Confirm custody before starting workers.
Use POSIX groups only as owned targets, not descendant containment.
Make the Linux supervisor a subreaper.
Reap workers and adopted children through `ECHILD` before status.
Run macOS campaigns in a private Linux PID namespace.
Mount source read-only.
Deny network, privileges, host PIDs, and Docker control.
Forward named campaign environment.
Use a non-breakaway Windows Job Object and wait for drainage.
Keep native storage through bounded quiescence.
Keep the [`UnregisterWaitEx` event](https://learn.microsoft.com/en-us/windows/win32/sync/unregisterwaitex) through its signal.
Keep each [`OVERLAPPED`](https://learn.microsoft.com/en-us/windows/win32/api/ioapiset/nf-ioapiset-cancelioex) through canceled I/O completion.
Defer cleanup past the deadline under a native owner.
Retry it at lifecycle boundaries.

## Alternatives

Groups miss new-session descendants.
Containers add custody and CI cost.

## Consequences

macOS campaigns require Docker Desktop.
Revisit isolation when supported systems verify subreaping.

## Confirmation

Test overflow, timeout, interruption, detached sessions, isolation, native cleanup, campaign controls, and environment forwarding.
Bind latching, custody, drainage, and release safety to Lean counterexamples.

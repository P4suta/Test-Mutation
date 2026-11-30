---
status: proposed
date: 2026-11-30
---

# Bound test process output outside mutated code

## Context

Self-mutation can corrupt supervision.

## Decision

Keep capture policy and its bypass gate under `t/lib`, outside mutable code.
Use one byte budget and monotonic deadline.
On POSIX, block signals through registration and keep a session leader as the lifetime token.
Send status through its own pipe, then stop the group after exit, overflow, or deadline.
Retry interrupted [waits](https://man7.org/linux/man-pages/man3/wait.3p.html) within the deadline.
Atomically assign the child to a non-breakaway Windows Job Object.
Capture both outputs concurrently.
Provide bounded input through a delete-on-close file.
End the Job after overflow, deadline, or root exit.
Bound callback removal and stream cancellation from one start time.
Free storage only after callbacks and overlapped operations complete.
If the deadline expires, close the Job.
Keep storage that Windows may still access.

## Alternatives

Production supervision is mutable.
Container quotas lose the verdict.
An unreaped worker hides silent descendants.

## Consequences

Capture has one allowance.
Root exit and interrupted startup preserve authority.
Unquiesced state may remain allocated to avoid blocking or use-after-free.
Require reliable process groups or Job Objects.

## Confirmation

Test overflow, timeout, interruption, isolation, and native cleanup.
Bind budget, ownership, and release safety to source in Lean.

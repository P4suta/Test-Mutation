---
status: proposed
date: 2026-11-30
---

# Bound test process output outside mutated code

## Context

Self-mutation can corrupt production supervision and exhaust the workspace before recording a verdict.

## Decision

Keep capture policy under `t/lib`, outside mutable code.
Share one byte budget and monotonic deadline.
On POSIX, block signals across supervisor `fork` registration, then require a private session handshake.
The confirmed session leader supervises a separate worker and remains the group lifetime token.
Send worker status through a dedicated pipe, then stop the group after worker exit, overflow, or deadline.
Retry interrupted [waits](https://man7.org/linux/man-pages/man3/wait.3p.html) and bound cleanup time.
Assign the child atomically to a non-breakaway Job Object and capture both outputs concurrently.
Provide bounded input through a delete-on-close file.
End the job after overflow, deadline, or root exit.
Reject reachable bypasses statically.

## Alternatives

The production pool is mutable.
A container quota loses the verdict.
An unreaped worker avoids a status protocol but cannot reveal silent descendants.

## Consequences

Capture has one finite allowance.
Root exit and interrupted startup preserve authority.
Reconsider if a target lacks reliable process groups or Job Objects.

## Confirmation

Test overflow, timeout, lifecycle interruption, descendant isolation, and native Windows cleanup.
Bind budget and ownership to source in Lean.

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
On POSIX, block signals across `fork` registration, register the child, restore signals, then require a private session handshake.
Keep the confirmed leader unreaped as a lifetime token until streams close or containment stops its group.
Its identifier cannot be reused before [wait](https://man7.org/linux/man-pages/man3/wait.3p.html), so the confirmed negative group target remains safe after leader exit.
Retry interrupted waits and bound cleanup time.
Assign the child atomically to a non-breakaway Job Object and capture both outputs concurrently.
Provide bounded input through a delete-on-close file.
End the job after overflow, deadline, or root exit.
Reject reachable bypasses statically.

## Alternatives

The production pool is mutable.
A container quota loses the verdict.
A dedicated supervisor adds a status protocol.

## Consequences

Capture has one finite allowance.
Root exit and interrupted startup preserve authority.
Reconsider if a target lacks reliable process groups or Job Objects.

## Confirmation

Test overflow, timeout, lifecycle interruption, descendant isolation, and native Windows cleanup.
Bind budget and ownership to source in Lean.

---
status: proposed
date: 2026-11-30
---

# Bound test process output outside mutated code

## Context

Self-mutation can corrupt production supervision under `lib`.
Nested files or scalars bypass its limit, and workspace exhaustion loses the verdict.

## Decision

Place `BoundedProcessCapture` under `t/lib`.
An unchanged parent drains both pipes concurrently against one shared byte budget and deadline.
Stop retaining bytes after overflow.
On POSIX, the child establishes a dedicated session and sends a private ready handshake.
Terminate its group only when PID, session ID, and group ID agree.
Wait for the exact child and retry [POSIX wait](https://man7.org/linux/man-pages/man3/wait.3p.html) only after interruption.
Move reachable nested commands behind the boundary and reject bypasses statically.
Continue private Linux self-mutation, and require an unchanged Job Object backend on Windows.

## Alternatives

The production pool is mutable, while nested capture bypasses it.
A container quota still loses the verdict, and separate stream budgets double the bound.

## Consequences

Nested commands receive one finite allowance, and signal tests request delivery through the boundary.

## Confirmation

Test overflow, concurrent reads, timeout, exact reap, descendants, and unrelated processes.
Bind budget and ownership to the helper source in Lean, then replay the closed-peer mutant privately.
Revisit before enabling self-mutation without the POSIX backend.

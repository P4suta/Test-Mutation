---
status: proposed
date: 2026-11-30
---

# Bound test process output outside mutated code

## Context

Self-mutation can corrupt production supervision under `lib`.
Nested files or scalars bypass its limit, so workspace exhaustion loses the verdict.

## Decision

Keep capture policy under `t/lib`, outside mutated production code.
Share one byte budget and deadline across both streams, and retain nothing after overflow.
On POSIX, require a private session handshake, target only its confirmed group, and retry the exact [wait](https://man7.org/linux/man-pages/man3/wait.3p.html) after interruption.
On Windows, load the native adapter directly.
Assign the child at creation to a non-breakaway Job Object, capture both outputs concurrently, and provide bounded input through an inherited delete-on-close temporary file.
End the job after overflow, deadline, or root exit.
Reject reachable bypasses statically.

## Alternatives

The production pool is mutable.
A container quota loses the verdict, and separate stream budgets double the allowance.

## Consequences

Nested commands receive one finite allowance.
Windows input cannot block process creation.

## Confirmation

Test overflow, concurrent reads, timeout, exact reap, descendants, and unrelated processes.
Test Windows input, root status, and Job Object cleanup natively.
Bind budget and ownership to source in Lean, then replay the closed-peer mutant privately.

---
status: proposed
date: 2026-12-12
---
# Retry a startup that never sent the start request

## Context

A startup can time out on a loaded machine, and the typed `process-unstartable` error ended the whole run.
The driver sends `S` as the last step of `start`, and only `S` releases the command.

## Decision

`_spawn` retries a `process-unstartable` error that `start` raises, with new pipes, up to `STARTUP_ATTEMPTS` attempts.
Any other error, and the last failure, still ends the run.
The time limit of a retried test counts from its last attempt.

## Alternatives

Ending the run on the first failure keeps the pool unchanged, and it loses a whole measurement to one slow fork.
Retrying inside `start` reuses streams that the driver already closed.

## Consequences

The deadlines of a startup that keeps failing sum to at most 18 seconds instead of 3.
A retry hides one transient failure from the report.

## Confirmation

`t/unit/pool-failures.t` times out one startup and counts one run of the command.
`xt/proofs/PosixDeadlines.lean` proves the single release and the bound.
Reconsider when a failure after `S` needs a retry.

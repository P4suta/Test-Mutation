---
status: proposed
date: 2026-12-18
---

# Wait for an empty Windows test job in the turns of the pool

## Context

`end_job` terminated a job and waited five seconds for it to empty.
Under load the wait passed its bound, and the run ended with an internal error.

## Decision

The pool terminates a job without waiting when the root ends or a test reaches a limit.
Each turn looks again, and the slot stays in use until the job holds no process.
A process that outlives the termination by 60 seconds fails the run with `process-wait-failed`, as on POSIX.
The direct command terminates its job, and its release waits five seconds before a native owner keeps the job.

## Alternatives

A typed error at five seconds still ends a loaded run.
Freeing the slot at termination lets a dying process share a workspace with the next test.

## Consequences

A terminated test lasts until the turn that reads the exit of its root.
A stuck job holds one slot for up to a minute.

## Confirmation

`t/unit/windows-events.t` holds a slot and fails on each bound, and `t/unit/windows-pool.t` empties a real job.
Revisit if Windows hosts report the error.

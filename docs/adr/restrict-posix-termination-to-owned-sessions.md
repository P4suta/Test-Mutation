---
status: proposed
date: 2026-11-29
---
# Restrict POSIX termination to owned sessions

## Context

A reaped PID can identify another process.
A file listing can include an unlocked lease.

## Decision

Start each POSIX task under a supervisor that leads a dedicated session.
The supervisor receives requests through a private socket and signals its own group.
Read reported descriptors without blocking and retry child observation after `EAGAIN`.
Keep signal wake writes nonblocking.
Bound every readiness wait and reobserve the direct child after the bound.
Keep each workspace until the original lease accepts an exclusive lock.
Fail the measurement when cleanup can't verify the lease.
[Superseded descendant lookup](own-every-temporary-file-in-one-workspace-outside-the-project.md)

## Alternatives

`waitid` with `WNOWAIT` leaves the child waitable, so another thread can still reap it before the signal.
[POSIX wait](https://man7.org/linux/man-pages/man3/waitid.3p.html)

Process handles also require evidence of task membership.

## Consequences

Each POSIX task starts one extra process.
An escaped descendant can keep its workspace lease.

## Confirmation

Check exit, timeout, cancellation, reaping, and an escaped lease holder.
Model signal targets and supervisor lifetime in Lean.
Inject false readiness for both descriptors and reject a blocking-read Lean counterexample.
Reject an unbounded lost-wake wait in the Lean counterexample campaign.
Revisit when supported systems provide stable task handles.

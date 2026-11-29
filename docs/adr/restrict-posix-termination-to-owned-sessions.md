---
status: proposed
date: 2026-11-29
---
# Restrict POSIX termination to owned sessions

## Context

A reaped child's PID can identify another process.
A file listing includes processes that opened a lease without locking it.

## Decision

Start each POSIX task under a supervisor that leads a dedicated session.
The supervisor receives requests through a private socket and signals its own group.
Keep workspaces until their original leases can be locked exclusively.
Report a failed measurement if cleanup cannot verify the lease.
[Superseded descendant lookup](own-every-temporary-file-in-one-workspace-outside-the-project.md)

## Alternatives

`waitid` with `WNOWAIT` leaves the child waitable, so another thread can still reap it before the signal.
[POSIX wait](https://man7.org/linux/man-pages/man3/waitid.3p.html)

Process handles also require evidence of task membership.

## Consequences

Each POSIX task starts one additional process.
A descendant outside the group can retain the workspace until it releases the lease.

## Confirmation

Check normal exit, timeout, cancellation, a reaped supervisor, and an escaped lease holder.
Model the signal target and the supervisor lifetime in Lean.
Revisit when supported systems provide stable task handles.

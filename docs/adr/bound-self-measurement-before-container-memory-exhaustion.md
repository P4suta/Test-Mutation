---
status: proposed
date: 2026-12-05
---

# Bound self-measurement before container memory exhaustion

## Context

A 4 GiB measurement cgroup recorded three out-of-memory events and two forced exits.
Its final check would reject the result after the campaign.
A cgroup memory-exhaustion event can't identify which mutant caused the pressure.

## Decision

Apply a 1 GiB soft and hard `RLIMIT_AS` with `prlimit`.
The limit propagates through `fork` and remains across `exec`.
Keep the 4 GiB cgroup as the shared boundary.
A direct supervisor polls the counters and owns the exact child.
Changed or unreadable counters cause bounded stop, exact reap, and report rejection.

## Alternatives

Increasing only the cgroup limit postpones the failure.
Accepting an exit selected by the memory-exhaustion handler as a mutant failure is unsound.

## Consequences

A single process can't consume the container allowance.
Shared memory exhaustion remains possible, and any event invalidates the report.
The process budget becomes part of the Linux mutation contract.
Reconsider the limit when a maintained clean test reaches it or the worker count changes.

## Confirmation

Test a failed over-limit allocation with `oom_killed=false`.
Test live counter changes, bounded termination, and source-bound proof rules.

## Sources

Linux documents [`RLIMIT_AS` and resource-limit inheritance](https://man7.org/linux/man-pages/man2/getrlimit.2.html).
Linux documents [`memory.events` and cgroup memory-exhaustion behavior](https://www.kernel.org/doc/html/latest/admin-guide/cgroup-v2.html).

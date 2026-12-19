---
status: proposed
date: 2026-12-18
---

# Bound every capture of the pool

## Context

`Pool::capture` ran the probes of the driver without a deadline or a byte bound.
A blocked child held a run before its baseline, and endless output grew the memory of the driver.

## Decision

Every task of the pool carries a deadline and a byte bound, and its type rejects a task without them.
A capture gets 600 seconds, the default deadline of a test of the unmodified run, and 256 MiB, the output limit of a test.
Its result reports `timed_out` and `overflowed`, and each caller treats either as a failure of its probe.
The probe of the configuration modules then lists no module, so their reads keep the inputs unknown.

## Alternatives

Passing the configured deadline into each probe changes four signatures for a bound that no probe nears.
A bound on one probe leaves the other three open.

## Consequences

A probe that runs longer than ten minutes fails.

## Confirmation

`t/unit/pool-capture.t` reaches both bounds, `t/unit/windows-events.t` reaches the deadline on the Windows back end, and a test of each caller covers both.
Revisit if a supported project needs a longer probe.

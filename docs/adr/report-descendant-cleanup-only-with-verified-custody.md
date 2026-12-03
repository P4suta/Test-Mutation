---
status: proposed
date: 2026-12-03
---

# Report descendant cleanup only with verified custody

## Context

An interrupt handler can write its marker before exiting.
Outer capture can still stop a leaked descendant, so the marker alone can't certify cleanup.
This decision extends [bounded capture](bound-test-process-output-outside-mutated-code.md).

## Decision

Expose `descendant_cleanup_signals` as `undef` or a non-negative integer.
`undef` means capture lacks verified Linux subreaper custody.
Under verified custody, count successful supervisor `KILL` requests and drain adopted children through `ECHILD`.
Publish the count atomically with worker status and preserve it through parsing, completion, and the capture result.
Zero means no supervisor cleanup intervention.
Encode unobserved cleanup as `U`.
Reject missing or malformed observations under verified custody.
Require the Linux interrupt end-to-end test to observe zero.

## Alternatives

Always returning zero simplifies callers but conflates unobserved cleanup with verified absence.
A post-run process scan races with process exit and can't attribute intervention.

## Consequences

Callers must distinguish `undef` from zero.
The internal status record gains a cleanup field.
Revisit the optional observation if every supported platform gains equivalent custody.

## Confirmation

Unit and isolation tests cover unknown, zero, positive, and malformed observations.
Lean counterexamples reject uncounted signals, dropped observations, and premature publication.

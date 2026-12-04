---
status: proposed
date: 2026-12-03
---

# Report descendant cleanup only with verified custody

## Context

An interrupt marker can precede exit while outer capture later stops a leaked descendant, so the marker can't certify cleanup.
Under permanent observation failure, native process groups can't both return within a fixed bound and preserve detached-descendant custody.
This decision extends [bounded capture](bound-test-process-output-outside-mutated-code.md).

## Decision

Expose `descendant_cleanup_signals` as `undef` or a non-negative integer.
`undef` means verified Linux subreaper custody was unavailable.
With custody, count successful post-worker direct-child `KILL` requests.
Zero means no successful request.
Keep the guardian, custody, and count across bounded retries until `waitpid` reports `ECHILD`.
Then publish one parsed status/count/retry record.
The ordering applies to exposed values, not operating-system write atomicity.
Encode unknown as `U` and reject malformed, oversize, or custody-mismatched records.
Native liveness assumes eventual observation recovery.
A verified PID namespace or cgroup provides the hard outer deadline.

## Alternatives

Always returning zero conflates unknown cleanup with verified absence.
Forcing the supervisor group can release detached descendants from custody.

## Consequences

Callers distinguish `undef` from zero, and retries can extend guardian lifetime.
Revisit the optional observation if every supported platform gains equivalent custody.

## Confirmation

Tests and Lean counterexamples cover values, retries, ranges, custody, malformed records, and publication order.

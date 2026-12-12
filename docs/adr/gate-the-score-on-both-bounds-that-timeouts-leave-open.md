---
status: proposed
date: 2026-12-12
---
# Gate the score on both bounds that timeouts leave open

## Context

`Timeout` stays outside the score, so 9 killed mutants and 1 timeout passed `--min-score 95`, although the timeout may hide a survivor.

## Decision

The lower bound counts every timeout as undetected, and the upper bound as detected.
The gate passes when the lower bound meets the threshold, fails when the upper bound misses it, and otherwise ends as `inconclusive`.
The reported score keeps its definition.
A merge without its own threshold refuses shards that record different ones.

## Alternatives

Counting timeouts as undetected reports failures that no observation supports.
Counting them as detected, or the status quo, passes the example.

## Consequences

A run whose timeouts straddle the threshold exits with status 4.

## Confirmation

`t/unit/result.t`, `t/contract/invariants.t`, and `t/unit/merge.t` check each outcome, and `xt/proofs/Outcome.lean` proves both bounds for the source.
Reconsider when a run can decide a timeout.

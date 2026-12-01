---
status: proposed
date: 2026-12-01
---

# Repeat an interrupted cache verification sample

## Context

Cached runs verify a rotating sample before publishing reused verdicts.
Process-clock sampling lost interruption state, split invalidation retained known-bad verdicts, and late outcomes could delete replacement content.

## Decision

Persist a sequence and pending sample in SQLite.
Bind each sample to a digest of verdict, baseline, and build bytes read under the writer transaction.
For stable inventory and content, consecutive sorted-ring windows cover all identifiers within one rotation.
Replay interruption state.
Accept agreement only for a complete identifier set and matching pending sequence and generation.
Atomically invalidate a mismatching generation, even after agreement.
Retry stale generations without cache.
Events publish a token and identifiers.
Live diagnostics show at most eight.

## Alternatives

Hash-ranking lacks bounded coverage.
Persisted generation counters must cover every checkpoint writer.
Content hashing covers all writers with a linear read.

## Consequences

Mismatch dominates agreement for one generation.
Digest equality assumes collision resistance.
Sequence comparison avoids that assumption.
The unreleased API replaces seed fields without adapters.
Schema-one cache content remains readable, but decoding discards old pending state.

## Confirmation

Tests cover rotation, interruption, completeness, rollback, concurrency, diagnostics, and resumption.
The proof gate checks transitions.
Revisit if hashing affects warm-run latency.

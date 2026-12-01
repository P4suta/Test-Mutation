---
status: proposed
date: 2026-12-01
---

# Repeat an interrupted cache verification sample

## Context

Cached runs verify a rotating sample before publishing reused verdicts.
Process-clock sampling lost interruptions, split invalidation retained bad verdicts, and late outcomes could delete replacements.

## Decision

Persist each sequence and pending sample in SQLite.
Bind each sample to a digest of verdict, baseline, and build bytes read under an immediate transaction.
For stable content, sorted-ring windows cover every identifier within one rotation.
Replay interruption state.
Accept agreement only for complete identifiers and a matching sequence and generation.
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

Tests cover rotation, interruption, completeness, rollback, two-process concurrency, diagnostics, and resumption.
The proof gate checks the cache transitions and their source bindings.
Revisit if hashing affects warm-run latency.

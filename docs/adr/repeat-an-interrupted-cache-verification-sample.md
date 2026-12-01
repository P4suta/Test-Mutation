---
status: proposed
date: 2026-12-01
---

# Repeat an interrupted cache verification sample

## Context

Cached runs verify a rotating sample before publishing reused verdicts.
Clock sampling lost interruptions, split invalidation retained bad verdicts, and late outcomes could delete replacements.

## Decision

Persist each sequence and pending sample in SQLite.
Read reusable verdicts and their content generation from one SQLite snapshot.
Hash verdict, baseline, and build bytes into the generation.
Require verification start to match the snapshot generation.
Reject stale starts without state changes, then retry without cache.
Stable sorted-ring windows cover every identifier within one rotation.
Replay interruption state.
Accept agreement only for complete identifiers and a matching sequence and generation.
Atomically invalidate a mismatching generation, even after agreement.
Events publish a token and identifiers.

## Alternatives

Hash-ranking lacks bounded coverage.
Counters must cover every writer.
Content hashing covers all writers with a linear read.

## Consequences

Mismatch dominates agreement for one generation.
Digest equality assumes collision resistance.
Sequence comparison avoids that assumption.
Schema-one content remains readable, but decoding discards old pending state.

## Confirmation

Tests cover rotation, interruption, completeness, rollback, interleaving, concurrency, diagnostics, and resumption.
The proof gate checks the cache transitions and their source bindings.
Revisit if hashing affects warm-run latency.

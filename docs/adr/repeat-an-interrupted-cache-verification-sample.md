---
status: proposed
date: 2026-12-01
---

# Repeat an interrupted cache verification sample

## Context

A cached run verifies a rotating sample before trusting reused verdicts.
The previous process and clock seed made an interrupted sample irreproducible.

## Decision

Store a pending sample and increasing sequence in SQLite.
Derive its seed from the sequence and reusable inventory.
Reuse the pending identifiers while that inventory is unchanged.
Clear them only after every fresh comparison finishes.
Publish the seed and identifiers before measurement starts.

## Alternatives

A fixed seed weakens rotation.
A longer deadline or retry hides the interruption.
A seed alone loses the exact sample after a concurrent inventory change.

## Consequences

Successful verification advances the sequence.
Interruption preserves the sample for the next run.
Concurrent readers of one pending state verify one sample.

## Confirmation

Tests cover interruption, completion, inventory replacement, stale completion, and resumption.
Revisit the protocol if cache verification moves outside the SQLite store.

## Related decisions

[Reuse verdicts by the inputs that produced them](reuse-verdicts-by-the-inputs-that-produced-them.md)

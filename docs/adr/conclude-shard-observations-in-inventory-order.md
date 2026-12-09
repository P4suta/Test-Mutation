---
status: proposed
date: 2026-11-27
---

# Conclude shard observations in inventory order

## Context

The [merge](merge-shard-reports-only-as-one-complete-run.md) requires one inventory order.
Splitting duplicate Fold mutants changes the score.
Equal deparsed code can hide different compile-time data.

## Decision

Store test observations and compiler comparisons per mutant.
Fingerprint sources, tests, execution settings, interpreter, and dependencies.
Identify an external compiler input by its observed logical path and digest its current physical target.
Require identified inputs and a known protocol when reusing or merging observations.
Compare matching bindings by content and match the driver's parser dependency versions.
Verify copied inputs, exclude unchanged reports, and fingerprint linked reports.
Interleave shards in verified inventory order.
Keep each source's first undetected mutant per compiled digest.

## Alternatives

File-based shards can overload one worker.
Recompilation requires the original environment.
Physical-target identity hides link retargeting.

## Consequences

Merge verified reports offline.
Older reports remain readable.
Use an unsplit run when compiler inputs remain unknown.
Retargeting one binding changes its content, while distinct aliases remain distinct bindings.

## Confirmation

Compare verdicts, reasons, scores, and exits across modes.
Reject reordered inventories and incompatible inputs.
Retarget file links, directory links, and Windows reparse points without changing their logical bindings.
Revisit when compiler inputs gain non-path identities.

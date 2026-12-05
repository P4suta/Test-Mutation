---
status: proposed
date: 2026-12-05
---

# Publish report formats as one locked transaction

## Context

Independent renames can expose mixed report generations.
[Advisory locks](https://perldoc.perl.org/functions/flock) require authenticated ownership and cooperating readers.
Publication can fail during installation, rollback, cleanup, or release.

## Decision

Return `Acquired`, `Busy`, or `Failed` from acquisition.
A private registry binds each opaque capability to one exclusive live handle and output directory identity.
Reject forged, released, shared, and foreign capabilities.
Close all stages before replacing stable paths.
Return `Committed`, `Unchanged`, or `Indeterminate` with distinct fault roles.
Release before reporting the primary failure and retain secondary context.
Locked readers hold one shared parent lock through inspection and release it on every path.

## Alternatives

Sequential replacement permits mixed generations.
A generation pointer changes paths and links.

## Consequences

Cooperating readers observe one generation.
Backups preserve paths but add recovery failures.

## Confirmation

Inject every transaction and release fault.
Reject invalid capabilities and source counterexamples.
Model fault roles and production predicates in Lean.
Give the complete counterexample gate a measured 300-second budget.
Use `set -eu` and immediate checker failure to expose individual errors before timeout.
Reconsider if generation pointers become compatible.

---
status: proposed
date: 2026-12-05
---

# Publish report formats as one locked transaction

## Context

Independent renames expose mixed report generations.
[Advisory locks](https://perldoc.perl.org/functions/flock) require cooperating participants.
Replacement and file links can detach locked names or misplace bytes, and `fork` inherits descriptors.

## Decision

Bind each capability to a live handle, directory identity, mode, and issuer PID.
Each stage carries its logical path and resolved destination.
Authorize the logical parent under the locked identity and require the re-resolved staged destination.
Reject forged, expired, shared-for-write, foreign-process, or identity-mismatched capabilities.
Close stages, install formats, classify faults, release, then report.
Shared-lock readers validate identity around inspection.
Forbid `fork` within CLI lock scopes.

## Alternatives

Generation pointers change public paths.
Rejecting external file-link targets breaks the contract.
Locking resolved parents adds ordering yet misses direct external readers.

## Consequences

Readers see one generation or rejection, except complete files of both after an `Indeterminate` outcome.
Linked outputs update external targets only while their logical bindings persist.
Noncooperating target writers remain uncoordinated.
Merge inputs need listable parents.

## Confirmation

Test external targets, forged paths, retargeted links, inherited descriptors, and transaction faults.
Prove coherent observations and reject missing identity, partial installation, and forked authority.
Revisit for portable handle access or cross-directory coordination.

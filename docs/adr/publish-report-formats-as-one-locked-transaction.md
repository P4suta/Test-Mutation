---
status: proposed
date: 2026-12-05
---

# Publish report formats as one locked transaction

## Context

Independent renames can expose mixed report generations.
[Advisory locks](https://perldoc.perl.org/functions/flock) require cooperating participants.
Replacement and file links can detach locked names or place bytes elsewhere, and `fork` inherits descriptors.

## Decision

Bind each capability to a live handle, directory identity, mode, and issuer PID.
Each stage carries its logical path and resolved destination.
Authorize the logical parent under the locked identity, then re-resolve and require the staged destination.
Reject forged, expired, shared-for-write, foreign-process, or identity-mismatched capabilities.
Close stages, install formats, classify faults, release, then report.
Readers validate identity before and after inspection under a shared lock.
Forbid `fork` within CLI lock scopes.

## Alternatives

Generation pointers change public paths.
Rejecting external file-link targets breaks the existing contract.
Locking resolved parents adds ordering and cannot coordinate direct external readers.

## Consequences

Participants observe one generation or rejection.
A linked output updates its external target only while the logical path retains the staged binding.
Noncooperating target writers remain uncoordinated.

## Confirmation

Test external targets, forged paths, retargeted links, inherited descriptors, and transaction faults.
Prove coherent observations and reject missing identity, partial installation, forked authority, and in-scope forks.
Revisit for portable handle access or cross-directory coordination.

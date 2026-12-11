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
Accept each stage only under the locked identity of its logical parent and its re-resolved destination.
Close stages, mark the directory, install formats, classify faults, release, then report.
Clear the mark after a commit or a complete rollback.
Shared-lock readers validate identity around inspection.
Forbid `fork` within CLI lock scopes.

## Alternatives

Generation pointers change public paths.
Rejecting external file-link targets breaks the contract.
Locking resolved parents misses direct external readers.

## Consequences

Readers see one generation or refuse a marked directory.
The mark survives process death, not power loss.
Linked outputs update targets only while their bindings persist.
Noncooperating target writers remain uncoordinated.
Merge inputs need listable parents.

## Confirmation

Test external targets, forged paths, retargeted links, inherited descriptors, and transaction faults.
Prove that no publication prefix shows mixed reports, and reject missing identity, partial installation, and forked authority.
Revisit for portable handle access or cross-directory coordination.

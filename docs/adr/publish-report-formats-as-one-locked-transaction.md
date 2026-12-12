---
status: proposed
date: 2026-12-05
---

# Publish report formats as one locked transaction

## Context

Independent renames expose mixed report generations.
[Advisory locks](https://perldoc.perl.org/functions/flock) require cooperating participants.
Replacements and links can detach locked names or misplace bytes, and `fork` inherits descriptors.

## Decision

Bind each capability to a live handle, directory identity, mode, and issuer PID.
Accept stages only under their logical parent's locked identity and re-resolved destination, never the mark.
Close stages, mark the directory, install formats, classify faults, release, then report.
Commits and complete rollbacks clear their mark, but an earlier mark needs every report replaced.
Shared-lock readers validate identity around inspection.
Forbid `fork` within CLI lock scopes.

## Alternatives

Generation pointers change public paths.
Rejecting external file-link targets breaks the contract.
Locking resolved parents misses direct external readers.

## Consequences

Readers see one generation or refuse marked directories; skipped formats keep earlier commits.
The mark survives process death, not power loss.
Linked outputs follow their current bindings.
Noncooperating target writers remain uncoordinated.
Merge inputs need listable parents.

## Confirmation

Test external targets, forged paths, retargeted links, inherited descriptors, and transaction faults.
Prove no publication prefix shows mixed reports, and reject missing identity, partial installation, and forked authority.
Revisit for portable handle access or cross-directory coordination.

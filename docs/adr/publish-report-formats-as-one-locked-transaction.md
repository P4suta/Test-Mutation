---
status: proposed
date: 2026-12-05
---

# Publish report formats as one locked transaction

## Context

Separate JSON, HTML, and receipt renames can expose mixed measurements.
[Perl locks are advisory](https://perldoc.perl.org/functions/flock).
Windows uses the directory identity from [Coordinate Windows report readers and writers](coordinate-windows-report-readers-and-writers.md).

## Decision

Represent each lock attempt as `Acquired`, `Busy`, or `Failed`.
Close every requested format and its receipt before changing stable paths.
Under one exclusive directory lock, back up owned targets, install all stages, and restore backups after failure.
Report success only after installation and lock release.
A completed rollback certifies no mixed generation.
An unrecovered rollback reports an indeterminate generation and retains unrestored backups.

## Alternatives

Sequential replacement permits partial publication.
A generation pointer is simpler but changes stable paths and link behavior.
Replacing the directory would move unrelated files.

## Consequences

Cooperating readers observe one complete generation.
Unrelated processes may ignore the lock.
Backups add failure cases while preserving links, modes, receipts, and Windows close-before-rename behavior.
[File::Temp already opens binary handles](https://perldoc.perl.org/File::Temp#BINMODE).

## Confirmation

Inject every write, close, backup, install, rollback, receipt, acquisition, and release failure.
Check prior generations on POSIX and Windows.
Prove complete success and unchanged `Busy` or `Failed` states.
Reconsider when the public contract permits a generation pointer.

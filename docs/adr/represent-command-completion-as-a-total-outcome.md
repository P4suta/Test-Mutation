---
status: proposed
date: 2026-12-05
---

# Represent command completion as a total outcome

## Context

`mutation exec` used a raw wait tuple from separate POSIX and Windows branches.
A dropped branch result became `undef` before workspace cleanup and hid the command's actual completion.

## Decision

Normalize every platform result to one finite outcome before leaving the workspace callback.
The variants are `Exited(status)`, `Signaled(signal)`, and `LaunchFailed(missing, reason)`.
Run workspace cleanup for every variant and every callback failure.
Map the outcome to a public exit status or typed launch error in one exhaustive function.
Select the platform adapter independently from the mapping.

## Alternatives

Raw wait tuples expose encoding details and allow platform branches to omit a value.
Platform-specific public mappings can drift.

## Consequences

Linux tests can exercise a fake Windows adapter.
Native Windows tests still verify process creation and job cleanup.

## Confirmation

Test exit zero, another exit, a signal, missing and denied launches, callback failure, and `undef`.
Check cleanup ordering separately from result mapping.
Prove that every outcome maps to exactly one public result.

## Sources

Perl documents [`system` wait status](https://perldoc.perl.org/functions/system).
POSIX documents [`waitpid`](https://pubs.opengroup.org/onlinepubs/9799919799/functions/waitpid.html).

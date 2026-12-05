---
status: proposed
date: 2026-12-05
---

# Publish report formats as one locked transaction

## Context

Independent renames can expose mixed report generations.
[Advisory locks](https://perldoc.perl.org/functions/flock) require authenticated, cooperating participants.
Path replacement can detach a pathname from its locked inode, and `fork` inherits the descriptor.

## Decision

Bind each opaque capability to its live handle, directory identity, mode, and issuer PID.
Reject forged, released, shared-for-write, foreign-process, and identity-mismatched capabilities.
Close all stages, install every format, classify transaction faults, and release before reporting.
Readers hold a shared lock and validate pathname identity before and after inspection.
Do not fork within CLI lock scopes.

## Alternatives

Generation pointers change public paths, while portable handle-relative directory reads are unavailable.

## Consequences

Cooperating participants observe one generation or a rejected observation.
Checks detect stable replacement but cannot exclude noncooperating ABA that restores the identity between checks.
Children cannot use inherited capabilities, although their descriptors retain the kernel lock until exit.

## Confirmation

Process tests cover replacement, fork authority, inherited descriptor lifetime, and transaction faults.
Lean proves coherent observations and rejects missing identity, partial installation, forked authority, and in-scope fork counterexamples.
Run the counterexample gate with immediate failure and a measured 300-second limit.

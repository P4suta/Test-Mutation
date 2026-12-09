---
status: proposed
date: 2026-12-06
---

# Store publication lock state in the clone-skipped capability

## Context

Creating a Windows Perl thread raised an access violation with live and released publication locks.
A field hash stored lock state and [updated its keys after cloning](https://perldoc.perl.org/Hash::Util::FieldHash#How-field-hashes-work).
In the new interpreter, references to skipped locks point to unblessed, undefined scalars under [Perl's cloning rules](https://perldoc.perl.org/perlmod#Making-your-module-threadsafe).

## Decision

Store the handle, directory identity, mode, and issuer PID in the lock that opts out of cloning with `CLONE_SKIP`.
Validate a private seal and a weak reference to the issuing object before using the state.
Keep the existing handle, directory, mode, and process checks.

## Alternatives

Dropping one lock reference leaves other registered locks on the clone path.
A registry keyed by reference address needs explicit handling during cloning and destruction.

## Consequences

Dropping the last reference to a lock releases its handle.
Code in the issuing interpreter can inspect the object's representation.
Revisit the design if an extension needs to transfer locks between interpreters.

## Confirmation

Run the Windows thread test with live and released locks.
Require the proof checks to reject registry storage, a strong owner reference, cloning, and missing owner, seal, or process identity checks.

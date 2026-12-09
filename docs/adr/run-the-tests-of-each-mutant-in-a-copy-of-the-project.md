---
status: proposed
date: 2026-11-23
---
# Run the tests of each mutant in a copy of the project

## Context

[Rechecks](recheck-the-tests-when-the-mutants-change-the-project.md) can leave stray files, and broken tests can hide verdicts.
A library lost 67 of 881 verdicts.

## Decision

Private project copies exclude `.git`, work, cache, report, and verified published-output paths, while linking `local`.
Copy policy follows execution topology, not the `--in-place` measurement setting.
`mutation exec` always uses a private copy.
The unmodified run uses it.
Each job then works in its own copy of the result.
After every mutant, the run compares that copy with its recorded state and restores a changed one.
`--in-place` keeps the recheck.

## Alternatives

One shared copy protects the project but lets changes mislead later mutants.
Direct execution leaves files behind and loses verdicts.

## Consequences

Runs pay for one copy per job and one comparison per mutant.
Absolute paths, symbolic links, and `local` can still lead outside.
Tests needing repository data fail in copy mode and receive `--in-place` guidance.

## Confirmation

`t/unit/job-copy.t` checks private bytes and modes.
`t/unit/original-state.t` checks that private copies expose ordinary inputs and hide tool state.
`t/e2e/unmodified-pass.t` verifies restored test state.
Reconsider when copying costs more than testing.

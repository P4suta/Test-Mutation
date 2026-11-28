---
status: proposed
date: 2026-11-29
---

# Record compiler inputs before loading the deparser

## Context

On Strawberry Perl, `B::Deparse` loads `Config`, which loads six distribution modules before the source compiles.
The same modules can also be dependencies of the program.

## Decision

Run the compiler input observer as a generation-specific [Perl compiler backend](https://perldoc.perl.org/O).
At the end of compilation, record the inputs and delegate deparsing to the selected interpreter's `B::Deparse`.
Syntax-only tasks use Perl's `-c` switch and the same observer.

## Alternatives

Filtering known modules would discard genuine dependencies when the program loads them.
A separate syntax check would execute the program's compile-time code twice.

## Consequences

Each comparison uses one interpreter process.
Modules loaded by the source or its compiler switches remain visible when the observer records the inputs.

## Confirmation

Compare standard deparser output and diagnostics for valid and rejected programs on the default and an alternate Perl.
Check the input record when only the deparser loads a distribution module and when the program explicitly loads it.
Revisit the backend if the selected Perl produces different code or diagnostics.

---
status: proposed
date: 2026-12-17
---

# Treat the configuration modules of the interpreter as core

## Context

On portable Strawberry Perl, `Config` loads `Portable` from the vendor library, and `Portable` reads `portable.perl`.
`lib`, `Errno`, and `B::Deparse` load `Config`, so most compilations showed a read and kept unknown inputs.

## Decision

Before the baseline, the driver starts the selected interpreter once and loads `Config`.
It lists the modules that `Config` adds from the core and vendor libraries.
Like a core module, a listed module adds no read operand and no mark, so the inputs stay known and the code comparable.

## Alternatives

Loading `Config` in the observer recorded modules that only the observer loaded.
Keeping the read or the mark leaves reuse, same-code exclusion, or shard merges unavailable on a portable Perl.

## Consequences

The run key omits the files that listed modules read, such as `portable.perl`.
A module that `Config` loads from another directory keeps its read and its mark.
Each run starts one more interpreter.
A probe past a bound lists no module, and those reads keep the inputs unknown.

## Confirmation

`t/unit/compile-reads.t` covers both directories, and a portable Perl reuses each verdict.
Revisit if a listed module reads a file that changes a compilation.

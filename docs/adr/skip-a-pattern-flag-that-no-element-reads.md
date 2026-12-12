---
status: proposed
date: 2026-12-12
---
# Skip a pattern flag that no element reads

## Context

[perlre](https://perldoc.perl.org/perlre#Modifiers) lets `m` change only `^` and `$`, and `s` only `.`.
Removing either from a pattern without them leaves the compiled program unchanged, so no test can detect the mutant.

## Decision

`Test::Mutation::Syntax::PatternFlags` marks an `m` or `s` of a match or substitution unread when fixed tables know every token of its pattern and none reads the flag.
`regex-flag` yields no mutant there.
An unknown token, a modifier that sets or resets either flag, or an escaped delimiter other than `/` reads both.
`qr` keeps its flags, because its string shows them.

## Alternatives

`i` stays, because a sound table would follow Unicode folds such as `ß` to `ss`.
Comparing `re Debug` programs during the analysis covers every flag but compiles each pattern twice per flag.

## Consequences

Fewer `regex-flag` mutants, so scores can rise.
A new table entry needs a Lean leaf and an assumption case.

## Confirmation

[Measurement proofs](../measurement-proofs.md#pattern-flags) show that an unread flag keeps every match and bind the tables.
`t/assumptions/pattern-flags.t` compares the programs and matches of generated patterns.

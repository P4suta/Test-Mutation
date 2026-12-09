---
status: proposed
date: 2026-12-05
---

# Select filesystem adapters from the active Perl platform

## Context

Native source discovery used `$^O`, while build freshness used `$Config{osname}`.
Perl normally gives both names the same value, but simulation can separate them.
A simulated Windows source then used the POSIX clock, hiding the Windows matrix from Linux tests.

## Decision

Use `$^O` to select runtime adapters.
Keep `%Config` for toolchain values such as `make` and `dlext`.
Read Windows filesystem snapshots in an effect adapter.
Decide freshness with a pure total function.
A product is current when both snapshots exist and its time is at least as recent as the input.

## Alternatives

Separate authorities preserve runtime behavior but block host-independent tests.

## Consequences

Source selection and clocks follow one platform value.
Linux tests cover the Windows matrix with fixed snapshots, while native Windows tests verify the adapter.
Reconsider the authority when an adapter must distinguish platforms that share one `$^O` value.

## Confirmation

Check snapshot availability, timestamp order, and contradictory clocks under simulated `MSWin32`.
Prove `current(c, i)` if and only if `present(c) ∧ present(i) ∧ modified(c) ≥ modified(i)`.

## Sources

Perl documents [`$^O`](https://perldoc.perl.org/variables#$%5EO) as the operating-system name of the active Perl build.
Perl documents [`Config`](https://perldoc.perl.org/Config) as access to the interpreter's configuration information.

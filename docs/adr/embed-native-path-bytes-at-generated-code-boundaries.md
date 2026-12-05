---
status: proposed
date: 2026-12-05
---

# Embed native path bytes at generated-code boundaries

## Context

Perl paths can be byte strings or character strings.
Generated observers embed the driver and workspace paths as hexadecimal literals.
UTF-8 encoding every character string selects the wrong Windows ACP bytes.

## Decision

Use one native-path boundary for generated code.
On POSIX, preserve byte strings and UTF-8 encode character strings.
On Windows, preserve native byte strings and encode characters with the active ANSI code page.
Reject characters that the code page cannot represent.
Build generated literals by packing the resulting bytes from hexadecimal.
Keep canonical UTF-8 trace identities separate from filesystem bytes.

## Alternatives

Embedding Perl scalar storage leaks representation flags into generated code.
UTF-8 everywhere names different Windows files under non-UTF-8 code pages.

## Consequences

The runner and witness generator share one conversion.
Windows paths retain ACP round trips, and POSIX byte paths remain unchanged.

## Confirmation

Test fixed byte oracles for POSIX, CP932, CP1252, and CP65001.
Test rejection of an unrepresentable character.
Evaluate each generated literal and compare its bytes with the boundary result.

## Sources

Perl documents [the character-string model](https://perldoc.perl.org/utf8).
Encode documents [strict conversion failures](https://perldoc.perl.org/Encode#Handling-Malformed-Data).
Win32 documents [the active code page](https://perldoc.perl.org/Win32).

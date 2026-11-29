---
status: proposed
date: 2026-11-29
---

# Normalize Windows paths before encoding

## Context

CP932 encodes `U+30BD` as `0x83 0x5C`.
A byte-level separator operation can split the character.
That can change the settings file, search directory, or report selected by a measurement.
[Perl Win32 reference](https://perldoc.perl.org/Win32)

## Decision

Decode Windows paths before computing absolute paths, parents, names, or path relationships.
Encode the result for Perl filesystem calls.
Write human-readable report paths as characters.
Stage a module that the generated shim and compiler observer can load on Perl 5.10.
Use the driver's code page when an older target lacks `Win32::GetACP`.
[Win32 code page API history](https://metacpan.org/release/JDB/Win32-0.45/changes)

## Alternatives

Wide Windows calls can represent the full path.
Perl's built-in filesystem operations use its filesystem encoding.
Byte-level path calculations can mistake part of a filename for a separator.

## Consequences

The generated Windows observer carries a path module.
An undecodable path makes its compiler-input observation unavailable for cache reuse.
Revisit the design if all supported Perl builds offer wide filesystem operations.

## Confirmation

Check CP932 filenames at the end of a directory component.
Exercise settings, reports, cache keys, and compile inputs with those paths.
Verify the generated observer on Perl 5.10.
Verify the installed driver on native Windows.

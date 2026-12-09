---
status: proposed
date: 2026-12-06
---

# Inherit the Windows Unicode environment

## Context

A Perl process can use UTF-8 for Windows paths and a different C locale for case conversion.
On Windows, Perl uppercases the bytes of each environment key before the driver receives them.
Copying `%ENV` back into the process can lose a variable that a parent set by its Unicode name.
[Perl environment keys](https://github.com/Perl/perl5/blob/v5.42.3/hv.c#L716-L731)

## Decision

Read the Windows Unicode environment block when preparing a child process.
Apply task overrides to the child's environment and limit temporary changes to the variables that need them.
Use the Windows ordinal comparison to match and sort names while preserving their spelling.
[Environment blocks](https://learn.microsoft.com/en-us/windows/win32/procthread/changing-environment-variables) [Ordinal comparison](https://learn.microsoft.com/en-us/windows/win32/api/stringapiset/nf-stringapiset-comparestringordinal)

## Alternatives

Decoding Perl's environment with the active Windows code page can't recover bytes changed during case conversion.

## Consequences

Each Windows launch obtains and frees one native snapshot.

## Confirmation

Read a Unicode variable from PowerShell in a child launched by `mutation exec` under an English C locale.
Revisit the native snapshot if Perl exposes the original Unicode entries.

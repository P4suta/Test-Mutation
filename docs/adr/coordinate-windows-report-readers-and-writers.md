---
status: proposed
date: 2026-11-29
---

# Coordinate Windows report readers and writers

## Context

Readers must see reports and their digests together.
Windows rejects byte-range locks on directory handles.
Scanning a read-only project must leave its files untouched.

## Decision

Identify the directory by its volume and file ID.
Readers open a named event and a writer creates a named mutex under the same name.
Windows accepts additional event handles and rejects a different object type.
A writer that finds an existing mutex closes its extra handle and waits.
Closing the last handle releases the name even when a process exits.
Microsoft documents both [events](https://learn.microsoft.com/en-us/windows/win32/api/synchapi/nf-synchapi-createeventw) and [mutexes](https://learn.microsoft.com/en-us/windows/win32/api/synchapi/nf-synchapi-createmutexw).

## Alternatives

A lock file in every scanned directory needs write permission and changes the inputs.
Denying directory sharing through a file handle can also block ordinary directory enumeration.

## Consequences

Processes coordinate across path aliases and logon sessions.
Separate machines using a network share have separate kernel namespaces.
Revisit the design if users need concurrent report publication across Windows machines.

## Confirmation

Use two processes to check shared reads, exclusive writes, independent directories, and release after process exit.
Check that failed publication releases the lock and leaves ordinary project files intact.

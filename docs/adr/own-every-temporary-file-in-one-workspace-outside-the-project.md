---
status: proposed
date: 2026-11-26
---
# Own every temporary file in one workspace outside the project

## Context

Measurements must support read-only checkouts.
Tests can leave background processes and altered files.

## Decision

Keep the reference tree, job slots, and task files in one private directory outside the checkout.
On Windows, create the directory with a protected access control list that grants the calling user full control over its contents.
Preserve the checkout basename for tests that inspect it.
Reclaim marked workspaces after their exclusive lock expires, except those retained by `--keep-work`.
Identify escaped descendants by an inherited shared lock.
Discard unrestorable slots and report their verdicts as inconclusive.

## Alternatives

Project-local storage requires write access.
Setting permissions after creation initially leaves the directory with its [inherited permissions](https://learn.microsoft.com/en-us/windows/win32/fileio/file-security-and-access-rights).
The operating system reuses process IDs.

## Consequences

Concurrent runs have independent lifetimes.
Descendant lookup requires procfs on Linux or `lsof` on macOS.
Windows workspaces require a volume that enforces access control lists.

## Confirmation

Tests cover concurrent runs, escaped descendants, interruption, and same-size rewrites with restored timestamps.
A Windows test checks the workspace and its files under a parent with an extra inheritable access rule.
[Successor to descendant lookup](restrict-posix-termination-to-owned-sessions.md)

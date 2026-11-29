---
status: proposed
date: 2026-11-29
---

# Read file identity and timestamps from the native handle

## Context

Strawberry Perl reports creation time as `ctime`.
A Windows file with new bytes, the same size, and its original write time reused an old digest.
Perl's high-resolution time update function also failed while copying a project.

## Decision

Read volume, file ID, size, write time, and change time from the same Windows handle.
Use the same metadata for cached digests and worktree comparisons.
Use the native timestamp precision to preserve access and write times during copying and compare build products.
[Windows file identity](https://learn.microsoft.com/en-us/windows/win32/api/winbase/ns-winbase-file_id_info) [Windows file timestamps](https://learn.microsoft.com/en-us/windows/win32/api/winbase/ns-winbase-file_basic_info)

## Alternatives

Hashing every file avoids relying on change time and costs another read on warm runs.
Reading a creation time through Perl cannot establish that an existing file kept its bytes.

## Consequences

An unavailable identity or change time prevents digest reuse.
The driver owns the native calls alongside the existing platform adapter.

## Confirmation

Test same-length rewrites with restored write times, hard links, replacement files, and subsecond copy times.
Revisit the metadata source when Perl exposes equivalent values across its supported Windows filesystems.

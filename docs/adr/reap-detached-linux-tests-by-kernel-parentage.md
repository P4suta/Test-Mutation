---
status: proposed
date: 2026-11-29
---
# Reap detached Linux tests by kernel parentage

## Context

A descendant can leave its test's process group and keep the workspace lease.
PID listings and transferable file descriptors cannot establish parentage.

## Decision

Make the dedicated Linux supervisor a child subreaper and place its command in a separate group within the session.
Observe the command with `waitid` before reaping it, so its lifetime still identifies the group.
Verify direct parentage before ending each adopted child.
Confirm cleanup with the kernel's child wait state.
[Linux child subreaper](https://man7.org/linux/man-pages/man2/PR_SET_CHILD_SUBREAPER.2const.html)

## Alternatives

Process descriptors preserve process identity but do not establish parentage.
PID namespaces contain detached children but require kernel settings that vary by installation.

## Consequences

The Linux system calls keep the Unix build independent of a compiler.
If the supervisor cannot verify ownership, the workspace lease remains the recovery boundary.

## Confirmation

Test a normal group, an adopted daemon, an interrupted run, and an unrelated lease reader.
Revisit the operation when a supported portable API can supervise the full process family.

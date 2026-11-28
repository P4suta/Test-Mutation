---
status: proposed
date: 2026-11-29
---

# Supervise native Windows tests with job objects

## Context

Strawberry Perl lacks POSIX process groups.
Tests can clear their environment and outlive their parent.
The driver must attribute measurements and release descendants.

## Decision

Use one job per test with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` and no breakaway flags.
Assign the process to the job at creation through `PROC_THREAD_ATTRIBUTE_JOB_LIST`.
Pass only the task's standard streams and measurement handle through the explicit handle list.
Microsoft documents both attributes in [UpdateProcThreadAttribute](https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-updateprocthreadattribute).

Compile the Windows adapter with the driver.
Name the XS input for its target OS.
Share scheduling, test output parsing, and verdicts across platforms.
Let the target interpreter load its own core modules.

## Alternatives

The Unix pool uses process groups.
The Perl module [Win32::Job](https://fastapi.metacpan.org/source/JDB/Win32-Job-0.05/Job.xs) permits breakaway and terminates jobs on a timed wait.

## Consequences

The native driver requires Windows 10 or Windows Server 2016 or later and a C compiler at installation.
Windows controls descendant lifetime through [job objects](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects).

## Confirmation

Install the distribution on Windows and compare CLI and API measurements across platforms.
Exercise interleaved output, timeout, failed launch, interruption, and a grandchild that clears its environment.
Revisit the adapter when a maintained Perl binding provides the required process supervision.

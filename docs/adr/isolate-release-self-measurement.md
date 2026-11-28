---
status: proposed
date: 2026-11-29
---

# Isolate release self-measurement

## Context

Self-measurement deliberately alters process supervision.
A mutated cleanup path sent a termination signal to other processes on the development machine.
Any change to the measuring program can invalidate its own cleanup.

## Decision

Run the complete self-measurement with the candidate commit in a Linux container.
Give it a private PID namespace without network access or elevated capabilities.
Mount source and detector reports read-only, and copy out the measured report.
Keep CPU, memory, and process limits on the container.

## Alternatives

Signal guards prevent known invalid PIDs in the driver.
The self-measurement can alter those guards.
A private virtual machine also isolates processes and costs a separate operating system image.

## Consequences

The local release gate needs Docker for self-measurement.
Run native tests separately for platform behavior.

## Confirmation

Test that the release invokes the bounded container and fails if it returns an error or has no report.
Check its PID namespace and report transfer on a minimal project.
Revisit the runtime when an equivalent isolation tool is available on every development host.

---
status: proposed
date: 2026-12-02
---

# Verify release archives on each native platform

## Context

Release archives must install on Linux, macOS, and Windows.
GitHub documents that the arm64 `macos-15` runner lacks [nested virtualization](https://docs.github.com/en/actions/reference/runners/github-hosted-runners#limitations-for-arm64-macos-runners).
The shared task entered a Linux container, so the macOS job couldn't run or test macOS.

## Decision

Run `verify-install` on the current host.
Run `verify-install-linux` in the private Linux container.
Map macOS to the native task and Linux to the isolated task.
Keep Windows native and install the same candidate archive everywhere.

## Alternatives

An Intel macOS runner with a container runtime adds cost and still tests Linux.
Duplicated workflow commands can drift from the shared archive contract.

## Consequences

The native task executes the candidate build in a temporary prefix.
Linux isolation remains, and macOS gains native coverage.

## Confirmation

Reject a release workflow with reversed task mappings.
Run the native installation check on macOS and Windows and the isolated installation check on Linux.
Revisit when every hosted runner can isolate its native operating system.

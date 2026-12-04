---
status: proposed
date: 2026-12-02
---

# Verify release archives on each native platform

## Context

Release archives must install on Linux, macOS, and Windows.
GitHub documents that the arm64 `macos-15` runner lacks [nested virtualization](https://docs.github.com/en/actions/reference/runners/github-hosted-runners#limitations-for-arm64-macos-runners).
The shared Linux-container task can't validate macOS.

## Decision

Run `verify-install-linux` in the private Linux container, then upload its archive as an immutable Actions artifact.
On macOS and Windows, download the artifact by ID, verify its Linux-recorded SHA-256, and run native `verify-install` with the same bytes.
Use cpanm `--notest` with the selected mirror.
`make disttest` owns distribution tests, and the probe checks installed module origins, command, and API behavior.

## Alternatives

An Intel macOS runner with a container runtime adds cost and still tests Linux.
Duplicated workflow commands can drift from the shared archive contract.

## Consequences

Linux remains isolated while macOS and Windows gain native coverage without local rebuilds.

## Confirmation

Reject a release workflow unless both native jobs depend on the Linux artifact ID and SHA-256.
Require each native check to consume the uploaded archive, skip dependency tests, and exercise the installed driver.
Revisit when every hosted runner can isolate its native operating system.

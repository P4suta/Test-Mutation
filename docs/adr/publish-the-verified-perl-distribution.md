---
status: proposed
date: 2026-11-28
---

# Publish the verified Perl distribution after merging its release proposal

## Context

Perl `0.001` equals tag `v0.1.0`.
The Perl Authors Upload Server (PAUSE) reserves filenames without idempotency keys.
The GitHub [asset update API](https://docs.github.com/en/rest/releases/assets#update-a-release-asset) supports label-only updates with `Contents: write`.

## Decision

Merge a Release Please proposal to select source and version, and draft its tested archive.
Use archive, `.sha256` claim, and `.submission` attempt assets.
Persist the attempt immediately before POST, and each definite outcome in its label before deletion.
Resume a claim lacking an attempt.
Delete an attempt only after definite rejection or proof of no POST, and reconcile ambiguity without another POST.
Verify tag, release, archive bytes, checksum, public archive, and indexed version, including existing releases.
Limit credentials to the publication environment.

## Alternatives

Rebuilding would test different bytes.
Uploading each push would bypass the release decision.

## Consequences

An ambiguous or unlabeled outcome blocks retry until the public archive and index match.
Archive publication can precede indexing.
Proposal and credential jobs accept a repository write token revoked at job end.

## Confirmation

Test cancelled claims, rejection, ambiguous POST, duplicate filenames, conflicting bytes, public releases, interrupted assets, and skipped token revocation.
Revisit when PAUSE offers authenticated receipts.

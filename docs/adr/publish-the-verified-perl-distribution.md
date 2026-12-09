---
status: proposed
date: 2026-11-28
---

# Publish the verified Perl distribution after merging its release proposal

## Context

Perl `0.001` equals tag `v0.1.0`.
PAUSE reserves filenames without upload idempotency keys.
The GitHub [asset update API](https://docs.github.com/en/rest/releases/assets#update-a-release-asset) supports label-only updates with `Contents: write`.

## Decision

Merge a Release Please proposal to select source and version.
Attach its tested archive to a draft.
Use archive, `.sha256` claim, and `.submission` attempt assets.
Persist the attempt immediately before POST.
Persist definite outcomes in the attempt label before deletion.
Resume a claim lacking an attempt.
Delete an attempt only after definite rejection or proof that no POST occurred.
Keep ambiguous attempts and reconcile without another POST.
Verify the exact tag, release identity, archive bytes, checksum, public archive, and indexed `Test::Mutation` version.
Run every check against existing public releases.
Limit credentials to the publication environment.

## Alternatives

Rebuilding would test different bytes.
Uploading each push would bypass the release decision.

## Consequences

An ambiguous POST blocks retry until the public archive and package index match.
An unlabeled definite outcome also stays reconcile-only.
Archive publication can precede package indexing.

## Confirmation

Test cancelled claims, definite rejection, ambiguous POST, duplicate filenames, conflicting bytes, public releases, and interrupted assets.
Revisit when PAUSE offers authenticated receipts.

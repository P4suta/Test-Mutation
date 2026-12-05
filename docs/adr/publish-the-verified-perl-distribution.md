---
status: proposed
date: 2026-11-28
---

# Publish the verified Perl distribution after merging its release proposal

## Context

Perl version `0.001` compares equal to Git tag `v0.1.0`.
PAUSE reserves filenames but offers no upload idempotency key.

## Decision

Merge one Release Please proposal to select the source and version.
Attach its tested Linux archive to a GitHub draft.
Represent publication with the archive, a `.sha256` claim, and a `.submission` attempt marker.
Record the attempt immediately before POST.
Resume a claim without an attempt.
Remove an attempt only after definite rejection or proof that POST did not occur.
Keep an ambiguous attempt and reconcile without another POST.
Require the exact source tag, release identity, archive bytes, checksum, public archive, and indexed `Test::Mutation` version.
Apply every check to existing public releases.
Limit the registry credential to the publication environment.

## Alternatives

Rebuilding would test different bytes.
Uploading each push would bypass the release decision.

## Consequences

An ambiguous POST blocks retry until the uniquely named public archive and package index match.
Archive publication can precede package indexing.

## Confirmation

Test cancelled claims, definite rejection, ambiguous POST, duplicate filenames, conflicting bytes, public releases, and interrupted assets.
Revisit when PAUSE offers authenticated receipts.

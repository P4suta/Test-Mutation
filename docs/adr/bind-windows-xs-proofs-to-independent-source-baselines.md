---
status: proposed
date: 2026-12-04
---
# Bind Windows XS proofs to independent source baselines

## Context

Windows proofs extract claims from the Job, XS, and included XSI sources.
ParseXS gives meaning to line position, directives, aliases, POD, and helper C.
Fragment checks admitted sources whose generated C changed.

## Decision

Keep separate reviewed raw-byte baselines for the XS and XSI files.
Compare each candidate with its baseline before include expansion.
Make any mismatch falsify the source-owned translation-unit rule.
Retain exact include checks and narrower semantic diagnostics.
Never generate a baseline from the candidate during the proof run.

## Alternatives

ParseXS keyword allowlists remain open to other source semantics.
A digest hides the reviewed source from the baseline diff.
Generated-C control-flow analysis permits more changes but adds a compiler-version boundary.

## Consequences

Comments and formatting require an explicit baseline update.
Generated-C claims remain conditional on supported ParseXS behavior.

## Confirmation

Reject includes, typemaps, aliases, POD, moved macros, and helper early exits.
Require both baselines in the manifest and resolve them relative to the proof module.
Run focused source rules and the complete Lean replay.
Revisit when generated C can be compared across every supported Perl version.

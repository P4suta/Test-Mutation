---
status: proposed
date: 2026-11-26
---

# Reuse verdicts by the inputs that produced them

## Context

Tests can read data, environment values, and modules outside the distribution.
An earlier include path can also shadow a previously loaded module.

## Decision

Fingerprint the interpreter, observers, include paths, launch settings, environment, and project support files.
After an isolated copy, accept only its verified support-file digest.
Key each test by its source and compiled targets.
A `Killed` verdict depends on its detecting test.
A surviving mutant depends on every covering test.
Measure a sample on each reuse and discard the store if a verdict differs.
Store environment digests, not values.

## Alternatives

Recording loaded modules misses new files earlier in the search path.
One target-content key invalidates independent tests together.

## Consequences

The first run reads external libraries.
Later selections can reuse matching verdicts.

## Confirmation

Differential tests change one input and compare against an uncached run.
A copy-boundary test changes an auxiliary checkout input after copying and rejects reuse under its key.
Sampling changes a stored verdict and checks the fresh result.
Expand fingerprints when fresh verdicts expose missing inputs.

## Related decisions

[Earlier cache decision](key-a-cached-result-by-the-files-it-depends-on.md)

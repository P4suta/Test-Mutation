# Verify shard results and prepared work

Run `mise run setup`, then `mise run proofs`.
The command reads the Perl source, checks the theorems with Lean 4.34.1, and replays them with the kernel.
The verifier runs in a container with two processors and 2 GiB of memory.

## Shard results

Start with one ordered inventory, a positive shard count, and identical observations for each mutant.
`Select::resolve` computes `position % width` to choose a shard.
`Merge::merge` reads one entry from each shard in turn and checks the resulting identifier sequence.
The proof reconstructs the entire list even when the last row has gaps or some shards are empty.
Applying the shared verdict function to the reconstructed list gives the same result as applying it to the original list.

The Perl source supplies the shard predicate and the admission guard used in the proof.
The source check follows the part number through ordering and interleaving to the shared verdict function.
The merge tests exercise report validation, compiler inputs, and the first representative of identical compiled code.

## Prepared work

Each admitted mutant occupies a slot until the runner publishes its result.
An isolated retry keeps the slot, and confirmation can hold the first verdict while it obtains a second.
For any sequence of admissions, retries, confirmations, publications, and interruptions, at most `jobs` slots hold at most `2 × jobs` logical verdict states.
Two simultaneous confirmations reach the bound for two jobs.
Native tests measure process lifetime, the behavior of the filesystem, and recovery after interruption.

## Process targets

The pool, workspace cleanup, and inherited signal handlers validate POSIX identifiers with the same `PosixChildPid` type.
The source check reads its bounds from 2 to the platform's C integer limit and verifies the calls to `waitpid` and `kill`.
The theorem establishes that the validated identifier and its negated group identifier stay within their respective ranges.
The reserved targets `0` and `-1` can reach processes beyond the requested child.
[Linux kill(2)](https://man7.org/linux/man-pages/man2/kill.2.html)

The checker also runs with a reversed shard predicate, an extra admission at capacity, and a lower bound that admits process 1.
Each change must fail its corresponding theorem.
The project inspects theorem dependencies using the procedure in the [Lean reference](https://lean-lang.org/doc/reference/latest/ValidatingProofs/).

## Test the assertions

Run `mise x -- prove -l xt/test-strength.t`.
The test removes assertions, reverses an expected compiler outcome, and narrows the input to an existing test.
It runs the edited Perl tests with independent reference behavior and known defects.
A missed boundary, an incorrect expected result, and a duplicate that identifies itself produce distinct failures.

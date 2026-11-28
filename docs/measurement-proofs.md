# Verify shard results, prepared work, and POSIX process ownership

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

## POSIX process ownership

The driver sends termination requests over a private socket.
The supervisor calls `setsid` before starting the command.
The group target exists only when the supervisor's PID matches both its new session ID and its current process group ID.
For a direct signal to the command, the supervisor checks that its own child remains unreaped.
The proofs distinguish a running supervisor from a controller, a collected supervisor, and a process observed through a workspace lease.
A reported PID gives the last three states no signal target.

The source check matches the fork and wait paths, control messages, and signal operations to the model.
It checks the library's explicit Perl calls to `kill` and `waitpid` and the calls into the supervisor's private termination functions.
The inherited POSIX signal handler can resend a signal to its own process.
The numeric proof bounds positive targets and their negated process groups using the platform's C integer limit.
[Linux signal targets](https://man7.org/linux/man-pages/man2/kill.2.html)

The model assumes POSIX session creation and process group membership as reported by the kernel.
The supervisor is the sole reaper of its command.
The controller reads the command result from the socket.
When another thread reaps children of the controller, the wait proof establishes the numeric bounds of the PID.
Tests exercise real sockets and workspace leases.
Substitutes for process calls check external reaping and reject invalid targets without sending signals.

The checker tests a reversed shard predicate, an extra admission at capacity, and a lower bound that admits process 1.
It also supplies a caller's PID, a collected supervisor's PID, and mismatched session and group identities as candidate signal targets.
Each change must fail its corresponding theorem.
The project inspects theorem dependencies using Lean's validation procedure.
[Lean reference](https://lean-lang.org/doc/reference/latest/ValidatingProofs/)

## Test the assertions

Run `mise x -- prove -l xt/test-strength.t`.
The test removes assertions, reverses an expected compiler outcome, and narrows the input to an existing test.
It runs the edited Perl tests with independent reference behavior and known defects.
A missed boundary, an incorrect expected result, and a duplicate that identifies itself produce distinct failures.

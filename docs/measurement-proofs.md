# Verify shard results, prepared work, the score gate, capture signals, and POSIX process ownership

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

## Cache verification

Cached runs select consecutive windows from a sorted identifier ring.
For a stable inventory and generation, the windows cover every identifier within one rotation.
The store reads reusable verdicts and their generation from one SQLite transaction snapshot.
Verification start rechecks the snapshot generation before sampling or publishing an event.
Changed content sends every cached verdict to a cache-free queue.
An interrupted verification reuses its pending sequence, token, generation, and identifiers.
Agreement requires one observation for every selected identifier and a matching pending token and generation.
A duplicate, unknown, missing, or mismatching observation prevents cached verdict publication.
A mismatch invalidates the verdicts, baseline, build command, and pending sample in one immediate transaction.
A late mismatch for the same generation dominates an earlier agreement.
A stale result leaves replacement content unchanged.
Rollback restores the prior logical state.
An interrupted transaction publishes no partial state.

The source rules bind the generation to canonical verdict, baseline, and build bytes read with the reusable verdicts.
They also bind snapshot checks, token identity, pending-state checks, immediate transactions, atomic invalidation, rollback, observation validation, and cache-free retry to the Lean transition model.
The checker rejects counterexamples for split snapshots, cross-generation starts, ignored stale starts, incomplete agreement, delayed mismatch, stale completion, split invalidation, and failed rollback.

The model treats generation digests and verification tokens as opaque identities.
Digest equality assumes collision resistance.
SQLite transaction isolation, rollback, and durability remain implementation properties checked by integration tests rather than proved by Lean.

## Score gate

`Outcome::of` decides interruptions, failing original tests, invalid mutants, and problems before the verdicts.
A passing run has none of those facts and no unfinished verdict.
The gate reads each timeout both ways.
A passed gate meets the threshold with every timeout counted as undetected, and a failed gate misses it with every timeout counted as detected.
Any other gated result is inconclusive.
A merge without its own threshold applies the threshold of every report or refuses the reports.
The merge theorem reuses the shard result above, so the merged counts equal the counts of the whole run.
The theorem still assumes that the other facts agree, because the merge combines them from the reports.

The source rules bind the order in `Outcome::of`, each early outcome in `Outcome::_early_outcome`, the unfinished check, both bounds in `Outcome::_bounds`, the role of `Timeout` in the status table, the gate order, and the floor check in `Merge::merge`.
The checker rejects counterexamples that reorder the early outcomes, measure an interrupted or unfinished run, or count a timeout on one side only.
It also rejects a failure read from the score, a passed undecided gate, and a merge that drops or ignores a disagreeing threshold.

The model compares exact fractions.
The Perl code compares the same quotients as floating-point numbers, so a bound within one unit in the last place of the threshold can compare as equal.

## Bounded capture signals

The capture helper treats a reported signal as an edge-triggered request.
It records the request before delivery and suppresses the same signal while the observation remains active.
An undefined observation clears the latch and permits a later request.
The source check binds the observation, latch, delivery order, and shared drain state to the model.
The Lean model proves one delivery for a stable observation and a new delivery after clearing.
Counterexamples that repeat a stable request or fail to clear the latch must fail the corresponding theorem.

## Test output buffers

The pool reads each test in pieces of at most `CHUNK_BYTES`, and its TAP reader keeps the unfinished line between pieces.
`_take` checks a line when it ends, and `_bounded` checks the unfinished line at the end of each piece.
The Lean model reads a stream as bytes and newlines, and proves that this lazy check equals a reader that stops at the first byte past the bound.
Every way to cut one stream into pieces therefore leaves the same reader, and its unfinished line never passes `held_bytes`.
The pool keeps two stream tails of `KEPT_BYTES`, the unfinished line and the open YAML block of at most `held_bytes` each, and a digest line of at most `CHUNK_BYTES` for each test.
With the default of one test fewer than its processors, the tests of the self-measurement keep less than its 1 GiB address space.
The source rules bind these checks and constants, and the case that ends a test with a TAP verdict as overflowed.
Counterexamples remove each check, raise the bound to 256 MiB, or keep an overlong test running, and must fail the corresponding theorem.

The model counts the bytes of the strings that the pool keeps between reads.
The copies that Perl makes inside one read, and the size of its scalars, are outside the model.
A task that the pool captures keeps its whole output and is outside the bound.

## POSIX process ownership

The driver sends termination requests over a private socket.
The supervisor calls `setsid` before starting the command.
Before releasing the command, the supervisor verifies that the command leads its own process group inside the new session.
On the portable POSIX path, the supervisor sends `SIGTERM` to the group while the command still belongs to it.
Forced cleanup sends `SIGKILL` to the original group before reaping the command, even when macOS can no longer look up the exited leader.
If group delivery can't confirm a signal to the command, forced cleanup also signals the unreaped command directly.
The proofs distinguish a running supervisor from a controller, a collected supervisor, and a process observed through a workspace lease.
A reported PID gives the last three states no signal target.

The source check matches the fork and wait paths, control messages, and signal operations to the model.
It checks the library's explicit Perl calls to `kill`, `waitpid`, and `syscall`, and the calls into the supervisor's private termination functions.
The inherited POSIX signal handler can resend a signal to its own process.
The numeric proof bounds positive targets and their negated process groups using the platform's C integer limit.
[Linux signal targets](https://man7.org/linux/man-pages/man2/kill.2.html)

The model assumes POSIX session creation and process group membership as reported by the kernel.
The supervisor is the sole reaper of its command.
The controller reads the command result from the socket.
Descriptor readiness is advisory, so the supervisor reads its event descriptors without blocking.
An interrupted or stale readiness result with no data returns to exact child observation.
Each readiness wait has a finite bound, so a lost self-pipe wake also returns to direct-child observation.
The source rule requires nonblocking descriptor flags and retries interrupted flag operations.
`EAGAIN` represents unavailable data, while a zero-byte read marks a closed descriptor.
The Lean state model proves that false readiness returns to observation rather than a blocked state.
It also proves that a lost wake returns to observation within the source-bound wait.
Counterexamples remove the nonblocking boundary or the finite wait and must fail their corresponding theorem.
When another thread reaps children of the controller, the wait proof establishes the numeric bounds of the PID.
Tests exercise real sockets and workspace leases.
Substitutes for process calls check external reaping and reject invalid targets without sending signals.

### POSIX session completion

After partitioning inherited endpoints, the session supervisor publishes its readiness record and waits for the custodian's decision.
The custodian owns the only start deadline.
When the deadline expires, the custodian performs one nonblocking readiness check before it rejects the handoff.
An already queued start request remains observable after a scheduling delay.

After the start request, the custodian accepts only termination or force requests from the driver.
It relays exactly one complete terminal frame and doesn't consume bytes from a later frame.
If the session closes its socket before a stop request arrives, the custodian still reads the queued reply.
A session end-of-file event and a failed start transfer require an exact child reap followed by a typed I/O error result.
The custodian waits for driver release only after the result reaches the driver.
A lost reap or failed result write gives the custodian a nonzero exit, so a clean channel close can't replace a terminal result.

The Lean model proves the queued start observation, typed end-of-file result, publication order, and both nonzero failure exits.
Source-bound counterexamples remove each decision independently and must fail only its corresponding theorem.
Targeted mutation testing exercises the same branches through the public and private protocols.

The Linux path requires an x86-64 or AArch64 LP64 build and a dedicated supervisor that verifies its child subreaper registration before running the command.
The command starts in its own process group within the supervisor's session.
Before signaling the group, the supervisor uses `waitid(P_PID)` with `WNOWAIT` to check its direct child without consuming the exit status.
The unreaped child reserves its PID until the supervisor collects it.
The supervisor can signal the child directly when the kernel reports no exit and the child's group ID differs from its PID.
[Linux child subreapers](https://man7.org/linux/man-pages/man2/PR_SET_CHILD_SUBREAPER.2const.html) · [Linux child wait semantics](https://man7.org/linux/man-pages/man2/waitpid.2.html)

The supervisor reads candidate PIDs from its own thread's `children` file in procfs.
Before signaling a candidate, it requires `waitpid(candidate, WNOHANG)` to return zero.
Procfs may omit a child during concurrent exits.
Successful cleanup requires `waitid(P_ALL)` to report `ECHILD` regardless of the candidate list.
A wait error or cleanup deadline can prevent a successful result.
Linux tests observe a private socket held by a child in a separate process group or by a double-forked daemon.
They require the socket to close after task completion and after an interruption returns control.
[Linux procfs child listing](https://man7.org/linux/man-pages/man5/proc_tid_children.5.html)

The checker tests a reversed shard predicate, an extra admission at capacity, and a lower bound that admits process 1.
It also supplies a caller's PID, a collected supervisor's PID, and mismatched session and group identities as candidate signal targets.
Linux counterexamples accept an exit report for another child, signal a candidate after a failed wait, or declare cleanup complete on a wait error other than `ECHILD`.
Each change must fail its corresponding theorem.
The project inspects theorem dependencies using Lean's validation procedure.
[Lean reference](https://lean-lang.org/doc/reference/latest/ValidatingProofs/)

### Nested POSIX deadlines

Each wait of the driver and the pool lasts as long as the wait inside it and a relay margin of `RELAY_SECONDS`.
The driver waits for the readiness frame for the startup deadline of the custodian and the margin.
The timeout frame of the custodian then decides a startup whose session never becomes ready.
The custodian waits `SESSION_STOP_SECONDS` for a stopped session, which covers the cleanup of its descendants and the margin.
After the driver asks a custodian to stop, it waits for that session stop and the margin before it reports a timeout.
The end of the pool and each turn wait up to `FORCE_SECONDS` after the force before they read the terminal frame.

The margin covers what the source can't bound: the preparation of the custodian, the reap of a killed command, and the delivery of a reply over a local socket.
Each theorem takes the margin as a hypothesis, so a machine that exceeds it can still end a startup at the deadline of the driver.

The driver sends `S` as the last step of `start`, and the pool retries only a `process-unstartable` error that `start` raises.
A startup that fails before `S` released no command, so the pool starts it again with new pipes, up to `STARTUP_ATTEMPTS` attempts.
The Lean model proves that the attempts release the command at most once, and that a startup that times out once and then starts releases it exactly once.
It also proves that the deadlines of the attempts of one startup sum to at most 18 seconds.
The fork and a reap after an end of file have no deadline of their own.
The source rules bind each deadline as whole milliseconds, the reply of the custodian at its deadline, the order of the startup, and the bound of the retry.
A deadline that the rules can't read becomes zero, and each theorem requires its inner deadlines and the margin to be positive.
Counterexamples shorten each outer wait, hide the cleanup deadline from the rules, or silence the custodian at its deadline.
Others send `S` before the readiness frame, keep one attempt, or remove the bound of the retry.
Each must fail its corresponding theorem.

## Pattern flags

The model reads a pattern as leaves, sets of leaves, sequences, alternatives, greedy and lazy repetition, atomic groups, and lookaround in both directions.
Each leaf takes one step from a position, and the classes of the engine stay abstract.
The flag `m` reaches the start and the end of a line, and the flag `s` reaches any character.
When no leaf of a pattern reads a flag, removing the flag keeps every end of every match from every position, so the first match stays the same.

The Perl source supplies the tables of readers, classes, assertions, and arranging tokens.
It also supplies the guards for an unknown token, a modifier of `m` or `s`, an escaped delimiter, the pattern part of a substitution, and a `qr` object.
The analysis marks a flag unread only when the rule finds it unread, and the mutator skips only a marked flag.
A counterexample for each table and each guard breaks the theorem that depends on it.
`t/assumptions/pattern-flags.t` checks the compiler and the matches of perl for the steps of the model.

## Time budget

`mise run proofs` runs the checker under a limit of 600 seconds in a container with two processors.
The checker compiles the models and replays their kernels first, then two workers share the counterexamples in private copies of the models and their compiled modules.
At the end it prints the Lean time of each module, summed over the workers, and the wall time of the whole check.

Before the workers, the hosted release gate of 2026-12-11 spent 390 seconds on the step, image build included, with every counterexample on one processor.
With the workers, a local run on two arm64 processors took 153 seconds of wall time for 286 seconds of Lean time.
The counterexamples of the report and compiler model and of the two capture models take most of that time.
The limit stops a check that exceeds the budget, and the printed times name the module to shrink.

## Test the assertions

Run `mise x -- prove -l xt/test-strength.t`.
The test removes assertions, reverses an expected compiler outcome, and narrows the input to an existing test.
It runs the edited Perl tests with independent reference behavior and known defects.
A missed boundary, an incorrect expected result, and a duplicate that identifies itself produce distinct failures.

# Release the distribution

Merging the release-please pull request into protected `main` authorizes publication.
Review its dated `Changes` entry and the proposed version before merging.
For example, Git tag `v0.1.0` corresponds to Perl version `0.001` and the archive `Test-Mutation-0.001.tar.gz`.
After the merge, the workflow checks the release commit and submits the verified archive to the Perl Authors Upload Server (PAUSE).
It compares the bytes on the Comprehensive Perl Archive Network (CPAN) with the verified archive.
It also confirms that MetaCPAN marks the matching `Test::Mutation` version as authorized and indexed before publishing the GitHub draft.

## Check a branch before pushing

From a clean checkout, run `mise run check-ci`.
The command runs the fast checks on the pinned Perl and repeats the pull request's driver and shim tests in Linux containers.
The release also checks the [measurement proofs and test assertions](measurement-proofs.md).

## Check the candidate before merging

Use a separate checkout for the release proposal so you can continue working during the local checks.
The local release gate checks the whole mutation inventory, test coverage, supported interpreters, and real Perl distributions.
The self-measurement runs in a Linux container with a private PID namespace, no network, and a read-only source bundle.
Run `mise run mutation` for an isolated measurement of the committed source or `mise run discover-mutants` for the isolated corpus checks.
The gate builds the archive, runs `make disttest`, and tests a fresh installation.
The full self-measurement starts after the compatibility, installation, and corpus checks pass.

```sh
git fetch origin release-please--branches--main
candidate_sha=$(git rev-parse FETCH_HEAD)
git worktree add --detach ../Test-Mutation-release "$candidate_sha"
cd ../Test-Mutation-release
mise trust
mise run setup
mise run record-release-check
```

To shorten the measurement, set `TEST_MUTATION_DETECTOR_DIR` to a directory outside the checkout containing earlier JSON reports.
The current measurement runs every original test and checks every mutant.
An earlier detection can only suggest which covering test to try first.
The gate prefers an exact mutant ID.
If an edit moves a mutant, the gate matches its span, mutator, and replacement within unchanged source lines.
The matching text includes up to two lines on each side and must occur once in each version of the same file.

The recording task sets the `release/local` commit status using your GitHub CLI account.
GitHub verifies that the repository account recorded the status.
The release gate builds and installs the distribution on Linux and macOS.
Windows verifies the Linux archive's SHA-256, installs those bytes, and runs the installed command and Perl API.
A release proposal with changed content needs a fresh local check.
Run the hosted checks with the candidate commit and its expected Perl version before merging.

```sh
gh workflow run release-credentials.yml --ref main
gh workflow run release-gate.yml --ref main -f source_sha="$candidate_sha" -f version=0.001
```

The credential check confirms that the release-please GitHub App can read the repository.
For PAUSE it checks token delivery, local token format, the public `YASUNOBU` account, and indexing permissions for `Test::Mutation`.
PAUSE authenticates the token only during submission.

## Renew credentials

The Doppler project `test-mutation` stores `GITHUB_APP_CLIENT_ID` and `GITHUB_APP_PRIVATE_KEY` in the `release_please` config and `PAUSE_TOKEN` in the `cpan` config.
The GitHub environments `release-please` and `cpan` each use a read-only `DOPPLER_TOKEN` for the corresponding config.
Before the upload token expires, sign in to PAUSE as `YASUNOBU`, select **Generate a New Token**, and replace `PAUSE_TOKEN` in the publishing config.
Run the credential check after rotation.

## Recover an interrupted submission

Use the original merge workflow run and the archive attached to its GitHub draft.
The attached `.sha256` file claims the archive digest, and a `.submission` file records a request that may have reached PAUSE.
Without a `.submission` file, rerunning the failed job resumes the claim and submits the archive once.
When the `.submission` label records a definite rejection or an unsent request, rerunning the job removes the file and permits one corrected attempt.
For any other `.submission` file, rerunning the failed job sends no request.
It compares the digest of the public bytes with the original digest and checks the main package index.
A rejection or unsent request whose label write failed stays an unconfirmed submission, and the submit step's log shows the PAUSE result.
The [publication adapter](../xt/release-publish/README.md) describes the reconciliation exit codes.

While a retained `.submission` file waits for the public archive, sign in as `YASUNOBU`, check the acknowledgement email, and inspect **Repair a Pending Upload**.
Wait for an accepted upload to reach the mirror and the CPAN Index, then rerun the failed job.
If the status is unclear, ask the PAUSE administrators whether PAUSE accepted the exact filename.
If they confirm PAUSE received no submission, download the archive and its checksum from the draft.
Verify the checksum in the download directory with `shasum -a 256 -c Test-Mutation-0.001.tar.gz.sha256` for the example version.
An authorized maintainer can then submit the verified archive once through **Upload a file to CPAN**.
The workflow learns of a manual upload only from CPAN, so wait until the public archive and the CPAN Index show it.
Then run `gh run rerun "$merge_run_id" --failed` to confirm the public digest and finish the GitHub release.
Keep the tag and the draft's archive, checksum, and submission files intact throughout recovery.

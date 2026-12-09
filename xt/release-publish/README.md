# Verify a public distribution archive

The Perl Authors Upload Server (PAUSE) accepts distribution archives for the Comprehensive Perl Archive Network (CPAN).
Compile the adapter from the protected release controller before fetching credentials.
The adapter uses the runner's OpenSSL, jq, gzip, and curl 8.3 or later.

```sh
rustc --edition=2021 -D warnings xt/release-publish/pause.rs -o "$RUNNER_TEMP/pause"
```

`pause preflight` checks the format of `PAUSE_TOKEN` locally.
It reads the public account record for `YASUNOBU` and the indexing permissions for `Test::Mutation` from MetaCPAN.
An unclaimed main package can receive first-come permission on its first indexed release.
PAUSE assigns permissions according to its [operating model](https://pause.perl.org/pause/query?ACTION=pause_operating_model).

PAUSE exposes one token-authenticated operation, `POST https://pause.perl.org/api/upload`.
The endpoint has no version component.
It accepts the `upload:distributions` scope, a Bearer token, and a multipart field named `file`.
PAUSE checks the token's expiry, revocation, and permitted IP addresses through [token validation](https://github.com/andk/pause/blob/74add4411a0a1fc635c55b4234e480720c5175ae/lib/pause_2026/PAUSE/API/Controller/Root.pm#L47-L77).
The read-only preflight leaves authentication unverified because the [token routes](https://github.com/andk/pause/blob/74add4411a0a1fc635c55b4234e480720c5175ae/lib/pause_2026/PAUSE/API.pm#L32-L37) expose only submission.

`pause publish ARCHIVE SHA256` verifies the local archive and checks the public directory for `YASUNOBU`.
If the published bytes match, the command succeeds before accessing the credential.
For a missing archive, the release workflow records its intent to submit the original digest before authorizing one upload.
The adapter recognizes HTTP 200 with `{"result":"Upload succeeded"}` as the [acknowledgement of submission](https://github.com/andk/pause/blob/74add4411a0a1fc635c55b4234e480720c5175ae/lib/pause_2026/PAUSE/API/Controller/Upload.pm#L120-L138).
The draft controller stores the checksum claim as a `.sha256` release asset.
It stores a separate `.submission` asset immediately before calling PAUSE.
A cancelled job can resume a checksum claim that has no submission marker.
A definite rejection or a failure before the request removes the submission marker and permits a corrected attempt.
An ambiguous response keeps the marker and permits read-only reconciliation.
PAUSE has no idempotency key, so a retained marker forbids another upload request.

`pause reconcile ARCHIVE SHA256` checks the exact archive under `authors/id/Y/YA/YASUNOBU/`.
It checks that `02packages.details.txt.gz` maps `Test::Mutation` to the matching version and archive.
MetaCPAN supplies the public permission records used by preflight, but its unversioned module response doesn't decide reconciliation.
The command returns 0 when the archive and canonical package index match.
It returns 3 while either public state is missing.
It returns 1 for invalid input, an invalid public response, or conflicting bytes.
`pause publish` returns 0 after an acknowledged submission or a complete public release, and 3 while a matching archive waits for the package index.
It returns 4 for a definite PAUSE rejection, 5 for an ambiguous request outcome, and 6 when it sent no request.
After a duplicate response, an interrupted request, or a lost acknowledgement, repeat the read-only reconciliation with the original archive and digest.
An exact public archive and matching package index converge a duplicate-filename response to success.
A public archive with different bytes is a permanent conflict.
If the archive stays absent, inspect the PAUSE upload acknowledgement and pending uploads before authorizing any further submission.
If only the index stays absent, inspect the PAUSE indexing email and request reindexing before publishing the GitHub draft.

## Recover a draft asset upload

A GitHub upload that returns HTTP 502 can leave an empty asset in the [`starter` state](https://docs.github.com/en/rest/releases/assets#upload-a-release-asset).
Rerun the failed publication job to recover an unfinished archive, checksum, or submission-marker upload.
The controller checks the draft, asset name, uploader, and state before removing an unfinished upload.

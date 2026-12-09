use v5.36;
use Test2::V0;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp ();
use lib 't/lib';
use Gate;

my @source = qw(
  .github/workflows/publish-cpan.yml
  xt/release-publish/draft.rs
  xt/release-publish/pause.rs
);

sub read_file ($path) {
    open my $handle, '<:raw', $path or die "read $path: $!";
    local $/ = undef;
    return readline $handle;
}

sub write_file ( $path, $contents ) {
    open my $handle, '>:raw', $path or die "write $path: $!";
    print {$handle} $contents or die "write $path: $!";
    close $handle             or die "close $path: $!";
    return;
}

sub source_copy () {
    my $root = File::Temp::tempdir( CLEANUP => 1 );
    for my $path (@source) {
        my ($directory) = $path =~ m{\A(.+)/[^/]+\z};
        make_path("$root/$directory");
        copy( $path, "$root/$path" ) or die "copy $path: $!";
    }
    return $root;
}

sub replace_one ( $root, $path, $before, $after ) {
    my $contents = read_file("$root/$path");
    my $count    = $contents =~ s/\Q$before\E/$after/;
    is $count, 1, "the fixture changes one $path contract";
    write_file( "$root/$path", $contents );
    return;
}

sub generate ($root) {
    my $output = File::Temp::tempdir( CLEANUP => 1 );
    my $status = system( $^X, 'xt/bin/publication-proof-rules', $output, $root );
    return ( $status >> 8, "$output/PublicationRules.lean" );
}

subtest 'production publication rules generate one source-bound Lean module' => sub {
    my ( $status, $rules ) = generate( source_copy() );
    is $status, 0, 'the production sources satisfy the proof extractor';
    ok -f $rules, 'the extractor writes the publication rules';
    my $source = -f $rules ? read_file($rules) : q{};
    like $source, qr/def rejectedCode : Nat := 4/,                'the provider rejection code reaches Lean';
    like $source, qr/def ambiguousCode : Nat := 5/,               'the ambiguous provider code reaches Lean';
    like $source, qr/def notSubmittedCode : Nat := 6/,            'the no-request code reaches Lean';
    like $source, qr/def cleanupCodes : List Nat := \[1, 4, 6\]/, 'the workflow cleanup cases reach Lean';
    like $source, qr/def durableRetryStates : Bool := true/,      'the typed durable retry states reach Lean';
    like $source, qr/def durableAttemptBeforePost : Bool := true/,
      'the attempt recorded before the request reaches Lean';
    like $source, qr/def retryNeedsProviderOutcome : Bool := true/,
      'the provider outcome that a retry needs reaches Lean';
    like $source, qr/def unstartedRequestIsNotSubmitted : Bool := true/, 'the request that never started reaches Lean';
};

subtest 'extracted values follow the source' => sub {
    my $root = source_copy();
    replace_one( $root, 'xt/release-publish/pause.rs',        'Self::Rejected(_) => 4', 'Self::Rejected(_) => 7' );
    replace_one( $root, '.github/workflows/publish-cpan.yml', '4) outcome=rejected ;;', '7) outcome=rejected ;;' );
    my ( $status, $rules ) = generate($root);
    is $status, 0, 'the changed values still form publication rules';
    my $source = -f $rules ? read_file($rules) : q{};
    like $source, qr/def rejectedCode : Nat := 7/,                'the rejection code comes from the adapter';
    like $source, qr/def cleanupCodes : List Nat := \[1, 6, 7\]/, 'the cleanup codes come from the workflow';

    my $unmapped = source_copy();
    replace_one( $unmapped, 'xt/release-publish/pause.rs', 'Self::Rejected(_) => 4', 'Self::Rejected(_) => 7' );
    my ($refused) = generate($unmapped);
    isnt $refused, 0, 'an adapter code that the workflow does not map is refused';
};

subtest 'each counterexample changes one publication fact' => sub {
    my ( $status, $rules ) = generate( source_copy() );
    is $status, 0, 'the production sources satisfy the proof extractor';
    my %production  = map { $_ => 1 } split /\n/, -f $rules ? read_file($rules) : q{};
    my ($directory) = $rules =~ m{\A(.+)/[^/]+\z};
    my %variant     = (
        AbandonedSubmissionClaim      => 'def claimedResumesSubmission : Bool := false',
        AmbiguousReplyCleanup         => 'def cleanupCodes : List Nat := [1, 4, 5, 6]',
        LostRetryState                => 'def durableRetryStates : Bool := false',
        ResubmittedAttempt            => 'def attemptedReconciles : Bool := false',
        ResubmittedPublicRelease      => 'def publicReleaseReconciles : Bool := false',
        RetryWithoutProviderOutcome   => 'def retryNeedsProviderOutcome : Bool := false',
        UnrecordedSubmissionAttempt   => 'def durableAttemptBeforePost : Bool := false',
        UnstartedRequestLeftAmbiguous => 'def unstartedRequestIsNotSubmitted : Bool := false',
    );
    for my $name ( sort keys %variant ) {
        my $path    = "$directory/$name.lean";
        my @changed = grep { !$production{$_} } split /\n/, -f $path ? read_file($path) : q{};
        is \@changed, [ $variant{$name} ], "$name changes one fact";
    }
};

subtest 'source drift is rejected before proof checking' => sub {
    my @case = (
        [
            'draft state',
            'xt/release-publish/draft.rs',
            'PublicationState::Rejected | PublicationState::NotSubmitted => "recover"',
            'PublicationState::Rejected | PublicationState::NotSubmitted => "reconcile"'
        ],
        [
            'stage claimed action',
            'xt/release-publish/draft.rs',
            'PublicationState::Claimed => "submit",',
            'PublicationState::Claimed => "reconcile",'
        ],
        [
            'stage attempted and public actions',
            'xt/release-publish/draft.rs',
            "PublicationState::Attempted\n                | PublicationState::PublishedClaimed\n                | PublicationState::PublishedAttempted => \"reconcile\",",
            "PublicationState::Attempted\n                | PublicationState::PublishedClaimed\n                | PublicationState::PublishedAttempted => \"submit\","
        ],
        [
            'claim claimed action',
            'xt/release-publish/draft.rs',
            'PublicationState::Claimed => println!("action=submit"),',
            'PublicationState::Claimed => println!("action=reconcile"),'
        ],
        [
            'claim attempted and public actions',
            'xt/release-publish/draft.rs',
            "PublicationState::Attempted\n            | PublicationState::PublishedClaimed\n            | PublicationState::PublishedAttempted => println!(\"action=reconcile\"),\n            PublicationState::Empty => {",
            "PublicationState::Attempted\n            | PublicationState::PublishedClaimed\n            | PublicationState::PublishedAttempted => println!(\"action=submit\"),\n            PublicationState::Empty => {"
        ],
        [
            'begin claimed action',
            'xt/release-publish/draft.rs',
            "self.check_submission(&release, &digest)?;\n                println!(\"action=submit\");",
            "self.check_submission(&release, &digest)?;\n                println!(\"action=reconcile\");"
        ],
        [
            'begin attempted and public actions',
            'xt/release-publish/draft.rs',
            "PublicationState::Attempted\n            | PublicationState::PublishedClaimed\n            | PublicationState::PublishedAttempted => println!(\"action=reconcile\"),\n            PublicationState::Empty\n            | PublicationState::Staged",
            "PublicationState::Attempted\n            | PublicationState::PublishedClaimed\n            | PublicationState::PublishedAttempted => println!(\"action=submit\"),\n            PublicationState::Empty\n            | PublicationState::Staged"
        ],
        [
            'begin durable attempt',
            'xt/release-publish/draft.rs',
            "PublicationState::Claimed => {\n                self.upload(&self.staging_dir.join(self.submission()))?;",
            "PublicationState::Claimed => {\n                self.check_receipt(&release, &digest)?;"
        ],
        [
            'retry provider outcome',                                      'xt/release-publish/draft.rs',
            '.ok_or("an attempted submission needs a provider outcome")?', '.unwrap_or(SubmissionOutcome::Rejected)'
        ],
        [
            'unstarted request outcome',
            'xt/release-publish/pause.rs',
            'Err(Execution::Unstarted(error)) => Err(Failure::NotSubmitted(',
            'Err(Execution::Unstarted(error)) => Err(Failure::Ambiguous('
        ],
        [
            'invalid candidate outcome',
            'xt/release-publish/pause.rs',
            'Err(error) if command == "publish" => Err(Failure::NotSubmitted(error))',
            'Err(error) if command == "publish" => Err(Failure::Invalid(error))'
        ],
        [
            'workflow cleanup codes',
            '.github/workflows/publish-cpan.yml',
            '1|6) outcome=not-submitted ;;',
            '6) outcome=not-submitted ;;'
        ],
        [
            'durable cleanup command',
            '.github/workflows/publish-cpan.yml',
            'draft retry-rejected "$outcome"',
            'draft retry-rejected'
        ],
        [
            'extra PAUSE submission',
            '.github/workflows/publish-cpan.yml',
            'run: draft begin >> "$GITHUB_OUTPUT"',
            "run: |\n          draft begin >> \"\$GITHUB_OUTPUT\"\n"
              . '          pause publish "$CPAN_STAGING_DIR/$CPAN_ARCHIVE_NAME" "$ORIGINAL_SHA256"'
        ],
        [
            'weakened PAUSE submission guard',
            '.github/workflows/publish-cpan.yml',
            "if: steps.begin.outputs.action == 'submit'",
            "if: steps.begin.outputs.action == 'submit' || always()"
        ],
    );
    for my $case (@case) {
        my $root = source_copy();
        replace_one( $root, @$case[ 1 .. 3 ] );
        my ($status) = generate($root);
        isnt $status, 0, "$case->[0] drift is rejected";
    }
    Gate::checked( 'publication proof drift fixtures', scalar @case, at_least => 10 );
};

subtest 'the maintained proof gate checks publication transitions' => sub {
    my $runner = read_file('xt/bin/check-measurement-proofs');
    like $runner, qr/Publication[.]lean/,          'the proof runner copies the publication model';
    like $runner, qr/PublicationContracts[.]lean/, 'the proof runner copies the publication contracts';
    like $runner, qr/publication-proof-rules/,     'the proof runner extracts production publication rules';
    my $checker = read_file('xt/proofs/check.pl');
    like $checker, qr/checked\('Publication'\)/, 'the kernel checks the publication model';
    like $checker, qr/verify_axioms\( 'PublicationContracts', 'Publication'/,
      'the proof gate inspects publication theorem axioms';
    like $checker, qr/rejects_at\( \$variant, 'Publication'/, 'the proof gate rejects every publication counterexample';
};

done_testing;

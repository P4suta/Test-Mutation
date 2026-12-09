use v5.36;
use Test2::V0;
use YAML::PP   ();
use File::Temp ();
use lib 't/lib';
use Gate;

my $path = '.github/workflows/publish-cpan.yml';
ok -f $path, 'the Perl publication workflow exists' or bail_out('missing publication workflow');
my $workflow = YAML::PP->new( schema => ['Failsafe'] )->load_file($path);
my $gate     = $workflow->{jobs}{verify};
my $job      = $workflow->{jobs}{publish};
my @steps    = $job->{steps}->@*;
my %steps    = map { $_->{id} => $_ } grep { exists $_->{id} } @steps;
my $source   = 'f1' x 20;
my $temp     = File::Temp::tempdir( CLEANUP => 1 );

sub select_candidate (%extra) {
    local %ENV = (
        %ENV,
        CPAN_SOURCE_SHA   => $source,
        VERIFIED_SOURCE   => $source,
        CPAN_VERSION      => '0.001',
        VERIFIED_VERSION  => '0.001',
        CPAN_ARCHIVE_NAME => 'Test-Mutation-0.001.tar.gz',
        ARTIFACT_ID       => '123',
        RUNNER_TEMP       => $temp,
        GITHUB_ENV        => "$temp/env",
        %extra,
    );
    return system( 'bash', '-eu', '-o', 'pipefail', '-c', $steps{candidate}{run} ) == 0;
}

sub read_text ($path) {
    return q{} unless -f $path;
    open my $handle, '<', $path or die "Cannot read $path: $!";
    local $/ = undef;
    return <$handle> // q{};
}

sub submit_with_status ($pause_status) {
    my $case    = File::Temp::tempdir( CLEANUP => 1 );
    my %command = (
        pause => qq{#!/bin/sh\nexit "\$PAUSE_STATUS"\n},
        draft => qq{#!/bin/sh\nprintf '%s\\n' "\$*" >> "\$DRAFT_CALLS"\n},
    );
    for my $name ( sort keys %command ) {
        open my $handle, '>', "$case/$name" or die "Cannot write $case/$name: $!";
        print {$handle} $command{$name};
        close $handle or die "Cannot close $case/$name: $!";
        chmod 0755, "$case/$name" or die "Cannot make $case/$name executable: $!";
    }
    my $output = "$case/output";
    my $calls  = "$case/calls";
    local %ENV = (
        %ENV,
        PATH              => "$case:$ENV{PATH}",
        PAUSE_STATUS      => $pause_status,
        DRAFT_CALLS       => $calls,
        GITHUB_OUTPUT     => $output,
        CPAN_STAGING_DIR  => $case,
        CPAN_ARCHIVE_NAME => 'Test-Mutation-0.001.tar.gz',
        ORIGINAL_SHA256   => 'a1' x 32,
    );
    my $raw = system( 'bash', '-eu', '-o', 'pipefail', '-c', $steps{submit}{run} );
    return ( $raw >> 8, read_text($output), read_text($calls) );
}

subtest 'the release call verifies the selected source without a publication credential' => sub {
    is [ sort keys $workflow->{on}->%* ], ['workflow_call'], 'publication requires a release caller';
    is [ sort keys $workflow->{on}{workflow_call}{inputs}->%* ], [qw(release_id source_sha tag version)],
      'the caller selects the source, version, tag and draft';
    is $gate->{uses}, './.github/workflows/release-gate.yml', 'the full repository release gate checks the candidate';
    is $gate->{with}{source_sha}, '${{ inputs.source_sha }}', 'verification checks the requested commit';
    is $gate->{with}{version},    '${{ inputs.version }}',    'verification checks the selected Perl version';
    is $gate->{permissions}, { actions => 'read', contents => 'read', statuses => 'read' },
      'the publication caller grants read access to artifacts, commits and local statuses';
    my $proposal = YAML::PP->new( schema => ['Failsafe'] )->load_file('.github/workflows/release-please.yml');
    is $proposal->{jobs}{publish}{permissions}{statuses}, 'read',
      'the upstream reusable workflow grants access to local statuses';
    ok !exists $gate->{secrets}, 'candidate execution receives no environment credential';
    like $gate->{if}, qr{github[.]ref == 'refs/heads/main'}, 'the trusted workflow runs from main';
    like $gate->{if}, qr{github[.]ref_protected},            'publication requires branch protection';
    is $job->{needs},       'verify', 'the publishing job depends on all candidate checks';
    is $job->{environment}, 'cpan',   'only the publisher receives the publication environment';
    cmp_ok $job->{'timeout-minutes'}, '>=', 120, 'the publisher can wait for the CPAN Index';
};

subtest 'publication rejects a mismatched source or distribution artifact' => sub {
    my ($checkout) = grep { exists $_->{uses} && $_->{uses} =~ m{\Aactions/checkout@} } @steps;
    is $checkout->{with}{ref},                   '${{ github.sha }}', 'publication code comes from protected main';
    is $checkout->{with}{'persist-credentials'}, 'false',             'the checkout saves no deployment credentials';
    my ($download) = grep { exists $_->{uses} && $_->{uses} =~ m{\Aactions/download-artifact@} } @steps;
    is $download->{with}{'artifact-ids'}, '${{ needs.verify.outputs.artifact_id }}',
      'the workflow downloads the verified artifact';
    is $job->{env}{CPAN_ARCHIVE_SHA256}, '${{ needs.verify.outputs.archive_sha256 }}',
      'the expected digest comes from the release gate';
    ok select_candidate(), 'the release job admits the matching source and archive';
    for my $case (
        [ VERIFIED_SOURCE   => 'd2' x 20 ],
        [ VERIFIED_VERSION  => '0.002' ],
        [ CPAN_ARCHIVE_NAME => 'another.tar.gz' ],
        [ ARTIFACT_ID       => q{} ],
      )
    {
        ok !select_candidate( $case->@* ), "the release job rejects a mismatched $case->[0]";
    }
};

subtest 'only a newly reserved submission can send the Perl archive' => sub {
    is [ map { $_->{id} } grep { exists $_->{id} } @steps ],
      [qw(candidate stage recover credential preflight claim begin submit reconcile finish)],
      'verify, reserve and durably mark the archive before submission';
    is $steps{recover}{if}, q{steps.stage.outputs.action == 'recover'},
      'a durable provider outcome resumes cleanup before another attempt';
    like $steps{recover}{run}, qr/draft retry-rejected/, 'recovery removes an outcome marker idempotently';
    is $steps{credential}{if}, q{steps.stage.outputs.action != 'reconcile'},
      'a claim without a submission attempt may recover its credential';
    is $steps{preflight}{if}, $steps{credential}{if}, 'a first submission checks the credential';
    is $steps{claim}{if}, q{steps.stage.outputs.action == 'prepare'},
      'an unclaimed archive is reserved after preflight';
    is $steps{begin}{if}, $steps{credential}{if}, 'a recoverable claim receives a durable submission marker';
    like $steps{begin}{run}, qr/draft begin/, 'the controller records an attempted submission';
    is $steps{submit}{if}, q{steps.begin.outputs.action == 'submit'}, 'only a newly recorded attempt may submit';
    like $steps{submit}{run}, qr/draft retry-rejected/,
      'a definite pre-submission failure or rejection releases the attempt';
    like $steps{submit}{run}, qr/GITHUB_OUTPUT/,
      'an accepted, pending or ambiguous submission continues to reconciliation';
    is [ map { $_->{id} } grep { exists $_->{env}{PAUSE_TOKEN} } @steps ], [qw(preflight submit)],
      'only preflight and submission receive the upload token';
    is $steps{credential}{with}{ 'inject-env-vars' }, 'false',
      'the secret provider does not export tokens into later steps';
    like $steps{reconcile}{run},  qr/pause reconcile/, 'recovery checks the public bytes';
    like $steps{reconcile}{name}, qr/CPAN Index/,      'recovery waits for the main package index';
    like $steps{reconcile}{if}, qr/steps[.]stage[.]outputs[.]action == 'reconcile'/,
      'an existing attempt retries by reading the registry';
    like $steps{reconcile}{if}, qr/steps[.]submit[.]outputs[.]outcome/,
      'an uncertain submission outcome cannot issue another POST';
    like $steps{reconcile}{run}, qr/attempt<=90.*?sleep 60/s,
      'the read-only reconciliation allows the index ninety minutes to converge';
    like $steps{finish}{run}, qr/draft finish/,
      'the release controller rechecks the registry before making the release public';
};

subtest 'submission outcomes follow recoverable transitions' => sub {
    for my $case ( [ 0 => 'accepted' ], [ 3 => 'pending' ], [ 5 => 'ambiguous' ] ) {
        my ( $status, $output, $calls ) = submit_with_status( $case->[0] );
        is $status, 0,                      "submission status $case->[0] continues to reconciliation";
        is $output, "outcome=$case->[1]\n", "submission status $case->[0] records $case->[1]";
        is $calls,  q{},                    "submission status $case->[0] keeps the attempt marker";
    }
    for my $case ( [ 1 => 'not-submitted' ], [ 4 => 'rejected' ], [ 6 => 'not-submitted' ] ) {
        my ( $status, $output, $calls ) = submit_with_status( $case->[0] );
        is $status, $case->[0],                    "submission status $case->[0] fails the publication";
        is $output, q{},                           "submission status $case->[0] cannot enter reconciliation";
        is $calls,  "retry-rejected $case->[1]\n", "submission status $case->[0] records $case->[1] before cleanup";
    }
};

Gate::checked( 'publication steps', scalar keys %steps, at_least => 10 );
done_testing;

use v5.36;
use Test2::V0;
use Test::Mutation::Runner;
use Test::Mutation::Settings;
use Test::Mutation::Verdict;

## no critic (Modules::RequireFilenameMatchesPackage)
{

    package Local::VerificationMutant;

    sub id ($self) { return $self->{id} }
}
## use critic

sub killed () {
    return Test::Mutation::Verdict::step(
        Test::Mutation::Verdict::start(),
        {
            test        => 't/example.t',
            result      => 'fail',
            served      => 1,
            load_failed => 0,
            bypassed    => 0,
            syntax      => undef,
        }
    );
}

sub survived () {
    my $observed = Test::Mutation::Verdict::step(
        Test::Mutation::Verdict::start(),
        {
            test        => 't/example.t',
            result      => 'pass',
            served      => 1,
            load_failed => 0,
            bypassed    => 0,
            syntax      => undef,
        }
    );
    return Test::Mutation::Verdict::conclude($observed);
}

## no critic (Subroutines::ProtectPrivateSubs)
subtest 'the measurement input records whether named mutants require fresh confirmation' => sub {
    for my $case ( [ [], '0' ], [ ['0123456789ab'], '1' ], [ [qw(0123456789ab abcdef012345)], '1' ] ) {
        my ( $ids, $expected ) = @$case;
        my $config = Test::Mutation::Settings::of_call( { root => '.', mutant => $ids } );
        my $mode   = Test::Mutation::Runner::_confirms_named_mutants($config);
        is "$mode", $expected, 'the digest retains its confirmation mode for ' . scalar(@$ids) . ' named mutants';
    }
};

## no critic (Subroutines::ProtectPrivateSubs)
subtest 'confirmation has one finite transition for every verdict phase' => sub {
    my $killed      = killed();
    my $survived    = survived();
    my $uncovered   = Test::Mutation::Verdict::conclude( Test::Mutation::Verdict::start() );
    my $first       = killed();
    my @transitions = (
        [ 'ordinary candidate', 0, undef,  $killed,    'complete', 'Killed',     1 ],
        [ 'explicit killed',    1, undef,  $killed,    'repeat',   undef,        0 ],
        [ 'explicit survived',  1, undef,  $survived,  'repeat',   undef,        0 ],
        [ 'terminal verdict',   1, undef,  $uncovered, 'complete', 'NoCoverage', 0 ],
        [ 'confirmation',       1, $first, $killed,    'complete', 'Killed',     2 ],
    );

    for my $case (@transitions) {
        my ( $label, $explicit, $prior, $trial, $kind, $status, $tests ) = @$case;
        my $transition = Test::Mutation::Runner::_confirmation_transition( $explicit, $prior, $trial );
        is $transition->{kind},            $kind,   "$label chooses one transition";
        is $transition->{verdict}{status}, $status, "$label returns the intended verdict phase";
        is $transition->{verdict}{tests},  $tests,  "$label accounts for completed tests";
    }
};

## no critic (Subroutines::ProtectPrivateSubs)
subtest 'an explicit verdict makes exactly one confirmation attempt' => sub {
    my $trial  = killed();
    my $config = Test::Mutation::Settings::of_call( { root => '.', mutant => ['0123456789ab'] } );
    my $job    = { tests   => ['t/example.t'], index => 1, verdict => $trial, spec => 'first-spec' };
    my $run    = { config  => $config };
    my $task   = { payload => { job => $job, kind => 'test' } };
    my $repeats;
    my @released;
    my $starting;

    no warnings qw(redefine);                                                                  ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Runner::_after_test         = sub { return };                       ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Runner::_record_observation = sub { return };                       ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Runner::_release            = sub ( $actual_run, $actual_job ) {    ## no critic (Variables::ProtectPrivateVars)
        push @released, $actual_job->{spec};
        $actual_job->{restore_error} = 'first copy could not be restored';
        return;
    };
    local *Test::Mutation::Runner::_next_test = sub ( $actual_run, $actual_job, $baseline ) {    ## no critic (Variables::ProtectPrivateVars)
        ++$repeats;
        $starting = [
            $actual_job->{index},               $actual_job->{verdict},
            exists $actual_job->{spec} ? 1 : 0, exists $actual_job->{restore_error} ? 1 : 0
        ];
        $actual_job->{verdict} = $trial;
        $actual_job->{index}   = 1;
        return 'repeat';
    };
    local *Test::Mutation::Runner::_next_code = sub { return 'done' };                           ## no critic (Variables::ProtectPrivateVars)

    is Test::Mutation::Runner::_after_task( $run, {}, $task, {} ), 'repeat', 'the first verdict starts confirmation';
    is $job->{first},                                              $trial, 'the confirmation retains the first verdict';
    is $starting, [ 0, Test::Mutation::Verdict::start(), 0, 0 ],
      'the confirmation starts a fresh verdict and discards the old copy state';
    is Test::Mutation::Runner::_after_task( $run, {}, $task, {} ), 'done', 'the repeated verdict completes the job';
    is $repeats,               1,              'the completed confirmation schedules no third attempt';
    is \@released,             ['first-spec'], 'the first copy is released exactly once before confirmation';
    is $job->{verdict}{tests}, 2,              'the confirmed verdict accounts for both observations';
    ok !exists $job->{first}, 'the completed confirmation consumes its first verdict';
};

## no critic (Subroutines::ProtectPrivateSubs)
subtest 'retiring baseline references discards each defined root once' => sub {
    my $run = {
        free => {
            reference => [ { root => undef }, { root => 'copy' }, { root => 'copy' } ],
        },
        controls => {
            first  => { root => 'control' },
            second => { same => 1 },
        },
        pristine => undef,
    };
    my @discarded;
    no warnings qw(redefine);                                   ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Runner::_discard = sub (@paths) {    ## no critic (Variables::ProtectPrivateVars)
        @discarded = @paths;
        return;
    };

    Test::Mutation::Runner::_retire_baseline_references($run);
    is \@discarded, [qw(copy control)], 'cleanup preserves first occurrence order without undefined roots';
    ok !exists $run->{free},     'the retired copy pool is absent';
    ok !exists $run->{controls}, 'the retired control proofs are absent';
    ok !exists $run->{pristine}, 'no retired pristine root remains available';
};

## no critic (Subroutines::ProtectPrivateSubs)
subtest 'verification inspects the full observation sequence after malformed rows' => sub {
    my $expected = bless { id => 'aaaaaaaaaaaa' }, 'Local::VerificationMutant';
    my $unknown  = bless { id => 'xxxxxxxxxxxx' }, 'Local::VerificationMutant';
    my $cached   = { status => 'Survived', reason => undef, by => undef };
    my $changed  = { mutant => $expected, status => 'Killed', reason => undef, by => 't/example.t' };
    my $same     = { mutant        => $expected, $cached->%* };
    my $entries  = { $expected->id => $cached,   $unknown->id => $cached };
    my @cases    = (
        [ 'missing mutant',   [ {},                                  $changed ] ],
        [ 'unknown mutant',   [ { mutant => $unknown, $cached->%* }, $changed ] ],
        [ 'duplicate mutant', [ $same,                               $same ] ],
    );

    for my $case (@cases) {
        my ( $label, $observations ) = @$case;
        my $outcome = Test::Mutation::Runner::_verification_outcome( [ $expected->id ], $observations, $entries );
        is $outcome->{complete}, 0, "$label prevents cache acceptance";
        is $outcome->{changed_id}, $label eq 'duplicate mutant' ? undef : $expected->id,
          "$label does not hide a later changed verdict";
    }
    is Test::Mutation::Runner::_verification_outcome( [ $expected->id ], [$same], $entries ),
      { complete => 1, changed_id => undef }, 'one matching row completes verification of the sample';
    for my $field (qw(status reason by)) {
        my $before = { status => 'Killed', reason => 'fail', by => 't/old.t' };
        my $after  = { mutant => $expected, %$before, $field => 'changed' };
        my $got =
          Test::Mutation::Runner::_verification_outcome( [ $expected->id ], [$after], { $expected->id => $before } );
        is $got, { complete => 1, changed_id => $expected->id }, "a changed $field invalidates the cached verdict";
    }
    my $partial = Test::Mutation::Runner::_verification_outcome( [ $expected->id, $unknown->id ], [$same], $entries );
    ok !$partial->{complete}, 'one missing sampled observation prevents complete verification';
};

## no critic (Subroutines::ProtectPrivateSubs)
subtest 'publication changes memory only after durability succeeds' => sub {
    my $mutant = bless { id => 'bbbbbbbbbbbb' }, 'Local::VerificationMutant';
    my $entry  = { mutant => $mutant, status => 'Survived' };
    my $run;
    $run = { listener => sub ( $name, $payload ) { push @{ $run->{events} }, [ $name, $payload ]; return } };
    my $cache      = { path        => 'cache' };
    my $entries    = { $mutant->id => undef };
    my $unfinished = { $mutant->id => { mutant => $mutant } };
    my @saved      = ( 0, 1 );
    my @waits;
    no warnings qw(redefine);                                                                                          ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Runner::_save_observation = sub ( $actual_run, $actual_cache, $actual_entry, $may_wait ) {  ## no critic (Variables::ProtectPrivateVars)
        push @waits, $may_wait;
        return shift @saved;
    };
    my $checkpoint = Test::Mutation::Runner::_publish_finished( $run, $cache, $entry, $entries, $unfinished );

    is $checkpoint->(0), 0, 'a failed durability attempt remains pending';
    is $entries, { $mutant->id => undef }, 'a failed durability attempt preserves the unpublished reservation';
    ok exists $unfinished->{ $mutant->id }, 'a failed durability attempt remains unfinished';
    is $run->{events}, undef, 'a failed durability attempt emits no completion event';

    is $checkpoint->(1),          1,      'a durable result acknowledges completion';
    is $entries->{ $mutant->id }, $entry, 'the durable result enters memory once';
    ok !exists $unfinished->{ $mutant->id }, 'the durable result leaves unfinished work';
    is $run->{events}, [ [ 'mutant', $entry ] ], 'the durable result emits one completion event';

    is $checkpoint->(0), 1,                        'a repeated checkpoint acknowledges the published result';
    is \@waits,          [ 0, 1 ],                 'the repeated checkpoint performs no extra durable write';
    is $run->{events},   [ [ 'mutant', $entry ] ], 'the repeated checkpoint emits no duplicate event';
};

## no critic (Subroutines::ProtectPrivateSubs)
subtest 'observation transitions separate normal and detector phases' => sub {
    my $mutant  = bless { id => 'cccccccccccc' }, 'Local::VerificationMutant';
    my $outcome = sub ($result) {
        return {
            test        => 't/example.t',
            result      => $result,
            served      => 1,
            load_failed => 0,
            bypassed    => 0,
            syntax      => undef,
        };
    };
    my @cases = (
        [ 'normal observation',  undef,  'pass', undef,   0, 1, 1 ],
        [ 'successful detector', 'hint', 'fail', undef,   1, 1, 1 ],
        [ 'failed detector',     'hint', 'pass', undef,   1, 0, 0 ],
        [ 'failed restore',      'hint', 'fail', 'error', 1, 0, 0 ],
    );

    for my $case (@cases) {
        my ( $label, $detector, $result, $release_error, $releases, $index, $observations ) = @$case;
        my $job = {
            mutant   => $mutant,
            tests    => ['t/example.t'],
            index    => 0,
            verdict  => Test::Mutation::Verdict::start(),
            duration => 0,
            outcome  => $outcome->($result),
            defined $detector ? ( detector => $detector ) : (),
        };
        my $run = { stats => {} };
        my $released;
        no warnings qw(redefine);                          ## no critic (TestingAndDebugging::ProhibitNoWarnings)
        local *Test::Mutation::Runner::_release = sub {    ## no critic (Variables::ProtectPrivateVars)
            ++$released;
            $job->{restore_error} = $release_error if defined $release_error;
            return;
        };

        Test::Mutation::Runner::_record_observation( $run, $job );
        is $released || 0, $releases, "$label has the intended release effect";
        is $job->{index},  $index,    "$label has the intended progress";
        my $recorded = 0;
        $recorded += @$_ for @{ $job->{observations} || [] };
        is $recorded, $observations, "$label retains only accepted observations";
        is $run->{stats}{verifications} || 0, $detector && !$observations ? 1 : 0,
          "$label accounts for each discarded detector";
    }
};

## no critic (Subroutines::ProtectPrivateSubs)
subtest 'the task adapter records one observation before continuing' => sub {
    my $mutant = bless { id => 'dddddddddddd' }, 'Local::VerificationMutant';
    my $config = Test::Mutation::Settings::of_call( { root => '.' } );
    my $job    = {
        mutant   => $mutant,
        tests    => ['t/example.t'],
        index    => 0,
        verdict  => Test::Mutation::Verdict::start(),
        duration => 0,
        outcome  => {
            test        => 't/example.t',
            result      => 'pass',
            served      => 1,
            load_failed => 0,
            bypassed    => 0,
            syntax      => undef,
        },
    };
    my $run  = { config  => $config };
    my $task = { payload => { job => $job, kind => 'test' } };
    no warnings qw(redefine);                                                           ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Runner::_after_test = sub { return };                        ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Runner::_next_test  = sub { return 'unexpected repeat' };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Runner::_next_code  = sub { return 'done' };                 ## no critic (Variables::ProtectPrivateVars)

    is Test::Mutation::Runner::_after_task( $run, {}, $task, {} ), 'done', 'the completed observation continues';
    is $job->{index},                                              1,      'the adapter advances the test index once';
    is $job->{observations}, [ [ $job->{outcome} ] ], 'the adapter retains the completed outcome once';
};

done_testing;

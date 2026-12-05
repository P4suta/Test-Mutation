use v5.36;
use Test2::V0;
use Test::Mutation::Runner;
use Test::Mutation::Settings;
use Test::Mutation::Verdict;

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

## no critic (Subroutines::ProtectPrivateSubs)
subtest 'an explicit verdict makes exactly one confirmation attempt' => sub {
    my $trial  = killed();
    my $config = Test::Mutation::Settings::of_call( { root => '.', mutant => ['0123456789ab'] } );
    my $job    = { tests   => ['t/example.t'], index => 1, verdict => $trial };
    my $run    = { config  => $config };
    my $task   = { payload => { job => $job, kind => 'test' } };
    my $repeats;

    no warnings qw(redefine);                                                                             ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Runner::_after_test         = sub { return };                                  ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Runner::_record_observation = sub { return };                                  ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Runner::_release            = sub { return };                                  ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Runner::_next_test          = sub ( $actual_run, $actual_job, $baseline ) {    ## no critic (Variables::ProtectPrivateVars)
        ++$repeats;
        $actual_job->{verdict} = $trial;
        $actual_job->{index}   = 1;
        return 'repeat';
    };
    local *Test::Mutation::Runner::_next_code = sub { return 'done' };                                    ## no critic (Variables::ProtectPrivateVars)

    is Test::Mutation::Runner::_after_task( $run, {}, $task, {} ), 'repeat', 'the first verdict starts confirmation';
    is $job->{first},                                              $trial, 'the confirmation retains the first verdict';
    is Test::Mutation::Runner::_after_task( $run, {}, $task, {} ), 'done', 'the repeated verdict completes the job';
    is $repeats, 1, 'the completed confirmation schedules no third attempt';
    ok !exists $job->{first}, 'the completed confirmation consumes its first verdict';
};

done_testing;

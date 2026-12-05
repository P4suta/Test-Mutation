use v5.36;
use Test2::V0;
use Test::Mutation::CommandOutcome;
use Test::Mutation::Pool::Windows;
use Test::Mutation::Runner;

subtest 'wait results form one exhaustive command outcome' => sub {
    my @cases = (
        [ [ 0, 0, q{} ],        { kind => 'exited', status => 0 },                              0 ],
        [ [ 37 << 8, 0, q{} ],  { kind => 'exited', status => 37 },                             37 ],
        [ [ 15, 0, q{} ],       { kind => 'signaled', signal => 15 },                           143 ],
        [ [ -1, 1, 'absent' ],  { kind => 'launch-failed', missing => 1, reason => 'absent' },  undef ],
        [ [ -1, 0, 'refused' ], { kind => 'launch-failed', missing => 0, reason => 'refused' }, undef ],
    );
    for my $case (@cases) {
        my ( $wait, $expected, $status ) = @$case;
        my $outcome = Test::Mutation::CommandOutcome::from_wait($wait);
        is $outcome, $expected, "$expected->{kind} preserves its platform result";
        is Test::Mutation::CommandOutcome::public_status($outcome), $status,
          "$expected->{kind} has one public status mapping";
    }
};

subtest 'the wait boundary rejects malformed tuples and outcomes' => sub {
    like dies { Test::Mutation::CommandOutcome::from_wait( [0] ) }, qr/type constraint|parameter/,
      'a partial wait result cannot become an outcome';
    like dies { Test::Mutation::CommandOutcome::public_status( { kind => 'other' } ) }, qr/type constraint|parameter/,
      'an unknown outcome cannot reach the public mapping';
};

subtest 'the Windows adapter forwards its result through the common outcome' => sub {
    local $^O = 'MSWin32';
    my @calls;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Pool::Windows::run_command = sub ( $command, $cwd ) {
        push @calls, [ [@$command], $cwd ];
        return [ 37 << 8, 0, q{} ];
    };
    my $outcome = Test::Mutation::Runner->can('_run_command_outcome')->( {}, [ 'program', 'argument' ], 'C:\work' );
    is $outcome, { kind => 'exited', status => 37 }, 'the adapter preserves the Windows exit status';
    is \@calls, [ [ [ 'program', 'argument' ], 'C:\work' ] ], 'the selected adapter receives the command once';
};

done_testing;

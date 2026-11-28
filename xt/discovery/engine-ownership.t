use v5.36;
use Test2::V0;
use Errno       ();
use POSIX       ();
use Time::HiRes ();
use lib 't/lib', 'xt/discovery/lib';
use Gate;

our ( $wait_result, @operations );    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::waitpid = sub ( $pid, $flags ) {
        push @operations, [ wait => $pid, $flags ];
        $! = Errno::ECHILD() if $wait_result < 0;    ## no critic (Variables::RequireLocalizedPunctuationVars)
        $? = 7 << 8;                                 ## no critic (Variables::RequireLocalizedPunctuationVars)
        return $wait_result;
    };
    *CORE::GLOBAL::kill = sub (@arguments) {
        push @operations, [ signal => @arguments ];
        return 1;
    };
}

use Discovery::Engine;

my $cases = 0;

subtest 'the discovery runner only signals an unreaped direct child' => sub {
    my $end = Discovery::Engine->can('_end');
    my $now = 0;
    no warnings 'redefine';
    local *Time::HiRes::time = sub { return $now += 10 };
    for my $case ( [ 42, -1 ], [ 42, 42 ] ) {
        my ( $pid, $state ) = @$case;
        local $wait_result = $state;
        local @operations  = ();
        my $result;
        my $error = dies { $result = $end->($pid) };
        if ( $state < 0 ) {
            like $error, qr/cannot wait for the discovery child/, 'a lost child rejects cleanup';
        }
        else {
            is $error,  undef,  'a child that already ended supplies its own status';
            is $result, 7 << 8, 'the wait status survives';
        }
        is \@operations, [ [ wait => 42, POSIX::WNOHANG() ] ], 'no signal reaches a reaped child or group';
        ++$cases;
    }
};

subtest 'the discovery wait boundary rejects reserved IDs and signals a live child' => sub {
    local $wait_result = 0;
    local @operations  = ();
    for my $pid ( undef, -1, 0, 1, 4_294_967_295 ) {
        like dies { Discovery::Child::signal_if_running( 'KILL', $pid, 1 ) }, qr/invalid discovery child PID/,
          'an invalid PID cannot enter the kernel';
        ++$cases;
    }
    is \@operations, [], 'reserved IDs reach no kernel operation';
    Discovery::Child::signal_if_running( 'KILL', 42, 1 );
    is \@operations, [ [ wait => 42, POSIX::WNOHANG() ], [ signal => 'KILL', -42, 42 ] ],
      'only the unreaped child and its group are requested';
    ++$cases;
};

Gate::checked( 'discovery child process cases', $cases, at_least => 8 );

done_testing;

use v5.36;
use Test2::V0;
use Errno ();
use POSIX ();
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

use Discovery::Child;

my $cases = 0;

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

Gate::checked( 'discovery child process cases', $cases, at_least => 6 );

done_testing;

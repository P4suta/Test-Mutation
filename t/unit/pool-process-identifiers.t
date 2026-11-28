use v5.36;
use Test2::V0;
use POSIX ();

my @requests;

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::kill = sub {
        push @requests, [ signal => @_ ];
        return scalar @_ - 1;
    };
    *CORE::GLOBAL::waitpid = sub ( $pid, $flags ) {
        push @requests, [ wait => $pid, $flags ];
        return $pid;
    };
}
use Test::Mutation::Pool;

my $group  = Test::Mutation::Pool->can('_signal_group');
my $family = Test::Mutation::Pool->can('_end_escaped');
my $reap   = Test::Mutation::Pool->can('_reaped');
my $wait   = Test::Mutation::Pool->can('_waited');

subtest 'specific child processes pass through the operating system boundary' => sub {
    $group->( { pid => 42 }, 'TERM' );
    $family->( 51, 52 );
    ok $reap->( { pid => 2 }, 10 ), 'the smallest specific group identifier can be reaped';
    my @signals = map { @$_[ 2 .. $#$_ ] } grep { $_->[0] eq 'signal' } @requests;
    is \@signals, [ -42, 42, -51, 51, -52, 52, -2, 2 ], 'signals name only the requested groups and processes';
    is [ grep { $_->[0] eq 'wait' } @requests ], [ [ wait => 2, POSIX::WNOHANG() ] ], 'the wait names the child';
};

subtest 'reserved and out-of-range process identifiers never reach the operating system' => sub {
    for my $pid ( undef, -1, 0, 1, 1.5, 'anything', 4_294_967_295 ) {
        @requests = ();
        ok dies { $group->( { pid => $pid }, 'TERM' ) }, 'an invalid group cannot be signaled';
        ok dies { $family->( 42, $pid ) },               'a list with an invalid identifier is rejected as a unit';
        ok dies { $reap->( { pid => $pid }, 10 ) },      'an invalid child cannot be reaped';
        ok dies { $wait->( { pid => $pid }, 0 ) },       'cleanup cannot wait on an invalid child';
        is \@requests, [], 'neither a signal nor a wait crossed the boundary';
    }
};

done_testing;

use v5.36;
use Test2::V0;
use Fcntl      qw(:flock);
use File::Temp ();
use POSIX      ();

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
use Test::Mutation::Workspace::Processes;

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

subtest 'workspace cleanup checks every lease holder before sending a signal' => sub {
    plan skip_all => 'Windows releases jobs through their kernel handles' if $^O eq 'MSWin32';
    my ( $lease, $path ) = File::Temp::tempfile( UNLINK => 1 );
    flock $lease, LOCK_SH or die "lock test lease: $!";
    my @holders = ( 2, 51 );
    my $now = 0;
    no warnings qw(once redefine);
    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Workspace::Processes::_proc_holders = sub { return @holders };
    local *Test::Mutation::Workspace::Processes::_lsof_holders = sub { return @holders };
    ## use critic
    local *Time::HiRes::time = sub { return ++$now };
    @requests = ();
    ok !Test::Mutation::Workspace::Processes::finish($path), 'a held lease still prevents deletion';
    is \@requests, [ [ signal => 'KILL', 2, 51 ] ], 'valid holders receive individual process signals';
    for my $pid ( undef, -1, 0, 1, 1.5, 'anything', 4_294_967_295 ) {
        @holders  = ( 51, $pid );
        @requests = ();
        ok dies { Test::Mutation::Workspace::Processes::finish($path) }, 'an invalid lease holder rejects the list';
        is \@requests, [], 'no partial list reached the operating system';
    }
};

done_testing;

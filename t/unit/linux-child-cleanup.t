use v5.36;
use Test2::V0;
use POSIX ();
use lib 't/lib';
use Capability;

my $pid    = 42;
my $reaped = 0;

BEGIN {
    die "load the supervisor after installing the process doubles\n" if exists $INC{'Test/Mutation/Pool/Posix.pm'};
    no warnings 'once';
    *CORE::GLOBAL::kill    = sub { die "the exited fixture does not need a signal\n" };
    *CORE::GLOBAL::waitpid = sub ( $candidate, $flags ) {
        die "unexpected child wait\n" if $reaped || $candidate != $pid || $flags != POSIX::WNOHANG();
        $reaped = 1;
        return $pid;
    };
    *CORE::GLOBAL::syscall = sub { die "unexpected native process call\n" };
}

use Test::Mutation::Pool::Posix;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the cleanup scope installs a POSIX child signal handler' );

my ( $listed, $exhausted ) = ( 0, 0 );
{
    no warnings qw(once redefine);
    local *Test::Mutation::Pool::Linux::children = sub {
        return [] unless $listed++;
        return [$pid];
    };
    local *Test::Mutation::Pool::Linux::has_children = sub {
        die "the kernel observation is now unavailable\n" if $exhausted;
        return 1 unless $reaped;
        $exhausted = 1;
        return 0;
    };
    my $cleanup = Test::Mutation::Pool::Posix->can('_reap_adopted');
    is dies { $cleanup->() }, undef, 'a later unavailable observation preserves confirmed completion';
}
ok $reaped,    'an empty procfs listing cannot release a child that still needs collection';
ok $exhausted, 'the supervisor confirmed that the kernel had no children before returning';

done_testing;

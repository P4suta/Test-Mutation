use v5.36;
use Test2::V0;
use Errno      ();
use File::Temp ();
use POSIX      ();
use lib 't/lib';
use Capability;

our $setpgrp_fails;    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    *CORE::GLOBAL::setpgrp = sub ( $pid, $group ) {
        if ( $setpgrp_fails && ( caller 0 )[0] eq 'Test::Mutation::Pool::Posix' ) {
            $! = Errno::EPERM();    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 0;
        }
        return CORE::setpgrp( $pid, $group );
    };
}

use Test::Mutation::Pool::Linux;
use Test::Mutation::Pool::Posix;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the POSIX command group uses fork and process groups' );

subtest 'a portable command owns its process group' => sub {
    pipe my $read, my $write or die "create command-group record: $!";
    no warnings 'redefine';
    local *Test::Mutation::Pool::Linux::adopt = sub { return 0 };
    my $process = Test::Mutation::Pool::Posix::start(
        sub {
            close $read or POSIX::_exit(125);
            my $record = join ' ', $$, getpgrp(0);
            syswrite( $write, $record ) == length $record or POSIX::_exit(125);
            close $write                                  or POSIX::_exit(125);
            POSIX::_exit(0);
        },
        [],
        [$write]
    );
    my $result = Test::Mutation::Pool::Posix::finish($process);
    my $count  = sysread $read, my $record, 128;
    close $read or die "close command-group record: $!";
    my ( $pid, $group ) = split ' ', $record;
    is $result->{status}, 0, 'the portable command exited cleanly';
    ok $count && $pid == $group, 'the command PID is its validated process-group identifier';
};

subtest 'group validation failure cannot release the command' => sub {
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    my $marker    = "$directory/unexpected-command";
    no warnings 'redefine';
    local *Test::Mutation::Pool::Linux::adopt = sub { return 0 };
    local $setpgrp_fails                      = 1;
    my $process = Test::Mutation::Pool::Posix::start(
        sub {
            open my $ran, '>', $marker or POSIX::_exit(125);
            close $ran or POSIX::_exit(125);
            POSIX::_exit(0);
        },
        []
    );
    my $error = dies { Test::Mutation::Pool::Posix::finish($process) };
    is $error, object { call id => 'process-unstartable' }, 'the group failure has the process startup error type';
    ok !-e $marker, 'the command did not run before group validation';
};

done_testing;

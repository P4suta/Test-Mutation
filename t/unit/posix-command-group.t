use v5.36;
use Test2::V0;
use Errno      ();
use File::Temp ();
use IO::Select ();
use POSIX      ();
use lib 't/lib';
use Capability;
use TerminalFrame;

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
    my $result = Test::Mutation::Pool::Posix::finish( TerminalFrame::arrived($process) );
    my $count  = sysread $read, my $record, 128;
    close $read or die "close command-group record: $!";
    my ( $pid, $group ) = split ' ', $record;
    is $result->{status}, 0, 'the portable command exited cleanly';
    ok $count && $pid == $group, 'the command PID is its validated process-group identifier';
};

subtest 'portable child observation distinguishes a stopped command from an exited command' => sub {
    my $child_action = Test::Mutation::Pool::Posix->can('_child_action');
    ok $child_action, 'the supervisor exposes one explicit child-observation action';
    return unless $child_action;

    pipe my $wake, my $woken or die "create child-observation pipe: $!";
    my $previous = POSIX::SigAction->new;
    defined POSIX::sigaction( POSIX::SIGCHLD(), $child_action->($woken), $previous )
      or die "install child-observation action: $!";
    my $pid = fork;
    die "fork stopped command: $!" unless defined $pid;
    if ( !$pid ) {
        kill 'STOP', $$;
        POSIX::_exit(0);
    }

    my $stopped = waitpid $pid, POSIX::WUNTRACED();
    my @stopped_notifications = IO::Select->new($wake)->can_read(0);
    kill 'CONT', $pid;
    my $exited = waitpid $pid, 0;
    my @exit_notifications = IO::Select->new($wake)->can_read(1);
    defined POSIX::sigaction( POSIX::SIGCHLD(), $previous ) or die "restore child-observation action: $!";
    close $wake                                             or die "close child-observation reader: $!";
    close $woken                                            or die "close child-observation writer: $!";

    is $stopped,                   $pid, 'the native wait confirmed the stopped state';
    is \@stopped_notifications,    [],   'a stopped command produces no exit observation';
    is $exited,                    $pid, 'the resumed command remains available for exact reaping';
    is scalar @exit_notifications, 1,    'the command exit produces one observable wake';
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
    my $error = dies { Test::Mutation::Pool::Posix::finish( TerminalFrame::arrived($process) ) };
    is $error, object { call id => 'process-unstartable' }, 'the group failure has the process startup error type';
    ok !-e $marker, 'the command did not run before group validation';
};

done_testing;

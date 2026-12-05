use v5.36;
use Test2::V0;
use Errno       ();
use File::Temp  ();
use POSIX       ();
use Time::HiRes ();
use lib 't/lib';
use Capability;
use ManualClock;
use Test::Mutation::Pool::Posix;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the POSIX startup protocol uses fork and local sockets' );

my $directory = File::Temp::tempdir( CLEANUP => 1 );

sub reap_within ( $pid, $seconds ) {
    my $until = Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) + $seconds;
    while ( Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) < $until ) {
        my $waited = waitpid $pid, POSIX::WNOHANG();
        return 1                           if $waited == $pid;
        die "wait for supervisor $pid: $!" if $waited < 0 && $! != Errno::EINTR();
        Time::HiRes::sleep(0.005);
    }
    return 0;
}

sub bounded_command () {
    alarm 5;
    Time::HiRes::sleep(4);
    POSIX::_exit(0);
    return;
}

sub finish_if_started ($process) {
    return unless $process;
    return dies { Test::Mutation::Pool::Posix::finish($process) };
}

subtest 'startup failure reaches the driver before a command can start' => sub {
    my $driver = $$;
    my $setsid = POSIX->can('setsid');
    my $ran    = "$directory/unexpected-command";
    my $process;
    no warnings 'redefine';
    local *POSIX::setsid = sub {
        return $setsid->() if $$ == $driver;
        $! = Errno::EPERM();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return;
    };
    my $error = dies {
        $process = Test::Mutation::Pool::Posix::start(
            sub {
                open my $mark, '>', $ran or die "mark command: $!";
                close $mark or die "close command marker: $!";
                return;
            },
            []
        );
    };
    finish_if_started($process);
    is $error, object { call id => 'process-unstartable' }, 'the driver receives the typed setup failure from READY';
    ok !-e $ran, 'the command never ran after failed session setup';
};

subtest 'the driver transfers each command stream before START' => sub {
    pipe my $read, my $write or die "create command stream: $!";
    my $process = Test::Mutation::Pool::Posix::start(
        sub {
            close $read                  or POSIX::_exit(125);
            syswrite( $write, 'R' ) == 1 or POSIX::_exit(125);
            close $write                 or POSIX::_exit(125);
            POSIX::_exit(0);
        },
        [],
        [$write]
    );
    my $transferred = !defined fileno $write;
    my $result      = Test::Mutation::Pool::Posix::finish($process);
    my $count       = sysread $read, my $record, 1;
    close $write if defined fileno $write;
    close $read or die "close command stream: $!";
    ok $transferred, 'the driver owns no command writer after startup';
    is [ $result->{status}, $count, $record ], [ 0, 1, 'R' ], 'the command retained its transferred writer';
};

subtest 'closing a controller reaches its supervisor while another slot runs' => sub {
    my $first = Test::Mutation::Pool::Posix::start( \&bounded_command, [] );
    my $later = Test::Mutation::Pool::Posix::start( \&bounded_command, [ $first->{channel} ] );
    close $first->{channel} or die "close first controller: $!";
    my $first_reaped = reap_within( $first->{pid}, 1 );
    Test::Mutation::Pool::Posix::request( $later, 'K' );
    my $later_result = Test::Mutation::Pool::Posix::finish($later);
    if ( !$first_reaped ) {
        $first_reaped = reap_within( $first->{pid}, 1 );
        kill 'KILL', $first->{pid} if !$first_reaped;
        waitpid $first->{pid}, 0 if !$first_reaped;
    }
    ok $first_reaped, 'a later supervisor and command retain no copy of the first controller';
    is $later_result->{status} & 127, POSIX::SIGKILL(), 'the independent later command remains controllable';
};

subtest 'a silent supervisor cannot keep startup pending' => sub {
    my $driver = $$;
    my $setsid = POSIX->can('setsid');
    my $ran    = "$directory/silent-command";
    my $clock  = ManualClock->new( steps => [ sub ( $clock, @ ) { return $clock->move(1) } ], limit => 1 );
    no warnings 'redefine';
    local *POSIX::setsid = sub {
        return $setsid->() if $$ == $driver;
        Time::HiRes::sleep(5);
        return $setsid->();
    };
    my $error = dies {
        Test::Mutation::Pool::Posix::start(
            sub {
                open my $mark, '>', $ran or die "mark silent command: $!";
                close $mark or die "close silent marker: $!";
                return;
            },
            [],
            [],
            $clock
        );
    };
    is $error, object { call id => 'process-unstartable' }, 'the startup deadline returns a typed failure';
    ok !-e $ran, 'the timed-out supervisor started no command';
};

done_testing;

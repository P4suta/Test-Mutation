use v5.36;
use Test2::V0;
use Errno        ();
use File::Temp   ();
use IO::Select   ();
use POSIX        ();
use Scalar::Util ();
use Socket       ();
use Time::HiRes  ();
use lib 't/lib';
use Capability;
use ManualClock;
use Test::Mutation::Pool::Posix;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the POSIX startup protocol uses fork and local sockets' );

my $directory = File::Temp::tempdir( CLEANUP => 1 );

## no critic (Modules::RequireFilenameMatchesPackage)
{

    package Local::ExpiredStartClock;

    sub new ($class) {
        return bless { observations => 0 }, $class;
    }

    sub now ($self) {
        return $self->{observations}++ ? 1 : 0;
    }

    sub wait_for ( $self, @ ) {
        die "an expired start deadline must not block\n";
    }
}
## use critic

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

subtest 'the driver partitions every transferred endpoint before START' => sub {
    pipe my $worker, my $worker_peer or die "create worker pipe: $!";
    pipe my $stream, my $stream_peer or die "create stream pipe: $!";

    Test::Mutation::Pool::Posix->can('_partition_driver')->( $worker, [$stream] );

    ok !Scalar::Util::openhandle($worker), 'the driver closes the supervisor endpoint';
    ok !Scalar::Util::openhandle($stream), 'the driver closes the transferred stream endpoint';
    close $worker_peer or die "close worker peer: $!";
    close $stream_peer or die "close stream peer: $!";
};

subtest 'READY accepts only the exact startup frame' => sub {
    my $ready   = Test::Mutation::Pool::Posix->can('_ready');
    my $clock   = ManualClock->new;
    my $timeout = do { local $! = Errno::ETIMEDOUT(); "$!" };
    my $access  = do { local $! = Errno::EACCES();    "$!" };

    for my $case (
        [ [ 2, 0, 0 ],             $timeout, 'another result with a clean value' ],
        [ [ 3, 2, 0 ],             $timeout, 'READY with impossible custody' ],
        [ [ 2, 0, Errno::EACCES ], $timeout, 'another result with an operating-system value' ],
        [ [ 0, 0, Errno::EACCES ], $access,  'a startup error' ],
      )
    {
        my ( $frame, $reason, $name ) = @$case;
        no warnings 'redefine';                                                       ## no critic (TestingAndDebugging::ProhibitNoWarnings)
        local *Test::Mutation::Pool::Posix::_frame_before = sub { return $frame };    ## no critic (Variables::ProtectPrivateVars)
        is dies { $ready->( undef, $clock ) },
          object { call id => 'process-unstartable'; call message => match qr/\Q$reason\E/ },
          "$name is rejected with its authoritative reason";
    }
};

subtest 'startup abort requests and reaps the exact custodian' => sub {
    socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create abort controller: $!";
    pipe my $release, my $hold or die "create abort reap barrier: $!";
    my $pid = fork;
    die "fork abort custodian: $!" unless defined $pid;
    if ( !$pid ) {
        close $driver or POSIX::_exit(125);
        close $hold   or POSIX::_exit(125);
        my $read = sysread $custodian, my $request, 1;
        POSIX::_exit(125) unless defined $read && $read == 1 && $request eq 'A';
        my $end = sysread $release, my $byte, 1;
        POSIX::_exit( defined $end && $end == 0 ? 0 : 125 );
    }
    close $custodian or die "close abort custodian: $!";
    close $release   or die "close abort reap reader: $!";
    my $clock = ManualClock->new(
        at    => 10,
        steps => [ sub { close $hold or die "release abort reap: $!"; return 1 } ],
        limit => 1
    );

    my $timed_out = 0;
    local $SIG{ALRM} = sub {
        $timed_out = 1;
        kill 'KILL', $pid;
        waitpid $pid, 0;
        die "startup abort timed out\n";
    };
    alarm 1;
    my $error = dies {
        Test::Mutation::Pool::Posix->can('_abort_startup')
          ->( { pid => $pid, channel => $driver, guarded => 1 }, $clock );
    };
    alarm 0;
    my $waited = waitpid $pid, POSIX::WNOHANG();
    if ( !$waited ) {
        kill 'KILL', $pid;
        waitpid $pid, 0;
    }
    close $driver or die "close abort driver: $!";

    is $error,        undef, 'startup abort completed without an internal error';
    is $clock->asked, [1],   'the custodian has one second to exit after the abort request';
    is $timed_out,     0,    'startup abort did not wait past the cooperative stop';
    is $waited,       -1,    'startup abort already reaped the exact custodian';
};

subtest 'startup abort reports loss of reap custody' => sub {
    socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create failed abort controller: $!";
    my $pid = fork;
    die "fork reap failure custodian: $!" unless defined $pid;
    if ( !$pid ) {
        close $driver or POSIX::_exit(125);
        sysread $custodian, my $request, 1;
        POSIX::_exit(0);
    }
    close $custodian or die "close failed abort custodian: $!";

    no warnings 'redefine';                                                                ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Pool::Posix::_wait = sub { return ( -1, Errno::ECHILD() ) };    ## no critic (Variables::ProtectPrivateVars)
    my $error = dies {
        Test::Mutation::Pool::Posix->can('_abort_startup')->( { pid => $pid, channel => $driver, guarded => 1 } );
    };
    waitpid $pid, 0;
    close $driver or die "close failed abort driver: $!";

    is $error, object { call id => 'process-wait-failed' }, 'the exact reap failure has a typed result';
};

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
    ok $first_reaped, 'the inherited controller closes before the later slot ends';
    Test::Mutation::Pool::Posix::request( $later, 'K' );
    my $later_result = Test::Mutation::Pool::Posix::finish($later);
    if ( !$first_reaped ) {
        $first_reaped = reap_within( $first->{pid}, 1 );
        kill 'KILL', $first->{pid} if !$first_reaped;
        waitpid $first->{pid}, 0 if !$first_reaped;
    }
    is $later_result->{status} & 127, POSIX::SIGKILL(), 'the independent later command remains controllable';
};

subtest 'closing a running controller stops the command before its supervisor' => sub {
    pipe my $lease, my $holder or die "create command lease: $!";
    my $process = Test::Mutation::Pool::Posix::start(
        sub {
            close $lease                  or POSIX::_exit(125);
            syswrite( $holder, 'R' ) == 1 or POSIX::_exit(125);
            alarm 10;
            Time::HiRes::sleep(9);
            POSIX::_exit(0);
        },
        [],
        [$holder]
    );
    my $running = IO::Select->new($lease)->can_read(5) ? sysread( $lease, my $mark, 1 ) : undef;
    die "the command did not start\n" unless $running && $mark eq 'R';
    close $process->{channel} or die "close running controller: $!";
    my $released = IO::Select->new($lease)->can_read(5) ? sysread( $lease, my $byte, 1 ) : undef;
    my $reaped   = reap_within( $process->{pid}, 5 );
    close $lease or die "close command lease: $!";
    is $released, 0, 'the command ended and released its lease';
    ok $reaped, 'the custodian exited after stopping the command';
};

# Starts a command that marks its run, and records each frame that the driver reads and each abort that it sends.
sub observed_startup ( $clock, $ran ) {
    my $frame = Test::Mutation::Pool::Posix->can('_frame_before');
    my $abort = Test::Mutation::Pool::Posix->can('_abort_startup');
    my %seen  = ( frames => [], aborts => 0 );
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_frame_before = sub (@args) {    ## no critic (Variables::ProtectPrivateVars)
        my $reply = $frame->(@args);
        push $seen{frames}->@*, $reply;
        return $reply;
    };
    local *Test::Mutation::Pool::Posix::_abort_startup = sub (@args) {    ## no critic (Variables::ProtectPrivateVars)
        $seen{aborts}++;
        return $abort->(@args);
    };
    $seen{error} = dies {
        Test::Mutation::Pool::Posix::start(
            sub {
                open my $mark, '>', $ran or die "mark command: $!";
                close $mark or die "close command marker: $!";
                return;
            },
            [],
            [],
            $clock
        );
    };
    return \%seen;
}

# The custodian starts its wait for READY after the driver starts its own, so only a relay margin lets its frame arrive first.
subtest 'the timeout frame of the custodian decides a startup that its session never readies' => sub {
    my $driver  = $$;
    my $setsid  = POSIX->can('setsid');
    my $ran     = "$directory/unreadied-command";
    my $timeout = do { local $! = Errno::ETIMEDOUT(); "$!" };

    # The clock of the driver reaches the deadline of the custodian, and the abort then waits for the exit of the custodian.
    my $clock = ManualClock->new( steps => [ sub ( $clock, @ ) { return $clock->move(1) } ], limit => 2 );
    no warnings 'redefine';
    local *POSIX::setsid = sub {
        return $setsid->() if $$ == $driver;
        Time::HiRes::sleep(5);
        return $setsid->();
    };
    my $seen = observed_startup( $clock, $ran );

    is $seen->{frames},    [ [ 0, 0, Errno::ETIMEDOUT() ] ], 'the driver reads the timeout frame of the custodian';
    is $clock->asked->[0], 2, 'the driver waits for the startup deadline of the custodian and a relay margin';
    is $seen->{error}, object { call id => 'process-unstartable'; call message => match qr/\Q$timeout\E/ },
      'the frame of the custodian names the timeout';
    is $seen->{aborts}, 1, 'the failed startup aborts the exact supervisor once';
    ok !-e $ran, 'the timed-out supervisor started no command';
};

subtest 'only the deadline of the driver ends a startup whose custodian sends nothing' => sub {
    my $ran     = "$directory/silent-command";
    my $timeout = do { local $! = Errno::ETIMEDOUT(); "$!" };
    my $stop    = Test::Mutation::Pool::Posix->can('_stop_session_supervisor');
    my $clock   = ManualClock->new( steps => [ sub ( $clock, @ ) { return $clock->move(2) } ], limit => 2 );
    no warnings 'redefine';

    # The custodian holds its frame until the driver aborts, and then stops its session.
    local *Test::Mutation::Pool::Posix::_guard_startup_frame = sub ( $control, $session, $pid, $custodian_clock ) {    ## no critic (Variables::ProtectPrivateVars)
        IO::Select->new($control)->can_read(10);
        return { kind => 'done', status => $stop->($pid)->{kind} eq 'reaped' ? 0 : 127 };
    };
    my $seen = observed_startup( $clock, $ran );

    is $seen->{frames},    [undef], 'the driver reads no frame from a silent custodian';
    is $clock->asked->[0], 2,       'the driver ends its wait at its own deadline';
    is $seen->{error}, object { call id => 'process-unstartable'; call message => match qr/\Q$timeout\E/ },
      'the deadline of the driver names the timeout';
    is $seen->{aborts}, 1, 'the failed startup aborts the exact supervisor once';
    ok !-e $ran, 'the silent supervisor started no command';
};

subtest 'a queued START wins at its deadline' => sub {
    socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create queued START controller: $!";
    syswrite( $driver, 'S' ) == 1 or die "queue START at deadline: $!";

    is Test::Mutation::Pool::Posix->can('_message_before')->( $custodian, Local::ExpiredStartClock->new, 1, 1 ), 'S',
      'a scheduling delay cannot discard an already received START';

    close $custodian or die "close queued START custodian: $!";
    close $driver    or die "close queued START driver: $!";
};

subtest 'expiry before READY reports a timeout and releases exact session custody' => sub {
    for my $case ( [ { kind => 'reaped', status => 0 }, 0 ], [ { kind => 'failed', error => Errno::ECHILD() }, 127 ] ) {
        my ( $stopped, $expected ) = @$case;
        socketpair my $driver, my $control, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "create controller: $!";
        socketpair my $guard,  my $session, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "create session: $!";
        syswrite( $driver, 'R' ) == 1 or die "release timed-out session: $!";
        my @stops;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub ($pid) {    ## no critic (Variables::ProtectPrivateVars)
            push @stops, $pid;
            return $stopped;
        };
        my $outcome = Test::Mutation::Pool::Posix->can('_guard_startup_frame')
          ->( $control, $guard, 42, Local::ExpiredStartClock->new );
        is $outcome, { kind => 'done', status => $expected }, 'the release status records whether cleanup had custody';
        is \@stops, [42], 'the timeout applies to one session';
        my ( $size, $frame ) = ( 0, q{} );
        $size = sysread( $driver, $frame, 6 ) if IO::Select->new($driver)->can_read(0);
        is [ $size, [ unpack 'CCN', $frame ] ], [ 6, [ 0, 0, Errno::ETIMEDOUT() ] ],
          'the driver receives a complete startup timeout frame';
    }
};

subtest 'requests before READY stop the exact session' => sub {
    my $reaped = { kind => 'reaped', status => 0 };
    my $lost   = { kind => 'failed', error  => Errno::ECHILD() };
    for my $case (
        [ q{}, $reaped, 0 ],
        [ q{}, $lost,   127 ],
        [ 'A', $reaped, 0 ],
        [ 'A', $lost,   127 ],
        [ 'S', $reaped, 127 ],
        [ 'S', $lost,   127 ],
        [ '0', $reaped, 127 ],
        [ '0', $lost,   127 ],
      )
    {
        my ( $request, $stopped, $status ) = @$case;
        socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
          or die "create startup controller: $!";
        socketpair my $guard, my $session, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
          or die "create startup session: $!";
        if ( length $request ) {
            syswrite( $driver, $request ) == 1 or die "write startup request: $!";
        }
        else {
            shutdown $driver, Socket::SHUT_WR() or die "close startup request stream: $!";
        }
        my @stops;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub ($pid) {    ## no critic (Variables::ProtectPrivateVars)
            push @stops, $pid;
            return $stopped;
        };
        my $result = Test::Mutation::Pool::Posix->can('_guard_startup_frame')
          ->( $custodian, $guard, 42, ManualClock->new( limit => 1 ) );
        my $name = length($request) ? $request : 'EOF';
        is [ $result, \@stops ], [ { kind => 'done', status => $status }, [42] ],
          "$name with $stopped->{kind} custody stops the session once before READY";
    }
};

subtest 'the custodian forwards only an exact START request' => sub {
    my $start_request = Test::Mutation::Pool::Posix->can('_guard_start_request');
    for my $case (
        [ 'A', { kind => 'reaped', status => 127 }, { kind => 'done', status => 0 }, 'an abort after READY' ],
        [
            'X', { kind => 'failed', error => Errno::ECHILD() }, { kind => 'done', status => 127 },
            'an invalid request'
        ],
      )
    {
        my ( $request, $stopped, $expected, $name ) = @$case;
        my ( $sends, $stops );
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_message_before          = sub { return $request };       ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_send                    = sub { $sends++; return 1 };    ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub {                          ## no critic (Variables::ProtectPrivateVars)
            $stops++;
            return $stopped;
        };

        is $start_request->( undef, undef, 42, ManualClock->new ), $expected, "$name stops before command release";
        is [ $sends || 0, $stops || 0 ],                           [ 0, 1 ],  "$name is not forwarded";
    }
};

subtest 'only a START deadline that passed in silence publishes a startup timeout' => sub {
    my $start_request = Test::Mutation::Pool::Posix->can('_guard_start_request');
    for my $case (
        [ undef, 1,    [ [ 0, 0, Errno::ETIMEDOUT() ] ], 'silence until the deadline' ],
        [ undef, 0.75, [],                               'EOF before the deadline' ],
        [ 'A',   1,    [],                               'an abort at the deadline' ],
      )
    {
        my ( $request, $observed, $published, $name ) = @$case;
        my @moments = ( 0, $observed );
        my ( @replies, @released );
        no warnings 'redefine';
        ## no critic (Variables::ProtectPrivateVars)
        local *Local::ExpiredStartClock::now                         = sub ($self) { return shift @moments };
        local *Test::Mutation::Pool::Posix::_message_before          = sub { return $request };
        local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub { return { kind => 'reaped', status => 9 } };
        local *Test::Mutation::Pool::Posix::_reply = sub ( $driver, @frame ) { push @replies, \@frame; return 1 };
        local *Test::Mutation::Pool::Posix::_guard_release = sub ( $driver, $status ) {
            push @released, $status;
            return 5;
        };
        ## use critic

        is $start_request->( undef, undef, 42, Local::ExpiredStartClock->new ),
          { kind => 'done', status => @$published ? 5 : 0 }, "$name ends the handoff";
        is \@replies,  $published,             "$name publishes only an expired handoff";
        is \@released, @$published ? [0] : [], "$name waits for release only after a published timeout";
    }
};

subtest 'a completed startup or failed relay cannot enter the running protocol' => sub {
    my $protocol = Test::Mutation::Pool::Posix->can('_guard_session_protocol');
    my $frame    = pack 'CCN', 3, 0, 0;
    for my $case ( [ { kind => 'done', status => 0 }, [] ], [ { kind => 'frame', frame => $frame }, [$frame] ] ) {
        my ( $startup, $forwarded ) = @$case;
        my @sent;
        no warnings 'redefine';
        ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_guard_startup_frame = sub { return $startup };
        local *Test::Mutation::Pool::Posix::_send = sub ( $driver, $message ) { push @sent, $message; return 0 };
        local *Test::Mutation::Pool::Posix::_guard_start_request = sub { die 'unexpected START' };
        ## use critic
        is $protocol->( undef, undef, 42, undef ), @$forwarded ? 127 : 0, 'the startup boundary returns its status';
        is \@sent,                                 $forwarded,            'only an available frame reaches the driver';
    }
};

subtest 'a transferred START has one explicit outcome' => sub {
    my $start_request = Test::Mutation::Pool::Posix->can('_guard_start_request');
    my ( $sends, $stops );
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_message_before          = sub { return 'S' };            ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_send                    = sub { $sends++; return 1 };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub {                          ## no critic (Variables::ProtectPrivateVars)
        $stops++;
        return { kind => 'reaped', status => 0 };
    };

    is $start_request->( undef, undef, 42, ManualClock->new ), { kind => 'started' },
      'the successful handoff enters the running protocol';
    is [ $sends || 0, $stops || 0 ], [ 1, 0 ], 'the exact START is forwarded without stopping its session';
};

subtest 'a failed START transfer reaches the driver as a terminal result' => sub {
    my $driver = $$;
    my $send   = Test::Mutation::Pool::Posix->can('_send');
    my $process;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_send = sub ( $channel, $message ) {    ## no critic (Variables::ProtectPrivateVars)
        return 0 if $$ != $driver && getppid() == $driver && $message eq 'S';
        return $send->( $channel, $message );
    };

    $process = Test::Mutation::Pool::Posix::start( sub { POSIX::_exit(0) }, [] );
    my $error  = dies { Test::Mutation::Pool::Posix::finish($process) };
    my $reason = do { local $! = Errno::EIO(); "$!" };

    is $error, object {
        call id      => 'process-wait-failed';
        call message => match qr/\Q$reason\E/;
    }, 'the custodian publishes the failed handoff before it exits';
};

subtest 'a START that misses its deadline after READY reaches the driver as a startup timeout' => sub {
    my $driver = $$;
    my $send   = Test::Mutation::Pool::Posix->can('_send');
    my $ran    = "$directory/late-start-command";
    no warnings 'redefine';

    # The START waits for the timeout frame, so the custodian sees it only after its deadline.
    local *Test::Mutation::Pool::Posix::_send = sub ( $channel, $message ) {    ## no critic (Variables::ProtectPrivateVars)
        IO::Select->new($channel)->can_read(10) || die "no startup timeout frame\n"
          if $$ == $driver && $message eq 'S';
        return $send->( $channel, $message );
    };

    my $process = Test::Mutation::Pool::Posix::start(
        sub {
            open my $mark, '>', $ran or die "mark late command: $!";
            close $mark or die "close late command marker: $!";
            POSIX::_exit(0);
        },
        []
    );
    my $error  = dies { Test::Mutation::Pool::Posix::finish($process) };
    my $reason = do { local $! = Errno::ETIMEDOUT(); "$!" };

    is $error, object {
        call id      => 'process-unstartable';
        call message => match qr/\Q$reason\E/;
    }, 'the custodian publishes the expired handoff and accepts the late START during release';
    ok !-e $ran, 'the expired handoff started no command';
};

subtest 'published READY leaves the session startable until its custodian decides' => sub {
    my $driver         = $$;
    my $message_before = Test::Mutation::Pool::Posix->can('_message_before');
    my ( $process, $result );
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_message_before = sub (@args) {    ## no critic (Variables::ProtectPrivateVars)
        return if $$ != $driver && getppid() != $driver;
        return $message_before->(@args);
    };

    my $error = dies {
        $process = Test::Mutation::Pool::Posix::start( sub { POSIX::_exit(0) }, [] );
        $result  = Test::Mutation::Pool::Posix::finish($process);
    };

    is $error, undef, 'the session cannot expire the custodian-owned START handoff';
    is $result, { status => 0, requested => 0 }, 'the command completes after the published readiness';
};

done_testing;

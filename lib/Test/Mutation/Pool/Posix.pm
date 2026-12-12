package Test::Mutation::Pool::Posix;
use v5.36;
use Errno           ();
use Fcntl           qw(F_GETFL F_SETFL O_NONBLOCK);
use IO::Select      ();
use POSIX           ();
use Scalar::Util    ();
use Socket          ();
use Time::HiRes     ();
use Types::Standard qw(ArrayRef Bool CodeRef Dict Enum FileHandle HasMethods Int Optional Undef);
use Type::Params    qw(signature_for);
use Test::Mutation::Clock;
use Test::Mutation::Error;
use Test::Mutation::Pool::Linux;
use Test::Mutation::Pool::Posix::Lifecycle;
use Test::Mutation::Try;
use Test::Mutation::Types qw(PosixChildPid);

our $VERSION = '0.001';

my $SUPERVISOR                    = Dict [ pid => PosixChildPid, channel => FileHandle, guarded => Optional [Bool] ];
my $REPLY_SIZE                    = length pack 'CCN', 0, 0, 0;
my $CHILD_OBSERVATION_INTERVAL    = 1;
my $STARTUP_SECONDS               = 1;
my $TERMINAL_SECONDS              = 1;
my $CUSTODY_HANDOFF_SECONDS       = 1.5;
my $SESSION_STOP_SECONDS          = 2;
my $DESCENDANT_CLEANUP_SECONDS    = 1;
my $DESCENDANT_RETRY_SECONDS      = 0.005;
my $SUPERVISOR_REAP_RETRY_SECONDS = 0.005;
my $READY                         = 3;

# A wait of the driver outlasts the wait of the custodian inside it by this margin.
# The margin covers the preparation of the custodian, the reap that ends its wait, and the relay of its reply.
my $RELAY_SECONDS = 1;

signature_for start => (
    positional => [
        CodeRef,
        ArrayRef [FileHandle],
        ArrayRef [FileHandle],
        { default => sub { [] } },
        HasMethods [qw(now wait_for)],
        { default => sub { Test::Mutation::Clock->new } },
    ],
    returns => $SUPERVISOR,
);

# The driver closes the handles in $streams before it waits for READY.
# A failure before the fork or in a close leaves the remaining handles with the caller.
sub start ( $command, $controllers, $streams, $clock ) {
    socketpair my $host, my $worker, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or Test::Mutation::Error::raise( 'pipe-unopenable', reason => "$!" );
    my $pid = fork;
    Test::Mutation::Error::raise( 'process-unstartable', reason => "$!" ) unless defined $pid;
    if ($pid) {
        $pid = PosixChildPid->assert_return($pid);
        my $started = Test::Mutation::Try::attempt(
            sub {
                _partition_driver( $worker, $streams );
                _ready( $host, $clock );
                _send( $host, 'S' )
                  or Test::Mutation::Error::raise( 'process-unstartable', reason => "$!" );
                return { pid => $pid, channel => $host, guarded => 1 };
            },
            'interruption'
        );
        if ( exists $started->{error} ) {
            my $process = { pid => $pid, channel => $host, guarded => 1 };
            Test::Mutation::Try::attempt_effect( sub { _abort_startup( $process, $clock ) }, 'interruption' );
            die $started->{error};    ## no critic (ErrorHandling::RequireCarping)
        }
        return $started->{value};
    }

    my $custodian = Test::Mutation::Try::attempt(
        sub {
            close $host or POSIX::_exit(127);
            for my $controller (@$controllers) {
                close $controller or POSIX::_exit(127);
            }
            return _custodian( $worker, $command, $streams );
        },
        'interruption'
    );
    POSIX::_exit( exists $custodian->{error} ? 127 : $custodian->{value} );
    return;
}

sub _partition_driver ( $worker, $streams ) {
    close $worker or Test::Mutation::Error::raise( 'pipe-unclosable', reason => "$!" );
    for my $stream (@$streams) {
        close $stream or Test::Mutation::Error::raise( 'pipe-unclosable', reason => "$!" );
    }
    return;
}

sub _ready ( $channel, $clock ) {
    my $reply = _frame_before( $channel, $clock, $STARTUP_SECONDS + $RELAY_SECONDS );
    if ($reply) {
        my ( $result, $custody, $value ) = @$reply;
        return if $result == $READY && $custody <= 1 && $value == 0;
        if ( $result == 0 ) {
            local $! = $value;
            return Test::Mutation::Error::raise( 'process-unstartable', reason => "$!" );
        }
    }
    local $! = Errno::ETIMEDOUT();
    return Test::Mutation::Error::raise( 'process-unstartable', reason => "$!" );
}

sub _abort_startup ( $custodian, $clock = Test::Mutation::Clock->new ) {
    my $process = $SUPERVISOR->assert_return($custodian);
    local $SIG{CHLD} = 'DEFAULT';
    _send( $process->{channel}, 'A' );
    my $until = $clock->now + $TERMINAL_SECONDS;
    return _reap_supervisor( $process->{pid}, $process->{channel}, $clock, $until );
}

signature_for request => ( positional => [ $SUPERVISOR, Enum [qw(T K)] ], returns => Undef );

sub request ( $supervisor, $request ) {
    _send( $supervisor->{channel}, $request );
    return;
}

signature_for finish => (
    positional => [ $SUPERVISOR, HasMethods [qw(now wait_for)], { default => sub { Test::Mutation::Clock->new } }, ],
    returns    => Dict [ status => Int, requested => Bool ],
);

sub finish ( $supervisor, $clock ) {
    my $pid   = PosixChildPid->assert_return( $supervisor->{pid} );
    my $until = $clock->now + $TERMINAL_SECONDS;
    my ( $received, $reaped );
    {
        local $SIG{CHLD} = 'DEFAULT';
        $received =
          Test::Mutation::Try::attempt( sub { return _terminal_frame( $supervisor->{channel}, $clock, $until ) },
            'interruption' );
        if ( $supervisor->{guarded} ) {

            # A frame that the driver could not read leaves no result to release, so the custodian ends on an abort.
            _send( $supervisor->{channel}, exists $received->{error} ? 'A' : 'R' );
            $clock = Test::Mutation::Clock->new;
            $until = $clock->now + $CUSTODY_HANDOFF_SECONDS;
        }
        my $reap = exists $received->{error} ? \&_reap_supervisor_after_read_error : \&_reap_supervisor;
        $reaped = Test::Mutation::Try::attempt( sub { return $reap->( $pid, $supervisor->{channel}, $clock, $until ) },
            'interruption' );
    }
    die $reaped->{error}   if exists $reaped->{error};      ## no critic (ErrorHandling::RequireCarping)
    die $received->{error} if exists $received->{error};    ## no critic (ErrorHandling::RequireCarping)
    my $reply = $received->{value};
    my ( $result, $requested, $value ) = unpack 'CCN', $reply;
    return { status => $value, requested => $requested } if $result == 1;
    local $! = $value;
    return Test::Mutation::Error::raise( 'process-unstartable', reason => "$!" ) if $result == 0;
    return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
}

sub _terminal_frame ( $channel, $clock = undef, $until = undef ) {
    my $reply  = q{};
    my $select = $clock ? IO::Select->new($channel) : undef;
    while ( length($reply) < $REPLY_SIZE ) {
        if ($clock) {
            my $remaining = $until - $clock->now;
            return _terminal_deadline_error() if $remaining <= 0;
            next unless $clock->wait_for( $select, $remaining )->@*;
        }
        my $read = _read( $channel, $REPLY_SIZE - length $reply );
        next if $read->{kind} eq 'retry';
        if ( $read->{kind} eq 'error' ) {
            local $! = $read->{error};
            return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
        }
        return Test::Mutation::Error::raise( 'process-wait-failed', reason => 'the supervisor ended without a result' )
          if $read->{kind} eq 'eof';
        $reply .= $read->{message};
    }
    return $reply;
}

sub _reap_supervisor ( $pid, $channel = undef, $clock = undef, $until = undef ) {
    return _blocking_reap_supervisor($pid) unless $clock;
    my $select = IO::Select->new($channel);
    while (1) {
        my ( $waited, $status ) = _wait( $pid, POSIX::WNOHANG() );
        return _completed_supervisor_reap( $pid, $waited, $status ) if $waited;
        my $remaining = $until - $clock->now;
        return _expire_supervisor( { pid => $pid, channel => $channel } ) if $remaining <= 0;
        my $ready = $clock->wait_for( $select, $remaining );
        next unless @$ready;
        my $read = _read( $channel, 1 );
        next                                   if $read->{kind} eq 'retry';
        return _blocking_reap_supervisor($pid) if $read->{kind} eq 'eof';
        return _expire_supervisor( { pid => $pid, channel => $channel } );
    }
    return;
}

sub _reap_supervisor_after_read_error ( $pid, $channel, $clock, $until ) {
    my $wait = IO::Select->new;
    while (1) {
        my ( $waited, $status ) = _wait( $pid, POSIX::WNOHANG() );
        return _completed_supervisor_reap( $pid, $waited, $status ) if $waited;
        my $remaining = $until - $clock->now;
        return _expire_supervisor( { pid => $pid, channel => $channel } ) if $remaining <= 0;
        my $pause = $remaining < $SUPERVISOR_REAP_RETRY_SECONDS ? $remaining : $SUPERVISOR_REAP_RETRY_SECONDS;
        $clock->wait_for( $wait, $pause );
    }
    return;
}

sub _blocking_reap_supervisor ($pid) {
    my ( $waited, $status ) = _wait( $pid, 0 );
    return _completed_supervisor_reap( $pid, $waited, $status );
}

sub _completed_supervisor_reap ( $pid, $waited, $status ) {
    if ( $waited != $pid ) {
        local $! = $status;
        return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
    }
    return 1 if $status == 0;
    return Test::Mutation::Error::raise( 'process-wait-failed', reason => 'the supervisor exited abnormally' );
}

sub _expire_supervisor ($custodian) {
    my $process = $SUPERVISOR->assert_return($custodian);
    _send( $process->{channel}, 'A' );
    my $cleanup_clock = Test::Mutation::Clock->new;
    my $until         = $cleanup_clock->now + $SESSION_STOP_SECONDS + $RELAY_SECONDS;
    while (1) {
        my ( $waited, $status ) = _wait( $process->{pid}, POSIX::WNOHANG() );
        if ($waited) {
            _completed_supervisor_reap( $process->{pid}, $waited, $status );
            return _terminal_deadline_error();
        }
        if ( $cleanup_clock->now >= $until ) {
            return _terminal_deadline_error();
        }
        Time::HiRes::sleep($DESCENDANT_RETRY_SECONDS);
    }
    return;
}

sub _custodian ( $driver, $command, $streams ) {
    local $SIG{CHLD} = 'DEFAULT';
    my $child_signals = POSIX::SigSet->new( POSIX::SIGCHLD() );
    my $previous      = POSIX::SigSet->new;
    return _custodian_start_error( $driver, 0 + $! )
      unless defined POSIX::sigprocmask( POSIX::SIG_BLOCK(), $child_signals, $previous );
    socketpair my $guard, my $session, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or return _custodian_start_error( $driver, 0 + $! );
    my $child = fork;
    return _custodian_fork_error( $driver, $guard, $session, 0 + $! ) unless defined $child;
    if ( !$child ) {
        close $guard                                                       or POSIX::_exit(127);
        close $driver                                                      or POSIX::_exit(127);
        defined POSIX::sigprocmask( POSIX::SIG_UNBLOCK(), $child_signals ) or POSIX::_exit(127);
        my $lifecycle = _lifecycle_owner();
        my $served =
          Test::Mutation::Try::attempt( sub { return !!_serve( $session, $command, $streams, undef, $lifecycle ) },
            'interruption' );
        POSIX::_exit( _session_exit( $served, $lifecycle ) );
    }

    my $pid = PosixChildPid->assert_return($child);
    close $session or return _custodian_stop_after_error( $driver, $guard, $pid, 0 + $! );
    my $partition_error = _partition_supervisor($streams);
    return _custodian_stop_after_error( $driver, $guard, $pid, $partition_error )
      if defined $partition_error;
    return _guard_session( $driver, $guard, $pid, Test::Mutation::Clock->new );
}

sub _custodian_start_error ( $driver, $error ) {
    _reply( $driver, 0, 0, $error || Errno::EIO() );
    return _guard_release( $driver, 127 );
}

sub _custodian_fork_error ( $driver, $guard, $session, $error ) {
    close $guard;
    close $session;
    return _custodian_start_error( $driver, $error );
}

sub _custodian_stop_after_error ( $driver, $guard, $pid, $error ) {
    _reply( $driver, 0, 0, $error || Errno::EIO() );
    my $stopped = _stop_session_supervisor($pid);
    close $guard;
    return _guard_release( $driver, $stopped->{kind} eq 'reaped' ? 0 : 127 );
}

sub _guard_session ( $driver, $session, $pid, $clock ) {
    my $attempt =
      Test::Mutation::Try::attempt( sub { return _guard_session_protocol( $driver, $session, $pid, $clock ) },
        'interruption' );
    return $attempt->{value} unless exists $attempt->{error};

    my $cleanup = Test::Mutation::Try::attempt( sub { return _stop_session_supervisor($pid) }, 'interruption' );
    return _raise_guard_session_error( $attempt->{error}, $cleanup );
}

sub _guard_session_protocol ( $driver, $session, $pid, $clock ) {
    my $startup = _guard_startup_frame( $driver, $session, $pid, $clock );
    return $startup->{status} if $startup->{kind} eq 'done';
    my $frame = $startup->{frame};
    return _abandon_session($pid) unless _send( $driver, $frame );
    my ( $result, undef, undef ) = unpack 'CCN', $frame;
    if ( $result != $READY ) {
        return _guard_terminal_release( $driver, $pid );
    }

    my $start = _guard_start_request( $driver, $session, $pid, $clock );
    return $start->{status} if $start->{kind} eq 'done';
    return _guard_running( $driver, $session, $pid );
}

sub _raise_guard_session_error ( $primary, $cleanup ) {
    die $primary    ## no critic (ErrorHandling::RequireCarping)
      if !exists $cleanup->{error}
      && ref $cleanup->{value} eq 'HASH'
      && $cleanup->{value}{kind} eq 'reaped';
    die $primary    ## no critic (ErrorHandling::RequireCarping)
      if Scalar::Util::blessed($primary) && $primary->isa('Test::Mutation::Interrupted');

    my $primary_context = "$primary";
    chomp $primary_context;
    my $cleanup_context;
    if ( exists $cleanup->{error} ) {
        $cleanup_context = "$cleanup->{error}";
        chomp $cleanup_context;
    }
    else {
        local $! = $cleanup->{value}{error};
        $cleanup_context = "$!";
    }
    return Test::Mutation::Error::raise( 'process-wait-failed',
        reason => "$primary_context; session cleanup failed: $cleanup_context" );
}

sub _guard_startup_frame ( $driver, $session, $pid, $clock ) {
    my $until  = $clock->now + $STARTUP_SECONDS;
    my $events = IO::Select->new( $driver, $session );
    my $frame  = q{};
    while ( length($frame) < $REPLY_SIZE ) {
        my $remaining = $until - $clock->now;
        if ( $remaining <= 0 ) {
            _reply( $driver, 0, 0, Errno::ETIMEDOUT() );
            my $stopped = _stop_session_supervisor($pid);
            return {
                kind   => 'done',
                status => _guard_release( $driver, $stopped->{kind} eq 'reaped' ? 0 : 127 )
            };
        }
        my $ready = $clock->wait_for( $events, $remaining );
        next unless @$ready;
        for my $handle (@$ready) {
            if ( $handle == $driver ) {
                my $request = _custodian_receive( $driver, 1 );
                next unless defined $request;
                my $aborted = !length($request) || $request eq 'A';
                my $stopped = _stop_session_supervisor($pid);
                return { kind => 'done', status => $aborted && $stopped->{kind} eq 'reaped' ? 0 : 127 };
            }
            my $read = _read( $session, $REPLY_SIZE - length $frame );
            next if $read->{kind} eq 'retry';
            if ( $read->{kind} eq 'data' ) {
                $frame .= $read->{message};
                next;
            }
            if ( $read->{kind} eq 'error' ) {
                return {
                    kind   => 'done',
                    status => _stop_after_session_io_error( $driver, $pid, 0, $read->{error} )
                };
            }
            my $reaped = _reap_session_supervisor($pid);
            _reply( $driver, 0, 0, Errno::EIO() );
            return {
                kind   => 'done',
                status => _guard_release( $driver, $reaped->{kind} eq 'reaped' && $reaped->{status} == 0 ? 0 : 127 )
            };
        }
    }
    return { kind => 'frame', frame => $frame };
}

sub _guard_start_request ( $driver, $session, $pid, $clock ) {
    my $until   = $clock->now + $STARTUP_SECONDS;
    my $request = _message_before( $driver, $clock, $STARTUP_SECONDS, 1, \&_custodian_receive );
    if ( defined $request && $request eq 'S' ) {
        return { kind => 'started' } if _send( $session, 'S' );
        my $stopped = _stop_session_supervisor($pid);
        return { kind => 'done', status => _guard_report_session_failure( $driver, $stopped ) };
    }
    my $expired = !defined $request && $clock->now >= $until;
    my $stopped = _stop_session_supervisor($pid);
    my $status  = $stopped->{kind} eq 'reaped' ? 0 : 127;
    return { kind => 'done', status => $status } unless $expired;

    # A driver that started after the deadline learns of the expiry from the frame that it reads next.
    _reply( $driver, 0, 0, Errno::ETIMEDOUT() );
    return { kind => 'done', status => _guard_release( $driver, $status ) };
}

sub _guard_running ( $driver, $session, $pid ) {
    my $events = IO::Select->new( $driver, $session );
    my $frame  = q{};
    while (1) {
        for my $handle ( $events->can_read ) {
            if ( $handle == $driver ) {
                my $status = _guard_driver_request( $driver, $session, $pid );
                return $status if defined $status;
            }
            else {
                my $read = _read( $session, $REPLY_SIZE - length $frame );
                if ( $read->{kind} eq 'data' ) {
                    $frame .= $read->{message};
                    if ( length($frame) >= $REPLY_SIZE ) {
                        return _abandon_session($pid) unless _send( $driver, $frame );
                        return _guard_terminal_release( $driver, $pid );
                    }
                }
                elsif ( $read->{kind} eq 'error' ) {
                    return _stop_after_session_io_error( $driver, $pid, 2, $read->{error} );
                }
                elsif ( $read->{kind} ne 'retry' ) {
                    return _guard_unreported_session_exit( $driver, $pid );
                }
            }
        }
    }
    return;
}

sub _guard_driver_request ( $driver, $session, $pid ) {
    my $request = _custodian_receive( $driver, 1 );
    return unless defined $request;
    if ( $request eq 'T' || $request eq 'K' ) {
        return if _send( $session, $request );
        my $error = 0 + $!;
        return if $error == Errno::EPIPE() || $error == Errno::ECONNRESET();
        return _stop_after_session_io_error( $driver, $pid, 2, $error );
    }

    # The session stops its command and descendants before the custodian stops the session itself.
    _send( $session, 'K' );
    IO::Select->new($session)->can_read($SESSION_STOP_SECONDS);
    my $stopped = _stop_session_supervisor($pid);
    return $stopped->{kind} eq 'reaped' ? 0 : 127;
}

# A frame that never reached the driver cannot pass as a result, even after the exact session is reaped.
sub _abandon_session ($pid) {
    _stop_session_supervisor($pid);
    return 127;
}

sub _guard_unreported_session_exit ( $driver, $pid ) {
    my $reaped = _reap_session_supervisor($pid);
    return _guard_report_session_failure( $driver, $reaped );
}

sub _guard_report_session_failure ( $driver, $reaped ) {
    return 127 unless $reaped->{kind} eq 'reaped';
    return 127 unless _reply( $driver, 2, 0, Errno::EIO() );
    return _guard_release( $driver, 0 );
}

# A start or stop that the driver sent before it read the final frame waits behind the release.
sub _guard_release ( $driver, $status ) {
    my $release = _custodian_receive( $driver, 1 );
    $release = _custodian_receive( $driver, 1 ) while defined $release && $release =~ /\A[SKT]\z/;
    return $status if !defined $release || !length $release || $release eq 'R' || $release eq 'A';
    return 127;
}

sub _stop_after_session_io_error ( $driver, $pid, $result, $error ) {
    my $stopped = _stop_session_supervisor($pid);
    _reply( $driver, $result, 0, $error );
    return _guard_release( $driver, $stopped->{kind} eq 'reaped' ? 0 : 127 );
}

sub _guard_terminal_release ( $driver, $pid ) {
    my $events   = IO::Select->new($driver);
    my $released = 0;
    my $status;
    while (1) {
        if ( !defined $status ) {
            my ( $waited, $value ) = _wait( $pid, POSIX::WNOHANG() );
            $status = $value if $waited == $pid;
            return 127 if $waited < 0;
        }
        return $status == 0 ? 0 : 127 if $released && defined $status;
        next unless $events->can_read(0.01);
        my $request = _custodian_receive( $driver, 1 );
        next unless defined $request;
        if ( $request eq 'R' ) {
            $released = 1;
            next;
        }
        next if $request eq 'T' || $request eq 'K';
        if ( !length($request) || $request eq 'A' ) {
            return 0 if defined $status;
            my $stopped = _stop_session_supervisor($pid);
            return $stopped->{kind} eq 'reaped' ? 0 : 127;
        }
        return 127;
    }
    return;
}

sub _reap_session_supervisor ($child) {
    my $pid = PosixChildPid->assert_return($child);
    my ( $waited, $status ) = _wait( $pid, 0 );
    return { kind => 'reaped', status => $status } if $waited == $pid;
    return { kind => 'failed', error  => $status };
}

sub _stop_session_supervisor ($child) {
    my $pid = PosixChildPid->assert_return($child);
    my ( $waited, $status ) = _wait( $pid, POSIX::WNOHANG() );
    return { kind => 'reaped', status => $status }         if $waited == $pid;
    return { kind => 'failed', error  => $status }         if $waited < 0;
    return { kind => 'failed', error  => Errno::ECHILD() } if $waited;
    local $! = 0;
    my $signaled = kill 'KILL', $pid;
    my $error    = 0 + $!;
    return { kind => 'failed', error => $error } if !$signaled && $error != Errno::ESRCH();
    return _reap_session_supervisor($pid);
}

sub _terminal_deadline_error () {
    local $! = Errno::ETIMEDOUT();
    return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
}

sub _serve ( $channel, $command, $streams, $linux = undef, $lifecycle = _lifecycle_owner() ) {
    my $session = POSIX::setsid();
    return _reply( $channel, 0, 0, 0 + $! )       unless defined $session && $session == $$;
    $linux = Test::Mutation::Pool::Linux::adopt() unless defined $linux;
    return unless _advance_lifecycle( $lifecycle, 'partitioned', 'send-ready', custody => $linux ? 1 : 0 );
    return unless _reply( $channel, $READY, $linux ? 1 : 0, 0 );
    my $start = _receive( $channel, 1 );
    return unless defined $start && $start eq 'S';
    return unless _advance_lifecycle( $lifecycle, 'start', 'start-command' );
    return $linux
      ? _serve_with_custody( $channel, $command, $streams, $lifecycle )
      : _serve_without_custody( $channel, $command, $streams, $lifecycle );
}

sub _session_exit ( $attempt, $lifecycle ) {
    return 127 if ref $attempt ne 'HASH' || exists $attempt->{error};
    return 127 unless exists $attempt->{value} && $attempt->{value};
    return 127 unless ref $lifecycle eq 'HASH' && ref $lifecycle->{state} eq 'HASH';
    return $lifecycle->{state}{phase} eq 'closed' ? 0 : 127;
}

sub _serve_with_custody ( $channel, $command, $streams, $lifecycle ) {
    my $outcome;
    my $cleanup;
    my $completed = Test::Mutation::Try::with_cleanup(
        sub {
            $outcome = _supervise( $channel, $command, $streams, 1 );
            return $outcome;
        },
        sub {
            _command_finished( $lifecycle, $outcome );
            $cleanup = _cleanup_adopted(
                sub {
                    return _advance_lifecycle( $lifecycle, 'cleanup-retry', 'retry-cleanup' ) ? 1 : 0;
                }
            );
            return;
        },
    );
    return unless $lifecycle->{state};
    my $event = $completed->[0] == 1 && $cleanup->{kind} eq 'drained' ? 'cleanup-drained' : 'cleanup-failed';
    my $reply =
      $completed->[0] == 1 && $cleanup->{kind} eq 'failed'
      ? [ 2, $completed->[1], $cleanup->{error} ]
      : $completed;
    return _publish_terminal( $channel, $lifecycle, $event, $reply );
}

sub _serve_without_custody ( $channel, $command, $streams, $lifecycle ) {
    my $outcome = _supervise( $channel, $command, $streams, 0 );
    return unless _command_finished( $lifecycle, $outcome );
    return _publish_terminal( $channel, $lifecycle, 'cleanup-unavailable', $outcome );
}

sub _command_finished ( $lifecycle, $outcome ) {
    my $event = defined $outcome && $outcome->[0] == 1 ? 'command-reaped' : 'failure';
    return _advance_lifecycle( $lifecycle, $event, 'begin-cleanup' );
}

sub _publish_terminal ( $channel, $lifecycle, $event, $reply ) {
    return unless _advance_lifecycle( $lifecycle, $event, 'send-terminal' );
    return unless _reply( $channel, @$reply );
    return _advance_lifecycle( $lifecycle, 'reply-sent', 'exit' ) ? 1 : undef;
}

sub _lifecycle_owner ( $state = Test::Mutation::Pool::Posix::Lifecycle::initial() ) {
    return { state => $state };
}

sub _advance_lifecycle ( $lifecycle, $event, $action, %fact ) {
    return unless ref $lifecycle eq 'HASH' && exists $lifecycle->{state};
    my $state      = $lifecycle->{state};
    my $transition = Test::Mutation::Pool::Posix::Lifecycle::transition( $state, { type => $event, %fact } );
    return unless $transition->{kind} eq 'transition' && $transition->{action} eq $action;
    $lifecycle->{state} = $transition->{state};
    return 1;
}

sub _supervise ( $channel, $command, $streams, $linux ) {
    pipe my $wake,  my $woken   or return [ 0, 0, 0 + $! ];
    pipe my $start, my $release or return [ 0, 0, 0 + $! ];
    return [ 0, 0, 0 + $! ] unless _nonblocking($woken);
    my $previous = POSIX::SigSet->new;
    return [ 0, 0, 0 + $! ]
      unless defined POSIX::sigprocmask( POSIX::SIG_BLOCK(), POSIX::SigSet->new( POSIX::SIGTERM() ), $previous );
    my $previous_child = POSIX::SigAction->new;
    return [ 0, 0, 0 + $! ]
      unless defined POSIX::sigaction( POSIX::SIGCHLD(), _child_action($woken), $previous_child );
    local $SIG{TERM} = sub { return };
    my $child = fork;
    my $attempt;

    if ( !defined $child ) {
        $attempt = { value => [ 0, 0, 0 + $! ] };
    }
    elsif ( !$child ) {
        _run_command_child( $channel, $wake, $woken, $start, $release, $previous, $command );
    }
    else {
        $attempt = Test::Mutation::Try::attempt(
            sub { return _supervise_command( $child, $channel, $wake, $start, $release, $streams, $linux ) },
            'interruption' );
    }

    # The restoring call writes DEFAULT over the notifier before Perl dispatches a pending SIGCHLD to a handler of that name.
    # Deletion dispatches that signal to the notifier first and leaves the default disposition until the restore.
    delete $SIG{CHLD};
    defined POSIX::sigaction( POSIX::SIGCHLD(), $previous_child )
      or Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
    die $attempt->{error} if exists $attempt->{error};    ## no critic (ErrorHandling::RequireCarping)
    return $attempt->{value};
}

sub _child_action ($woken) {
    my $action = POSIX::SigAction->new( _child_notifier($woken), POSIX::SigSet->new, POSIX::SA_NOCLDSTOP() );
    $action->safe(1);
    return $action;
}

sub _child_notifier ($woken) {
    return sub {
        local $! = 0;
        while (1) {
            my $written = syswrite $woken, q{.};
            last if defined $written || $! != Errno::EINTR();
        }
        return;
    };
}

sub _run_command_child ( $channel, $wake, $woken, $start, $release, $previous, $command ) {
    close $_ or POSIX::_exit(127) for $channel, $wake, $woken, $release;
    local $SIG{CHLD} = 'DEFAULT';
    my $permission = _receive( $start, 1 );
    close $start or POSIX::_exit(127);
    POSIX::_exit(127) unless defined $permission && $permission eq 'S';
    local $SIG{TERM} = 'DEFAULT';
    POSIX::_exit(127) unless defined POSIX::sigprocmask( POSIX::SIG_SETMASK(), $previous );
    $command->();
    POSIX::_exit(127);
    return;
}

sub _supervise_command ( $child, $channel, $wake, $start, $release, $streams, $linux ) {
    my $pid     = PosixChildPid->assert_return($child);
    my $started = _start_command( $pid, $start, $release, $streams );
    return [ $started->{kind} eq 'start-error' ? 0 : 2, 0, $started->{error} ]
      unless $started->{kind} eq 'started';
    my $attempt =
      Test::Mutation::Try::attempt( sub { return [ _drive( $channel, $wake, $pid, $linux ) ] }, 'interruption' );
    if ( exists $attempt->{error} ) {
        _force( $pid, $linux );
        return [ 2, 0, Errno::EIO() ];
    }
    my ( $waited, $status, $requested ) = $attempt->{value}->@*;
    return [ $waited > 0 ? 1 : 2, $requested, $status ];
}

sub _partition_supervisor ($streams) {
    for my $stream (@$streams) {
        return 0 + $! || Errno::EIO() unless close $stream;
    }
    return;
}

sub _start_command ( $pid, $start, $release, $streams = [] ) {
    my $grouped = 0;
    my $error;
    if ( !close $start ) {
        $error = 0 + $!;
    }
    elsif ( !_establish_command_group($pid) ) {
        $error = 0 + $!;
    }
    else {
        $grouped = 1;
        my $partition_error = _partition_supervisor($streams);
        if ( defined $partition_error ) {
            $error = $partition_error;
        }
        elsif ( !_send( $release, 'S' ) || !close $release ) {
            $error = 0 + $! || Errno::EIO();
        }
    }
    return { kind => 'started' } unless defined $error;
    close $release if defined fileno $release;
    kill 'KILL', -$pid if $grouped;
    kill 'KILL', $pid;
    my ( $waited, $wait_error ) = _wait( $pid, 0 );
    return { kind => 'wait-error',  error => $waited < 0 ? $wait_error : Errno::ECHILD() } if $waited != $pid;
    return { kind => 'start-error', error => $error };
}

sub _establish_command_group ($pid) {
    my $changed = setpgrp( $pid, $pid );
    my $error   = 0 + $!;
    my $group   = getpgrp($pid);
    return 1 if $group == $pid;
    $! = $changed ? Errno::EPERM() : $error || Errno::EPERM();    ## no critic (Variables::RequireLocalizedPunctuationVars)
    return 0;
}

sub _drive ( $channel, $wake, $pid, $linux ) {
    for my $handle ( $channel, $wake ) {
        _nonblocking($handle)
          or Test::Mutation::Error::raise( 'process-unstartable', reason => "$!" );
    }
    my $events    = IO::Select->new( $wake, $channel );
    my $requested = 0;
    while (1) {
        my ( $waited, $status ) = $linux ? _observed($pid) : ( 0, 0 );
        return ( $waited, $status, $requested ) if $waited;

        # Linux polls its observable child state, and the portable handler retries an interrupted self-pipe write.
        for my $ready ( $events->can_read($CHILD_OBSERVATION_INTERVAL) ) {
            my $outcome = _drive_ready( $ready, $channel, $wake, $pid, $linux );
            $requested ||= $outcome->{requested};
            return ( $outcome->{waited}, $outcome->{status}, $requested ) if $outcome->{terminal};
        }
    }
    return;
}

sub _drive_ready ( $ready, $channel, $wake, $pid, $linux ) {
    return _wake_observation( $wake, $pid, $linux ) if $ready == $wake;
    my $request = _receive( $channel, 1 );
    return { terminal => 0, requested => 0 } unless defined $request;
    return _termination_request( $pid, $linux ) if $request eq 'T';
    my ( $waited, $status, $requested ) = _force( $pid, $linux );
    return { terminal => 1, waited => $waited, status => $status, requested => $requested };
}

sub _wake_observation ( $wake, $pid, $linux ) {
    my $noticed = _receive( $wake, 64 );
    return { terminal => 0, requested => 0 } if $linux || !defined $noticed || !length $noticed;
    _signal_portable( $pid, 'KILL' );
    my ( $waited, $status ) = _wait( $pid, POSIX::WNOHANG() );
    return { terminal => $waited ? 1 : 0, waited => $waited, status => $status, requested => 0 };
}

sub _termination_request ( $pid, $linux ) {
    if ($linux) {
        my ( $waited, $status ) = _observed($pid);
        return { terminal => 1, waited => $waited, status => $status, requested => 0 } if $waited;
        my $requested = _signal_command( $pid, 'TERM' );
        return { terminal => 0, requested => $requested };
    }
    my $requested = _signal_portable( $pid, 'TERM' );
    return { terminal => 0, requested => $requested };
}

sub _observed ($pid) {
    return unless Test::Mutation::Pool::Linux::exited($pid);
    _signal_command( $pid, 'KILL' );
    return _wait( $pid, 0 );
}

sub _force ( $child, $linux ) {
    my $pid = PosixChildPid->assert_return($child);
    if ($linux) {
        my $requested = _signal_command( $pid, 'KILL' );
        my ( $waited, $status ) = _wait( $pid, 0 );
        return ( $waited, $status, $requested );
    }
    my $requested = _signal_portable( $pid, 'KILL' );
    kill 'KILL', $pid unless $requested;
    my ( $waited, $status ) = _wait( $pid, 0 );

    # A command that exited before the signal keeps its own status, so only its death by the signal answers the request.
    return ( $waited, $status, ( $status & 127 ) == POSIX::SIGKILL() ? 1 : 0 );
}

sub _signal_portable ( $child, $signal ) {
    my $pid    = PosixChildPid->assert_return($child);
    my $member = getpgrp($pid) == $pid;
    return 0 unless $member || $signal eq 'KILL';
    my $sent = kill $signal, -$pid;
    return $member ? $sent : 0;
}

sub _signal_command ( $child, $signal ) {
    my $pid   = PosixChildPid->assert_return($child);
    my $ended = Test::Mutation::Pool::Linux::exited($pid);
    return 0 if $ended && $signal eq 'TERM';

    # The unreaped command reserves its group number even after it exits.
    kill $signal, -$pid;
    kill $signal, $pid if !$ended && getpgrp($pid) != $pid;
    return $ended ? 0 : 1;
}

sub _reap_adopted (
    $clock = Test::Mutation::Clock->new,
    $pause = sub ($seconds) { Time::HiRes::sleep($seconds) },
    $retry = sub { return 1 }
  )
{
    local $SIG{CHLD} = 'DEFAULT';
    my $until = $clock->now + $DESCENDANT_CLEANUP_SECONDS;
    while (1) {
        my $presence = _descendant_presence( $clock, $until );
        return $presence unless $presence->{kind} eq 'present';
        my $snapshot = _descendant_snapshot( $clock, $until );
        return $snapshot if $snapshot->{kind} eq 'failed';
        my $reaped = _reap_descendant_snapshot( $snapshot->{children}, $clock, $until );
        return $reaped if $reaped->{kind} eq 'failed';
        $presence = _descendant_presence( $clock, $until );
        return $presence                                   unless $presence->{kind} eq 'present';
        return { kind => 'failed', error => Errno::EIO() } unless $retry->();
        return _descendant_deadline_error() if _descendant_deadline_reached( $clock, $until );
        $pause->($DESCENDANT_RETRY_SECONDS);
        return _descendant_deadline_error() if _descendant_deadline_reached( $clock, $until );
    }
    return;
}

sub _descendant_presence ( $clock, $until ) {
    return _descendant_deadline_error() if _descendant_deadline_reached( $clock, $until );
    my $presence = Test::Mutation::Pool::Linux::child_presence();
    return _descendant_deadline_error() if _descendant_deadline_reached( $clock, $until );
    return { kind => 'failed', error => $presence->{error} } if $presence->{kind} eq 'failed';
    return { kind => 'drained' }                             if $presence->{kind} eq 'empty';
    return { kind => 'present' };
}

sub _descendant_snapshot ( $clock, $until ) {
    return _descendant_deadline_error() if _descendant_deadline_reached( $clock, $until );
    my $snapshot = Test::Mutation::Pool::Linux::child_snapshot();
    return _descendant_deadline_error() if _descendant_deadline_reached( $clock, $until );
    return $snapshot;
}

sub _reap_descendant_snapshot ( $children, $clock, $until ) {
    for my $child (@$children) {
        my $reaped = _reap_descendant( $child, $clock, $until );
        return $reaped if $reaped->{kind} eq 'failed';
    }
    return { kind => 'continued' };
}

sub _reap_descendant ( $child, $clock, $until ) {
    return _descendant_deadline_error() if _descendant_deadline_reached( $clock, $until );
    my $pid = PosixChildPid->assert_return($child);
    my ( $waited, $value ) = _wait( $pid, POSIX::WNOHANG() );
    return _descendant_deadline_error() if _descendant_deadline_reached( $clock, $until );
    return { kind => 'continued' }      if $waited == $pid;
    return _signal_descendant( $pid, $clock, $until ) unless $waited;
    return { kind => 'failed', error => $value } if $waited < 0;
    return { kind => 'failed', error => Errno::ECHILD() };
}

sub _signal_descendant ( $pid, $clock, $until ) {
    my $signaled     = kill 'KILL', $pid;
    my $signal_error = 0 + $!;
    return _descendant_deadline_error() if _descendant_deadline_reached( $clock, $until );
    return { kind => 'failed', error => $signal_error } if !$signaled && $signal_error != Errno::ESRCH();
    return { kind => 'continued' };
}

sub _descendant_deadline_reached ( $clock, $until ) {
    return $clock->now >= $until;
}

sub _descendant_deadline_error () {
    return { kind => 'failed', error => Errno::ETIMEDOUT() };
}

sub _cleanup_adopted ( $retry = sub { return 1 } ) {
    my $attempt = Test::Mutation::Try::attempt(
        sub {
            return _reap_adopted( Test::Mutation::Clock->new, sub ($seconds) { Time::HiRes::sleep($seconds) }, $retry );
        },
        'interruption'
    );
    return { kind => 'failed', error => Errno::EIO() } if exists $attempt->{error};
    my $cleanup = $attempt->{value};
    return $cleanup if ref $cleanup eq 'HASH' && $cleanup->{kind} eq 'drained';
    return $cleanup
      if ref $cleanup eq 'HASH' && $cleanup->{kind} eq 'failed' && $cleanup->{error};
    return { kind => 'failed', error => Errno::EIO() };
}

sub _wait ( $pid, $flags ) {
    my $waited;
    do { $waited = waitpid( $pid, $flags ) } while $waited < 0 && $! == Errno::EINTR();
    return ( $waited, $waited < 0 ? 0 + $! : $? );
}

sub _reply ( $channel, $result, $requested, $value ) {
    return _send( $channel, pack 'CCN', $result, $requested, $value );
}

sub _send ( $channel, $message ) {
    local $SIG{PIPE} = 'IGNORE';
    while ( length $message ) {
        my $written = syswrite $channel, $message;
        next if !defined $written && $! == Errno::EINTR();
        return 0 unless $written;
        substr $message, 0, $written, q{};
    }
    return 1;
}

sub _fcntl ( $handle, $operation, $argument ) {
    my $result;
    do { $result = fcntl $handle, $operation, $argument } while !defined $result && $! == Errno::EINTR();
    return $result;
}

sub _nonblocking ($handle) {
    my $flags = _fcntl( $handle, F_GETFL, 0 );
    return 0 unless defined $flags;
    return defined _fcntl( $handle, F_SETFL, $flags | O_NONBLOCK );
}

sub _receive ( $channel, $size ) {
    return _receive_outcome( _read( $channel, $size ) );
}

sub _custodian_receive ( $channel, $size ) {
    return _receive_outcome( _read( $channel, $size ) );
}

sub _receive_outcome ($read) {
    return     if $read->{kind} eq 'retry';
    return q{} if $read->{kind} eq 'eof';
    if ( $read->{kind} eq 'error' ) {
        local $! = $read->{error};
        return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
    }
    return $read->{message};
}

my %WOULD_BLOCK = map { $_ => 1 } ( Errno::EAGAIN(), Errno::EWOULDBLOCK() );

sub _read ( $channel, $size ) {
    my ( $count, $message );
    do { $count = sysread $channel, $message, $size } while !defined $count && $! == Errno::EINTR();
    if ( !defined $count ) {
        my $error = int $!;
        return { kind => 'retry' } if exists $WOULD_BLOCK{$error};
        return { kind => 'error', error => $error };
    }
    return { kind => 'eof' } unless $count;
    return { kind => 'data', message => $message };
}

sub _message_before ( $channel, $clock, $seconds, $size, $receive = \&_receive ) {
    my $until   = $clock->now + $seconds;
    my $select  = IO::Select->new($channel);
    my $message = q{};
    while ( length($message) < $size ) {
        my $remaining = $until - $clock->now;
        my $ready;
        if ( $remaining <= 0 ) {
            $ready = [ $select->can_read(0) ];
            return unless @$ready;
        }
        else {
            $ready = $clock->wait_for( $select, $remaining );
            next unless @$ready;
        }
        my $part = $receive->( $channel, $size - length $message );
        next   unless defined $part;
        return unless length $part;
        $message .= $part;
    }
    return $message;
}

sub _frame_before ( $channel, $clock, $seconds ) {
    my $message = _message_before( $channel, $clock, $seconds, $REPLY_SIZE );
    return unless defined $message;
    return [ unpack 'CCN', $message ];
}

1;

__END__

=head1 NAME

Test::Mutation::Pool::Posix - supervise a test in a dedicated POSIX session

=head1 FUNCTIONS

=head2 start

Starts a supervisor and waits until it owns a dedicated session.
The supervisor closes every other controller before it reports readiness.
The driver closes the optional stream handles before it waits for readiness and sends C<START> after readiness, so the command cannot run before endpoint ownership is partitioned.
A failure before the fork or in a close leaves the remaining stream handles with the caller.
Returns the controller and the supervisor's PID for reaping.

=head2 request

Asks the supervisor for a graceful end with C<T> or a forced end with C<K>.
Closing the control socket requests a forced end.

=head2 finish

Reads the command's wait status and whether the supervisor acted on a request.
Reaps the supervisor after reading its result.

=cut

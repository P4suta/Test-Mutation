package Test::Mutation::Pool::Posix;
use v5.36;
use Errno           ();
use Fcntl           qw(F_GETFL F_SETFL O_NONBLOCK);
use IO::Select      ();
use POSIX           ();
use Socket          ();
use Time::HiRes     ();
use Types::Standard qw(ArrayRef Bool CodeRef Dict Enum FileHandle HasMethods Int Undef);
use Type::Params    qw(signature_for);
use Test::Mutation::Clock;
use Test::Mutation::Error;
use Test::Mutation::Pool::Linux;
use Test::Mutation::Pool::Posix::Lifecycle;
use Test::Mutation::Try;
use Test::Mutation::Types qw(PosixChildPid);

our $VERSION = '0.001';

my $SUPERVISOR                 = Dict [ pid => PosixChildPid, channel => FileHandle ];
my $REPLY_SIZE                 = length pack 'CCN', 0, 0, 0;
my $CHILD_OBSERVATION_INTERVAL = 1;
my $STARTUP_SECONDS            = 1;
my $TERMINAL_SECONDS           = 1;
my $DESCENDANT_CLEANUP_SECONDS = 1;
my $DESCENDANT_RETRY_SECONDS   = 0.005;
my $READY                      = 3;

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
                return { pid => $pid, channel => $host };
            },
            'interruption'
        );
        if ( exists $started->{error} ) {
            _abort_startup($pid);
            die $started->{error};    ## no critic (ErrorHandling::RequireCarping)
        }
        return $started->{value};
    }

    Test::Mutation::Try::attempt(
        sub {
            close $host or POSIX::_exit(127);
            for my $controller (@$controllers) {
                close $controller or POSIX::_exit(127);
            }
            return _serve( $worker, $command, $streams );
        },
        'interruption'
    );
    POSIX::_exit(0);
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
    my $reply = _frame_before( $channel, $clock, $STARTUP_SECONDS );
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

sub _abort_startup ($child) {
    my $pid = PosixChildPid->assert_return($child);
    kill 'KILL', $pid;
    my ( $waited, $error ) = _wait( $pid, 0 );
    return if $waited == $pid;
    local $! = $error;
    return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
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
    my $received =
      Test::Mutation::Try::attempt( sub { return _terminal_frame( $supervisor->{channel}, $clock, $until ) },
        'interruption' );
    my $reaped =
      Test::Mutation::Try::attempt( sub { return _reap_supervisor( $pid, $supervisor->{channel}, $clock, $until ) },
        'interruption' );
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
        return _expire_supervisor($pid) if $remaining <= 0;
        $clock->wait_for( $select, $remaining );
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

sub _expire_supervisor ($pid) {
    kill 'KILL', $pid;
    my ( $waited, $error ) = _wait( $pid, 0 );
    if ( $waited != $pid ) {
        local $! = $error;
        return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
    }
    return _terminal_deadline_error();
}

sub _terminal_deadline_error () {
    local $! = Errno::ETIMEDOUT();
    return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
}

sub _serve ( $channel, $command, $streams, $linux = undef ) {
    my $state   = Test::Mutation::Pool::Posix::Lifecycle::initial();
    my $session = POSIX::setsid();
    return _reply( $channel, 0, 0, 0 + $! ) unless defined $session && $session == $$;
    $linux = Test::Mutation::Pool::Linux::adopt() unless defined $linux;
    my $ready = Test::Mutation::Pool::Posix::Lifecycle::transition( $state,
        { type => 'partitioned', custody => $linux ? 1 : 0 } );
    return unless $ready->{kind} eq 'transition' && $ready->{action} eq 'send-ready';
    return unless _reply( $channel, $READY, $linux ? 1 : 0, 0 );
    my $start = _message_before( $channel, Test::Mutation::Clock->new, $STARTUP_SECONDS, 1 );
    return unless defined $start && $start eq 'S';
    my $running = Test::Mutation::Pool::Posix::Lifecycle::transition( $ready->{state}, { type => 'start' } );
    return unless $running->{kind} eq 'transition' && $running->{action} eq 'start-command';
    $state = $running->{state};
    return $linux
      ? _serve_with_custody( $channel, $command, $streams, $state )
      : _serve_without_custody( $channel, $command, $streams, $state );
}

sub _serve_with_custody ( $channel, $command, $streams, $state ) {
    my $outcome;
    my $cleanup;
    my $completed = Test::Mutation::Try::with_cleanup(
        sub {
            $outcome = _supervise( $channel, $command, $streams, 1 );
            return $outcome;
        },
        sub {
            $state   = _command_finished( $state, $outcome );
            $cleanup = _cleanup_adopted(
                sub {
                    my $retry = _advance_lifecycle( $state, 'cleanup-retry', 'retry-cleanup' );
                    return 0 unless $retry;
                    $state = $retry;
                    return 1;
                }
            );
            return;
        },
    );
    return unless $state;
    my $event = $completed->[0] == 1 && $cleanup->{kind} eq 'drained' ? 'cleanup-drained' : 'cleanup-failed';
    my $reply =
      $completed->[0] == 1 && $completed->[2] == 0 && $cleanup->{kind} eq 'failed'
      ? [ 2, $completed->[1], $cleanup->{error} ]
      : $completed;
    return _publish_terminal( $channel, $state, $event, $reply );
}

sub _serve_without_custody ( $channel, $command, $streams, $state ) {
    my $outcome = _supervise( $channel, $command, $streams, 0 );
    $state = _command_finished( $state, $outcome );
    return unless $state;
    return _publish_terminal( $channel, $state, 'cleanup-unavailable', $outcome );
}

sub _command_finished ( $state, $outcome ) {
    my $event = defined $outcome && $outcome->[0] == 1 ? 'command-reaped' : 'failure';
    return _advance_lifecycle( $state, $event, 'begin-cleanup' );
}

sub _publish_terminal ( $channel, $state, $event, $reply ) {
    my $terminal = _advance_lifecycle( $state, $event, 'send-terminal' );
    return unless $terminal;
    return unless _reply( $channel, @$reply );
    my $closed = _advance_lifecycle( $terminal, 'reply-sent', 'exit' );
    return defined $closed ? 1 : undef;
}

sub _advance_lifecycle ( $state, $event, $action ) {
    return unless $state;
    my $transition = Test::Mutation::Pool::Posix::Lifecycle::transition( $state, { type => $event } );
    return unless $transition->{kind} eq 'transition' && $transition->{action} eq $action;
    return $transition->{state};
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
    return ( 0, 0 ) unless Test::Mutation::Pool::Linux::exited($pid);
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
    return ( $waited, $status, 1 );
}

sub _signal_portable ( $child, $signal ) {
    my $pid   = PosixChildPid->assert_return($child);
    my $group = getpgrp($pid);
    return 0 unless $group == $pid;
    return kill $signal, -$pid;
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
    while ( Test::Mutation::Pool::Linux::has_children() ) {
        for my $child ( Test::Mutation::Pool::Linux::children()->@* ) {
            my $pid = PosixChildPid->assert_return($child);
            my ( $waited, $value ) = _wait( $pid, POSIX::WNOHANG() );
            next if $waited == $pid;
            if ( !$waited ) {
                my $signaled     = kill 'KILL', $pid;
                my $signal_error = 0 + $!;
                if ( !$signaled && $signal_error != Errno::ESRCH() ) {
                    return { kind => 'failed', error => $signal_error };
                }
                next;
            }
            if ( $waited < 0 ) {
                return { kind => 'failed', error => $value };
            }
            return { kind => 'failed', error => Errno::ECHILD() };
        }
        return { kind => 'drained' } unless Test::Mutation::Pool::Linux::has_children();
        return { kind => 'failed', error => Errno::ETIMEDOUT() } if $clock->now >= $until;
        return { kind => 'failed', error => Errno::EIO() } unless $retry->();
        $pause->($DESCENDANT_RETRY_SECONDS);
    }
    return { kind => 'drained' };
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
    my $read = _read( $channel, $size );
    return     if $read->{kind} eq 'retry';
    return q{} if $read->{kind} eq 'eof';
    if ( $read->{kind} eq 'error' ) {
        local $! = $read->{error};
        return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
    }
    return $read->{message};
}

sub _read ( $channel, $size ) {
    my ( $count, $message );
    do { $count = sysread $channel, $message, $size } while !defined $count && $! == Errno::EINTR();
    return { kind => 'retry' } if !defined $count && ( $! == Errno::EAGAIN() || $! == Errno::EWOULDBLOCK() );
    return { kind => 'error', error => 0 + $! } unless defined $count;
    return { kind => 'eof' }                    unless $count;
    return { kind => 'data', message => $message };
}

sub _message_before ( $channel, $clock, $seconds, $size ) {
    my $until   = $clock->now + $seconds;
    my $select  = IO::Select->new($channel);
    my $message = q{};
    while ( length($message) < $size ) {
        my $remaining = $until - $clock->now;
        return if $remaining <= 0;
        my $ready = $clock->wait_for( $select, $remaining );
        next unless @$ready;
        my $part = _receive( $channel, $size - length $message );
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
The driver then closes the optional stream handles and sends C<START>, so the command cannot run before endpoint ownership is partitioned.
Returns the controller and the supervisor's PID for reaping.

=head2 request

Asks the supervisor for a graceful end with C<T> or a forced end with C<K>.
Closing the control socket requests a forced end.

=head2 finish

Reads the command's wait status and whether the supervisor acted on a request.
Reaps the supervisor after reading its result.

=cut

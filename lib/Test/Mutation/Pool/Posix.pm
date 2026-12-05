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

    my $served = Test::Mutation::Try::attempt(
        sub {
            close $host or POSIX::_exit(127);
            for my $controller (@$controllers) {
                close $controller or POSIX::_exit(127);
            }
            _serve( $worker, $command, $streams );
            return 1;
        },
        'interruption'
    );
    POSIX::_exit( exists $served->{value} ? 0 : 127 );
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

signature_for finish => ( positional => [$SUPERVISOR], returns => Dict [ status => Int, requested => Bool ] );

sub finish ($supervisor) {
    my $pid = PosixChildPid->assert_return( $supervisor->{pid} );
    my $received =
      Test::Mutation::Try::attempt( sub { return _terminal_frame( $supervisor->{channel} ) }, 'interruption' );
    my $reaped = Test::Mutation::Try::attempt( sub { return _reap_supervisor($pid) }, 'interruption' );
    die $reaped->{error}   if exists $reaped->{error};      ## no critic (ErrorHandling::RequireCarping)
    die $received->{error} if exists $received->{error};    ## no critic (ErrorHandling::RequireCarping)
    my $reply = $received->{value};
    my ( $result, $requested, $value ) = unpack 'CCN', $reply;
    return { status => $value, requested => $requested } if $result == 1;
    local $! = $value;
    return Test::Mutation::Error::raise( 'process-unstartable', reason => "$!" ) if $result == 0;
    return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
}

sub _terminal_frame ($channel) {
    my $reply = q{};
    while ( length($reply) < $REPLY_SIZE ) {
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

sub _reap_supervisor ($pid) {
    my ( $waited, $value ) = _wait( $pid, 0 );
    return 1 if $waited == $pid || ( $waited < 0 && $value == Errno::ECHILD() );
    local $! = $value;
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

    if ($linux) {
        my $outcome = Test::Mutation::Try::with_cleanup(
            sub { return _supervise( $channel, $command, $streams, 1 ) },
            sub { return _reap_adopted() },
        );
        return _reply( $channel, @$outcome );
    }
    Test::Mutation::Try::with_cleanup(
        sub { _reply( $channel, _supervise( $channel, $command, $streams, 0 )->@* ); return 1 },
        sub { return _signal_group('KILL') } );
    return;
}

sub _supervise ( $channel, $command, $streams, $linux ) {
    pipe my $wake, my $woken or return [ 0, 0, 0 + $! ];
    return [ 0, 0, 0 + $! ] unless _nonblocking($woken);
    my $previous = POSIX::SigSet->new;
    return [ 0, 0, 0 + $! ]
      unless defined POSIX::sigprocmask( POSIX::SIG_BLOCK(), POSIX::SigSet->new( POSIX::SIGTERM() ), $previous );
    local $SIG{CHLD} = sub { syswrite $woken, q{.}; return };
    local $SIG{TERM} = sub { return };
    my $child = fork;
    return [ 0, 0, 0 + $! ] unless defined $child;

    if ( !$child ) {
        close $_ or POSIX::_exit(127) for $channel, $wake, $woken;
        POSIX::_exit(127) if $linux && !setpgrp( 0, 0 );
        local $SIG{TERM} = 'DEFAULT';
        POSIX::_exit(127) unless defined POSIX::sigprocmask( POSIX::SIG_SETMASK(), $previous );
        $command->();
        POSIX::_exit(127);
    }
    my $pid = PosixChildPid->assert_return($child);
    setpgrp( $pid, $pid ) if $linux;
    my $attempt = Test::Mutation::Try::attempt(
        sub {
            for my $stream (@$streams) {
                close $stream or Test::Mutation::Error::raise( 'pipe-unclosable', reason => "$!" );
            }
            return [ _drive( $channel, $wake, $pid, $linux ) ];
        },
        'interruption'
    );
    if ( exists $attempt->{error} ) {
        _force( $pid, $linux );
        return [ 2, 0, Errno::EIO() ];
    }
    my ( $waited, $status, $requested ) = $attempt->{value}->@*;
    return [ $waited > 0 ? 1 : 2, $requested, $status ];
}

sub _drive ( $channel, $wake, $pid, $linux ) {
    for my $handle ( $channel, $wake ) {
        _nonblocking($handle)
          or Test::Mutation::Error::raise( 'process-unstartable', reason => "$!" );
    }
    my $events    = IO::Select->new( $wake, $channel );
    my $requested = 0;
    while (1) {
        my ( $waited, $status ) = _observed( $pid, $linux );
        return ( $waited, $status, $requested ) if $waited;

        # A missed self-pipe edge cannot hide a child exit beyond one observation interval.
        for my $ready ( $events->can_read($CHILD_OBSERVATION_INTERVAL) ) {
            if ( $ready == $wake ) {
                _receive( $wake, 64 );
                next;
            }
            my $request = _receive( $channel, 1 );
            next unless defined $request;
            if ( $request eq 'T' ) {
                ( $waited, $status ) = _observed( $pid, $linux );
                return ( $waited, $status, $requested ) if $waited;
                if ($linux) {
                    my $acted = _signal_command( $pid, 'TERM' );
                    $requested ||= $acted;
                }
                else {
                    _signal_group('TERM');
                    $requested = 1;
                }
                next;
            }

            my ( $forced_wait, $forced_status, $forced ) = _force( $pid, $linux );
            return ( $forced_wait, $forced_status, $requested || $forced );
        }
    }
    return;
}

sub _observed ( $pid, $linux ) {
    return _wait( $pid, POSIX::WNOHANG() ) unless $linux;
    return ( 0, 0 )                        unless Test::Mutation::Pool::Linux::exited($pid);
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
    my ( $waited, $status ) = _wait( $pid, POSIX::WNOHANG() );
    return ( $waited, $status, 0 ) if $waited;

    # The supervisor alone can reap its command.
    kill 'KILL', $pid;
    ( $waited, $status ) = _wait( $pid, 0 );
    return ( $waited, $status, 1 );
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

sub _reap_adopted () {
    local $SIG{CHLD} = 'DEFAULT';
    my $until = Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) + 1;
    while ( Test::Mutation::Pool::Linux::has_children() ) {
        for my $child ( Test::Mutation::Pool::Linux::children()->@* ) {
            my $pid = PosixChildPid->assert_return($child);
            my ($waited) = _wait( $pid, POSIX::WNOHANG() );
            kill 'KILL', $pid if !$waited;
        }
        last unless Test::Mutation::Pool::Linux::has_children();
        return Test::Mutation::Error::raise( 'process-wait-failed', reason => 'the supervisor still has live children' )
          if Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) >= $until;
        Time::HiRes::sleep(0.005);
    }
    return;
}

sub _wait ( $pid, $flags ) {
    my $waited;
    do { $waited = waitpid( $pid, $flags ) } while $waited < 0 && $! == Errno::EINTR();
    return ( $waited, $waited < 0 ? 0 + $! : $? );
}

sub _reply ( $channel, $result, $requested, $value ) {
    return _send( $channel, pack 'CCN', $result, $requested, $value );
}

sub _signal_group ($signal) {
    my $pid = PosixChildPid->assert_return($$);
    kill $signal, -$pid if getpgrp(0) == $pid;
    return;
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

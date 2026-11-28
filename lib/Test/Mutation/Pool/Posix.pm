package Test::Mutation::Pool::Posix;
use v5.36;
use Errno           ();
use IO::Select      ();
use POSIX           ();
use Socket          ();
use Types::Standard qw(ArrayRef Bool CodeRef Dict Enum FileHandle Int Undef);
use Type::Params    qw(signature_for);
use Test::Mutation::Error;
use Test::Mutation::Try;
use Test::Mutation::Types qw(PosixChildPid);

our $VERSION = '0.001';

my $SUPERVISOR = Dict [ pid => PosixChildPid, channel => FileHandle ];
my $REPLY_SIZE = length pack 'CCN', 0, 0, 0;

signature_for start => (
    positional => [ CodeRef, ArrayRef [FileHandle], ArrayRef [FileHandle], { default => sub { [] } } ],
    returns    => $SUPERVISOR,
);

sub start ( $command, $controllers, $streams ) {
    socketpair my $host, my $worker, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or Test::Mutation::Error::raise( 'pipe-unopenable', reason => "$!" );
    my $pid = fork;
    Test::Mutation::Error::raise( 'process-unstartable', reason => "$!" ) unless defined $pid;
    if ($pid) {
        close $worker or Test::Mutation::Error::raise( 'pipe-unclosable', reason => "$!" );
        return { pid => $pid, channel => $host };
    }

    Test::Mutation::Try::attempt(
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
    POSIX::_exit(127);
    return;
}

signature_for request => ( positional => [ $SUPERVISOR, Enum [qw(T K)] ], returns => Undef );

sub request ( $supervisor, $request ) {
    _send( $supervisor->{channel}, $request );
    return;
}

signature_for finish => ( positional => [$SUPERVISOR], returns => Dict [ status => Int, requested => Bool ] );

sub finish ($supervisor) {
    my $reply = q{};
    while ( length($reply) < $REPLY_SIZE ) {
        my $part = _receive( $supervisor->{channel}, $REPLY_SIZE - length $reply );
        last unless length $part;
        $reply .= $part;
    }

    my $pid = PosixChildPid->assert_return( $supervisor->{pid} );
    my $waited;
    do { $waited = waitpid( $pid, 0 ) } while $waited < 0 && $! == Errno::EINTR();
    if ( $waited != $pid && $! != Errno::ECHILD() ) {
        Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
    }
    if ( length($reply) != $REPLY_SIZE ) {
        return Test::Mutation::Error::raise( 'process-wait-failed', reason => 'the supervisor ended without a result' );
    }
    my ( $result, $requested, $value ) = unpack 'CCN', $reply;
    return { status => $value, requested => $requested } if $result == 1;
    local $! = $value;
    return Test::Mutation::Error::raise( 'process-unstartable', reason => "$!" ) if $result == 0;
    return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
}

sub _serve ( $channel, $command, $streams ) {
    my $session = POSIX::setsid();
    return _reply( $channel, 0, 0, 0 + $! ) unless defined $session && $session == $$;

    Test::Mutation::Try::with_cleanup( sub { _supervise( $channel, $command, $streams ); return 1 },
        sub { return _signal_group('KILL') } );
    return;
}

sub _supervise ( $channel, $command, $streams ) {
    pipe my $wake, my $woken or return _reply( $channel, 0, 0, 0 + $! );
    local $SIG{CHLD} = sub { syswrite $woken, q{.}; return };
    local $SIG{TERM} = sub { return };
    my $child = fork;
    return _reply( $channel, 0, 0, 0 + $! ) unless defined $child;
    if ( !$child ) {
        close $_ or POSIX::_exit(127) for $channel, $wake, $woken;
        local $SIG{TERM} = 'DEFAULT';
        $command->();
        POSIX::_exit(127);
    }
    my $pid     = PosixChildPid->assert_return($child);
    my $attempt = Test::Mutation::Try::attempt(
        sub {
            for my $stream (@$streams) {
                close $stream or Test::Mutation::Error::raise( 'pipe-unclosable', reason => "$!" );
            }
            return [ _drive( $channel, $wake, $pid ) ];
        },
        'interruption'
    );
    if ( exists $attempt->{error} ) {
        _force($pid);
        return _reply( $channel, 2, 0, Errno::EIO() );
    }
    my ( $waited, $status, $requested ) = $attempt->{value}->@*;
    return _reply( $channel, $waited > 0 ? 1 : 2, $requested, $status );
}

sub _drive ( $channel, $wake, $pid ) {
    my $events    = IO::Select->new( $wake, $channel );
    my $requested = 0;
    while (1) {
        my ( $waited, $status ) = _wait( $pid, POSIX::WNOHANG() );
        return ( $waited, $status, $requested ) if $waited;

        for my $ready ( $events->can_read ) {
            if ( $ready == $wake ) {
                _receive( $wake, 64 );
                next;
            }
            if ( _receive( $channel, 1 ) eq 'T' ) {
                ( $waited, $status ) = _wait( $pid, POSIX::WNOHANG() );
                return ( $waited, $status, $requested ) if $waited;
                _signal_group('TERM');
                $requested = 1;
                next;
            }

            my ( $forced_wait, $forced_status, $forced ) = _force($pid);
            return ( $forced_wait, $forced_status, $requested || $forced );
        }
    }
    return;
}

sub _force ($child) {
    my $pid = PosixChildPid->assert_return($child);
    my ( $waited, $status ) = _wait( $pid, POSIX::WNOHANG() );
    return ( $waited, $status, 0 ) if $waited;

    # The supervisor alone can reap its command.
    kill 'KILL', $pid;
    ( $waited, $status ) = _wait( $pid, 0 );
    return ( $waited, $status, 1 );
}

sub _wait ( $pid, $flags ) {
    my $waited;
    do { $waited = waitpid( $pid, $flags ) } while $waited < 0 && $! == Errno::EINTR();
    return ( $waited, $waited < 0 ? 0 + $! : $? );
}

sub _reply ( $channel, $result, $requested, $value ) {
    _send( $channel, pack 'CCN', $result, $requested, $value );
    return;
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
        last unless $written;
        substr $message, 0, $written, q{};
    }
    return;
}

sub _receive ( $channel, $size ) {
    my ( $count, $message );
    do { $count = sysread $channel, $message, $size } while !defined $count && $! == Errno::EINTR();
    return $count ? $message : q{};
}

1;

__END__

=head1 NAME

Test::Mutation::Pool::Posix - supervise a test in a dedicated POSIX session

=head1 FUNCTIONS

=head2 start

Starts a supervisor for the command and closes the other controllers in the supervisor.
The optional stream handles stay open in the command and close in the supervisor.
Returns the controller and the supervisor's PID for reaping.

=head2 request

Asks the supervisor for a graceful end with C<T> or a forced end with C<K>.
Closing the control socket requests a forced end.

=head2 finish

Reads the command's wait status and whether the supervisor acted on a request.
Reaps the supervisor after reading its result.

=cut

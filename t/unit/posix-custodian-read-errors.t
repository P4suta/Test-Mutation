use v5.36;
use Test2::V0;
use Errno        ();
use Fcntl        ();
use IO::Select   ();
use POSIX        ();
use Scalar::Util ();
use Socket       ();
use lib 't/lib';
use Capability;
use Test::Mutation::Clock;

my %kernel;

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::fcntl = sub : prototype(*$$) {
        return $kernel{flags}->(@_) if caller eq 'Test::Mutation::Pool::Posix' && $kernel{flags};
        return CORE::fcntl( $_[0], $_[1], $_[2] );
    };
}

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::syswrite = sub : prototype(*$;$$) ( $handle, $bytes, @range ) {
        return $kernel{write}->( $handle, $bytes, @range ) if caller eq 'Test::Mutation::Pool::Posix' && $kernel{write};
        return CORE::syswrite( $handle, $bytes, $range[0], $range[1] ) if @range == 2;
        return @range ? CORE::syswrite( $handle, $bytes, $range[0] ) : CORE::syswrite( $handle, $bytes );
    };
    *CORE::GLOBAL::sysread = sub : prototype(*\$$;$) ( $handle, $buffer, $size, @offset ) {
        my $errors = caller eq 'Test::Mutation::Pool::Posix' ? $kernel{read} : undef;
        if ($errors) {
            die "unexpected channel read\n" unless @$errors;
            my $error = shift @$errors;
            if ( defined $error ) {
                $! = $error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
                return;
            }
        }
        return @offset
          ? CORE::sysread( $handle, $$buffer, $size, $offset[0] )
          : CORE::sysread( $handle, $$buffer, $size );
    };
}
use Test::Mutation::Pool::Posix;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the POSIX custodian owns an exact session child' );

subtest 'channel reads distinguish interruptions, temporary unavailability, errors, data, and EOF' => sub {
    socketpair my $reader, my $peer, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "create channel: $!";
    syswrite( $peer, 'AB' ) == 2 or die "send channel bytes: $!";
    close $peer                  or die "close channel peer: $!";
    my $receive = Test::Mutation::Pool::Posix->can('_receive');
    my $read    = Test::Mutation::Pool::Posix->can('_read');
    local $kernel{read} = [ Errno::EINTR(), undef ];
    is $receive->( $reader, 1 ), 'A', 'an interrupted syscall retries the same read';
    is $kernel{read},            [],  'the successful read consumes one retry';

    for my $error ( Errno::EAGAIN(), Errno::EWOULDBLOCK() ) {
        local $kernel{read} = [$error];
        is $read->( $reader, 1 ), { kind => 'retry' }, 'a nonblocking conflict returns to readiness observation';
    }
    local $kernel{read} = [ Errno::EIO(), undef, undef ];
    is $read->( $reader, 1 ), { kind => 'error', error => Errno::EIO() }, 'a permanent error preserves the errno';
    is $receive->( $reader, 1 ), 'B', 'the next byte remains available after a failed read';
    is $receive->( $reader, 1 ), q{}, 'the peer closing yields an empty message';
    is $kernel{read}, [], 'each final outcome consumed exactly one syscall';
};

subtest 'nonblocking setup retries interrupted operations and retains the original descriptor flags' => sub {
    pipe my $reader, my $writer or die "create notification pipe: $!";
    my $setup = Test::Mutation::Pool::Posix->can('_nonblocking');
    my ( $get_flags, $set_flags, $nonblock, $append ) =
      ( Fcntl::F_GETFL(), Fcntl::F_SETFL(), Fcntl::O_NONBLOCK(), Fcntl::O_APPEND() );
    for my $case (
        [ [ [ $get_flags, 0, undef, Errno::EBADF() ] ],                                      0 ],
        [ [ [ $get_flags, 0, 0,     0 ], [ $set_flags, $nonblock, undef, Errno::EPERM() ] ], 0 ],
        [
            [
                [ $get_flags, 0,                   undef,   Errno::EINTR() ],
                [ $get_flags, 0,                   $append, 0 ],
                [ $set_flags, $append | $nonblock, undef,   Errno::EINTR() ],
                [ $set_flags, $append | $nonblock, 0,       Errno::EINTR() ]
            ],
            1
        ],
      )
    {
        my ( $steps, $expected ) = @$case;
        my @calls;
        my @pending = @$steps;
        local $kernel{flags} = sub ( $handle, $operation, $argument ) {
            die 'unexpected descriptor operation' unless @pending;
            my ( $result, $error ) = ( shift @pending )->@[ 2, 3 ];
            push @calls, [ $handle, $operation, $argument ];
            $! = $error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return $result;
        };
        my $ok    = $setup->($reader);
        my $error = int $!;
        is !!$ok,   !!$expected,     'only setting the required flags completes descriptor setup';
        is $error,  $steps->[-1][3], 'a failed operation preserves its errno' unless $expected;
        is \@calls, [ map { [ $reader, $_->[0], $_->[1] ] } @$steps ], 'each retry repeats the interrupted operation';
    }
};

subtest 'the child notifier retries interruptions and preserves the interrupted code errno' => sub {
    pipe my $wake, my $woken or die "create child notification pipe: $!";
    my $action = Test::Mutation::Pool::Posix->can('_child_action')->($woken);
    is $action->safe, 1, 'the child handler runs through safe signal delivery';
    my $notify = Test::Mutation::Pool::Posix->can('_child_notifier')->($woken);
    for my $case ( [ [ Errno::EINTR(), 0 ], 1 ], [ [ Errno::EAGAIN() ], 0 ], [ [ Errno::EIO() ], 0 ] ) {
        my ( $writes, $expected ) = @$case;
        local $kernel{write} = sub ( $handle, $bytes ) {
            die 'unexpected child notification write' unless @$writes;
            my $error = shift @$writes;
            if ($error) {
                $! = $error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
                return;
            }
            return CORE::syswrite( $handle, $bytes );
        };
        local $! = Errno::ENOENT();
        $notify->();
        my $preserved = int $!;
        is $preserved, Errno::ENOENT(), 'the handler preserves the interrupted operation errno';
        is $writes,    [],              'the handler stops at the first successful or nonretryable write';
        my $received = q{};
        sysread $wake, $received, 2 if IO::Select->new($wake)->can_read(0);
        is $received, $expected ? q{.} : q{}, 'only a successful notification reaches the wake pipe';
    }
};

subtest 'frame writes retry interruptions and send only the unsent suffix' => sub {
    socketpair my $driver, my $peer, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "create reply channel: $!";
    my $send = Test::Mutation::Pool::Posix->can('_send');
    for my $case (
        [ [ undef, 2, 2 ], Errno::EINTR(), 1, [qw(ABCD ABCD CD)] ],
        [ [undef],         Errno::EIO(),   0, ['ABCD'] ],
        [ [0],             0,              0, ['ABCD'] ],
      )
    {
        my ( $writes, $error, $expected, $messages ) = @$case;
        my @sent;
        local $kernel{write} = sub ( $handle, $bytes ) {
            die 'unexpected reply write' unless @$writes;
            push @sent, $bytes;
            my $size = shift @$writes;
            $! = $error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return $size;
        };
        is $send->( $driver, 'ABCD' ), $expected, 'only a complete frame reports success';
        is \@sent,                     $messages, 'each write uses the outstanding portion of the frame';
        is $writes,                    [],        'the write loop consumes the required operations exactly once';
    }
};

sub live_guard_fixture () {
    socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create driver socket: $!";
    socketpair my $guard, my $session, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create session socket: $!";
    my $pid = fork;
    die "fork live session: $!" unless defined $pid;
    if ( !$pid ) {
        close $driver    or POSIX::_exit(125);
        close $custodian or POSIX::_exit(125);
        close $guard     or POSIX::_exit(125);
        my $read = sysread $session, my $request, 1;
        POSIX::_exit( defined($read) && $read == 0 ? 0 : 125 );
    }
    close $session                 or die "close session peer: $!";
    syswrite( $driver, q{.} ) == 1 or die "make driver readable: $!";
    return ( $driver, $custodian, $guard, $pid );
}

sub reap_fixture ($pid) {
    my $waited = waitpid( $pid, POSIX::WNOHANG() );
    if ( !$waited ) {
        kill 'KILL', $pid;
        waitpid $pid, 0;
    }
    return $waited;
}

sub guard_read_failure ( $phase, $cleanup_error = 0 ) {
    my ( $driver, $custodian, $guard, $pid ) = live_guard_fixture();
    my $identity = Scalar::Util::refaddr($custodian);
    my $read     = Test::Mutation::Pool::Posix->can('_read');
    my $stop     = Test::Mutation::Pool::Posix->can('_stop_session_supervisor');
    my $startup  = Test::Mutation::Pool::Posix->can('_guard_startup_frame');
    my $start    = Test::Mutation::Pool::Posix->can('_guard_start_request');
    my ( $reads, $stops, $error );
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_read = sub ( $handle, $size ) {    ## no critic (Variables::ProtectPrivateVars)
        if ( Scalar::Util::refaddr($handle) == $identity ) {
            $reads++;
            return { kind => 'error', error => Errno::EIO() };
        }
        return $read->( $handle, $size );
    };
    local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub ($child) {    ## no critic (Variables::ProtectPrivateVars)
        $stops++;
        my $stopped = $stop->($child);
        return $cleanup_error ? { kind => 'failed', error => $cleanup_error } : $stopped;
    };
    local *Test::Mutation::Pool::Posix::_guard_startup_frame = sub ( $control, $channel, $child, $clock ) {    ## no critic (Variables::ProtectPrivateVars)
        return $startup->( $control, $channel, $child, $clock ) if $phase eq 'startup';
        my $result = $phase eq 'release' ? 2 : 1;
        return { kind => 'frame', frame => pack 'CCN', $result, 0, 0 };
    };
    local *Test::Mutation::Pool::Posix::_guard_start_request = sub ( $control, $channel, $child, $clock ) {    ## no critic (Variables::ProtectPrivateVars)
        return $start->( $control, $channel, $child, $clock ) if $phase eq 'start';
        return { kind => 'started' };
    };
    local $SIG{ALRM} = sub { die "custodian read cleanup exceeded its bound\n" };
    alarm 1;
    $error = dies {
        Test::Mutation::Pool::Posix->can('_guard_session')->( $custodian, $guard, $pid, Test::Mutation::Clock->new );
    };
    alarm 0;
    my $waited = reap_fixture($pid);
    close $guard     or die "close session guard: $!";
    close $custodian or die "close custodian driver: $!";
    close $driver    or die "close driver peer: $!";
    return ( $error, $reads || 0, $stops || 0, $waited );
}

my $primary = do { local $! = Errno::EIO(); "$!" };
for my $phase (qw(startup start running release)) {
    subtest "$phase driver read failures release session custody" => sub {
        my ( $error, $reads, $stops, $waited ) = guard_read_failure($phase);
        is $error, object { call id => 'process-wait-failed'; call message => match qr/\Q$primary\E/ },
          "$phase preserves the primary read failure";
        is $reads,   1, "$phase consumes the failed read once";
        is $stops,   1, "$phase stops the session once";
        is $waited, -1, "$phase already reaped the exact child";
    };
}

subtest 'a cleanup failure remains secondary to its driver read failure' => sub {
    my $cleanup = do { local $! = Errno::EPERM(); "$!" };
    my ( $error, $reads, $stops, $waited ) = guard_read_failure( 'running', Errno::EPERM() );
    is $error, object {
        call id      => 'process-wait-failed';
        call message => match qr/\Q$primary\E.*\Q$cleanup\E/;
    }, 'the primary error precedes the cleanup context';
    is [ $reads, $stops, $waited ], [ 1, 1, -1 ], 'the failed cleanup report follows one exact stop and reap';
};

subtest 'session cleanup preserves the original exception and reports a second exception' => sub {
    my $guard        = Test::Mutation::Pool::Posix->can('_guard_session');
    my $interruption = Test::Mutation::Interrupted->new( signal => 'TERM' );
    my $read_error   = dies { Test::Mutation::Error::raise( 'process-wait-failed', reason => 'driver read failed' ) };
    no warnings 'redefine';
    for my $failure ( $read_error, $interruption, "driver unavailable\n" ) {
        local *Test::Mutation::Pool::Posix::_guard_session_protocol = sub { die $failure };    ## no critic (Variables::ProtectPrivateVars)
        {
            local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub {               ## no critic (Variables::ProtectPrivateVars)
                return { kind => 'reaped', status => 0 };
            };
            is dies { $guard->( undef, undef, 42, undef ) }, $failure,
              'exact cleanup passes the original failure to the driver';
        }
        local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub { die "reap failed\n" };    ## no critic (Variables::ProtectPrivateVars)
        my $error = dies { $guard->( undef, undef, 42, undef ) };
        if ( Scalar::Util::blessed($failure) && $failure->isa('Test::Mutation::Interrupted') ) {
            ref_is $error, $interruption, 'an interruption keeps its identity after cleanup fails';
        }
        else {
            my $message = "$failure";
            chomp $message;
            is $error, object {
                call id => 'process-wait-failed';
                call message => match qr/\Q$message\E; session cleanup failed: reap failed\z/
            }, 'the driver reports both failures in order without embedded newlines';
        }
    }
};

done_testing;

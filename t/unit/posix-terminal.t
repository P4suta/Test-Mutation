use v5.36;
use Test2::V0;
use Errno       ();
use POSIX       ();
use Socket      ();
use Time::HiRes ();
use lib 't/lib';
use Capability;
use TerminalFrame;
use ManualClock;
use Test::Mutation::Pool::Posix;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the POSIX terminal protocol uses fork and local sockets' );

## no critic (Modules::RequireFilenameMatchesPackage)
{

    package Local::StaticWaitClock;

    sub new ( $class, @ready ) {
        return bless { now => 0, waits => [], ready => \@ready }, $class;
    }

    # A clock that stands at a deadline lets a case take the expiry branch without real time.
    sub at ( $self, $now ) {
        $self->{now} = $now;
        return $self;
    }

    sub now ($self) {
        return $self->{now};
    }

    sub wait_for ( $self, $select, $seconds ) {
        die "unexpected wait after the final readiness observation\n" unless $self->{ready}->@*;
        push $self->{waits}->@*, $seconds;
        return shift $self->{ready}->@*;
    }

    sub waits ($self) {
        return $self->{waits};
    }
}
## use critic

subtest 'a fragmented handshake keeps its deadline and reads only the remaining bytes' => sub {
    socketpair my $channel, my $peer, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "create handshake channel: $!";
    my $clock = Local::StaticWaitClock->new( [], [$channel], [$channel], [$channel] );
    my @parts = ( 'AB', undef, 'C' );
    my @sizes;
    my $receive = sub ( $handle, $size ) {
        die "unexpected handshake read\n" unless @parts;
        push @sizes, $size;
        return shift @parts;
    };
    is Test::Mutation::Pool::Posix->can('_message_before')->( $channel, $clock, 1, 3, $receive ), 'ABC',
      'the message includes both fragments after an empty readiness observation and a retry';
    is \@sizes, [ 3, 1, 1 ], 'both reads after the first fragment request one remaining byte';
    is $clock->waits, [ 1, 1, 1, 1 ], 'only readiness permits a read and every wait shares the deadline';
};

sub fragmented_terminal () {
    socketpair my $driver, my $supervisor, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create terminal socket: $!";
    my $pid = fork;
    die "fork terminal writer: $!" unless defined $pid;
    if ( !$pid ) {
        close $driver or POSIX::_exit(125);
        my $frame = pack 'CCN', 1, 1, 9;
        for my $byte ( split //, $frame ) {
            syswrite( $supervisor, $byte ) == 1 or POSIX::_exit(125);
            Time::HiRes::sleep(0.005);
        }
        close $supervisor or POSIX::_exit(125);
        POSIX::_exit(0);
    }
    close $supervisor or die "close terminal writer: $!";
    return Test::Mutation::Pool::Posix::finish( { pid => $pid, channel => $driver } );
}

subtest 'a fragmented startup frame processes every ready endpoint before the next wait' => sub {
    socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "driver socket: $!";
    socketpair my $guard,  my $session,   Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "session socket: $!";
    my $clock =
      Local::StaticWaitClock->new( [], [ $custodian, $guard ], [ $guard, $custodian ], [ $guard, $custodian ] );
    my @parts = ( 'AB', undef, 'CDEF' );
    my @reads;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_custodian_receive = sub ( $handle, $size ) {    ## no critic (Variables::ProtectPrivateVars)
        push @reads, [ driver => $size ];
        return;
    };
    local *Test::Mutation::Pool::Posix::_read = sub ( $handle, $size ) {                 ## no critic (Variables::ProtectPrivateVars)
        die 'unexpected session read' unless @parts;
        push @reads, [ session => $size ];
        my $part = shift @parts;
        return defined $part ? { kind => 'data', message => $part } : { kind => 'retry' };
    };
    is Test::Mutation::Pool::Posix->can('_guard_startup_frame')->( $custodian, $guard, 42, $clock ),
      { kind => 'frame', frame => 'ABCDEF' }, 'a retry and a temporary empty wait retain the partial frame';
    is \@reads,
      [ [ driver => 1 ], [ session => 6 ], [ session => 4 ], [ driver => 1 ], [ session => 4 ], [ driver => 1 ] ],
      'each readiness batch observes both channels and requests only the missing bytes';
};

subtest 'terminal release waits for both the driver and the exact session' => sub {
    socketpair my $driver, my $peer, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "release socket: $!";
    my $release = Test::Mutation::Pool::Posix->can('_guard_terminal_release');
    my $ended   = [ 42, 0 ];
    my $failed  = [ 42, 23 << 8 ];
    my $live    = [  0, 0 ];
    my $lost    = [ -1, Errno::ECHILD() ];
    for my $case (
        [ [$lost],           [],                       undef,    127 ],
        [ [ $live, $ended ], ['R'],                    undef,    0 ],
        [ [ $live, $ended ], [ [], 'R' ],              undef,    0 ],
        [ [$failed],         [ undef, 'T', 'K', 'R' ], undef,    127 ],
        [ [$ended],          ['X'],                    undef,    127 ],
        [ [$failed],         ['A'],                    undef,    0 ],
        [ [$failed],         [q{}],                    undef,    0 ],
        [ [$live],           ['A'],                    'reaped', 0 ],
        [ [$live],           [q{}],                    'failed', 127 ],
      )
    {
        my ( $waits, $requests, $cleanup, $status ) = @$case;
        my @stops;
        no warnings 'redefine';
        local *IO::Select::can_read = sub ( $select, $seconds ) {
            die 'unexpected driver readiness poll' if $seconds != 0.01 || !@$requests;
            if ( ref $requests->[0] eq 'ARRAY' ) {
                shift @$requests;
                return;
            }
            return $driver;
        };
        ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_wait = sub ( $pid, $flags ) {
            die 'unexpected session poll' unless @$waits && $pid == 42 && $flags == POSIX::WNOHANG();
            return ( shift @$waits )->@*;
        };
        local *Test::Mutation::Pool::Posix::_custodian_receive = sub ( $handle, $size ) {
            die 'unexpected release read' unless @$requests && $handle == $driver && $size == 1;
            return shift @$requests;
        };
        local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub ($pid) {
            die 'unexpected session stop' unless defined $cleanup;
            push @stops, $pid;
            return { kind => $cleanup };
        };
        ## use critic
        is $release->( $driver, 42 ), $status, 'the terminal status follows the release and exact wait results';
        is [ $waits, $requests, \@stops ], [ [], [], defined($cleanup) ? [42] : [] ],
          'each required observation is consumed once';
    }
};

my $fragmented;
my $fragmented_error = do {
    local $SIG{ALRM} = sub { die "terminal frame did not complete\n" };
    alarm 1;
    my $error = dies { $fragmented = fragmented_terminal() };
    alarm 0;
    $error;
};
is $fragmented_error, undef, 'the fragmented terminal frame completes within its bound';
is $fragmented, { status => 9, requested => 1 }, 'finish reconstructs one fragmented terminal frame';

subtest 'the custodian relays exactly one fragmented terminal frame' => sub {
    socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create fragmented driver socket: $!";
    socketpair my $guard, my $session, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create fragmented session socket: $!";
    syswrite( $session, q{.} ) == 1 or die "make fragmented session readable: $!";
    my $first = pack 'CCN', 1, 1, 9;
    my $wire  = substr( $first, 1 ) . pack( 'CCN', 2, 0, 17 );
    my ( $first_read, @sizes, @relayed, @released );
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_read = sub ( $handle, $size ) {    ## no critic (Variables::ProtectPrivateVars)
        push @sizes, $size;
        return { kind => 'data', message => substr( $first, 0, 1 ) } unless $first_read++;
        return { kind => 'eof' }                                     unless length $wire;
        return { kind => 'data', message => substr( $wire, 0, $size, q{} ) };
    };
    local *Test::Mutation::Pool::Posix::_send = sub ( $handle, $message ) {    ## no critic (Variables::ProtectPrivateVars)
        push @relayed, $message;
        return 1;
    };
    local *Test::Mutation::Pool::Posix::_guard_terminal_release = sub ( $handle, $pid ) {    ## no critic (Variables::ProtectPrivateVars)
        push @released, $pid;
        return 23;
    };

    is Test::Mutation::Pool::Posix->can('_guard_running')->( $custodian, $guard, 42 ), 23,
      'the completed frame enters terminal release';
    is \@sizes,    [ 6, 5 ], 'each session read is bounded by the missing frame bytes';
    is \@relayed,  [$first], 'the next frame remains outside the relayed terminal result';
    is \@released, [42],     'one complete frame starts one terminal release';

    close $session   or die "close fragmented session: $!";
    close $guard     or die "close fragmented guard: $!";
    close $custodian or die "close fragmented custodian: $!";
    close $driver    or die "close fragmented driver: $!";
};

subtest 'a failed terminal relay fails the custodian' => sub {
    socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create failed-relay driver socket: $!";
    socketpair my $guard, my $session, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create failed-relay session socket: $!";
    syswrite( $session, q{.} ) == 1 or die "make failed-relay session readable: $!";
    my ( $relays, $releases );
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_read = sub {    ## no critic (Variables::ProtectPrivateVars)
        return { kind => 'data', message => pack 'CCN', 1, 0, 0 };
    };
    local *Test::Mutation::Pool::Posix::_send = sub {    ## no critic (Variables::ProtectPrivateVars)
        $relays++;
        return 0;
    };
    local *Test::Mutation::Pool::Posix::_guard_terminal_release = sub {    ## no critic (Variables::ProtectPrivateVars)
        $releases++;
        return 0;
    };

    is Test::Mutation::Pool::Posix->can('_guard_running')->( $custodian, $guard, 42 ), 127,
      'a broken driver channel cannot become a clean custodian exit';
    is [ $relays || 0, $releases || 0 ], [ 1, 0 ], 'terminal release follows only a successful relay';

    close $session   or die "close failed-relay session: $!";
    close $guard     or die "close failed-relay guard: $!";
    close $custodian or die "close failed-relay custodian: $!";
    close $driver    or die "close failed-relay driver: $!";
};

sub stop_terminal_session ( $custodian, $guard, $announced, $supervisor, $message ) {
    close $custodian or POSIX::_exit(125);
    close $guard     or POSIX::_exit(125);
    close $announced or POSIX::_exit(125);
    if ( length($message) == 6 ) {
        syswrite( $supervisor, $message ) == length($message) or POSIX::_exit(125);
    }
    kill 'STOP', $$;
    POSIX::_exit(0);
    return;
}

sub guard_stalled_session ( $custodian, $announced, $message ) {
    socketpair my $guard, my $supervisor, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or POSIX::_exit(125);
    my $session = fork;
    POSIX::_exit(125)                                                              unless defined $session;
    stop_terminal_session( $custodian, $guard, $announced, $supervisor, $message ) unless $session;
    close $supervisor                                   or POSIX::_exit(125);
    waitpid( $session, POSIX::WUNTRACED() ) == $session or POSIX::_exit(125);
    syswrite( $announced, pack 'N', $session ) == 4     or POSIX::_exit(125);
    close $announced                                    or POSIX::_exit(125);
    return Test::Mutation::Pool::Posix->can('_guard_running')->( $custodian, $guard, $session )
      if length($message) == 6;
    syswrite( $custodian, $message ) == length($message) or POSIX::_exit(125);
    return Test::Mutation::Pool::Posix->can('_guard_terminal_release')->( $custodian, $session );
}

sub stalled_terminal ($message) {
    socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create stalled terminal socket: $!";
    pipe my $ready, my $announced or die "create stalled terminal gate: $!";
    my $pid = fork;
    die "fork stalled custodian: $!" unless defined $pid;
    if ( !$pid ) {
        close $driver or POSIX::_exit(125);
        close $ready  or POSIX::_exit(125);
        POSIX::_exit( guard_stalled_session( $custodian, $announced, $message ) );
    }
    close $custodian                            or die "close stalled custodian: $!";
    close $announced                            or die "close stalled terminal announcement: $!";
    sysread( $ready, my $announcement, 4 ) == 4 or die "read stalled terminal announcement: $!";
    close $ready                                or die "close stalled terminal gate: $!";
    return ( { pid => $pid, channel => $driver, guarded => 1 }, unpack 'N', $announcement );
}

# The stopped session belongs to the custodian, so the fixture ends the session before its custodian.
sub end_stalled_terminal ( $process, $session ) {
    kill 'KILL', $session, $process->{pid};
    waitpid $process->{pid}, 0;
    return;
}

sub terminal_clock () {
    return ManualClock->new(
        steps => [ sub { return 1 }, sub ( $clock, $seconds, @ ) { return $clock->move($seconds) }, ],
        limit => 2,
    );
}

for my $case (
    [
        'a partial frame shares the terminal deadline with exact reaping',
        substr( pack( 'CCN', 1, 0, 0 ), 0, 1 ),
        [ 1, 1 ],
        'frame and reap observation consume one shared deadline'
    ],
    [
        'a complete frame starts a bounded custody handoff',
        pack( 'CCN', 1, 0, 0 ),
        [1],
        'the complete frame ends semantic deadline observation'
    ],
  )
{
    my ( $name, $message, $waits, $wait_reason ) = @$case;
    subtest $name => sub {
        my ( $process, $session ) = stalled_terminal($message);
        my $clock = terminal_clock();
        my $error = do {
            local $SIG{ALRM} = sub {
                end_stalled_terminal( $process, $session );
                die "terminal deadline escaped its bound\n";
            };
            alarm 2;
            my $caught = dies { Test::Mutation::Pool::Posix::finish( $process, $clock ) };
            alarm 0;
            $caught;
        };
        my $waited = waitpid( $process->{pid}, POSIX::WNOHANG() );
        end_stalled_terminal( $process, $session ) if !$waited;
        close $process->{channel} or die "close stalled terminal driver: $!";
        my $timeout = do { local $! = Errno::ETIMEDOUT(); "$!" };

        is $error, object { call id => 'process-wait-failed'; call message => match qr/\Q$timeout\E/ },
          'the bounded deadline reports its operating-system reason';
        is $waited,       -1,     'the deadline reaped the exact stalled supervisor before returning';
        is $clock->asked, $waits, $wait_reason;
    };
}

subtest 'terminal reads remain bounded by the frame remainder' => sub {
    my $frame = pack 'CCN', 1, 1, 9;
    my @parts = ( substr( $frame, 0, 1 ), substr( $frame, 1 ) );
    my @sizes;

    no warnings 'redefine';                                                  ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Pool::Posix::_read = sub ( $channel, $size ) {    ## no critic (Variables::ProtectPrivateVars)
        push @sizes, $size;
        return { kind => 'data', message => shift @parts };
    };

    is Test::Mutation::Pool::Posix->can('_terminal_frame')->(undef), $frame, 'the fragmented frame is reconstructed';
    is \@sizes, [ 6, 5 ], 'each read requests only the missing frame bytes';
};

subtest 'a retryable terminal read preserves the pending frame' => sub {
    my $frame = pack 'CCN', 1, 0, 17;
    my @reads = ( { kind => 'retry' }, { kind => 'data', message => $frame } );
    socketpair my $channel, my $peer, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "create terminal socket: $!";
    my $clock = Local::StaticWaitClock->new( [], [$channel], [$channel] );

    no warnings 'redefine';                              ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Pool::Posix::_read = sub {    ## no critic (Variables::ProtectPrivateVars)
        die "unexpected terminal read\n" unless @reads;
        return shift @reads;
    };

    is Test::Mutation::Pool::Posix->can('_terminal_frame')->( $channel, $clock, 1 ), $frame,
      'the complete frame follows the retryable read';
    is $clock->waits, [ 1, 1, 1 ], 'the empty wait and the retry both return to readiness observation';
    is \@reads,       [],          'the retry and data transitions were each consumed once';
};

subtest 'reaping polls again after empty readiness or a retryable read and waits exactly once after EOF' => sub {
    socketpair my $channel, my $peer, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "create reap socket: $!";
    my $clock = Local::StaticWaitClock->new( [], [$channel], [$channel] );
    my @reads = ( { kind => 'retry' }, { kind => 'eof' } );
    my @polls;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_wait = sub ( $pid, $flags ) {    ## no critic (Variables::ProtectPrivateVars)
        push @polls, [ $pid, $flags ];
        die "unexpected wait after EOF\n" if @polls > 4;
        return ( $flags ? 0 : $pid, 0 );
    };
    local *Test::Mutation::Pool::Posix::_read = sub (@) {                 ## no critic (Variables::ProtectPrivateVars)
        die "unexpected read after EOF\n" unless @reads;
        return shift @reads;
    };
    is Test::Mutation::Pool::Posix->can('_reap_supervisor')->( 42, $channel, $clock, 1 ), 1, 'the exact reap completes';
    is \@polls,       [ ( [ 42, POSIX::WNOHANG() ] ) x 3, [ 42, 0 ] ], 'only EOF permits a blocking wait';
    is $clock->waits, [ 1, 1, 1 ],                                     'each pending poll observes the channel again';
};

subtest 'a clean exact reap returns one completed transition' => sub {
    my $pid = fork;
    die "fork clean supervisor: $!" unless defined $pid;
    POSIX::_exit(0) if !$pid;

    is Test::Mutation::Pool::Posix->can('_reap_supervisor')->($pid), 1,
      'the exact clean supervisor completes one reap transition';
};

subtest 'a terminal frame requires a clean supervisor exit' => sub {
    socketpair my $driver, my $supervisor, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create failed supervisor socket: $!";
    my $pid = fork;
    die "fork failed supervisor: $!" unless defined $pid;
    if ( !$pid ) {
        close $driver or POSIX::_exit(125);
        my $frame = pack 'CCN', 1, 0, 0;
        syswrite( $supervisor, $frame ) == length($frame) or POSIX::_exit(125);
        close $supervisor                                 or POSIX::_exit(125);
        POSIX::_exit(127);
    }
    close $supervisor or die "close failed supervisor writer: $!";

    my $error = dies { Test::Mutation::Pool::Posix::finish( { pid => $pid, channel => $driver } ) };
    is $error, object { call id => 'process-wait-failed' }, 'a nonzero supervisor exit invalidates its terminal frame';
    is waitpid( $pid, POSIX::WNOHANG() ), -1,               'the failed supervisor was already reaped';
};

subtest 'EOF is typed after the exact supervisor is reaped' => sub {
    socketpair my $driver, my $supervisor, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create EOF socket: $!";
    my $pid = fork;
    die "fork EOF writer: $!" unless defined $pid;
    if ( !$pid ) {
        close $driver     or POSIX::_exit(125);
        close $supervisor or POSIX::_exit(125);
        POSIX::_exit(0);
    }
    close $supervisor or die "close EOF writer: $!";
    my $error = dies { Test::Mutation::Pool::Posix::finish( { pid => $pid, channel => $driver } ) };
    is $error, object { call id => 'process-wait-failed' }, 'EOF has the terminal protocol error type';
    is waitpid( $pid, POSIX::WNOHANG() ), -1,               'finish already reaped the exact supervisor after EOF';
    is 0 + $!,                            Errno::ECHILD(),  'the completed reap left no child in driver custody';
};

subtest 'read-error reaping advances through the injected wait seam' => sub {
    no warnings 'redefine';
    local *Time::HiRes::sleep = sub ($seconds) { die "read-error reap used real time\n" };
    for my $case ( [ 1, 0.005 ], [ 0.001, 0.001 ] ) {
        my ( $until, $pause ) = @$case;
        my $clock = Local::StaticWaitClock->new( [] );
        my @waits = ( [ 0, 0 ], [ 42, 0 ] );
        local *Test::Mutation::Pool::Posix::_wait = sub ( $pid, $flags ) {    ## no critic (Variables::ProtectPrivateVars)
            return ( shift @waits )->@*;
        };
        is Test::Mutation::Pool::Posix->can('_reap_supervisor_after_read_error')->( 42, undef, $clock, $until ), 1,
          'the exact child completes after the wait seam';
        is $clock->waits, [$pause], 'the pause is bounded by both the retry interval and the remaining deadline';
        is \@waits,       [],       'the finite wait consumes both child observations';
    }
};

subtest 'read-error reaping aborts the supervisor at its deadline' => sub {
    socketpair my $channel, my $peer, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "create expiry socket: $!";
    $peer->blocking(0);
    no warnings 'redefine';
    local *Time::HiRes::sleep = sub ($seconds) { die "read-error expiry used real time\n" };
    my $clock = Local::StaticWaitClock->new->at(5);
    my @waits = ( [ 0, 0 ], [ 42, 0 ] );
    local *Test::Mutation::Pool::Posix::_wait = sub ( $pid, $flags ) {    ## no critic (Variables::ProtectPrivateVars)
        return ( shift @waits )->@*;
    };
    my $error =
      dies { Test::Mutation::Pool::Posix->can('_reap_supervisor_after_read_error')->( 42, $channel, $clock, 5 ) };
    my $timeout = do { local $! = Errno::ETIMEDOUT(); "$!" };
    my $read    = sysread $peer, my $request, 2;

    is $error, object { call id => 'process-wait-failed'; call message => match qr/\Q$timeout\E/ },
      'the reached deadline reports its operating-system reason';
    is [ $read, $request ], [ 1, 'A' ], 'the driver asks the supervisor to abort once';
    is $clock->waits,       [],         'a reached deadline allows no further pause';
    is \@waits,             [],         'the abort reaps the exact supervisor';
    close $peer    or die "close expiry peer: $!";
    close $channel or die "close expiry channel: $!";
};

subtest 'a reap failure takes priority over a terminal read failure' => sub {
    socketpair my $driver, my $supervisor, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create cleanup-error socket: $!";
    syswrite( $supervisor, q{.} ) == 1 or die "make cleanup-error socket readable: $!";
    my $reads = 0;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_read = sub ( $channel, $size ) {    ## no critic (Variables::ProtectPrivateVars)
        $reads++;
        return { kind => 'error', error => Errno::EBADF() };
    };
    local *Test::Mutation::Pool::Posix::_wait = sub ( $pid, $flags ) {       ## no critic (Variables::ProtectPrivateVars)
        return ( -1, Errno::ECHILD() );
    };
    my $error   = dies { Test::Mutation::Pool::Posix::finish( { pid => 42, channel => $driver } ) };
    my $primary = do { local $! = Errno::EBADF();  "$!" };
    my $cleanup = do { local $! = Errno::ECHILD(); "$!" };

    is $error, object { call id => 'process-wait-failed'; call message => match qr/\Q$cleanup\E/ },
      'lost reap custody is the cleanup result';
    unlike $error->message, qr/\Q$primary\E/,
      'the cleanup contract does not replace custody loss with the primary read error';
    is $reads, 1, 'the primary read failure is consumed once';
    close $supervisor or die "close cleanup-error peer: $!";
    close $driver     or die "close cleanup-error driver: $!";
};

subtest 'a terminal read error retains its operating-system reason and reaps' => sub {
    socketpair my $driver, my $supervisor, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create read-error socket: $!";
    my $pid = fork;
    die "fork read-error child: $!" unless defined $pid;
    if ( !$pid ) {
        close $driver     or POSIX::_exit(125);
        close $supervisor or POSIX::_exit(125);
        Time::HiRes::sleep(0.05);
        POSIX::_exit(0);
    }
    syswrite( $supervisor, q{.} ) == 1 or die "make read-error socket readable: $!";
    my $reads = 0;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_read = sub ( $channel, $size ) {    ## no critic (Variables::ProtectPrivateVars)
        $reads++;
        return { kind => 'error', error => Errno::EBADF() };
    };
    my $error  = dies { Test::Mutation::Pool::Posix::finish( { pid => $pid, channel => $driver } ) };
    my $reason = do { local $! = Errno::EBADF(); "$!" };
    is $error, object { call id => 'process-wait-failed'; call message => match qr/\Q$reason\E/ },
      'the typed error retains the failed read reason';
    is $reads,                             1,              'the broken terminal channel is consumed once';
    is waitpid( $pid, POSIX::WNOHANG() ), -1,              'finish reaped the exact supervisor after the read error';
    is 0 + $!,                            Errno::ECHILD(), 'the failed read left no child in driver custody';
    close $supervisor or die "close read-error peer: $!";
    close $driver     or die "close read-error driver: $!";
};

subtest 'a terminal read error releases a guarded custodian and keeps its reason' => sub {
    my $driver = $$;
    my $read   = Test::Mutation::Pool::Posix->can('_read');
    my $send   = Test::Mutation::Pool::Posix->can('_send');
    my ( $process, @handoff, $broken );
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_read = sub ( $channel, $size ) {    ## no critic (Variables::ProtectPrivateVars)
        return $read->( $channel, $size ) if !$broken || $$ != $driver || !$process || $channel != $process->{channel};
        return { kind => 'error', error => Errno::EIO() };
    };
    local *Test::Mutation::Pool::Posix::_send = sub ( $channel, $message ) {    ## no critic (Variables::ProtectPrivateVars)
        push @handoff, $message if $$ == $driver && defined $process && $channel == $process->{channel};
        return $send->( $channel, $message );
    };

    $process = Test::Mutation::Pool::Posix::start( sub { POSIX::_exit(0) }, [] );
    is Test::Mutation::Pool::Posix::finish( TerminalFrame::arrived($process) ), { status => 0, requested => 0 },
      'a readable frame completes';
    is \@handoff, ['R'], 'the driver releases the custodian after a readable frame';

    ( $broken, $process, @handoff ) = (1);
    $process = Test::Mutation::Pool::Posix::start( sub { POSIX::_exit(0) }, [] );
    my $error  = dies { Test::Mutation::Pool::Posix::finish( TerminalFrame::arrived($process) ) };
    my $reason = do { local $! = Errno::EIO(); "$!" };

    is $error, object { call id => 'process-wait-failed'; call message => match qr/\Q$reason\E/ },
      'the custodian leaves on an abort before the terminal deadline';
    is \@handoff,                                    ['A'], 'the driver aborts the custodian after an unreadable frame';
    is waitpid( $process->{pid}, POSIX::WNOHANG() ), -1,    'finish reaped the released custodian';
};

done_testing;

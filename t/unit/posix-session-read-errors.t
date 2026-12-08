use v5.36;
use Test2::V0;
use Errno        ();
use IO::Select   ();
use POSIX        ();
use Scalar::Util ();
use Socket       ();
use lib 't/lib';
use Capability;
use Test::Mutation::Clock;
use Test::Mutation::Pool::Posix;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the POSIX custodian owns an exact session child' );

sub live_session_fixture () {
    socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create driver socket: $!";
    socketpair my $guard, my $session, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create session socket: $!";
    my $pid = fork;
    die "fork live session: $!" unless defined $pid;
    if ( !$pid ) {
        close $driver                   or POSIX::_exit(125);
        close $custodian                or POSIX::_exit(125);
        close $guard                    or POSIX::_exit(125);
        syswrite( $session, q{.} ) == 1 or POSIX::_exit(125);
        my $read = sysread $session, my $request, 1;
        POSIX::_exit( defined($read) && $read == 0 ? 0 : 125 );
    }
    close $session or die "close session peer: $!";
    return ( $driver, $custodian, $guard, $pid );
}

sub ended_session_fixture ( $message, $status = 23 ) {
    socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create ended driver socket: $!";
    socketpair my $guard, my $session, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create ended session socket: $!";
    my $pid = fork;
    die "fork ended session: $!" unless defined $pid;
    if ( !$pid ) {
        close $driver    or POSIX::_exit(125);
        close $custodian or POSIX::_exit(125);
        close $guard     or POSIX::_exit(125);
        shutdown $session, Socket::SHUT_RD() or POSIX::_exit(125);
        syswrite( $session, $message ) == length($message) or POSIX::_exit(125) if length($message);
        close $session                                     or POSIX::_exit(125);
        POSIX::_exit($status);
    }
    close $session or die "close ended session peer: $!";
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

for my $case ( [ startup => 0 ], [ running => 2 ] ) {
    my ( $phase, $result ) = @$case;
    subtest "$phase session read errors stop the exact child" => sub {
        my ( $driver, $custodian, $guard, $pid ) = live_session_fixture();
        my $identity = Scalar::Util::refaddr($guard);
        my $read     = Test::Mutation::Pool::Posix->can('_read');
        my $stop     = Test::Mutation::Pool::Posix->can('_stop_session_supervisor');
        my $reap     = Test::Mutation::Pool::Posix->can('_reap_session_supervisor');
        my ( $stops, $direct_reaps, $inside_stop, $outcome );
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_read = sub ( $handle, $size ) {    ## no critic (Variables::ProtectPrivateVars)
            return { kind => 'error', error => Errno::EIO() }
              if Scalar::Util::refaddr($handle) == $identity;
            return $read->( $handle, $size );
        };
        local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub ($child) {    ## no critic (Variables::ProtectPrivateVars)
            $stops++;
            $inside_stop = 1;
            my $stopped = $stop->($child);
            $inside_stop = 0;
            return $stopped;
        };
        local *Test::Mutation::Pool::Posix::_reap_session_supervisor = sub ($child) {    ## no critic (Variables::ProtectPrivateVars)
            $direct_reaps++ unless $inside_stop;
            return $reap->($child);
        };
        local *Test::Mutation::Pool::Posix::_guard_release = sub ( $handle, $status ) {    ## no critic (Variables::ProtectPrivateVars)
            return $status;
        };
        local $SIG{ALRM} = sub { die "session read cleanup exceeded its bound\n" };
        alarm 1;
        my $error = dies {
            $outcome =
              $phase eq 'startup'
              ? Test::Mutation::Pool::Posix->can('_guard_startup_frame')
              ->( $custodian, $guard, $pid, Test::Mutation::Clock->new )
              : Test::Mutation::Pool::Posix->can('_guard_running')->( $custodian, $guard, $pid );
        };
        alarm 0;
        my $reaped = reap_fixture($pid);
        my ( $count, $frame ) = ( 0, q{} );
        $count = sysread $driver, $frame, 6 if IO::Select->new($driver)->can_read(0.1);

        is $error,                              undef,    "$phase cleanup returns within its bound";
        is [ $stops || 0, $direct_reaps || 0 ], [ 1, 0 ], "$phase distinguishes a read error from EOF";
        is $reaped,                             -1,       "$phase cleanup reaps the exact child";
        is [ $count, [ unpack 'CCN', $frame ] ], [ 6, [ $result, 0, Errno::EIO() ] ],
          "$phase preserves the read error in its reply";
        close $guard     or die "close session guard: $!";
        close $custodian or die "close custodian driver: $!";
        close $driver    or die "close driver peer: $!";
    };
}

for my $case ( [ empty => q{} ], [ partial => q{..} ] ) {
    my ( $name, $message ) = @$case;
    subtest "$name terminal EOF becomes a complete typed failure" => sub {
        my ( $driver, $custodian, $guard, $pid ) = ended_session_fixture($message);
        my ( $releases, $release_status, $outcome );
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_guard_release = sub ( $handle, $status ) {    ## no critic (Variables::ProtectPrivateVars)
            $releases++;
            $release_status = $status;
            return $status;
        };

        $outcome = Test::Mutation::Pool::Posix->can('_guard_running')->( $custodian, $guard, $pid );
        my $reaped = reap_fixture($pid);
        my $count  = sysread $driver, my $frame, 6;

        is $outcome,                            0,        'the custodian completed the semantic failure protocol';
        is [ $releases || 0, $release_status ], [ 1, 0 ], 'the typed failure precedes one clean release';
        is $reaped,                             -1,       'the custodian reaped the exact failed session';
        is [ $count, [ unpack 'CCN', $frame ] ], [ 6, [ 2, 0, Errno::EIO() ] ],
          'the driver received one complete terminal failure frame';
        close $guard     or die "close ended session guard: $!";
        close $custodian or die "close ended custodian driver: $!";
        close $driver    or die "close ended driver peer: $!";
    };
}

for my $request (qw(T K)) {
    subtest "a late $request preserves the queued terminal result" => sub {
        my $frame = pack 'CCN', 1, 0, 23 << 8;
        my ( $driver, $custodian, $guard, $pid ) = ended_session_fixture( $frame, 0 );
        my $ready = IO::Select->new($guard);
        $ready->can_read(5)                      or die 'the session did not publish its result';
        syswrite( $driver, $request . 'R' ) == 2 or die "queue driver requests: $!";

        my @order    = ( $custodian, $guard );
        my $can_read = IO::Select->can('can_read');
        no warnings 'redefine';
        local *IO::Select::can_read = sub ( $selector, @timeout ) {
            return shift @order if @order;
            return $can_read->( $selector, @timeout );
        };
        local $SIG{ALRM} = sub { die "terminal handoff exceeded its bound\n" };
        alarm 2;
        my $outcome = Test::Mutation::Pool::Posix->can('_guard_running')->( $custodian, $guard, $pid );
        alarm 0;
        my $received;
        sysread $driver, $received, 6 if $can_read->( IO::Select->new($driver), 0 );
        is $received,                         $frame, 'the driver receives the complete original result';
        is $outcome,                           0,     'the custodian completes the handoff';
        is waitpid( $pid, POSIX::WNOHANG() ), -1,     'the session was reaped';
    };
}

subtest 'stop transfer outcomes preserve the session or publish the I/O error' => sub {
    for my $case (
        [ undef, 0,                   [],    undef ],
        [ 'T',   0,                   ['T'], undef ],
        [ 'K',   Errno::EPIPE(),      ['K'], undef ],
        [ 'T',   Errno::ECONNRESET(), ['T'], undef ],
        [ 'K',   Errno::EIO(),        ['K'], 127 ],
      )
    {
        my ( $request, $error, $forwarded, $status ) = @$case;
        my ( @sent, @failures );
        no warnings 'redefine';
        ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_custodian_receive = sub { return $request };
        local *Test::Mutation::Pool::Posix::_send              = sub ( $session, $message ) {
            push @sent, $message;
            return !$error;
        };
        local *Test::Mutation::Pool::Posix::_stop_after_session_io_error = sub ( $driver, $pid, $kind, $errno ) {
            push @failures, [ $pid, $kind, $errno ];
            return 127;
        };
        local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub { die 'unexpected abort' };
        ## use critic
        local $! = $error;
        is Test::Mutation::Pool::Posix->can('_guard_driver_request')->( undef, undef, 42 ), $status,
          'only the failed transfer finishes the custodian';
        is \@sent,     $forwarded, 'the custodian forwards each available request once';
        is \@failures, defined($status) ? [ [ 42, 2, $error ] ] : [], 'the failed transfer retains its exact error';
    }
};

subtest 'the running custodian rejects unknown driver requests' => sub {
    for my $case (
        [ { kind => 'reaped', status => 23 },              0,   'an exact reap' ],
        [ { kind => 'failed', error  => Errno::ECHILD() }, 127, 'lost reap custody' ],
      )
    {
        my ( $stopped, $expected, $name ) = @$case;
        socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
          or die "create invalid-request driver socket: $!";
        socketpair my $guard, my $session, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
          or die "create invalid-request session socket: $!";
        syswrite( $driver, 'X' ) == 1 or die "send invalid driver request: $!";
        my ( @sent, @waits, @order, $stops );
        my $can_read = IO::Select->can('can_read');
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_send = sub ( $handle, $message ) {    ## no critic (Variables::ProtectPrivateVars)
            push @sent,  $message;
            push @order, 'send';
            return 0;
        };
        local *IO::Select::can_read = sub ( $selector, @timeout ) {
            return $can_read->($selector) unless @timeout;
            push @waits, [ [ $selector->handles ], @timeout ];
            push @order, 'wait';
            return;
        };
        local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub {       ## no critic (Variables::ProtectPrivateVars)
            $stops++;
            push @order, 'stop';
            return $stopped;
        };

        local $SIG{ALRM} = sub { die "unknown driver request exceeded its cleanup bound\n" };
        alarm 1;
        is Test::Mutation::Pool::Posix->can('_guard_running')->( $custodian, $guard, 42 ), $expected,
          "$name determines the custodian result";
        alarm 0;
        is \@sent,  ['K'],                'an unknown request reaches the session only as a stop';
        is \@waits, [ [ [$guard], 2 ] ],  'the custodian waits a bounded time for the session to stop';
        is \@order, [qw(send wait stop)], 'the session stops its command before the custodian stops it';
        is $stops,  1,                    'an unknown request stops the exact session once';

        close $session   or die "close invalid-request session: $!";
        close $guard     or die "close invalid-request guard: $!";
        close $custodian or die "close invalid-request custodian: $!";
        close $driver    or die "close invalid-request driver: $!";
    }
};

subtest 'session failure publication requires exact reap custody' => sub {
    my $replies = 0;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_reply = sub {    ## no critic (Variables::ProtectPrivateVars)
        $replies++;
        return 1;
    };

    is Test::Mutation::Pool::Posix->can('_guard_report_session_failure')->( undef, { kind => 'failed' } ), 127,
      'lost reap custody fails the custodian';
    is $replies, 0, 'lost custody cannot publish a terminal result';
};

subtest 'startup EOF reports a complete failure and requires a clean exact reap' => sub {
    for my $case ( [ 0, 0, 0 ], [ 23, 0, 127 ], [ 0, 1, 127 ] ) {
        my ( $exit, $already_reaped, $status ) = @$case;
        my ( $driver, $custodian, $guard, $pid ) = ended_session_fixture( q{}, $exit );
        waitpid( $pid, 0 ) == $pid or die "reap ended session: $!" if $already_reaped;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_guard_release = sub ( $handle, $value ) { return $value };    ## no critic (Variables::ProtectPrivateVars)
        my $outcome = Test::Mutation::Pool::Posix->can('_guard_startup_frame')
          ->( $custodian, $guard, $pid, Test::Mutation::Clock->new );
        is $outcome, { kind => 'done', status => $status }, 'EOF distinguishes clean, failed, and lost sessions';
        is waitpid( $pid, POSIX::WNOHANG() ), -1, 'the session was collected exactly once';
        my $frame = q{};
        sysread $driver, $frame, 6 if IO::Select->new($driver)->can_read(0);
        is $frame, pack( 'CCN', 0, 0, Errno::EIO() ), 'the driver receives the complete startup failure';
    }
};

subtest 'the release protocol recognizes its two requests and closed channels' => sub {
    for my $case (
        [ [undef],          23 ],
        [ [q{}],            23 ],
        [ ['R'],            23 ],
        [ ['A'],            23 ],
        [ [qw(T K S R)],    23 ],
        [ [ qw(K S), q{} ], 23 ],
        [ [qw(T 0)],        127 ],
        [ ['0'],            127 ],
      )
    {
        my ( $requests, $status ) = @$case;
        my @queued = @$requests;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_custodian_receive = sub {    ## no critic (Variables::ProtectPrivateVars)
            die "the release read past its queued requests\n" unless @queued;
            return shift @queued;
        };
        is Test::Mutation::Pool::Posix->can('_guard_release')->( undef, 23 ), $status,
          'queued requests wait for a release, an abort, or an unavailable channel';
        is \@queued, [], 'the release consumes the queued requests';
    }
};

subtest 'session I/O failure reports the original errno and exact cleanup outcome' => sub {
    for my $case ( [ 'reaped', 0 ], [ 'failed', 127 ] ) {
        socketpair my $driver, my $custodian, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "driver socket: $!";
        syswrite( $driver, 'R' ) == 1 or die "release failed session: $!";
        my @stops;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub ($child) {    ## no critic (Variables::ProtectPrivateVars)
            push @stops, $child;
            return { kind => $case->[0] };
        };
        is Test::Mutation::Pool::Posix->can('_stop_after_session_io_error')->( $custodian, 42, 2, Errno::EPERM() ),
          $case->[1], 'the release status reflects exact cleanup';
        is \@stops, [42], 'cleanup stops the acquired session once';
        my $frame = q{};
        sysread $driver, $frame, 6 if IO::Select->new($driver)->can_read(0);
        is $frame, pack( 'CCN', 2, 0, Errno::EPERM() ), 'the terminal frame preserves its kind and errno';
    }
};

subtest 'session failure publication must reach the driver' => sub {
    my $releases = 0;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_reply         = sub { return 0 };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_guard_release = sub {                ## no critic (Variables::ProtectPrivateVars)
        $releases++;
        return 0;
    };

    is Test::Mutation::Pool::Posix->can('_guard_report_session_failure')->( undef, { kind => 'reaped' } ), 127,
      'a failed terminal write fails the custodian';
    is $releases, 0, 'a failed terminal write cannot begin release';
};

for my $case ( [ startup => pack 'CCN', 3, 0, 0 ], [ running => pack 'CCN', 1, 0, 0 ] ) {
    my ( $phase, $frame ) = @$case;
    subtest "a $phase frame that cannot reach the driver still reaps the exact session" => sub {
        my ( $driver, $custodian, $guard, $pid ) = ended_session_fixture( $frame, 0 );
        my $identity = Scalar::Util::refaddr($custodian);
        my $send     = Test::Mutation::Pool::Posix->can('_send');
        my @relayed;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_send = sub ( $handle, $message ) {    ## no critic (Variables::ProtectPrivateVars)
            return $send->( $handle, $message ) unless Scalar::Util::refaddr($handle) == $identity;
            push @relayed, $message;
            return 0;
        };
        local $SIG{ALRM} = sub { die "the failed relay exceeded its cleanup bound\n" };
        alarm 2;
        my $outcome =
          $phase eq 'startup'
          ? Test::Mutation::Pool::Posix->can('_guard_session_protocol')
          ->( $custodian, $guard, $pid, Test::Mutation::Clock->new )
          : Test::Mutation::Pool::Posix->can('_guard_running')->( $custodian, $guard, $pid );
        alarm 0;
        my $waited = reap_fixture($pid);

        is \@relayed, [$frame], "the $phase frame was offered to the driver once";
        is $outcome,  127,      'a frame the driver never received fails the custodian';
        is $waited,   -1,       'the custodian reaped its exact session before it failed';
        close $guard     or die "close relay session guard: $!";
        close $custodian or die "close relay custodian: $!";
        close $driver    or die "close relay driver: $!";
    };
}

done_testing;

use v5.36;
use Test2::V0;
use English    qw(-no_match_vars);
use Errno      ();
use File::Temp ();
use IO::Select ();
use POSIX      ();
use Socket     ();
use lib 't/lib';
use Capability;
use ManualClock;

my ( @requests, %kernel );

sub record_request (@operation) {
    die "too many simulated process operations\n" if @requests >= 16;
    push @requests, \@operation;
    return;
}

BEGIN {
    die "load process fixtures after installing the recording boundary\n"
      if grep { exists $INC{$_} }
      qw(FixtureProcess.pm Test/Mutation/Pool.pm Test/Mutation/Pool/Posix.pm Test/Mutation/Signals.pm Test/Mutation/Workspace/Processes.pm);
    no warnings 'once';
    *CORE::GLOBAL::pipe = sub : prototype(**) {
        if ( caller eq 'Test::Mutation::Pool::Posix' && $kernel{pipe_errors} ) {
            die "unexpected command pipe\n" unless $kernel{pipe_errors}->@*;
            if ( my $error = shift $kernel{pipe_errors}->@* ) {
                $OS_ERROR = $error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
                return;
            }
        }
        return CORE::pipe( $_[0], $_[1] );
    };
    *CORE::GLOBAL::socketpair = sub : prototype(**$$$) {
        if ( caller eq 'Test::Mutation::Pool::Posix' && $kernel{pair_error} ) {
            $OS_ERROR = $kernel{pair_error};    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return;
        }
        my $ok = CORE::socketpair( $_[0], $_[1], $_[2], $_[3], $_[4] );
        if ( $ok && caller eq 'Test::Mutation::Pool::Posix' && $kernel{pair} ) {
            $kernel{pair}->@* = @_[ 0, 1 ];
        }
        return $ok;
    };
    *CORE::GLOBAL::close = sub : prototype(;*) (@handles) {
        my $closed = @handles ? CORE::close( $handles[0] ) : CORE::close();
        return $kernel{closed}->( $handles[0], $closed )
          if @handles && caller eq 'Test::Mutation::Pool::Posix' && $kernel{closed};
        return $closed;
    };
}

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::fork = sub {
        die "unexpected fork\n" unless exists $kernel{fork};
        $OS_ERROR = $kernel{fork_error} if exists $kernel{fork_error};    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return $kernel{fork};
    };
    *CORE::GLOBAL::getpgrp = sub ($pid) {
        record_request( group => $pid );
        die "unexpected process group lookup\n" unless exists $kernel{group};
        return $kernel{group};
    };
    *CORE::GLOBAL::setpgrp = sub : prototype(;$$) (@args) {
        return @args ? CORE::setpgrp( $args[0], $args[1] ) : CORE::setpgrp()
          unless caller eq 'Test::Mutation::Pool::Posix';
        return $kernel{set_group}->(@args) if $kernel{set_group};
        $OS_ERROR = Errno::ESRCH();                                       ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };
    *CORE::GLOBAL::kill = sub {
        record_request( signal => @_ );
        if ( $kernel{signal_error} ) {
            $OS_ERROR = $kernel{signal_error};                            ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 0;
        }
        return scalar @_ - 1;
    };
    *CORE::GLOBAL::waitpid = sub ( $pid, $flags ) {
        record_request( wait => $pid, $flags );
        die "unexpected wait\n" unless $kernel{wait};
        return $kernel{wait}->( $pid, $flags );
    };
}
use FixtureProcess ();
use Test::Mutation::Pool;
use Test::Mutation::Pool::Posix;
use Test::Mutation::Signals;

sub posix_channels () {
    return Capability::has( 'posix-processes', $^O ne 'MSWin32',
        'the supervisor communicates through Unix-domain sockets' );
}

sub controller ($pid) {
    socketpair my $host, my $worker, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "socketpair: $!";
    return ( { pid => $pid, channel => $host }, $worker );
}

sub channel_bytes ($peer) {
    die "controller is still open without a request\n" unless IO::Select->new($peer)->can_read(0);
    defined sysread $peer, my $bytes, 16 or die "read controller: $!";
    return $bytes;
}

sub supervisor_waits (@results) {
    return sub ( $pid, $flags ) {
        my $expected_flags = @results && defined $results[0][2] ? $results[0][2] : 0;
        die "unexpected supervisor wait for PID $pid\n"
          if !@results || $flags != $expected_flags || $results[0][0] != $pid;
        my $error = ( shift @results )->[1];
        if ( !defined $error ) {
            $CHILD_ERROR = 0;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return $pid;
        }
        $OS_ERROR = $error;      ## no critic (Variables::RequireLocalizedPunctuationVars)
        return -1;
    };
}

subtest 'the simulated kernel rejects repeated waits and bounds its recorded operations' => sub {
    @requests = ();
    local $kernel{wait} = supervisor_waits( [ 42, Errno::ECHILD() ] );
    is CORE::GLOBAL::waitpid( 42, 0 ), -1,              'the supervisor was already reaped';
    is 0 + $OS_ERROR,                  Errno::ECHILD(), 'the failed wait reports ECHILD';
    like dies { CORE::GLOBAL::waitpid( 42, 0 ) }, qr/unexpected supervisor wait for PID 42/,
      'a second wait for the same supervisor fails immediately';

    @requests = ();
    like dies { CORE::GLOBAL::kill( 0, 42 ) for 1 .. 100 }, qr/too many simulated process operations/,
      'a looping caller cannot accumulate an unlimited signal trace';
    cmp_ok scalar @requests, '<', 100, 'recording stops before retaining every operation';
};

subtest 'finishing a supervisor retries EINTR and preserves other wait results' => sub {
    posix_channels() or return;
    for my $error ( undef, Errno::ECHILD(), Errno::EINVAL() ) {
        my ( $process, $peer ) = controller(42);
        my $reply = pack 'CCN', 1, 0, 7 << 8;
        syswrite( $peer, $reply ) == length $reply or die "write supervisor result: $!";
        local $kernel{wait} =
          supervisor_waits( [ 42, Errno::EINTR(), POSIX::WNOHANG() ], [ 42, $error, POSIX::WNOHANG() ] );
        @requests = ();
        my $result;
        my $caught = dies { $result = Test::Mutation::Pool::Posix::finish($process) };
        if ( defined $error ) {
            is $caught, object { call id => 'process-wait-failed' },
              'a missing exact child or wait error reaches the caller';
        }
        else {
            is $caught, undef, 'the wait succeeds when the exact supervisor was reaped';
            is $result, { status => 7 << 8, requested => 0 }, 'the caller receives the status from the channel';
        }
        is \@requests, [ [ wait => 42, POSIX::WNOHANG() ], [ wait => 42, POSIX::WNOHANG() ] ],
          'only the interrupted exact poll was retried';
        is [ grep { $_->[0] eq 'signal' } @requests ], [],
          'lost supervisor custody cannot signal a numeric process identifier';
    }
};

subtest 'startup abort stays on the control channel after custody loss' => sub {
    posix_channels() or return;
    my ( $process, $peer ) = controller(42);
    local $kernel{wait} = supervisor_waits( [ 42, Errno::ECHILD(), POSIX::WNOHANG() ] );
    @requests = ();

    is dies { Test::Mutation::Pool::Posix->can('_abort_startup')->($process) },
      object { call id => 'process-wait-failed' }, 'lost exact custody remains an abort failure';
    my $message = IO::Select->new($peer)->can_read(0) ? channel_bytes($peer) : undef;
    is $message,                                   'A', 'the cooperative abort uses the owned control channel';
    is [ grep { $_->[0] eq 'signal' } @requests ], [],  'the lost numeric identifier receives no signal';
};

subtest 'terminal expiry stays on the control channel' => sub {
    posix_channels() or return;
    my ( $process, $peer ) = controller(42);
    local $kernel{wait} = supervisor_waits( [ 42, undef, POSIX::WNOHANG() ] );
    @requests = ();

    is dies { Test::Mutation::Pool::Posix->can('_expire_supervisor')->($process) },
      object { call id => 'process-wait-failed' }, 'terminal expiry retains its typed deadline';
    is channel_bytes($peer),                       'A', 'terminal expiry asks the custodian to stop';
    is [ grep { $_->[0] eq 'signal' } @requests ], [],  'the driver never signals the custodian identifier';

    local $kernel{wait} = supervisor_waits( [ 42, Errno::ECHILD(), POSIX::WNOHANG() ] );
    my $lost = do { local $OS_ERROR = Errno::ECHILD(); "$OS_ERROR" };
    is dies { Test::Mutation::Pool::Posix->can('_expire_supervisor')->($process) },
      object { call id => 'process-wait-failed'; call message => match qr/\Q$lost\E/ },
      'lost reap custody keeps its kernel error during expiration';
};

subtest 'terminal expiry polls a pending custodian until its deadline' => sub {
    posix_channels() or return;
    my ( $process, $peer ) = controller(42);
    my $clock = ManualClock->new( at => 7 );
    my @pauses;
    no warnings 'redefine';
    local *Test::Mutation::Clock::new = sub { return $clock };
    local *Time::HiRes::sleep         = sub ($seconds) { push @pauses, $seconds; return $clock->move(1) };
    local $kernel{wait}               = sub { die "custodian polled after its deadline\n" if @requests > 2; return 0 };
    @requests = ();
    my $timeout = do { local $OS_ERROR = Errno::ETIMEDOUT(); "$OS_ERROR" };
    is dies { Test::Mutation::Pool::Posix->can('_expire_supervisor')->($process) },
      object { call id => 'process-wait-failed'; call message => match qr/\Q$timeout\E/ },
      'the deadline reports a pending custodian';
    is \@requests,           [ ( [ wait => 42, POSIX::WNOHANG() ] ) x 2 ], 'only the specific custodian was polled';
    is \@pauses,             [0.005],                                      'one pause separates the polls';
    is channel_bytes($peer), 'A',                                          'expiration sends a single abort request';
};

subtest 'unexpected data after the terminal reply expires the custodian' => sub {
    posix_channels() or return;
    my ( $process, $peer ) = controller(42);
    syswrite( $peer, 'X' ) == 1 or die "queue data after the terminal reply: $!";
    my @results = ( 0, 42 );
    local $kernel{wait} = sub { die "unexpected extra reap\n" unless @results; return shift @results };
    local $CHILD_ERROR = 0;
    @requests = ();
    my $clock = ManualClock->new( limit => 1 );
    is dies { Test::Mutation::Pool::Posix->can('_reap_supervisor')->( 42, $process->{channel}, $clock, 1 ) },
      object { call id => 'process-wait-failed' }, 'additional data cannot complete the reap';
    is \@requests,           [ ( [ wait => 42, POSIX::WNOHANG() ] ) x 2 ], 'expiration collects the exact custodian';
    is channel_bytes($peer), 'A',                                          'the extra data requires an abort';
};

subtest 'the custodian stops only its unreaped direct supervisor' => sub {
    my $stop = Test::Mutation::Pool::Posix->can('_stop_session_supervisor');
    local $kernel{wait} = supervisor_waits( [ 42, Errno::ECHILD(), POSIX::WNOHANG() ] );
    @requests = ();
    is $stop->(42), { kind => 'failed', error => Errno::ECHILD() }, 'lost custody fails closed';
    is [ grep { $_->[0] eq 'signal' } @requests ], [], 'lost custody prevents every numeric signal';

    my @waits = ( [ 0, 0 ], [ 42, 0 ] );
    local $kernel{wait} = sub ( $pid, $flags ) {
        my ( $waited, $status ) = ( shift @waits )->@*;
        $CHILD_ERROR = $status;    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return $waited;
    };
    @requests = ();
    is $stop->(42), { kind => 'reaped', status => 0 }, 'the direct child is reaped after the stop';
    is \@requests,
      [ [ wait => 42, POSIX::WNOHANG() ], [ signal => 'KILL', 42 ], [ wait => 42, 0 ] ],
      'the custodian confirms live custody before signaling and reaps the same child';

    for my $case (
        [ 42, 23 << 8, { kind => 'reaped', status => 23 << 8 } ],
        [ 52, 0,       { kind => 'failed', error  => Errno::ECHILD() } ],
      )
    {
        local $kernel{wait} = sub {
            $CHILD_ERROR = $case->[1];    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return $case->[0];
        };
        @requests = ();
        is $stop->(42), $case->[2],                           'a completed poll retains its exact identity and status';
        is \@requests,  [ [ wait => 42, POSIX::WNOHANG() ] ], 'a completed poll never signals or waits again';
    }
    for my $error ( Errno::EPERM(), Errno::ESRCH() ) {
        local $kernel{signal_error} = $error;
        local $kernel{wait}         = sub ( $pid, $flags ) {
            return 0 if $flags == POSIX::WNOHANG();
            $OS_ERROR = Errno::ECHILD();    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return -1;
        };
        @requests = ();
        my @expected = ( [ wait => 42, POSIX::WNOHANG() ], [ signal => 'KILL', 42 ] );
        push @expected, [ wait => 42, 0 ] if $error == Errno::ESRCH();
        my $reason = $error == Errno::ESRCH() ? Errno::ECHILD() : $error;
        is $stop->(42), { kind => 'failed', error => $reason }, 'the failed stop preserves the authoritative errno';
        is \@requests, \@expected, 'only a vanished signal target requires a final exact wait';
    }
};

subtest 'a false controller readiness cannot block child observation' => sub {
    posix_channels() or return;
    socketpair my $controller, my $worker, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "socketpair: $!";
    pipe my $wake, my $woken or die "wake pipe: $!";
    my $drive = Test::Mutation::Pool::Posix->can('_drive');
    my $polls = 0;
    my @result;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_observed = sub ($pid) {    ## no critic (Variables::ProtectPrivateVars)
        return ++$polls == 1 ? ( 0, 0 ) : ( $pid, 7 << 8 );
    };
    local *IO::Select::can_read = sub { return $worker };
    local $SIG{ALRM} = sub { die "controller read blocked\n" };
    alarm 2;
    my $error = dies { @result = $drive->( $worker, $wake, 52, 1 ) };
    alarm 0;
    is $error,   undef,             'the false readiness returns to child observation';
    is \@result, [ 52, 7 << 8, 0 ], 'the observed child keeps its status without a request';
    is $polls,   2,                 'the supervisor observes the child again after the false readiness';
};

subtest 'a rejected command start reports whether exact cleanup kept custody' => sub {
    my $start = Test::Mutation::Pool::Posix->can('_start_command');
    for my $case (
        [ [ 42, 0 ],               { kind => 'start-error', error => Errno::EPERM() } ],
        [ [ -1, Errno::ECHILD() ], { kind => 'wait-error',  error => Errno::ECHILD() } ],
      )
    {
        pipe my $permission,     my $permission_writer or die "permission pipe: $!";
        pipe my $release_reader, my $release           or die "release pipe: $!";
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_establish_command_group = sub {    ## no critic (Variables::ProtectPrivateVars)
            $OS_ERROR = Errno::EPERM();                                         ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 0;
        };
        local *Test::Mutation::Pool::Posix::_wait = sub { return $case->[0]->@* };    ## no critic (Variables::ProtectPrivateVars)
        @requests = ();

        is $start->( 42, $permission, $release ), $case->[1], 'the start outcome preserves the cleanup boundary';
        is \@requests, [ [ signal => 'KILL', 42 ] ],          'cleanup addresses the unreleased command exactly';
        close $permission_writer or die "close permission writer: $!";
        close $release_reader    or die "close release reader: $!";
    }

    my $supervise = Test::Mutation::Pool::Posix->can('_supervise_command');
    for my $case (
        [ { kind => 'start-error', error => Errno::EPERM() },  [ 0, 0, Errno::EPERM() ] ],
        [ { kind => 'wait-error',  error => Errno::ECHILD() }, [ 2, 0, Errno::ECHILD() ] ],
      )
    {
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_start_command           = sub { return $case->[0] };      ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_close_streams_and_drive = sub { return [ 42, 0, 0 ] };    ## no critic (Variables::ProtectPrivateVars)
        is $supervise->( 42, undef, undef, undef, undef, [], 0 ), $case->[1],
          'the terminal result preserves the start outcome';
    }
};

subtest 'command supervisor setup preserves the failed operation and its errno' => sub {
    posix_channels() or return;
    my $supervise = Test::Mutation::Pool::Posix->can('_supervise');
    for my $case (
        [ wake        => Errno::EMFILE() ],
        [ release     => Errno::ENFILE() ],
        [ nonblocking => Errno::EBADF() ],
        [ mask        => Errno::EINVAL() ],
        [ handler     => Errno::EPERM() ],
        [ fork        => Errno::EAGAIN() ],
      )
    {
        my ( $phase, $error ) = @$case;
        local $kernel{pipe_errors} = $phase eq 'wake' ? [$error] : [ 0, $phase eq 'release' ? $error : 0 ];
        local $kernel{fork}        = undef  if $phase eq 'fork';
        local $kernel{fork_error}  = $error if $phase eq 'fork';
        my $operation = sub ($name) {
            return 1 unless $phase eq $name;
            $OS_ERROR = $error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return;
        };
        my @actions;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_nonblocking = sub { return $operation->('nonblocking') };    ## no critic (Variables::ProtectPrivateVars)
        local *POSIX::sigprocmask                        = sub { return $operation->('mask') };
        local *POSIX::sigaction                          = sub ( $signal, $action, @previous ) {
            push @actions, @previous ? 'install' : 'restore';
            return $operation->('handler');
        };
        is $supervise->( undef, sub { die 'unexpected command' }, [], 0 ), [ 0, 0, $error ],
          "the $phase failure reaches the driver in a startup frame";
        my $expected = $phase eq 'fork' ? [qw(install restore)] : $phase eq 'handler' ? ['install'] : [];
        is \@actions, $expected, 'only an installed signal action needs restoration';
    }
};

subtest 'the command child closes inherited endpoints and requires START and its original signal mask' => sub {
    posix_channels() or return;
    my $child = Test::Mutation::Pool::Posix->can('_run_command_child');
    for my $case ( [ 'S', 1, 1 ], [ 'S', 0, 0 ], [ 'A', 1, 0 ], [ q{}, 1, 0 ] ) {
        my ( $permission, $restored, $runs ) = @$case;
        pipe my $start, my $writer or die "start pipe: $!";
        syswrite( $writer, $permission ) == length $permission or die "write command permission: $!";
        close $writer                                          or die "close permission writer: $!";
        my ( $channel, $wake, $woken, $release ) = map { File::Temp->new } 1 .. 4;
        my $previous = POSIX::SigSet->new;
        my ( @masks, @commands );
        local $SIG{TERM} = sub { die 'unexpected signal' };
        local $SIG{CHLD} = sub { return };
        no warnings 'redefine';
        local *POSIX::_exit       = sub ($status) { die "command exit $status\n" };    ## no critic (Variables::ProtectPrivateVars)
        local *POSIX::sigprocmask = sub ( $how, $mask ) {
            push @masks, [ $how, $mask ];
            return $restored ? 0 : undef;
        };
        my $command = sub {
            push @commands,
              [ $SIG{TERM}, $SIG{CHLD}, map { defined fileno($_) ? 1 : 0 } $channel, $wake, $woken, $start, $release ];
            return;
        };
        is dies { $child->( $channel, $wake, $woken, $start, $release, $previous, $command ) }, "command exit 127\n",
          'the command child never returns to its caller';
        is \@masks, $permission eq 'S' ? [ [ POSIX::SIG_SETMASK(), $previous ] ] : [],
          'only permission to start authorizes signal mask restoration';
        is \@commands, $runs ? [ [ 'DEFAULT', 'DEFAULT', 0, 0, 0, 0, 0 ] ] : [],
          'the command sees its signal handlers and no inherited control descriptors';
    }
};

subtest 'the command result distinguishes completed waits from execution and custody failures' => sub {
    my $supervise = Test::Mutation::Pool::Posix->can('_supervise_command');
    for my $case (
        [ [ 42, 23 << 8,         1 ], [ 1, 1, 23 << 8 ] ],
        [ [ -1, Errno::ECHILD(), 0 ], [ 2, 0, Errno::ECHILD() ] ],
        [ undef, [ 2, 0, Errno::EIO() ] ],
      )
    {
        my ( $waited, $expected ) = @$case;
        my @stops;
        no warnings 'redefine';
        ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_start_command = sub { return { kind => 'started' } };
        local *Test::Mutation::Pool::Posix::_drive =
          sub { die 'control channel failed' unless $waited; return @$waited };
        local *Test::Mutation::Pool::Posix::_force = sub (@target) { push @stops, \@target; return };
        ## use critic
        is $supervise->( 42, undef, undef, undef, undef, [], 1 ), $expected,
          'the terminal frame retains the exact result';
        is \@stops, $waited ? [] : [ [ 42, 1 ] ],
          'an exception forces the acquired command before reporting the failure';
    }
};

subtest 'command release failures close the permission channel before exact cleanup' => sub {
    posix_channels() or return;
    for my $case (
        [ start   => Errno::EBADF(), [42],        -1 ],
        [ start   => Errno::EBADF(), [42],        42 ],
        [ stream  => Errno::EPERM(), [ -42, 42 ], 42 ],
        [ send    => Errno::EPIPE(), [ -42, 42 ], 52 ],
        [ send    => Errno::EPIPE(), [ -42, 42 ], 42 ],
        [ release => 0,              [ -42, 42 ], 42 ],
      )
    {
        my ( $phase, $error, $targets, $waited ) = @$case;
        pipe my $start, my $release or die "permission pipe: $!";
        my $stream  = File::Temp->new;
        my %handles = ( start => $start, stream => $stream, release => $release );
        local $kernel{closed} = sub ( $handle, $closed ) {
            return $closed unless $handles{$phase} && $handle == $handles{$phase};
            $OS_ERROR = $error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return;
        };
        my @released;
        local $kernel{wait} = sub ( $pid, $flags ) {
            push @released, defined fileno($release) ? 0 : 1;
            $OS_ERROR = Errno::ECHILD() if $waited == -1;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return $waited;
        };
        no warnings 'redefine';
        ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_establish_command_group = sub { return 1 };
        local *Test::Mutation::Pool::Posix::_send                    = sub {
            return 1 unless $phase eq 'send';
            $OS_ERROR = $error;                              ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 0;
        };
        ## use critic
        @requests = ();
        my $outcome = Test::Mutation::Pool::Posix->can('_start_command')->( 42, $start, $release, [$stream] );
        my $expected =
          $waited == 42
          ? { kind => 'start-error', error => $error || Errno::EIO() }
          : { kind => 'wait-error',  error => Errno::ECHILD() };
        is $outcome,   $expected, 'startup preserves the partition error or reports loss of exact custody';
        is \@released, [1],       'the permission writer was closed before the only wait';
        is \@requests, [ ( map { [ signal => 'KILL', $_ ] } @$targets ), [ wait => 42, 0 ] ],
          'group cleanup applies only after establishment and the exact child is always reaped';
    }
};

subtest 'a successfully partitioned command receives one START and enters supervision' => sub {
    posix_channels() or return;
    pipe my $start, my $release or die "command pipe: $!";
    my $stream = File::Temp->new;
    my @sent;
    no warnings 'redefine';
    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_establish_command_group = sub { return 1 };
    local *Test::Mutation::Pool::Posix::_send                    = sub ( $channel, $message ) {
        push @sent, [ $channel == $release, $message, defined fileno($start) ? 1 : 0, defined fileno($stream) ? 1 : 0 ];
        return 1;
    };
    ## use critic
    @requests = ();
    is Test::Mutation::Pool::Posix->can('_start_command')->( 42, $start, $release, [$stream] ), { kind => 'started' },
      'the command enters the running state';
    is \@sent, [ [ 1, 'S', 0, 0 ] ], 'START uses the owned writer after partitioning the other streams';
    ok !defined fileno($release), 'the successful send closes the permission writer';
    is \@requests, [], 'the running command remains available for supervision';
};

subtest 'group establishment requires the group actually observed for the command' => sub {
    my $group = Test::Mutation::Pool::Posix->can('_establish_command_group');
    for my $case (
        [ 1, 52, 0,               Errno::EPERM() ],
        [ 0, 52, Errno::EACCES(), Errno::EACCES() ],
        [ 0, 52, 0,               Errno::EPERM() ],
        [ 0, 42, Errno::EPERM(),  0 ]
      )
    {
        my ( $changed, $actual, $error, $expected ) = @$case;
        local $kernel{group}     = $actual;
        local $kernel{set_group} = sub ( $pid, $requested ) {
            record_request( set_group => $pid, $requested );
            $OS_ERROR = $error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return $changed;
        };
        @requests = ();
        local $OS_ERROR = 0;
        my $established = $group->(42);
        my $reason      = int $OS_ERROR;
        is $established, $actual == 42 ? 1 : 0, 'observed membership determines whether the group was established';
        is $reason,      $expected,             'unverified membership retains the establishing error' if $expected;
        is \@requests, [ [ set_group => 42, 42 ], [ group => 42 ] ],
          'establishment and confirmation target the same child';
    }
};

subtest 'failed command supervision restores the child handler before propagating its error' => sub {
    posix_channels() or return;
    local $kernel{fork} = 42;
    my $supervise = Test::Mutation::Pool::Posix->can('_supervise');
    for my $restore ( 1, 0 ) {
        my @actions;
        no warnings 'redefine';
        local *POSIX::sigprocmask = sub { return 0 };
        local *POSIX::sigaction   = sub ( $signal, $action, @previous ) {
            push @actions, @previous ? 'install' : 'restore';
            return 0 if @previous || $restore;
            $OS_ERROR = Errno::EIO();    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return;
        };
        local *Test::Mutation::Pool::Posix::_supervise_command = sub { die "command supervision failed\n" };    ## no critic (Variables::ProtectPrivateVars)
        my $failed = dies {
            $supervise->( undef, sub { die 'unexpected command' }, [], 0 )
        };
        if ($restore) {
            is $failed, "command supervision failed\n", 'successful restoration propagates the command exception';
        }
        else {
            my $reason = do { local $OS_ERROR = Errno::EIO(); "$OS_ERROR" };
            is $failed, object { call id => 'process-wait-failed'; call message => match qr/\Q$reason\E/ },
              'failed restoration reports the kernel error';
        }
        is \@actions, [qw(install restore)], 'the previous handler is restored exactly once';
    }
};

subtest 'a child notification pending at restoration never calls the restored default as a handler' => sub {
    posix_channels() or return;
    local $kernel{fork} = 42;
    my $supervise = Test::Mutation::Pool::Posix->can('_supervise');
    my $sigaction = \&POSIX::sigaction;
    my $mask      = \&POSIX::sigprocmask;
    my $child     = POSIX::SigSet->new( POSIX::SIGCHLD() );
    my $before    = $SIG{CHLD};
    my $blocked   = sub {
        my $current = POSIX::SigSet->new;
        defined $mask->( POSIX::SIG_BLOCK(), POSIX::SigSet->new, $current ) or die "read signal mask: $OS_ERROR";
        return [ map { $current->ismember($_) } POSIX::SIGTERM(), POSIX::SIGCHLD() ];
    };
    my $original = $blocked->();
    my @warnings;
    {
        local $SIG{CHLD}     = 'DEFAULT';
        local $SIG{__WARN__} = sub ($message) { push @warnings, $message };
        no warnings 'redefine';
        local *POSIX::sigprocmask = sub ( $how, $signals, $previous ) {
            die "unexpected simulated signal mask\n"
              unless $how == POSIX::SIG_BLOCK() && $signals->ismember( POSIX::SIGTERM() );
            return 0;
        };
        local *POSIX::sigaction = sub ( $signal, $action, @previous ) {
            return $sigaction->( $signal, $action, @previous ) if @previous;
            defined $mask->( POSIX::SIG_BLOCK(), $child ) or die "hold a child notification: $OS_ERROR";
            CORE::kill 'CHLD', $PID or die "send a child notification: $OS_ERROR";

            # The kernel releases the notification after the last dispatch point before the real restore.
            return ( $mask->( POSIX::SIG_UNBLOCK(), $child ), $sigaction->( $signal, $action ) )[-1];
        };
        local *Test::Mutation::Pool::Posix::_supervise_command = sub { return [ 1, 0, 0 ] };    ## no critic (Variables::ProtectPrivateVars)
        is $supervise->( undef, sub { die 'unexpected command' }, [], 0 ), [ 1, 0, 0 ],
          'supervision returns the command outcome';
        my $current = POSIX::SigAction->new;
        defined $sigaction->( POSIX::SIGCHLD(), undef, $current ) or die "read the child disposition: $OS_ERROR";
        is [ $current->handler, $current->safe ], [ 'DEFAULT', 0 ], 'the default child disposition is restored';
    }
    is \@warnings,   [],        'no pending notification calls a handler named DEFAULT';
    is $SIG{CHLD},   $before,   'the caller recovers its own child disposition';
    is $blocked->(), $original, 'simulating a supervisor preserves the real test process signal mask';
};

subtest 'supervision requires both input handles to be nonblocking' => sub {
    posix_channels() or return;
    my ( $channel, $wake ) = map { File::Temp->new } 1 .. 2;
    my $drive = Test::Mutation::Pool::Posix->can('_drive');
    for my $expected ( [$channel], [ $channel, $wake ] ) {
        my @checked;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_nonblocking = sub ($handle) {    ## no critic (Variables::ProtectPrivateVars)
            push @checked, $handle;
            return 1 unless $handle == $expected->[-1];
            $OS_ERROR = Errno::EBADF();                                       ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 0;
        };
        local *Test::Mutation::Pool::Posix::_observed = sub { die 'observed a child before checking descriptors' };    ## no critic (Variables::ProtectPrivateVars)
        my $reason = do { local $OS_ERROR = Errno::EBADF(); "$OS_ERROR" };
        is dies { $drive->( $channel, $wake, 42, 1 ) },
          object { call id => 'process-unstartable'; call message => match qr/\Q$reason\E/ },
          'a descriptor setup failure aborts observation with the original errno';
        is \@checked, $expected, 'descriptor setup stops at the failed handle';
    }
};

subtest 'a portable wake authorizes a nonblocking wait only after reading data' => sub {
    posix_channels() or return;
    my $wake    = File::Temp->new;
    my $observe = Test::Mutation::Pool::Posix->can('_wake_observation');
    for my $case (
        [ 1, q{.},  undef ],
        [ 0, undef, undef ],
        [ 0, q{},   undef ],
        [ 0, q{0},  0 ],
        [ 0, q{.},  42 ],
        [ 0, q{.},  -1 ],
      )
    {
        my ( $linux, $message, $waited ) = @$case;
        my $status = defined $waited && $waited < 0 ? Errno::ECHILD() : 0x700;
        my @reads;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_receive = sub (@args) { push @reads, \@args; return $message };    ## no critic (Variables::ProtectPrivateVars)
        local $kernel{group}                         = 42;
        local $kernel{wait}                          = sub {
            die 'unexpected child wait' unless defined $waited;
            $OS_ERROR    = $status if $waited < 0;                                                              ## no critic (Variables::RequireLocalizedPunctuationVars)
            $CHILD_ERROR = $status;                                                                             ## no critic (Variables::RequireLocalizedPunctuationVars)
            return $waited;
        };
        @requests = ();
        my $expected = { terminal => 0, requested => 0 };
        if ( defined $waited ) {
            $expected = { terminal => $waited ? 1 : 0, requested => 0, waited => $waited, status => $status };
        }
        is $observe->( $wake, 42, $linux ), $expected, 'the wake preserves the exact observation and request state';
        is \@reads,                         [ [ $wake, 64 ] ], 'one read consumes the wake notification';
        is \@requests,
          defined $waited ? [ [ group => 42 ], [ signal => 'KILL', -42 ], [ wait => 42, POSIX::WNOHANG() ] ] : [],
          'only readable portable data checks the group and waits on its child';
    }
};

subtest 'readiness selects the command or wake descriptor that supplied the event' => sub {
    my ( $channel, $wake ) = map { File::Temp->new } 1 .. 2;
    my $ready = Test::Mutation::Pool::Posix->can('_drive_ready');
    for my $handle ( $channel, $wake ) {
        my @reads;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_receive = sub (@args) { push @reads, \@args; return };    ## no critic (Variables::ProtectPrivateVars)
        is $ready->( $handle, $channel, $wake, 42, 0 ), { terminal => 0, requested => 0 },
          'a temporarily unavailable descriptor returns control to the driver';
        is \@reads, $handle == $channel ? [ [ $channel, 1 ] ] : [ [ $wake, 64 ] ],
          'a control event reads one command byte and a wake event drains its notification';
    }
};

subtest 'a false wake readiness cannot block child observation' => sub {
    posix_channels() or return;
    socketpair my $controller, my $worker, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "socketpair: $!";
    pipe my $wake, my $woken or die "wake pipe: $!";
    my $drive = Test::Mutation::Pool::Posix->can('_drive');
    my $polls = 0;
    my @result;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_observed = sub ($pid) {    ## no critic (Variables::ProtectPrivateVars)
        return ++$polls == 1 ? ( 0, 0 ) : ( $pid, 7 << 8 );
    };
    local *IO::Select::can_read = sub { return $wake };
    local $SIG{ALRM} = sub { die "wake read blocked\n" };
    alarm 2;
    my $error = dies { @result = $drive->( $worker, $wake, 52, 1 ) };
    alarm 0;
    is $error,   undef,             'the false readiness returns to child observation';
    is \@result, [ 52, 7 << 8, 0 ], 'the observed child keeps its status without a request';
    is $polls,   2,                 'the supervisor observes the child again after the false readiness';
};

subtest 'a consumed wake cannot hide a later child exit' => sub {
    posix_channels() or return;
    socketpair my $controller, my $worker, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "socketpair: $!";
    pipe my $wake, my $woken or die "wake pipe: $!";
    my $drive = Test::Mutation::Pool::Posix->can('_drive');
    my ( $polls, @waits, @result );
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_observed = sub ($pid) {    ## no critic (Variables::ProtectPrivateVars)
        return ++$polls == 1 ? ( 0, 0 ) : ( $pid, 7 << 8 );
    };
    local *IO::Select::can_read = sub ( $select, $seconds = undef ) {
        push @waits, $seconds;
        die "the supervisor waits forever after a consumed child notification\n" unless defined $seconds;
        return;
    };

    my $error = dies { @result = $drive->( $worker, $wake, 52, 1 ) };
    is $error,   undef,             'the missing notification returns to child observation';
    is \@result, [ 52, 7 << 8, 0 ], 'the child exit keeps its status without another event';
    is $polls,   2,                 'the supervisor observes the child after the bounded wait';
    is \@waits,  [1],               'the readiness wait has a one-second observation bound';
};

subtest 'a command request preserves the result of the child observation and its signal target' => sub {
    posix_channels() or return;
    my $observe   = Test::Mutation::Pool::Posix->can('_observed');
    my $terminate = Test::Mutation::Pool::Posix->can('_termination_request');
    my $force     = Test::Mutation::Pool::Posix->can('_force');
    my $dispatch  = Test::Mutation::Pool::Posix->can('_signal_command');
    for my $case (
        [
            1, 1, 42,
            { terminal => 1, waited => 42, status => 0x700, requested => 0 },
            [ [ signal => 'KILL', -42 ], [ wait => 42, 0 ] ]
        ],
        [ 1, 0, 42, { terminal => 0, requested => 1 }, [ [ signal => 'TERM', -42 ], [ group => 42 ] ] ],
        [
            1, 0, 91,
            { terminal => 0, requested => 1 },
            [ [ signal => 'TERM', -42 ], [ group => 42 ], [ signal => 'TERM', 42 ] ]
        ],
        [ 0, 0, 42, { terminal => 0, requested => 1 }, [ [ group => 42 ], [ signal => 'TERM', -42 ] ] ],
        [ 0, 0, 91, { terminal => 0, requested => 0 }, [ [ group => 42 ] ] ],
      )
    {
        my ( $linux, $ended, $group, $expected, $effects ) = @$case;
        @requests = ();
        local $kernel{group} = $group;
        local $kernel{wait}  = sub {
            $CHILD_ERROR = 0x700;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 42;
        };
        no warnings 'redefine';
        local *Test::Mutation::Pool::Linux::exited =
          sub ($child) { die 'unrelated child' unless $child == 42; return $ended };
        if ( $linux && !$ended ) {
            is [ $observe->(42) ], [], 'a live child has no wait result';
            is \@requests,         [], 'a live observation neither signals nor waits on the child';
        }
        is $terminate->( 42, $linux ), $expected, 'a termination request reflects child completion and signal delivery';
        is \@requests, $effects, 'the recorded operations address only the command and its reserved group';
        next unless $linux && $ended;
        @requests = ();
        is $dispatch->( 42, 'TERM' ), 0,                'a later termination request has no live recipient';
        is \@requests,                [],               'a terminated leader receives no further termination signal';
        is [ $force->( 42, 1 ) ],     [ 42, 0x700, 0 ], 'forced cleanup retains the already-ended child status';
        is \@requests,                $effects, 'force releases only the reserved group before collecting the leader';
    }
};

subtest 'the supervisor signals the validated command group before reaping its leader' => sub {
    posix_channels() or return;
    my $mask                = POSIX->can('sigprocmask');
    my $termination_blocked = sub {
        my $current = POSIX::SigSet->new;
        defined $mask->( POSIX::SIG_BLOCK(), POSIX::SigSet->new, $current ) or die "read signal mask: $!";
        return $current->ismember( POSIX::SIGTERM() );
    };
    my $before = $termination_blocked->();
    local $PROCESS_ID = 42;
    local $kernel{fork} = 52;
    no warnings 'redefine';
    local *POSIX::sigprocmask = sub ( $how, $signals, $previous ) {
        die "unexpected simulated signal mask\n"
          unless $how == POSIX::SIG_BLOCK() && $signals->ismember( POSIX::SIGTERM() );
        return 0;
    };
    local *POSIX::setsid = sub { return $PROCESS_ID };
    local *POSIX::_exit  = sub { die "unexpected exit from the simulated supervisor\n" };         ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_start_command = sub { return { kind => 'started' } };    ## no critic (Variables::ProtectPrivateVars)
    my $serve  = Test::Mutation::Pool::Posix->can('_serve');
    my $killed = POSIX::SIGKILL();
    for my $case (
        [ 'T',   52, 7 << 8,  1, [ [ signal => 'TERM', -52 ], [ signal => 'KILL', -52 ] ], [ 52, 52 ] ],
        [ 'K',   52, 7 << 8,  0, [ [ signal => 'KILL', -52 ] ],                            [52] ],
        [ 'K',   52, $killed, 1, [ [ signal => 'KILL', -52 ] ],                            [52] ],
        [ undef, 52, 7 << 8,  0, [ [ signal => 'KILL', -52 ] ],                            [52] ],
        [ 'T',   91, 7 << 8,  0, [ [ signal => 'KILL', -52 ], [ signal => 'KILL', 52 ] ],  [ 52, 52 ] ],
      )
    {
        my ( $request, $group, $exit, $requested, $expected, $groups ) = @$case;
        my ( $process, $worker ) = controller($PROCESS_ID);
        syswrite( $process->{channel}, 'S' ) == 1 or die "send START: $!";
        Test::Mutation::Pool::Posix::request( $process, $request ) if defined $request;
        shutdown $process->{channel}, 1 or die "shutdown controller: $!";
        @requests = ();
        local $kernel{group} = $group;
        my $select = IO::Select->can('can_read');
        my $polls  = 0;
        local *IO::Select::can_read = sub ( $events, @timeout ) {
            die 'the simulated command ignored a ready descriptor' if ++$polls > 6;
            return $select->( $events, @timeout );
        };
        my $reaped = 0;
        local $kernel{wait} = sub ( $pid, $flags ) {
            die "wait for unrelated PID $pid\n" unless $pid == $kernel{fork};
            die "wait after PID reuse\n" if $reaped;
            $reaped = 1;
            record_request( reaped => $pid );
            $CHILD_ERROR = $exit;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return $pid;
        };
        $serve->( $worker, sub { die "the simulated fork started a command\n" }, [], 0 );
        shutdown $worker, 1 or die "shutdown worker: $!";
        is [ grep { $_->[0] eq 'signal' } @requests ], $expected, 'signals stay with the live command or owned group';
        ok $reaped, 'the command was reaped';
        my $reassigned = 0;
        for my $event (@requests) {
            $reassigned = 1 if $event->[0] eq 'reaped';
            isnt abs $event->[2], 52, 'a reused command identifier receives no signal'
              if $reassigned && $event->[0] eq 'signal';
        }
        is [ map { $_->[1] } grep { $_->[0] eq 'group' } @requests ], $groups,
          'only the validated command group was inspected';
        my $ready = q{};
        sysread( $process->{channel}, $ready, 6 ) == 6 or die "read READY: $!";
        is [ unpack 'CCN', $ready ], [ 3, 0, 0 ], 'READY reports unavailable descendant custody on this path';
        local $kernel{wait} = supervisor_waits( [ $PROCESS_ID, undef, POSIX::WNOHANG() ] );
        @requests = ();
        is Test::Mutation::Pool::Posix::finish($process), { status => $exit, requested => $requested },
          'the channel retains the result and whether the supervisor acted before reaping';
        is \@requests, [ [ wait => 42, POSIX::WNOHANG() ] ],
          'reaping the supervisor sends no signal to its reassigned PID';
    }
    is $termination_blocked->(), $before, 'simulating a supervisor preserves the real test process signal mask';
};

subtest 'shutting down while output drains respects completed and newly reaped children' => sub {
    posix_channels() or return;
    my $clock = ManualClock->new(
        at    => 10,
        limit => 1,
        steps => [ sub ( $clock, $seconds, $select ) { return $clock->move($seconds) } ]
    );
    my ( $completed_process, $completed_peer ) = controller(51);
    my ( $active_process,    $active_peer )    = controller(52);
    my ( $failed_process,    $failed_peer )    = controller(53);
    for my $terminal ( [ $completed_peer, 1, 0 ], [ $active_peer, 1, 0 ], [ $failed_peer, 2, Errno::EIO() ] ) {
        my ( $peer, $kind, $value ) = @$terminal;
        my $reply = pack 'CCN', $kind, 0, $value;
        syswrite( $peer, $reply ) == length $reply or die "write result: $!";
        shutdown $peer, 1 or die "shutdown worker: $!";
    }
    pipe my $output, my $output_writer or die "output pipe: $!";
    pipe my $wake,   my $wake_writer   or die "wake pipe: $!";
    my $draining = {
        process => $completed_process,
        handles => { control => $completed_process->{channel}, output => $output },
        open    => 1
    };
    my $exiting = { process => $active_process, handles => { control => $active_process->{channel} }, open => 0 };
    my $failed  = { process => $failed_process, handles => { control => $failed_process->{channel} }, open => 0 };
    my $pool    = {
        slots  => { completed => $draining, active => $exiting, failed => $failed },
        clock  => $clock,
        wake   => $wake,
        select => IO::Select->new($wake),
        owners => {},
    };
    Test::Mutation::Pool->can('_register_endpoints')->( $pool, $_ ) for $draining, $exiting, $failed;
    local $kernel{wait} = supervisor_waits( map { [ $_, undef, POSIX::WNOHANG() ] } 51, 53, 52 );
    my $finished = Test::Mutation::Pool->can('_finished');
    my $end_all  = Test::Mutation::Pool->can('_end_all');
    my $take     = Test::Mutation::Pool->can('_take');
    @requests = ();
    $take->( $pool, $completed_process->{channel} );
    is $draining->{status}, 0, 'the completed command has a result';
    ok !$finished->( $draining, $clock->now ), 'the first output stream is still draining';
    is dies { $take->( $pool, $failed_process->{channel} ) }, object { call id => 'process-wait-failed' },
      'the failed terminal reply reaches the caller after reaping';
    is $failed->{status}, undef, 'the failed reply supplies no command exit status';
    $end_all->($pool);
    is channel_bytes($completed_peer), q{}, 'the completed command receives no shutdown request';
    is channel_bytes($failed_peer),    q{}, 'the reaped supervisor receives no request after a failed reply';
    is channel_bytes($active_peer),    'T', 'the running command receives its own graceful request';
    is $exiting->{status},             0,   'the second result arrived during the grace period';
    is \@requests, [ map { [ wait => $_, POSIX::WNOHANG() ] } 51, 53, 52 ],
      'each supervisor is reaped once and reassigned identifiers receive no signals';
};

subtest 'portable cleanup retains the established group until the command is reaped' => sub {
    posix_channels() or return;
    my $signal = Test::Mutation::Pool::Posix->can('_signal_portable');
    for my $case (
        [ -1, 'KILL', 0, [ [ signal => 'KILL', -42 ] ] ],
        [ 91, 'KILL', 0, [ [ signal => 'KILL', -42 ] ] ],
        [ 42, 'KILL', 1, [ [ signal => 'KILL', -42 ] ] ],
        [ -1, 'TERM', 0, [] ],
        [ 91, 'TERM', 0, [] ],
        [ 42, 'TERM', 1, [ [ signal => 'TERM', -42 ] ] ],
      )
    {
        my ( $group, $request, $expected, $effects ) = @$case;
        local $kernel{group} = $group;
        @requests = ();
        is $signal->( 42, $request ), $expected, 'delivery reaches the command only while it is a group member';
        is \@requests, [ [ group => 42 ], @$effects ],
          'cleanup targets the original group even after the command exits';
    }
    local $kernel{group}        = 42;
    local $kernel{signal_error} = Errno::EPERM();
    is $signal->( 42, 'KILL' ), 0, 'failed delivery cannot confirm a signal to the group leader';
};

subtest 'reserved and out-of-range process identifiers never reach the operating system' => sub {
    my $channel = File::Temp->new;
    my $force   = Test::Mutation::Pool::Posix->can('_force');
    for my $pid ( undef, -1, 0, 1, 1.5, 'anything', 4_294_967_295 ) {
        my $process = { pid => $pid, channel => $channel };
        @requests = ();
        ok dies { Test::Mutation::Pool::Posix::request( $process, 'K' ) },
          'an invalid supervisor cannot receive a request';
        ok dies { Test::Mutation::Pool::Posix::finish($process) }, 'an invalid supervisor cannot be reaped';
        ok dies { $force->($pid) }, 'an invalid command cannot enter the forced wait or signal path';
        is \@requests, [], 'neither a signal nor a wait reached the operating system';
    }
    is -s $channel->filename, 0, 'no request was written';
    my $group = Test::Mutation::Pool::Posix->can('_signal_portable');
    for my $pid ( -1, 0, 1, 4_294_967_295 ) {
        @requests = ();
        ok dies { $group->( $pid, 'TERM' ) }, 'an invalid command cannot signal a group';
        is \@requests, [], 'the command identity check precedes operating system access';
    }
};

subtest 'custodian setup errors reach the driver before session startup' => sub {
    posix_channels() or return;
    for my $case ( [ mask => Errno::EINVAL() ], [ pair => Errno::EMFILE() ], [ fork => Errno::EAGAIN() ] ) {
        my ( $operation, $error )  = @$case;
        my ( $process,   $driver ) = controller(42);
        syswrite( $process->{channel}, 'R' ) == 1 or die "release custodian: $!";
        no warnings 'redefine';
        local *POSIX::sigprocmask = sub {
            return 0 unless $operation eq 'mask';
            $OS_ERROR = $error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return;
        };
        local $kernel{pair_error} = $error if $operation eq 'pair';
        local $kernel{fork}       = undef  if $operation eq 'fork';
        local $kernel{fork_error} = $error if $operation eq 'fork';
        local $kernel{pair}       = [];
        my $release = Test::Mutation::Pool::Posix->can('_guard_release');
        local *Test::Mutation::Pool::Posix::_guard_release = sub (@args) {    ## no critic (Variables::ProtectPrivateVars)
            is [ map { defined fileno($_) ? 1 : 0 } $kernel{pair}->@* ], $operation eq 'fork' ? [ 0, 0 ] : [],
              'the release wait retains neither end of the failed session';
            return $release->(@args);
        };
        my $status =
          Test::Mutation::Pool::Posix->can('_custodian')->( $driver, sub { die "unexpected command\n" }, [] );
        is $status, 127, 'failed setup cannot start a session';
        is [ unpack 'CCN', channel_bytes( $process->{channel} ) ], [ 0, 0, $error ],
          "the startup frame preserves the $operation error and reports no custody";
    }
};

subtest 'the session child partitions its sockets and restores child notifications before serving' => sub {
    posix_channels() or return;
    my ( $process, $driver ) = controller(42);
    local $kernel{fork} = 0;
    local $kernel{pair} = [];
    my ( @masks, @endpoints );
    no warnings 'redefine';
    local *POSIX::sigprocmask = sub ( $how, $signals, @ ) {
        push @masks, [ $how, $signals->ismember( POSIX::SIGCHLD() ) ];
        return 0;
    };
    local *POSIX::_exit                        = sub ($status) { die "session exited $status\n" };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_serve = sub ( $session, @ ) {                                ## no critic (Variables::ProtectPrivateVars)
        @endpoints = map { defined fileno($_) ? 1 : 0 } ( $kernel{pair}[0], $driver, $session );
        return;
    };
    like dies {
        Test::Mutation::Pool::Posix->can('_custodian')->( $driver, sub { die 'unexpected command' }, [] )
    }, qr/session exited 127/, 'the session child exits after serving';
    is \@masks, [ [ POSIX::SIG_BLOCK(), 1 ], [ POSIX::SIG_UNBLOCK(), 1 ] ],
      'the session restores the signal before command supervision';
    is \@endpoints, [ 0, 0, 1 ], 'only the session socket remains open for serving';
};

subtest 'failed parent partition releases the session after an exact stop' => sub {
    posix_channels() or return;
    for my $case (
        [ close => Errno::EIO(),   'reaped', 0 ],
        [ split => Errno::EBADF(), 'failed', 127 ],
        [ split => 0,              'reaped', 0 ],
      )
    {
        my ( $phase, $error, $kind, $status ) = @$case;
        my ( $process, $driver ) = controller(42);
        syswrite( $process->{channel}, 'R' ) == 1 or die "release failed partition: $!";
        local $kernel{fork}   = 42;
        local $kernel{pair}   = [];
        local $kernel{closed} = sub ( $handle, $closed ) {
            return $closed unless $phase eq 'close' && $handle == $kernel{pair}[1];
            $OS_ERROR = $error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return;
        };
        my ( @stops, @release );
        my $release = Test::Mutation::Pool::Posix->can('_guard_release');
        no warnings 'redefine';
        local *POSIX::sigprocmask = sub { return 0 };
        ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_partition_supervisor = sub {
            die 'partition after failed close' if $phase eq 'close';
            return $error;
        };
        local *Test::Mutation::Pool::Posix::_stop_session_supervisor = sub ($pid) {
            push @stops, $pid;
            return { kind => $kind };
        };
        local *Test::Mutation::Pool::Posix::_guard_release = sub (@args) {
            @release = map { defined fileno($_) ? 1 : 0 } $kernel{pair}->@*;
            return $release->(@args);
        };
        ## use critic
        is Test::Mutation::Pool::Posix->can('_custodian')->( $driver, sub { die 'unexpected command' }, [] ),
          $status, 'the release reports whether the exact session was collected';
        is \@stops, [42], 'only the acquired session is stopped';
        is \@release, [ 0, 0 ], 'both endpoints are closed before waiting for release';
        is [ unpack 'CCN', channel_bytes( $process->{channel} ) ], [ 0, 0, $error || Errno::EIO() ],
          'the driver receives the partition error before release';
    }
};

subtest 'only a specific fork result can identify the supervisor' => sub {
    posix_channels() or return;
    my $command = sub { die "a simulated supervisor started its command\n" };
    no warnings 'redefine';
    local *POSIX::setsid                       = sub { die "a simulated supervisor entered a session\n" };
    local *POSIX::_exit                        = sub { die "unexpected exit from the simulated supervisor\n" };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_ready = sub { return };                                                   ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_send  = sub { return 1 };                                                 ## no critic (Variables::ProtectPrivateVars)
    for my $pid ( undef, -1, 1, 1.5, 'anything', 4_294_967_295 ) {
        local $kernel{fork} = $pid;
        my $stream = File::Temp->new;
        @requests = ();
        ok dies { return scalar Test::Mutation::Pool::Posix::start( $command, [], [$stream] ) },
          'the invalid fork result is rejected';
        ok defined fileno($stream), 'the caller retains its command stream after an invalid fork result';
        is \@requests, [], 'neither a signal nor a wait used the rejected result';
    }
    local $kernel{fork} = 2;
    my $supervisor = Test::Mutation::Pool::Posix::start( $command, [] );
    is $supervisor->{pid},                      2,   'the first specific child PID is accepted';
    is channel_bytes( $supervisor->{channel} ), q{}, 'the parent closed its copy of the peer';
};

subtest 'startup preserves its original failure after a successful abort' => sub {
    posix_channels() or return;
    local $kernel{fork} = 42;
    my @aborted;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_ready         = sub { die "handshake refused\n" };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_abort_startup = sub ( $process, $clock ) {            ## no critic (Variables::ProtectPrivateVars)
        push @aborted, $process->{pid};
        return;
    };
    is dies {
        Test::Mutation::Pool::Posix::start( sub { die 'unexpected command' }, [] )
    }, "handshake refused\n", 'a successful cleanup leaves the handshake error intact';
    is \@aborted, [42], 'startup aborts the acquired child once';
};

subtest 'an inherited signal handler only addresses a specific process' => sub {
    my $deliver = sub ($pid) {
        @requests = ();
        return Test::Mutation::Signals::watch(
            sub {
                local $PROCESS_ID = $pid;
                $SIG{TERM}->('TERM');
                return 1;
            }
        );
    };
    for my $reserved ( -1, 0, 1, 4_294_967_295 ) {
        ok dies { $deliver->($reserved) }, 'a reserved or out-of-range process cannot receive the signal';
        is \@requests, [], 'the signal stayed on the Perl side of the boundary';
    }
    {
        local $^O = 'MSWin32';
        no warnings qw(once redefine);
        local $INC{'Win32.pm'}            = __FILE__;
        local *Win32::GetCurrentProcessId = sub { return 411 };
        local *Win32::GetCurrentThreadId  = sub { return 72 };
        $deliver->(-72);
        is \@requests, [ [ signal => 'TERM', -72 ] ], 'a Windows pseudo-process addresses its own thread';
        $deliver->(411);
        is \@requests, [ [ signal => 'TERM', 411 ] ], 'a native Windows process addresses its own PID';

        for my $other ( -73, 412 ) {
            ok dies { $deliver->($other) }, 'another Windows process or thread cannot receive the inherited signal';
            is \@requests, [], 'the caller retained no external target';
        }
    }
};

subtest 'only complete child PID records reach fixture process probes' => sub {
    my $dir   = File::Temp::tempdir( CLEANUP => 1 );
    my $path  = "$dir/child.pid";
    my $probe = sub { return kill 0, FixtureProcess::read_pid($path) };
    @requests = ();
    ok dies { $probe->() }, 'a missing record is rejected';
    for my $record ( q{}, '0', '1', '-1', '2.5', 'no PID', "41\n42", '4294967295' ) {
        open my $out, '>:raw', $path or die "open $path: $!";
        print {$out} $record or die "write $path: $!";
        close $out           or die "close $path: $!";
        ok dies { $probe->() }, 'an incomplete or invalid fixture record is rejected';
    }
    is \@requests, [], 'no rejected record reaches the operating system';
    open my $out, '>:raw', $path or die "open $path: $!";
    print {$out} "42\n" or die "write $path: $!";
    close $out          or die "close $path: $!";
    ok $probe->(), 'a complete fixture record can be probed';
    is \@requests, [ [ signal => 0, 42 ] ], 'only the recorded process was probed';
};

subtest 'a detached fixture releases only its own script after recording its child' => sub {
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    my ( $script, $other ) = map { "$dir/$_.t" } qw(first second);
    for my $path ( $script, $other ) {
        open my $out, '>', $path or die "open $path: $!";
        close $out or die "close $path: $!";
    }
    @requests = ();
    ok dies { FixtureProcess::release_script($script) }, 'an unstarted child cannot be released';
    ok -e $script,                                       'the script stays while the child is unconfirmed';
    open my $pid, '>', "$script.child" or die "open: $!";
    print {$pid} '42' or die "write: $!";
    close $pid        or die "close: $!";
    FixtureProcess::release_script($script);
    ok !-e $script && -e $other, 'only the started fixture sees its script disappear';
    is \@requests, [], 'releasing a fixture sends no operating system signal';
};

subtest 'fixture interruption targets its registered handler or its own specific process' => sub {
    @requests = ();
    {
        local $^O = 'linux';
        for my $pid ( -1, 0, 1 ) {
            local $PROCESS_ID = $pid;
            ok dies { FixtureProcess::deliver_signal('TERM') }, 'a reserved process is rejected';
        }
        is \@requests, [], 'no reserved target received a signal';
        local $PROCESS_ID = 42;
        FixtureProcess::deliver_signal('TERM');
        is \@requests, [ [ signal => 'TERM', 42 ] ], 'the POSIX fixture targets its specific process';
    }
    {
        local $^O = 'MSWin32';
        my @received;
        local $SIG{TERM} = sub { push @received, @_ };
        FixtureProcess::deliver_signal('TERM');
        is \@received,       ['TERM'], 'the registered handler receives its signal name';
        is scalar @requests, 1,        'the fixture issues no Windows process signal';
    }
};

subtest 'a Windows PID record yields only a wait operation on its process' => sub {
    my $path = File::Temp->new;
    my ( @opened, @waited );
    no warnings qw(once redefine);
    local $INC{'Win32/Process.pm'} = __FILE__;
    local *Win32::Process::Open = sub {
        push @opened, $_[1];
        $_[0] = bless {}, 'FixtureObservation';
        return 1;
    };
    local *FixtureObservation::Wait = sub ( $process, $millis ) {
        push @waited, $millis;
        return $millis;
    };
    ok dies { FixtureProcess::observe_exit( $path->filename ) }, 'an unconfirmed child cannot be opened';
    is \@opened, [], 'the operating system saw no invalid PID';
    print {$path} '42' or die "write: $!";
    $path->flush       or die "flush: $!";
    my $observe = FixtureProcess::observe_exit( $path->filename );
    is ref $observe,   'CODE',    'the observation exposes only a wait operation';
    is $observe->(0),  0,         'the child is still running';
    is $observe->(20), 20,        'the bounded wait reached the same handle';
    is \@opened,       [42],      'the child was opened once';
    is \@waited,       [ 0, 20 ], 'both waits used the pinned handle';
};

done_testing;

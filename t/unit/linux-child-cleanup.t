use v5.36;
use Test2::V0;
use Errno ();
use POSIX ();
use lib 't/lib';
use Capability;
use TerminalFrame;

sub Local::BoundaryClock::new ( $class, $now = 0 ) {
    return bless { now => $now }, $class;
}

sub Local::BoundaryClock::now ($self) {
    return $self->{now};
}

sub Local::BoundaryClock::move ( $self, $seconds ) {
    $self->{now} += $seconds;
    return;
}

my $pid    = 42;
my $reaped = 0;
our $kill_request;    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    die "load the supervisor after installing the process doubles\n" if exists $INC{'Test/Mutation/Pool/Posix.pm'};
    no warnings 'once';
    *CORE::GLOBAL::kill = sub {
        return $kill_request->(@_) if $kill_request;
        die "the exited fixture does not need a signal\n";
    };
    *CORE::GLOBAL::waitpid = sub ( $candidate, $flags ) {
        return CORE::waitpid( $candidate, $flags ) if $candidate != $pid;
        die "unexpected child wait\n"              if $reaped || $flags != POSIX::WNOHANG();
        $reaped = 1;
        return $pid;
    };
    *CORE::GLOBAL::syscall = sub { die "unexpected native process call\n" };
}

use Test::Mutation::Pool::Posix;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the cleanup scope installs a POSIX child signal handler' );

my ( $listed, $exhausted ) = ( 0, 0 );
{
    no warnings qw(once redefine);
    local *Test::Mutation::Pool::Linux::child_snapshot = sub {
        return { kind => 'snapshot', children => [] } unless $listed++;
        return { kind => 'snapshot', children => [$pid] };
    };
    local *Test::Mutation::Pool::Linux::child_presence = sub {
        die "the kernel observation is now unavailable\n" if $exhausted;
        return { kind => 'present' } unless $reaped;
        $exhausted = 1;
        return { kind => 'empty' };
    };
    my $cleanup = Test::Mutation::Pool::Posix->can('_reap_adopted');
    is $cleanup->(), { kind => 'drained' }, 'a later unavailable observation preserves confirmed completion';
}
ok $reaped,    'an empty procfs listing cannot release a child that still needs collection';
ok $exhausted, 'the supervisor confirmed that the kernel had no children before returning';

subtest 'an adopted child remains under exact wait custody' => sub {
    my @children = ( 1, 0 );
    no warnings qw(once redefine);
    local *Test::Mutation::Pool::Linux::child_presence = sub {    ## no critic (Variables::ProtectPrivateVars)
        return { kind => shift(@children) ? 'present' : 'empty' };
    };
    local *Test::Mutation::Pool::Linux::child_snapshot = sub {    ## no critic (Variables::ProtectPrivateVars)
        return { kind => 'snapshot', children => [$pid] };
    };
    local *Test::Mutation::Pool::Posix::_wait = sub { return ( -1, Errno::ECHILD() ) };    ## no critic (Variables::ProtectPrivateVars)

    is Test::Mutation::Pool::Posix->can('_reap_adopted')->(), { kind => 'failed', error => Errno::ECHILD() },
      'ECHILD cannot confirm custody of a listed child';
};

subtest 'an adopted child signal failure preserves the operating system reason' => sub {
    my @children = ( 1, 0 );
    my @signals;
    no warnings qw(once redefine);
    local *Test::Mutation::Pool::Linux::child_presence = sub {                             ## no critic (Variables::ProtectPrivateVars)
        return { kind => shift(@children) ? 'present' : 'empty' };
    };
    local *Test::Mutation::Pool::Linux::child_snapshot = sub {                             ## no critic (Variables::ProtectPrivateVars)
        return { kind => 'snapshot', children => [$pid] };
    };
    local *Test::Mutation::Pool::Posix::_wait = sub { return ( 0, 0 ) };                   ## no critic (Variables::ProtectPrivateVars)
    local $kill_request                       = sub (@request) {
        push @signals, \@request;
        $! = Errno::EPERM();                                                               ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };

    is Test::Mutation::Pool::Posix->can('_reap_adopted')->(), { kind => 'failed', error => Errno::EPERM() },
      'a denied signal cannot be reported as completed cleanup';
    is \@signals, [ [ 'KILL', $pid ] ], 'the signal addressed the listed child exactly once';
};

subtest 'adopted child cleanup has one monotonic retry budget' => sub {
    my $clock        = Local::BoundaryClock->new;
    my $sleeps       = 0;
    my $observations = 0;
    no warnings qw(once redefine);
    local *Test::Mutation::Pool::Linux::child_presence = sub {    ## no critic (Variables::ProtectPrivateVars)
        die 'observed children after the retry budget' if ++$observations > 2;
        return { kind => 'present' };
    };
    local *Test::Mutation::Pool::Linux::child_snapshot = sub {    ## no critic (Variables::ProtectPrivateVars)
        return { kind => 'snapshot', children => [] };
    };

    is Test::Mutation::Pool::Posix->can('_reap_adopted')->(
        $clock,
        sub {
            $sleeps++;
            $clock->move(1);
            return;
        }
      ),
      { kind => 'failed', error => Errno::ETIMEDOUT() }, 'a child table that never drains reaches the typed deadline';
    is $sleeps, 1, 'the shared deadline bounds every empty snapshot retry';
};

subtest 'the cleanup deadline surrounds every child snapshot' => sub {
    my $cleanup = Test::Mutation::Pool::Posix->can('_reap_adopted');
    for my $boundary (qw(presence listing)) {
        my $clock = Local::BoundaryClock->new;
        my ( $listings, $waits );
        no warnings qw(once redefine);
        local *Test::Mutation::Pool::Linux::child_presence = sub {    ## no critic (Variables::ProtectPrivateVars)
            $clock->move(1) if $boundary eq 'presence';
            return { kind => 'present' };
        };
        local *Test::Mutation::Pool::Linux::child_snapshot = sub {    ## no critic (Variables::ProtectPrivateVars)
            $listings++;
            $clock->move(1) if $boundary eq 'listing';
            return { kind => 'snapshot', children => [$pid] };
        };
        local *Test::Mutation::Pool::Posix::_wait = sub { $waits++; return ( $pid, 0 ) };    ## no critic (Variables::ProtectPrivateVars)

        is $cleanup->($clock), { kind => 'failed', error => Errno::ETIMEDOUT() },
          "the $boundary observation cannot cross the cleanup deadline";
        is $listings || 0, $boundary eq 'presence' ? 0 : 1, "the $boundary deadline starts no later snapshot operation";
        is $waits    || 0, 0,                               "the $boundary deadline starts no child operation";
    }
};

subtest 'the cleanup deadline bounds the number of child operations' => sub {
    my $clock    = Local::BoundaryClock->new;
    my @children = ( $pid, $pid + 1 );
    my @waited;
    no warnings qw(once redefine);
    local *Test::Mutation::Pool::Linux::child_presence = sub { return { kind => 'present' } };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Linux::child_snapshot = sub {                                    ## no critic (Variables::ProtectPrivateVars)
        return { kind => 'snapshot', children => \@children };
    };
    local *Test::Mutation::Pool::Posix::_wait = sub ( $child, $flags ) {                          ## no critic (Variables::ProtectPrivateVars)
        push @waited, $child;
        $clock->move(1);
        return ( $child, 0 );
    };

    is Test::Mutation::Pool::Posix->can('_reap_adopted')->($clock),
      { kind => 'failed', error => Errno::ETIMEDOUT() }, 'a long child snapshot reaches the shared deadline';
    is \@waited, [$pid], 'the deadline prevents the next child operation';
};

subtest 'Linux observation errno remains typed through cleanup' => sub {
    my $cleanup = Test::Mutation::Pool::Posix->can('_reap_adopted');
    for my $case ( [ presence => Errno::EACCES() ], [ snapshot => Errno::ENOMEM() ], ) {
        my ( $boundary, $error ) = @$case;
        no warnings qw(once redefine);
        local *Test::Mutation::Pool::Linux::child_presence = sub {    ## no critic (Variables::ProtectPrivateVars)
            return { kind => 'failed', error => $error } if $boundary eq 'presence';
            return { kind => 'present' };
        };
        local *Test::Mutation::Pool::Linux::child_snapshot = sub {    ## no critic (Variables::ProtectPrivateVars)
            return { kind => 'failed', error => $error };
        };

        is $cleanup->(), { kind => 'failed', error => $error }, "$boundary preserves its operating-system errno";
    }
};

subtest 'descendant cleanup requires each operation to finish inside the same deadline' => sub {
    my $presence = Test::Mutation::Pool::Posix->can('_descendant_presence');
    my $snapshot = Test::Mutation::Pool::Posix->can('_descendant_snapshot');
    my $reap     = Test::Mutation::Pool::Posix->can('_reap_descendant');
    my $signal   = Test::Mutation::Pool::Posix->can('_signal_descendant');
    my $timeout  = { kind => 'failed', error => Errno::ETIMEDOUT() };
    for my $at ( 1, 2 ) {
        my $expired = Local::BoundaryClock->new($at);
        no warnings 'redefine';
        ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Linux::child_presence = sub { die 'late child observation' };
        local *Test::Mutation::Pool::Linux::child_snapshot = sub { die 'late child snapshot' };
        local *Test::Mutation::Pool::Posix::_wait          = sub { die 'late child wait' };
        ## use critic
        is $presence->( $expired, 1 ),   $timeout, 'an expired observation never enters procfs';
        is $snapshot->( $expired, 1 ),   $timeout, 'an expired snapshot never reads the process table';
        is $reap->( $pid, $expired, 1 ), $timeout, 'an expired reap never waits on the process identifier';
    }
    for my $case (
        [ 1, 0,              0, { kind => 'continued' } ],
        [ 0, Errno::ESRCH(), 0, { kind => 'continued' } ],
        [ 0, Errno::EPERM(), 0, { kind => 'failed', error => Errno::EPERM() } ],
        [ 0, Errno::EPERM(), 1, $timeout ]
      )
    {
        my ( $ok, $error, $elapsed, $expected ) = @$case;
        my $clock = Local::BoundaryClock->new;
        my @requests;
        local $kill_request = sub (@args) {
            push @requests, \@args;
            $clock->move($elapsed);
            $! = $error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return $ok;
        };
        is $signal->( $pid, $clock, 1 ), $expected,            'the signal result is accepted only within the deadline';
        is \@requests,                   [ [ 'KILL', $pid ] ], 'cleanup sends one signal to the acquired child';
    }
    for my $case (
        [ $pid,     11,             { kind => 'continued' } ],
        [ $pid + 1, 0,              { kind => 'failed', error => Errno::ECHILD() } ],
        [ -1,       Errno::EPERM(), { kind => 'failed', error => Errno::EPERM() } ]
      )
    {
        my ( $waited, $value, $expected ) = @$case;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_wait = sub { return ( $waited, $value ) };    ## no critic (Variables::ProtectPrivateVars)
        is $reap->( $pid, Local::BoundaryClock->new, 1 ), $expected, 'the exact wait identity determines its outcome';
    }
};

subtest 'descendant retries retain the measured delay and the original cleanup reason' => sub {
    my $drain = Test::Mutation::Pool::Posix->can('_reap_adopted');
    for my $allow ( 0, 1 ) {
        my $clock = Local::BoundaryClock->new;
        my ( @pauses, @retry );
        no warnings 'redefine';
        ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Linux::child_presence = sub { return { kind => 'present' } };
        local *Test::Mutation::Pool::Linux::child_snapshot = sub { return { kind => 'snapshot', children => [] } };
        ## use critic
        my $status = $drain->(
            $clock,
            sub ($seconds) { push @pauses, $seconds; $clock->move(1) },
            sub { die 'unexpected second retry' if @retry; push @retry, 1; return $allow }
        );
        is $status, { kind => 'failed', error => $allow ? Errno::ETIMEDOUT() : Errno::EIO() },
          'a refused retry and a lapsed deadline retain distinct reasons';
        is \@pauses, $allow ? [0.005] : [], 'the pause follows retry authorization';
        is \@retry,  [1],                   'one retry decision covers the observation';
    }
    my $cleanup = Test::Mutation::Pool::Posix->can('_cleanup_adopted');
    for my $observed (
        q{invalid},
        { kind => 'failed', error => 0 },
        { kind => 'failed', error => Errno::EPERM() },
        { kind => 'drained' }
      )
    {
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_reap_adopted = sub { return $observed };    ## no critic (Variables::ProtectPrivateVars)
        my $expected =
          ref $observed && ( $observed->{kind} eq 'drained' || $observed->{error} )
          ? $observed
          : { kind => 'failed', error => Errno::EIO() };
        is $cleanup->(), $expected, 'only a completed drain or an explicit failure supplies the cleanup result';
    }
};

subtest 'cleanup checks the child table again before requesting its next retry' => sub {
    my $drain   = Test::Mutation::Pool::Posix->can('_reap_adopted');
    my $cleanup = Test::Mutation::Pool::Posix->can('_cleanup_adopted');
    for my $run ( $drain, $cleanup ) {
        my @presence = qw(present present empty);
        my @pauses;
        no warnings 'redefine';
        local *Time::HiRes::sleep                          = sub ($seconds) { push @pauses, $seconds; return 0 };
        local *Test::Mutation::Pool::Linux::child_presence = sub {                                                  ## no critic (Variables::ProtectPrivateVars)
            die 'unexpected child observation' unless @presence;
            return { kind => shift @presence };
        };
        local *Test::Mutation::Pool::Linux::child_snapshot = sub { return { kind => 'snapshot', children => [] } };    ## no critic (Variables::ProtectPrivateVars)
        is $run->(), { kind => 'drained' }, 'the default retry permits a second observation cycle';
        is \@pauses, [0.005], 'the default pause separates observations of a still-present child';
    }
    for my $changed (qw(failed empty expired)) {
        my $clock    = Local::BoundaryClock->new;
        my @presence = (
            { kind => 'present' },
            $changed eq 'expired' ? { kind => 'present' } : { kind => $changed, error => Errno::EACCES() }
        );
        my ( @retry, @pause );
        no warnings 'redefine';
        local *Test::Mutation::Pool::Linux::child_presence = sub {                                                     ## no critic (Variables::ProtectPrivateVars)
            die 'unexpected child observation' unless @presence;
            return shift @presence;
        };
        local *Test::Mutation::Pool::Linux::child_snapshot = sub { return { kind => 'snapshot', children => [] } };    ## no critic (Variables::ProtectPrivateVars)
        my $got =
          $drain->( $clock, sub ($delay) { push @pause, $delay }, sub { push @retry, 1; $clock->move(1); return 1 } );
        my $expected =
          $changed eq 'empty'
          ? { kind => 'drained' }
          : { kind => 'failed', error => $changed eq 'expired' ? Errno::ETIMEDOUT() : Errno::EACCES() };
        is $got,    $expected, 'cleanup reports the latest child observation or expiration during retry';
        is \@retry, $changed eq 'expired' ? [1] : [], 'only a present child requires another retry';
        is \@pause, [],                               'a terminal outcome skips the retry pause';
    }
};

subtest 'a cleanup operation returns the decision at its own deadline' => sub {
    my $read    = Test::Mutation::Pool::Posix->can('_descendant_snapshot');
    my $reap    = Test::Mutation::Pool::Posix->can('_reap_descendant');
    my $batch   = Test::Mutation::Pool::Posix->can('_reap_descendant_snapshot');
    my $cleanup = Test::Mutation::Pool::Posix->can('_cleanup_adopted');
    my $clock   = Local::BoundaryClock->new;
    my $timeout = { kind => 'failed', error => Errno::ETIMEDOUT() };
    no warnings 'redefine';
    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Linux::child_snapshot =
      sub { $clock->move(1); return { kind => 'snapshot', children => [] } };
    local *Test::Mutation::Pool::Posix::_wait         = sub { $clock->move(1); return ( $pid, 0 ) };
    local *Test::Mutation::Pool::Posix::_reap_adopted = sub { die 'child observation failed' };
    ## use critic
    is $read->( $clock, 1 ),       $timeout, 'a snapshot finishing at the deadline reports expiration';
    is $reap->( $pid, $clock, 2 ), $timeout, 'an exact wait finishing at the deadline reports expiration';
    is $batch->( [], $clock, 3 ), { kind => 'continued' },        'an empty snapshot completes its batch';
    is $cleanup->(), { kind => 'failed', error => Errno::EIO() }, 'an interrupted observation reports an I/O failure';
};

subtest 'a descendant cleanup errno crosses the supervisor boundary' => sub {
    no warnings 'redefine';
    local *Test::Mutation::Pool::Linux::adopt         = sub { return 1 };              ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_supervise    = sub { return [ 1, 0, 0 ] };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_reap_adopted = sub {                          ## no critic (Variables::ProtectPrivateVars)
        return { kind => 'failed', error => Errno::EPERM() };
    };
    my $process = Test::Mutation::Pool::Posix::start( sub { POSIX::_exit(0) }, [] );
    my $error   = dies { Test::Mutation::Pool::Posix::finish( TerminalFrame::arrived($process) ) };
    my $reason  = do { local $! = Errno::EPERM(); "$!" };

    is $error, object { call id => 'process-wait-failed'; call message => match qr/\Q$reason\E/ },
      'the driver receives the typed cleanup reason from one terminal reply';
    is waitpid( $process->{pid}, POSIX::WNOHANG() ), -1, 'the failed cleanup left no supervisor child';
};

subtest 'a descendant cleanup errno does not replace the primary failure' => sub {
    no warnings 'redefine';
    local *Test::Mutation::Pool::Linux::adopt         = sub { return 1 };                            ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_supervise    = sub { return [ 0, 0, Errno::ENOENT() ] };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_reap_adopted = sub {                                        ## no critic (Variables::ProtectPrivateVars)
        return { kind => 'failed', error => Errno::EPERM() };
    };
    my $process = Test::Mutation::Pool::Posix::start( sub { POSIX::_exit(0) }, [] );
    my $error   = dies { Test::Mutation::Pool::Posix::finish( TerminalFrame::arrived($process) ) };
    my $reason  = do { local $! = Errno::ENOENT(); "$!" };

    is $error, object { call id => 'process-unstartable'; call message => match qr/\Q$reason\E/ },
      'the driver receives the primary failure from one terminal reply';
    is waitpid( $process->{pid}, POSIX::WNOHANG() ), -1, 'the primary failure left no supervisor child';
};

subtest 'a descendant cleanup failure withholds the status of a failing command' => sub {
    no warnings 'redefine';
    local *Test::Mutation::Pool::Linux::adopt         = sub { return 1 };                ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_supervise    = sub { return [ 1, 0, 256 ] };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_reap_adopted = sub {                            ## no critic (Variables::ProtectPrivateVars)
        return { kind => 'failed', error => Errno::EPERM() };
    };
    my $process = Test::Mutation::Pool::Posix::start( sub { POSIX::_exit(0) }, [] );
    my $error   = dies { Test::Mutation::Pool::Posix::finish( TerminalFrame::arrived($process) ) };
    my $reason  = do { local $! = Errno::EPERM(); "$!" };

    is $error, object { call id => 'process-wait-failed'; call message => match qr/\Q$reason\E/ },
      'a failing test result cannot count as a detection while a descendant survives';
    is waitpid( $process->{pid}, POSIX::WNOHANG() ), -1, 'the failed cleanup left no supervisor child';
};

done_testing;

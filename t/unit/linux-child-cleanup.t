use v5.36;
use Test2::V0;
use Errno ();
use POSIX ();
use lib 't/lib';
use Capability;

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
    my $clock  = Local::BoundaryClock->new;
    my $sleeps = 0;
    no warnings qw(once redefine);
    local *Test::Mutation::Pool::Linux::child_presence = sub { return { kind => 'present' } };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Linux::child_snapshot = sub {                                    ## no critic (Variables::ProtectPrivateVars)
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

subtest 'a descendant cleanup errno crosses the supervisor boundary' => sub {
    no warnings 'redefine';
    local *Test::Mutation::Pool::Linux::adopt         = sub { return 1 };              ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_supervise    = sub { return [ 1, 0, 0 ] };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_reap_adopted = sub {                          ## no critic (Variables::ProtectPrivateVars)
        return { kind => 'failed', error => Errno::EPERM() };
    };
    my $process = Test::Mutation::Pool::Posix::start( sub { POSIX::_exit(0) }, [] );
    my $error   = dies { Test::Mutation::Pool::Posix::finish($process) };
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
    my $error   = dies { Test::Mutation::Pool::Posix::finish($process) };
    my $reason  = do { local $! = Errno::ENOENT(); "$!" };

    is $error, object { call id => 'process-unstartable'; call message => match qr/\Q$reason\E/ },
      'the driver receives the primary failure from one terminal reply';
    is waitpid( $process->{pid}, POSIX::WNOHANG() ), -1, 'the primary failure left no supervisor child';
};

subtest 'a descendant cleanup errno does not replace a command failure' => sub {
    no warnings 'redefine';
    local *Test::Mutation::Pool::Linux::adopt         = sub { return 1 };                ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_supervise    = sub { return [ 1, 0, 256 ] };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_reap_adopted = sub {                            ## no critic (Variables::ProtectPrivateVars)
        return { kind => 'failed', error => Errno::EPERM() };
    };
    my $process = Test::Mutation::Pool::Posix::start( sub { POSIX::_exit(0) }, [] );

    is Test::Mutation::Pool::Posix::finish($process), { status => 256, requested => 0 },
      'the driver receives the command status from one terminal reply';
    is waitpid( $process->{pid}, POSIX::WNOHANG() ), -1, 'the command failure left no supervisor child';
};

done_testing;

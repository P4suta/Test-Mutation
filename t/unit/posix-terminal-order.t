use v5.36;
use Test2::V0;
use Errno      ();
use IO::Select ();
use POSIX      ();
use Socket     ();
use lib 't/lib';
use Capability;
use Test::Mutation::Pool::Posix;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the POSIX terminal protocol uses local sockets' );

my $reply = Test::Mutation::Pool::Posix->can('_reply');
my $serve = Test::Mutation::Pool::Posix->can('_serve');
Test::Mutation::Pool::Posix::Lifecycle::transition( Test::Mutation::Pool::Posix::Lifecycle::initial(),
    { type => 'partitioned', custody => 0 } );
my $transition = Test::Mutation::Pool::Posix::Lifecycle->can('transition');
for my $custody ( 0, 1 ) {
    socketpair my $driver, my $supervisor, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create ordered terminal socket: $!";
    syswrite( $driver, 'S' ) == 1 or die "send ordered START: $!";
    my @event;
    no warnings 'redefine';
    local *POSIX::setsid                                      = sub { return $$ };
    local *Test::Mutation::Pool::Posix::Lifecycle::transition = sub ( $state, $next ) {    ## no critic (Variables::ProtectPrivateVars)
        push @event, $next->{type};
        return $transition->( $state, $next );
    };
    local *Test::Mutation::Pool::Posix::_supervise = sub ( $channel, $command, $streams, $linux ) {    ## no critic (Variables::ProtectPrivateVars)
        push @event, 'supervise-effect';
        return [ 1, 0, 0 ];
    };
    local *Test::Mutation::Pool::Posix::_signal_group = sub { push @event, 'late-cleanup'; return };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_reap_adopted = sub (@arguments) {                              ## no critic (Variables::ProtectPrivateVars)
        push @event, 'cleanup-attempt';
        if ( my $retry = $arguments[2] ) {
            is $retry->(), 1, 'a cleanup retry retains its current custody';
            push @event, 'retry-effect';
        }
        push @event, 'cleanup-effect';
        return { kind => 'drained' };
    };
    local *Test::Mutation::Pool::Posix::_reply = sub ( $channel, $kind, @value ) {                      ## no critic (Variables::ProtectPrivateVars)
        push @event, $kind == 3 ? 'ready-effect' : 'terminal-effect';
        return $reply->( $channel, $kind, @value );
    };
    $serve->( $supervisor, sub { die "an ordered fixture started a command\n" }, [], $custody );
    my @cleanup =
      $custody
      ? qw(cleanup-attempt cleanup-retry retry-effect cleanup-effect cleanup-drained)
      : qw(cleanup-unavailable);
    is \@event,
      [
        'partitioned',    'ready-effect', 'start',           'supervise-effect',
        'command-reaped', @cleanup,       'terminal-effect', 'reply-sent'
      ],
      "production effects advance the lifecycle in order with custody $custody";
    my $count = sysread $driver, my $frames, 12;
    is $count, 12, "READY and one terminal frame were published with custody $custody";
    is [ map { ( unpack 'CCN', substr $frames, $_, 6 )[0] } 0, 6 ], [ 3, 1 ],
      "the two frames have distinct protocol roles with custody $custody";
    close $supervisor or die "close ordered supervisor: $!";
    close $driver     or die "close ordered driver: $!";
}

subtest 'a failed terminal effect does not record a reply' => sub {
    socketpair my $driver, my $supervisor, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create failed terminal socket: $!";
    syswrite( $driver, 'S' ) == 1 or die "send failed terminal START: $!";
    my @event;
    no warnings 'redefine';
    local *POSIX::setsid                                      = sub { return $$ };
    local *Test::Mutation::Pool::Posix::Lifecycle::transition = sub ( $state, $next ) {    ## no critic (Variables::ProtectPrivateVars)
        push @event, $next->{type};
        return $transition->( $state, $next );
    };
    local *Test::Mutation::Pool::Posix::_supervise = sub {                                 ## no critic (Variables::ProtectPrivateVars)
        push @event, 'supervise-effect';
        return [ 1, 0, 0 ];
    };
    local *Test::Mutation::Pool::Posix::_reply = sub ( $channel, $kind, @value ) {         ## no critic (Variables::ProtectPrivateVars)
        push @event, $kind == 3 ? 'ready-effect' : 'terminal-effect';
        return 0 unless $kind == 3;
        return $reply->( $channel, $kind, @value );
    };

    $serve->( $supervisor, sub { die "a failed terminal fixture started a command\n" }, [], 0 );
    is \@event,
      [qw(partitioned ready-effect start supervise-effect command-reaped cleanup-unavailable terminal-effect)],
      'reply-sent follows a successful terminal write';
    close $supervisor or die "close failed terminal supervisor: $!";
    close $driver     or die "close failed terminal driver: $!";
};

subtest 'a terminal authorization is consumed by its first effect' => sub {
    my $state = Test::Mutation::Pool::Posix::Lifecycle::initial();
    for my $event ( { type => 'partitioned', custody => 0 }, { type => 'start' }, { type => 'command-reaped' } ) {
        $state = $transition->( $state, $event )->{state};
    }
    my $owner   = Test::Mutation::Pool::Posix->can('_lifecycle_owner')->($state);
    my $publish = Test::Mutation::Pool::Posix->can('_publish_terminal');
    my $replies = 0;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_reply = sub {    ## no critic (Variables::ProtectPrivateVars)
        die 'duplicate terminal reply' if $replies++;
        is $owner->{state}{phase}, 'terminal', 'the effect observes the committed terminal transition';
        is $publish->( undef, $owner, 'cleanup-unavailable', [ 1, 0, 0 ] ), undef,
          'a nested publication cannot consume the same authorization';
        return 1;
    };

    is $publish->( undef, $owner, 'cleanup-unavailable', [ 1, 0, 0 ] ), 1,
      'the cleaning authorization publishes one terminal frame';
    is $publish->( undef, $owner, 'cleanup-unavailable', [ 1, 0, 0 ] ), undef,
      'the consumed authorization cannot publish another frame';
    is $replies,               1,        'one effect reaches the terminal channel';
    is $owner->{state}{phase}, 'closed', 'the effect owner retains the closed lifecycle';
};

subtest 'the session exit reflects both attempt outcome and terminal phase' => sub {
    my $session_exit = Test::Mutation::Pool::Posix->can('_session_exit');
    my $closed       = Test::Mutation::Pool::Posix->can('_lifecycle_owner')->(
        {
            phase            => 'closed',
            custody          => 0,
            direct_reaped    => 1,
            terminal_replies => 1,
        }
    );
    my $running = Test::Mutation::Pool::Posix->can('_lifecycle_owner')->(
        {
            phase            => 'running',
            custody          => 0,
            direct_reaped    => 0,
            terminal_replies => 0,
        }
    );

    is $session_exit->( { value => 1 }, $closed ), 0, 'a completed terminal effect permits a clean session exit';
    is $session_exit->( { error => "injected session failure\n" }, $closed ), 127,
      'an exception remains visible after terminal state';
    is $session_exit->( { value => 1 }, $running ), 127,
      'a returned attempt cannot bypass an incomplete terminal phase';
    for my $case ( [ [], $closed ], [ { value => 0 }, $closed ], [ { value => 1 }, {} ], [ { value => 1 }, [] ] ) {
        is warnings { is $session_exit->(@$case), 127, 'an incomplete attempt or lifecycle fails the session' },
          [], 'rejecting an incomplete session does not dereference a missing state';
    }
};

subtest 'an unavailable or unexpected session identity cannot publish readiness' => sub {
    for my $session ( undef, $$ + 1 ) {
        my @frames;
        no warnings 'redefine';
        local *POSIX::setsid = sub {
            $! = Errno::EPERM();    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return $session;
        };
        local *Test::Mutation::Pool::Posix::_reply = sub ( $channel, @frame ) {    ## no critic (Variables::ProtectPrivateVars)
            push @frames, \@frame;
            return 1;
        };
        local *Test::Mutation::Pool::Posix::_receive = sub { die 'unexpected START wait' };    ## no critic (Variables::ProtectPrivateVars)
        is $serve->( undef, sub { die 'unexpected command' }, [], 0 ), 1,
          'the failed startup report reaches the driver';
        is \@frames, [ [ 0, 0, Errno::EPERM() ] ], 'a missing session identity returns exactly one failure';
    }
};

subtest 'an abort after READY leaves the session before command startup' => sub {
    socketpair my $driver, my $session, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "startup socket: $!";
    syswrite( $driver, 'A' ) == 1 or die "abort startup: $!";
    no warnings 'redefine';
    local *POSIX::setsid                           = sub { return $$ };
    local *Test::Mutation::Pool::Posix::_supervise = sub { die 'unexpected command supervision' };    ## no critic (Variables::ProtectPrivateVars)
    is $serve->( $session, sub { die 'unexpected command' }, [], 0 ), undef, 'only START releases the command';
};

subtest 'a command startup failure survives successful descendant cleanup' => sub {
    socketpair my $driver, my $session, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "terminal socket: $!";
    syswrite( $driver, 'S' ) == 1 or die "start session: $!";
    my @events;
    no warnings 'redefine';
    local *POSIX::setsid = sub { return $$ };
    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_supervise            = sub { return [ 0, 0, Errno::ENOENT() ] };
    local *Test::Mutation::Pool::Posix::_reap_adopted         = sub { return { kind => 'drained' } };
    local *Test::Mutation::Pool::Posix::Lifecycle::transition = sub ( $state, $event ) {
        push @events, $event->{type};
        return $transition->( $state, $event );
    };
    ## use critic
    is $serve->( $session, sub { die 'unexpected command' }, [], 1 ), 1, 'the primary error is published successfully';
    is \@events, [qw(partitioned start failure cleanup-failed reply-sent)],
      'a drained session cannot report an unstarted command as reaped';
    my $frames = q{};
    sysread $driver, $frames, 12 if IO::Select->new($driver)->can_read(0);
    is $frames, pack( 'CCNCCN', 3, 1, 0, 0, 0, Errno::ENOENT() ), 'READY precedes the original startup failure';
};

subtest 'only a matching action advances a live lifecycle' => sub {
    my $advance = Test::Mutation::Pool::Posix->can('_advance_lifecycle');
    my $initial = Test::Mutation::Pool::Posix::Lifecycle::initial();
    my $guard   = { state => $initial };
    is $advance->( $guard, 'partitioned', 'begin-cleanup', custody => 0 ), undef,
      'a transition for another effect cannot grant authority';
    ref_is $guard->{state}, $initial, 'an unperformed effect retains the prior state';
    for my $inactive ( {}, [] ) {
        is $advance->( $inactive, 'start', 'start-command' ), undef, 'a missing state cannot advance';
    }
};

done_testing;

use v5.36;
use Test2::V0;
use POSIX  ();
use Socket ();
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
            $retry->();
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
    local *Test::Mutation::Pool::Posix::_reply = sub { $replies++; return 1 };    ## no critic (Variables::ProtectPrivateVars)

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
};

done_testing;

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
for my $custody ( 0, 1 ) {
    socketpair my $driver, my $supervisor, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
      or die "create ordered terminal socket: $!";
    syswrite( $driver, 'S' ) == 1 or die "send ordered START: $!";
    my @event;
    no warnings 'redefine';
    local *POSIX::setsid                           = sub { return $$ };
    local *Test::Mutation::Pool::Posix::_supervise = sub ( $channel, $command, $streams, $linux ) {    ## no critic (Variables::ProtectPrivateVars)
        push @event, 'command-reaped';
        push @event, 'cleanup' if !$linux;
        return [ 1, 0, 0 ];
    };
    local *Test::Mutation::Pool::Posix::_signal_group = sub { push @event, 'late-cleanup'; return };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Posix::_reap_adopted = sub {                                           ## no critic (Variables::ProtectPrivateVars)
        push @event, 'cleanup';
        return { kind => 'drained' };
    };
    local *Test::Mutation::Pool::Posix::_reply = sub ( $channel, $kind, @value ) {                      ## no critic (Variables::ProtectPrivateVars)
        push @event, $kind == 3 ? 'ready' : 'terminal';
        return $reply->( $channel, $kind, @value );
    };
    $serve->( $supervisor, sub { die "an ordered fixture started a command\n" }, [], $custody );
    is \@event, [qw(ready command-reaped cleanup terminal)],
      "cleanup precedes one terminal reply with custody $custody";
    my $count = sysread $driver, my $frames, 12;
    is $count, 12, "READY and one terminal frame were published with custody $custody";
    is [ map { ( unpack 'CCN', substr $frames, $_, 6 )[0] } 0, 6 ], [ 3, 1 ],
      "the two frames have distinct protocol roles with custody $custody";
    close $supervisor or die "close ordered supervisor: $!";
    close $driver     or die "close ordered driver: $!";
}

done_testing;

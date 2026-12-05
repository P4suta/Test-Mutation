use v5.36;
use Test2::V0;
use Errno       ();
use File::Temp  ();
use POSIX       ();
use Socket      ();
use Time::HiRes ();
use lib 't/lib';
use Capability;
use Test::Mutation::Pool::Posix;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the POSIX terminal protocol uses fork and local sockets' );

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

is fragmented_terminal(), { status => 9, requested => 1 }, 'finish reconstructs one fragmented terminal frame';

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

subtest 'a terminal read error retains its operating-system reason and reaps' => sub {
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    open my $write_only, '>', "$directory/write-only" or die "open write-only terminal: $!";
    my $pid = fork;
    die "fork read-error child: $!" unless defined $pid;
    POSIX::_exit(0) if !$pid;
    my $error = do {
        no warnings 'io';
        dies { Test::Mutation::Pool::Posix::finish( { pid => $pid, channel => $write_only } ) };
    };
    my $reason = do { local $! = Errno::EBADF(); "$!" };
    is $error, object { call id => 'process-wait-failed'; call message => match qr/\Q$reason\E/ },
      'the typed error retains the failed read reason';
    is waitpid( $pid, POSIX::WNOHANG() ), -1,              'finish reaped the exact supervisor after the read error';
    is 0 + $!,                            Errno::ECHILD(), 'the failed read left no child in driver custody';
};

subtest 'cleanup precedes the single terminal reply' => sub {
    my $reply = Test::Mutation::Pool::Posix->can('_reply');
    my $serve = Test::Mutation::Pool::Posix->can('_serve');
    for my $custody ( 0, 1 ) {
        socketpair my $driver, my $supervisor, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0
          or die "create ordered terminal socket: $!";
        syswrite( $driver, 'S' ) == 1 or die "send ordered START: $!";
        my @event;
        no warnings 'redefine';
        local *POSIX::setsid                              = sub { return $$ };
        local *Test::Mutation::Pool::Posix::_supervise    = sub { push @event, 'command-reaped'; return [ 1, 0, 0 ] }; ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_signal_group = sub { push @event, 'cleanup';        return };             ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_reap_adopted = sub { push @event, 'cleanup';        return };             ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_reply        = sub ( $channel, $kind, @value ) {                          ## no critic (Variables::ProtectPrivateVars)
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
};

done_testing;

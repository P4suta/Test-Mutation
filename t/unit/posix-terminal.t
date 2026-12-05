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

subtest 'a terminal read error retains its operating-system reason and reaps' => sub {
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    open my $write_only, '>', "$directory/write-only" or die "open write-only terminal: $!";
    my $pid = fork;
    die "fork read-error child: $!" unless defined $pid;
    POSIX::_exit(0) if !$pid;
    my $error = do {
        local $SIG{__WARN__} = sub ($message) {
            return if $message =~ /opened only for output/;
            warn $message;    ## no critic (ErrorHandling::RequireCarping)
        };
        dies { Test::Mutation::Pool::Posix::finish( { pid => $pid, channel => $write_only } ) };
    };
    my $reason = do { local $! = Errno::EBADF(); "$!" };
    is $error, object { call id => 'process-wait-failed'; call message => match qr/\Q$reason\E/ },
      'the typed error retains the failed read reason';
    is waitpid( $pid, POSIX::WNOHANG() ), -1,              'finish reaped the exact supervisor after the read error';
    is 0 + $!,                            Errno::ECHILD(), 'the failed read left no child in driver custody';
};

done_testing;

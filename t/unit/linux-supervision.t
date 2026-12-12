use v5.36;
use Test2::V0;
use Config     qw(%Config);
use Fcntl      qw(F_SETFD FD_CLOEXEC);
use File::Temp ();
use IO::Select ();
use POSIX      ();
use Socket     ();
use lib 't/lib';
use Capability;
use TerminalFrame;
use FixtureProcess qw(deliver_signal);
use Test::Mutation::Pool;
use Test::Mutation::Pool::Posix ();
use Test::Mutation::Signals     ();

Capability::need(
    'linux-subreaper',
    $^O eq 'linux' && $Config{longsize} == 8 && $Config{ptrsize} == 8 && $Config{archname} =~ /\A(?:x86_64|aarch64)-/,
    'kernel adoption requires Linux with an x86-64 or AArch64 LP64 Perl'
);

my $command = <<'PERL';
use v5.36;
use POSIX ();
my ( $shape, $finish, $descriptor ) = @ARGV;
open my $lifetime, '+<&=', $descriptor or die "open fixture socket: $!";
pipe my $ready, my $mark or die "create readiness pipe: $!";
my $child = fork // die "fork fixture: $!";
if ( !$child ) {
    close $ready or die $!;
    if ( $shape eq 'daemon' ) {
        my $session = POSIX::setsid();
        die "create fixture session: $!" unless defined $session && $session == $$;
        my $detached = fork // die "fork daemon: $!";
        POSIX::_exit(0) if $detached;
        alarm 20;
        select undef, undef, undef, 0.005 while getppid() == $session;
        die "daemon remained the session leader" unless getpgrp(0) == $session && $$ != $session;
    }
    else {
        alarm 20;
        setpgrp( 0, 0 ) or die "leave the command group: $!";
        die "child did not lead its own group" unless getpgrp(0) == $$;
    }
    close STDOUT or die $!;
    close STDERR or die $!;
    syswrite( $mark, 'R' ) == 1 or die "mark descendant ready: $!";
    close $mark or die $!;
    sysread $lifetime, my $release, 1;
    POSIX::_exit(0);
}
alarm 20;
close $mark or die $!;
my $count = sysread $ready, my $ack, 1;
die "descendant failed to detach" unless defined $count && $count == 1 && $ack eq 'R';
syswrite( $lifetime, 'R' ) == 1 or die "mark command ready: $!";
close $lifetime or die $!;
sleep 20 if $finish eq 'interruption';
print "1..1\nok 1\n";
PERL

sub ended ( $socket, $seconds ) {
    return 0 unless IO::Select->new($socket)->can_read($seconds);
    my $read = sysread $socket, my $unexpected, 1;
    die "read the descendant socket: $!" unless defined $read;
    return $read == 0;
}

my $directory = File::Temp::tempdir( CLEANUP => 1 );
subtest 'a pending parent interruption leaves the supervisor able to report the command status' => sub {
    my ( $reply, $failure );
    my $interrupted = dies {
        Test::Mutation::Signals::watch(
            sub {
                $SIG{TERM}->('TERM');
                my $process = Test::Mutation::Pool::Posix::start( sub { POSIX::_exit(7) }, [] );
                $failure = dies { $reply = Test::Mutation::Pool::Posix::finish( TerminalFrame::arrived($process) ) };
                Test::Mutation::Signals::check();
                return 1;
            }
        );
    };
    is $failure, undef, 'the supervisor sent its reply after collecting the command' or diag "$failure";
    is $reply, { status => 7 << 8, requested => 0 }, 'the real command retained its exit status';
    isa_ok $interrupted, ['Test::Mutation::Interrupted'], 'the parent still received the pending interruption';
    is $interrupted->signal, 'TERM', 'the parent delivered its original signal'
      if ref $interrupted eq 'Test::Mutation::Interrupted';
};

for my $shape (qw(group daemon)) {
    for my $finish (qw(exit interruption)) {
        subtest "$shape cleanup on $finish" => sub {
            socketpair my $observer, my $child_end, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "socketpair: $!";
            fcntl $observer,  F_SETFD, FD_CLOEXEC or die "protect the observer socket: $!";
            fcntl $child_end, F_SETFD, 0          or die "inherit the fixture socket: $!";
            my @queue = (
                {
                    command         => [ $^X, '-e', $command, $shape, $finish, fileno($child_end) ],
                    cwd             => $directory,
                    env             => {},
                    timeout         => 10,
                    output_limit    => 10_000,
                    stop_on_failure => 0,
                }
            );
            my ( $ready, $closed, $result );
            my $error = dies {
                Test::Mutation::Pool::run(
                    jobs => 2,
                    next => sub {
                        return shift @queue if @queue;
                        return              if $ready;
                        close $child_end or die "release the driver's copy of the fixture socket: $!";
                        IO::Select->new($observer)->can_read(10) or die "fixture did not start";
                        my $count = sysread $observer, my $ack, 1;
                        die "fixture did not become ready" unless defined $count && $count == 1 && $ack eq 'R';
                        $ready = 1;
                        deliver_signal('TERM') if $finish eq 'interruption';
                        return;
                    },
                    done => sub ( $task, $outcome ) {
                        $closed = ended( $observer, 0 );
                        $result = $outcome;
                        return;
                    },
                );
            };
            ok $ready, 'the descendant held its private socket after leaving the command group';
            if ( $finish eq 'interruption' ) {
                isa_ok $error, ['Test::Mutation::Interrupted'], 'the pool reports the interruption';
                is $error->signal, 'TERM', 'the original signal survives cleanup'
                  if ref $error eq 'Test::Mutation::Interrupted';
                $closed = ended( $observer, 0 );
            }
            else {
                is $error, undef, 'the pool returned normally';
                like $result, { passed => 1, exit => 0, signal => 0 }, 'the command kept its own successful result';
            }
            ok $closed, 'the descendant socket reached EOF before the pool completed';
            close $child_end if defined fileno $child_end;
            shutdown $observer, Socket::SHUT_WR();
            ok ended( $observer, 5 ), 'the descendant has exited after cooperative release';
        };
    }
}
done_testing;

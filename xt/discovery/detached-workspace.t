use v5.36;
use Test2::V0;
use Cwd              ();
use Fcntl            qw(:flock);
use File::Glob       ();
use File::Path       ();
use File::Temp       ();
use IO::Select       ();
use IO::Socket::UNIX ();
use Socket           ();
use lib 't/lib', 't/e2e/lib';
use Capability;
use Fixture qw(write_file);
use Test::Mutation::Pool;
use Test::Mutation::Workspace;

Capability::need( 'darwin', $^O eq 'darwin', 'the retained-workspace cases exercise macOS process supervision' );

my $test = <<'PERL';
use v5.36;
use Test::More tests => 1;
use IO::Select ();
use IO::Socket::UNIX ();
use POSIX ();
use Socket ();
use Sum;

if (mkdir $ENV{DETACHED_STARTED}) {
    pipe my $ready, my $mark or die "create readiness pipe: $!";
    my $child = fork // die "fork fixture: $!";
    if (!$child) {
        close $ready or POSIX::_exit(1);
        my $group = getpgrp(0);
        if ($ENV{DETACHED_SHAPE} eq 'group') {
            setpgrp(0, 0) && getpgrp(0) == $$ && $$ != $group or POSIX::_exit(1);
        } else {
            my $session = POSIX::setsid();
            POSIX::_exit(1) unless defined $session && $session == $$ && $session != $group;
            my $daemon = fork // POSIX::_exit(1);
            POSIX::_exit(0) if $daemon;
            POSIX::_exit(1) unless getpgrp(0) == $session && $$ != $session;
        }
        close STDIN;
        close STDOUT;
        close STDERR;
        my $peer = IO::Socket::UNIX->new(Type => Socket::SOCK_STREAM(), Peer => $ENV{DETACHED_SOCKET})
          or POSIX::_exit(1);
        syswrite($mark, 'R') == 1 or POSIX::_exit(1);
        close $mark or POSIX::_exit(1);
        my $control = IO::Select->new($peer);
        $control->can_read(30) or POSIX::_exit(1);
        my $read = sysread $peer, my $request, 1;
        POSIX::_exit(1) unless defined $read && $read == 1 && $request eq '?';
        syswrite($peer, '!') == 1 or POSIX::_exit(1);
        $control->can_read(30) or POSIX::_exit(1);
        $read = sysread $peer, $request, 1;
        POSIX::_exit(defined $read && $read == 0 ? 0 : 1);
    }
    close $mark or die "close readiness writer: $!";
    if ($ENV{DETACHED_SHAPE} eq 'daemon') {
        waitpid($child, 0) == $child && $? == 0 or die "the session leader failed";
    }
    IO::Select->new($ready)->can_read(8) or die "the detached child did not start";
    my $count = sysread $ready, my $ack, 1;
    defined $count && $count == 1 && $ack eq 'R' or die "the detached child failed before it was ready";
}
is Sum::add(4, 1), 5, 'addition';
PERL

sub reply ($peer) {
    return unless IO::Select->new($peer)->can_read(5);
    my $count = sysread $peer, my $byte, 1;
    return defined $count ? $byte : undef;
}

my $library = Cwd::abs_path('lib');
my $command = Cwd::abs_path('bin/mutation');
for my $shape (qw(group daemon)) {
    subtest "the workspace of a detached $shape is retained until its lease closes" => sub {
        my $base = Cwd::abs_path( File::Temp::tempdir( 'detached-XXXXXX', DIR => '/tmp', CLEANUP => 1 ) );
        my ( $project, $temporary ) = map { "$base/$_" } qw(project workspaces);
        File::Path::make_path($temporary);
        write_file( "$project/lib/Sum.pm", "package Sum;\nsub add { return \$_[0] + \$_[1] }\n1;\n" );
        write_file( "$project/t/sum.t",    $test );
        my $socket   = "$base/control";
        my $listener = IO::Socket::UNIX->new( Type => Socket::SOCK_STREAM(), Local => $socket, Listen => 1 )
          or die "listen on the private fixture socket: $!";
        my @tasks = (
            {
                command =>
                  [ $^X, "-I$library", $command, 'run', '--jobs', '1', '--no-cache', '--baseline-timeout', '10' ],
                cwd             => $project,
                timeout         => 20,
                output_limit    => 65536,
                stop_on_failure => 0,
                capture         => 1,
                env             => {
                    TMPDIR           => $temporary,
                    DETACHED_SHAPE   => $shape,
                    DETACHED_SOCKET  => $socket,
                    DETACHED_STARTED => "$base/started",
                },
            }
        );
        my $run;
        Test::Mutation::Pool::run(
            jobs => 1,
            next => sub { shift @tasks },
            done => sub ( $task, $result ) { $run = $result; return }
        );
        is [ $run->@{qw(exit signal timed_out)} ], [ 5, 0, 0 ], 'the CLI reports an environment failure'
          or diag $run->{errors}, $run->{output};

        my @retained = File::Glob::bsd_glob("$temporary/mutation-*");
        is scalar @retained, 1, 'one workspace remains';
        if ( my ($held) = @retained ) {
            like $run->{errors},
              qr/^mutation: cannot confirm release of the original process lease, so the workspace remains at \Q$held\E$/m,
              'the diagnostic names the exact retained workspace';
            open my $lease, '<:raw', "$held/processes" or die "open original lease: $!";
            ok !flock( $lease, LOCK_EX | LOCK_NB ), 'the detached process holds the original lease';
            close $lease or die "close lease probe: $!";
        }

        local $SIG{PIPE} = 'IGNORE';
        ok scalar( IO::Select->new($listener)->can_read(3) ), 'the detached process connects to its private socket'
          or return;
        my $observer = $listener->accept or die "accept the detached process: $!";
        is syswrite( $observer, '?' ), 1,   'the observer asks the escaped process for a reply';
        is reply($observer),           '!', 'the escaped process responds after the CLI has exited';
        shutdown $observer, Socket::SHUT_WR() or die "release the fixture: $!";
        is reply($observer), q{}, 'the escaped process closes its socket after cooperative release';
        local $ENV{TMPDIR} = $temporary;
        my $next = Test::Mutation::Workspace::acquire($project);
        ok !-e $retained[0],  'the next acquisition reclaims the original workspace' if @retained;
        ok $next->release(0), 'the following workspace also closes';
    };
}
done_testing;

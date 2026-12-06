use v5.36;
use Test2::V0;
use lib 't/lib';
use Capability;
use Config     qw(%Config);
use Fcntl      qw(LOCK_EX LOCK_NB LOCK_SH);
use File::Temp ();
use POSIX      ();
use Test::Mutation::Report::Publication;
use BoundedWorkerProtocol qw(await_worker_start bounded_workers_available run_bounded_workers);

sub take ( $path, $mode ) {
    my $attempt = Test::Mutation::Report::Publication::directory_lock( $path, $mode | LOCK_NB, $path );
    die $attempt->{error} if $attempt->{outcome} eq 'Failed';
    return $attempt->{outcome} eq 'Acquired' ? $attempt->{lock} : undef;
}

sub release ( $lock, $path ) {
    return Test::Mutation::Report::Publication::release_lock( $lock, $path );
}

if ( @ARGV && $ARGV[0] eq 'writer' ) {
    my $lock  = take( $ARGV[1], LOCK_EX );
    my $reply = $lock ? "locked\n" : "busy\n";
    die "write lock reply: $!" if syswrite( STDOUT, $reply ) != length($reply);
    await_worker_start();
    POSIX::_exit(0);
}

if ( @ARGV && $ARGV[0] eq 'thread-clone' ) {
    require threads;
    require Scalar::Util;
    my $writer = take( $ARGV[1], LOCK_EX ) or die "no writer";
    release( $writer, $ARGV[1] ) if $ARGV[2] eq 'released';
    my $copy = threads->create( sub { return Scalar::Util::blessed($writer) } )->join;
    POSIX::_exit( defined $copy ? 1 : 0 );
}

my $directory = File::Temp::tempdir( CLEANUP => 1 );
my $other     = File::Temp::tempdir( CLEANUP => 1 );

{
    my $reader = take( $directory,     LOCK_SH );
    my $alias  = take( "$directory/.", LOCK_SH );
    ok $reader && $alias, 'readers share the same directory through different paths';
    ok !take( $directory, LOCK_EX ), 'a writer waits for the readers';
    ok take( $other,      LOCK_EX ), 'a second directory can publish independently';
    release( $reader, $directory );
    ok !take( $directory, LOCK_EX ), 'the last reader still excludes writers';
    release( $alias, $directory );
}

like dies {
    my $writer = take( $directory, LOCK_EX ) or die "no writer";
    die "staged report failed";
}, qr/staged report failed/, 'the staged write can fail while holding the lock';

subtest 'a bounded process observes publication locks' => sub {
    if ( $^O eq 'MSWin32' ) {
        return
          unless Capability::has(
            'perl-threads',
            bounded_workers_available(),
            'bounded workers require Perl interpreter threads on Windows'
          );
    }
    my $worker = run_bounded_workers(
        workers => [
            {
                command => [ $^X, '-It/lib', '-Ilib', '-Iblib/arch', __FILE__, 'writer', $directory ],
                input   => "release\n",
            }
        ],
        output_limit   => 1_024,
        timeout        => 30,
        before_release => sub {
            ok !take( "$directory/.", LOCK_EX ), 'the other process excludes a second writer';
            ok !take( $directory,     LOCK_SH ), 'the other process excludes readers';
        },
    )->[0];
    is $worker->{stdout}, "locked\n", 'a new process can publish after an exception releases the writer';
    is [ $worker->@{qw(exit signal overflowed timed_out cleanup_errors stderr)} ], [ 0, 0, 0, 0, [], q{} ],
      'the bounded child exits without running Perl destructors';
    ok take( $directory, LOCK_EX ), 'the operating system released the abandoned lock';
    opendir my $dir, $directory or die "open the directory: $!";
    is [ sort readdir $dir ], [qw(. ..)], 'locking leaves no file in the measured directory';
    closedir $dir or die "close the directory: $!";
};

subtest 'a forked child keeps an inherited kernel lock alive until exit' => sub {
    return if !Capability::has( 'posix-processes', $^O ne 'MSWin32', 'the test needs native fork inheritance' );
    my $inherited = File::Temp::tempdir( CLEANUP => 1 );
    my $lock      = take( $inherited, LOCK_EX );
    pipe my $reader, my $writer or die "create inherited lock pipe: $!";
    my $pid = fork;
    die "fork inherited lock holder: $!" unless defined $pid;
    if ( !$pid ) {
        close $writer or die "close inherited lock writer: $!";
        my $size = sysread $reader, my $byte, 1;
        POSIX::_exit( defined $size && $size == 1 ? 0 : 1 );
    }
    close $reader or die "close inherited lock reader: $!";
    release( $lock, $inherited );
    ok !take( $inherited, LOCK_EX ), 'the inherited descriptor retains the kernel lock after parent release';
    my $written = syswrite $writer, q{.};
    die "release inherited lock holder: $!" unless defined $written && $written == 1;
    close $writer or die "close inherited lock release: $!";
    waitpid $pid, 0;
    is $?, 0, 'the inherited lock holder exits after release';
    my $next = take( $inherited, LOCK_EX );
    ok $next, 'a new process authority can acquire the lock after child exit';
    release( $next, $inherited );
};

subtest 'a second Perl interpreter retains no Windows report handle' => sub {
    return unless Capability::has( 'windows-native', $^O eq 'MSWin32',     'Windows native handles' );
    return unless Capability::has( 'perl-threads',   $Config{useithreads}, 'Perl interpreter threads are unavailable' );
    for my $state (qw(live released)) {
        my @command = ( $^X, '-It/lib', '-Ilib', '-Iblib/arch', __FILE__, 'thread-clone', $directory, $state );
        system {$^X} @command;
        is $?, 0, "a second interpreter receives no $state publication capability";
    }
};

done_testing;

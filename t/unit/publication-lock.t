use v5.36;
use Test2::V0;
use lib 't/lib';
use Capability;
use Config     qw(%Config);
use Fcntl      qw(LOCK_EX LOCK_NB LOCK_SH);
use File::Temp ();
use IPC::Open2 ();
use POSIX      ();
use Test::Mutation::Report::Publication;

if ( @ARGV && $ARGV[0] eq 'writer' ) {
    my $lock = Test::Mutation::Report::Publication::directory_lock( $ARGV[1], LOCK_EX | LOCK_NB, $ARGV[1] );
    binmode STDOUT, ':raw' or die "set the reply mode: $!";
    STDOUT->autoflush(1);
    print $lock ? "locked\n" : "busy\n";
    scalar <STDIN>;
    POSIX::_exit(0);
}

my $directory = File::Temp::tempdir( CLEANUP => 1 );
my $other     = File::Temp::tempdir( CLEANUP => 1 );

sub take ( $path, $mode ) {
    return Test::Mutation::Report::Publication::directory_lock( $path, $mode | LOCK_NB, $path );
}

my $reader = take( $directory,     LOCK_SH );
my $alias  = take( "$directory/.", LOCK_SH );
ok $reader && $alias, 'readers share the same directory through different paths';
ok !take( $directory, LOCK_EX ), 'a writer waits for the readers';
ok take( $other,      LOCK_EX ), 'a second directory can publish independently';
close $reader or die "close the first reader: $!";
ok !take( $directory, LOCK_EX ), 'the last reader still excludes writers';
close $alias or die "close the second reader: $!";

like dies {
    my $writer = take( $directory, LOCK_EX ) or die "no writer";
    die "staged report failed";
}, qr/staged report failed/, 'the staged write can fail while holding the lock';

my $pid = IPC::Open2::open2( my $reply, my $command, $^X, '-Ilib', '-Iblib/arch', __FILE__, 'writer', $directory );
is scalar <$reply>, "locked\n", 'a new process can publish after an exception releases the writer';
ok !take( "$directory/.", LOCK_EX ), 'the other process excludes a second writer';
ok !take( $directory,     LOCK_SH ), 'the other process excludes readers';
print {$command} "release\n" or die "signal the child: $!";
close $command               or die "end the child command: $!";
close $reply                 or die "close the child reply: $!";
is waitpid( $pid, 0 ), $pid, 'the child exited without running Perl destructors';
ok take( $directory, LOCK_EX ), 'the operating system released the abandoned lock';
opendir my $dir, $directory or die "open the directory: $!";
is [ sort readdir $dir ], [qw(. ..)], 'locking leaves no file in the measured directory';
closedir $dir or die "close the directory: $!";

subtest 'a second Perl interpreter retains no Windows report handle' => sub {
    return unless Capability::has( 'windows-native', $^O eq 'MSWin32',     'Windows native handles' );
    return unless Capability::has( 'perl-threads',   $Config{useithreads}, 'Perl interpreter threads are unavailable' );
    require threads;
    require Scalar::Util;
    my $writer = take( $directory, LOCK_EX );
    my $guard  = tied *{$writer};
    my $copy   = threads->create( sub { return Scalar::Util::blessed($guard) } )->join;
    is $copy, undef, 'a second interpreter cannot close handles from the first';
    ok !take( $directory, LOCK_SH ), 'the writer still holds its lock after the other interpreter exits';
    ok close($writer),               'the creating interpreter owns both handles until it closes them';
};

done_testing;

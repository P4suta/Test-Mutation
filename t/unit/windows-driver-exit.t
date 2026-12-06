use v5.36;
use Test2::V0;
use Cwd         ();
use File::Temp  ();
use Time::HiRes ();
use lib 't/lib';
use Capability;
use FixtureProcess qw(observe_exit);

Capability::need( 'windows-native', $^O eq 'MSWin32', 'Windows job objects require native Windows' );
require Win32::Process;
require Test::Mutation::Pool::Windows;

my $dir = File::Temp::tempdir( CLEANUP => 1 );

sub script ( $name, $body ) {
    my $file = "$dir/$name.pl";
    open my $out, '>', $file or die $!;
    print {$out} $body or die $!;
    close $out         or die $!;
    return $file;
}

my $hold = <<'PERL';
use Time::HiRes ();
my $until = Time::HiRes::time() + 15;
Time::HiRes::sleep(0.01) while -e $ARGV[-1] && Time::HiRes::time() < $until;
PERL
my $publish_pid = <<'PERL';
open my $file, '>', $pid_file or die $!;
print {$file} "$$\n" or die $!;
close $file or die $!;
open my $ready, '>', "$pid_file.ready" or die $!;
close $ready or die $!;
PERL
my $child = script( 'child', <<'PERL' . $publish_pid . $hold );
%ENV = ();
my $pid_file = $ARGV[0];
PERL
my $root = script( 'root', <<'PERL' . $publish_pid . $hold );
my ($child, $child_pid, $pid_file, $lease) = @ARGV;
system(1, $^X, $child, $child_pid, $lease) > 0 or die $!;
PERL
my $driver = script( 'driver', <<'PERL' );
use v5.36;
use Test::Mutation::Pool;
my $cwd = shift;
my @tasks = ({ command => [$^X, @ARGV], env => {}, cwd => $cwd, timeout => 15, output_limit => 1000, stop_on_failure => 0 });
Test::Mutation::Pool::run(jobs => 1, next => sub { shift @tasks }, done => sub { return });
PERL
my @files = ( "$dir/child.pid", "$dir/root.pid" );
my $lease = "$dir/live";
open my $live, '>', $lease or die "open $lease: $!";
close $live or die "close $lease: $!";
my $supervisor;
my @waiters;

END {
    unlink $lease if defined $lease && -e $lease;
    if ( $supervisor && !$supervisor->Wait(2000) ) {
        $supervisor->Kill(1);
        $supervisor->Wait(2000);
    }
    $_->(2000) for @waiters;
}
my $command =
  Test::Mutation::Pool::Windows::command_line( [ $^X, '-Mblib', $driver, $dir, $root, $child, @files, $lease ] );
ok Win32::Process::Create( $supervisor, $^X, $command, 0, 0, Cwd::getcwd() ), 'the test driver started'
  or bail_out "driver failed to start: $^E";
my $until = Time::HiRes::time() + 10;
Time::HiRes::sleep(0.01) while ( grep { !-e "$_.ready" } @files ) && Time::HiRes::time() < $until;
for my $file (@files) {
    -e "$file.ready" or die "the job member did not publish its PID in $file\n";
    my $wait = observe_exit($file);
    ok !$wait->(0), 'the observed job member is running before the driver exits';
    push @waiters, $wait;
}
ok $supervisor->Kill(1),    'Windows ended the driver without running Perl cleanup';
ok $supervisor->Wait(2000), 'the driver exited';
ok $_->(2000),              'a member of the job exited after its last job handle closed' for @waiters;

done_testing;

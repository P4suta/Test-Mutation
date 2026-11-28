use v5.36;
use Test2::V0;
use File::Temp  ();
use Time::HiRes ();

plan skip_all => 'Windows job objects require native Windows' unless $^O eq 'MSWin32';
require Win32::Process;

my $dir = File::Temp::tempdir( CLEANUP => 1 );

sub script ( $name, $body ) {
    my $file = "$dir/$name.pl";
    open my $out, '>', $file or die $!;
    print {$out} $body or die $!;
    close $out         or die $!;
    return $file;
}

my $child = script( 'child', <<'PERL' );
%ENV = ();
open my $file, '>', $ARGV[0] or die $!;
print {$file} "$$\n";
close $file or die $!;
sleep 15;
PERL
my $root = script( 'root', <<'PERL' );
my ($child, $child_pid, $root_pid) = @ARGV;
system(1, $^X, $child, $child_pid) > 0 or die $!;
open my $file, '>', $root_pid or die $!;
print {$file} "$$\n";
close $file or die $!;
sleep 15;
PERL
my $driver = script( 'driver', <<'PERL' );
use v5.36;
use Test::Mutation::Pool;
my $cwd = shift;
my @tasks = ({ command => [$^X, @ARGV], env => {}, cwd => $cwd, timeout => 15, output_limit => 1000, stop_on_failure => 0 });
Test::Mutation::Pool::run(jobs => 1, next => sub { shift @tasks }, done => sub { return });
PERL
my @files = ( "$dir/child.pid", "$dir/root.pid" );
my $pid   = system( 1, $^X, '-Mblib', $driver, $dir, $root, $child, @files );
ok $pid > 0, 'the test driver started' or bail_out 'driver failed to start';
my @processes;

sub observed ($id) {
    Win32::Process::Open( my $p, $id, 0 ) or die "open process $id: $^E";
    push @processes, $p;
    return $p;
}

END {
    for my $p (@processes) {
        $p->Kill(1) unless $p->Wait(0);
        $p->Wait(2000);
    }
}
my $supervisor = observed($pid);
my $until      = Time::HiRes::time() + 10;
Time::HiRes::sleep(0.01) while ( grep { !-s $_ } @files ) && Time::HiRes::time() < $until;
my @family;
for my $file (@files) {
    open my $in, '<', $file or die "open $file: $!";
    my $id = readline $in;
    close $in or die $!;
    push @family, observed($id);
}
ok $supervisor->Kill(1),    'Windows ended the driver without running Perl cleanup';
ok $supervisor->Wait(2000), 'the driver exited';
ok $_->Wait(2000),          'a member of the job exited after its last job handle closed' for @family;

done_testing;

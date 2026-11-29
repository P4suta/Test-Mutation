use v5.36;
use Test2::V0;
use Cwd        ();
use Encode     ();
use File::Temp ();
use lib 't/e2e/lib', 't/lib';
use Capability;
use Fixture qw(write_file);
use Test::Mutation::Record;
use Test::Mutation::Runner;
use Test::Mutation::Workspace;
use Test::Mutation::Witness;

Capability::need( 'windows-native', $^O eq 'MSWin32', 'the Windows pool passes native handles' );
require Win32;
my $page = 'cp' . Win32::GetACP();
my ($name) = grep { defined } map {
    eval { Encode::encode( $page, $_, Encode::FB_CROAK() | Encode::LEAVE_SRC() ) }
} chr(0x6e2c) . chr(0x5b9a), chr(0xe9), chr(0x3b1);
my $base =
  Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) ) . q{/} . ( $name // 'test' ) . ' measurement [records] archive';
mkdir $base           or die "create measurement directory: $!";
mkdir "$base/project" or die "create project: $!";
mkdir "$base/tmp"     or die "create temp: $!";
local @ENV{qw(TMP TEMP TMPDIR)} = ("$base/tmp") x 3;
my $workspace = Test::Mutation::Workspace::acquire("$base/project");
my $run       = { workspace => $workspace };
Test::Mutation::Runner::_prepare_work($run);    ## no critic (Subroutines::ProtectPrivateSubs)
my $work   = $run->{work};
my $module = write_file(
    "$base/Observed.pm",
    Test::Mutation::Witness::insert(
        "package Observed; sub answer { 31 } 1;\n",
        0, $run->{generation}, 0, "$work/records", 5
    )
);
my $child = write_file( "$base/child.pl", <<'PERL' );
my ($target_perl, $module) = @ARGV;
%ENV = ();
system {$target_perl} $target_perl, '-e', 'require shift; exit(Observed::answer() == 31 ? 0 : 1)', $module;
exit($? >> 8);
PERL
my @directories;

for my $number ( 1, 2 ) {
    my $task = "$work/tmp/$number";
    mkdir $task or die "create task: $!";
    my $directory = "$work/records/" . join( '-', ( stat $task )[ 0, 1 ] );
    mkdir $directory or die "create records: $!";
    push @directories, $directory;
    my ( $owner, $handle ) = Test::Mutation::Witness::native_handle($task);
    ok $owner && $handle > 0, 'the parent owns the native handle passed to the test';
    my $target = $ENV{TEST_MUTATION_SECOND_PERL} || $^X;
    system {$^X} $^X, $child, $target, $module;
    is $?, 0, 'the grandchild executes the module with an empty environment';
    my $record = Test::Mutation::Record::read_directory( $directory, ['Observed.pm'] );
    is $record->{compiled}, { 'Observed.pm' => 1 }, 'the inherited handle identifies the record directory of its task';
}
for my $directory (@directories) {
    opendir my $entries, $directory or die "open records: $!";
    my @records = grep { /[.]rec\z/ && -f "$directory/$_" } readdir $entries;
    closedir $entries or die "close records: $!";
    is scalar(@records), 1, 'the task receives only its own grandchild';
}
{
    my $owner = Test::Mutation::Witness::native_handle("$work/tmp/1");
    ok ref($owner) && defined fileno($owner), 'a scalar caller keeps an open task handle';
}
my $lookup = write_file( "$base/lookup.pl", <<'PERL' );
my ($script, $records, $driver, $package) = @ARGV;
%ENV = ();
require $script;
my $which = $package->can('native_record_directory');
my $answer = $which->($records, $driver, $script);
exit length($answer) ? 1 : 0;
PERL
my @command = (
    $ENV{TEST_MUTATION_SECOND_PERL} || $^X,
    $lookup, "$work/trace.pl", "$work/records", $^X, Test::Mutation::Witness::trace_package($work)
);
is system( { $command[0] } @command ), 0, 'stale handle numbers identify no task';
{
    my @owners = map { scalar Test::Mutation::Witness::native_handle("$work/tmp/$_") } 1, 2;
    is system( { $command[0] } @command ), 0, 'two inherited task directories leave the observation unassigned';
}
ok $workspace->release(0), 'the workspace closes every registered handle';
done_testing;

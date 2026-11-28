use v5.36;
use Test2::V0;
use Fcntl      ();
use File::Temp ();
use IO::File   ();
use POSIX      ();
use lib 't/e2e/lib';
use Fixture qw(write_file);
use Test::Mutation::Witness;
use Test::Mutation::Shim ();
use Test::Mutation::Runner;
use Test::Mutation::Settings;
use Test::Mutation::Workspace;

my $work = File::Temp::tempdir( CLEANUP => 1 );
my $task = "$work/tmp/first";
my $file = write_file( "$task/marker", 'one' );
mkdir "$work/records" or die "create records: $!";
{
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local $INC{'Win32API/File.pm'}                    = __FILE__;
    local *Win32API::File::GENERIC_READ               = sub { 1 };
    local *Win32API::File::FILE_SHARE_READ            = sub { 2 };
    local *Win32API::File::FILE_SHARE_WRITE           = sub { 4 };
    local *Win32API::File::FILE_SHARE_DELETE          = sub { 8 };
    local *Win32API::File::OPEN_EXISTING              = sub { 3 };
    local *Win32API::File::FILE_FLAG_BACKUP_SEMANTICS = sub { 16 };
    local *Win32API::File::HANDLE_FLAG_INHERIT        = sub { 1 };
    local *Win32API::File::CreateFileW                = sub { 42 };
    local *Win32API::File::SetHandleInformation       = sub { 1 };
    local *Win32API::File::OsFHandleOpen = sub ( $owner, $handle, $access ) { return open $owner, '<', $file };
    my ( $list_owner, $value ) = Test::Mutation::Witness::native_handle($task);
    is $value, 42, 'the pool receives the native handle in list context';
    ok defined fileno($list_owner), 'the pool can retain the handle for the duration of process creation';
    my $owner = Test::Mutation::Witness::native_handle($task);
    ok ref($owner) && defined fileno($owner), 'a scalar caller retains ownership of an open handle';
}
my $child = write_file( "$work/reserve.pl", <<'PERL' );
use strict;
use warnings;
use Fcntl ();
BEGIN {
    if ($^O ne 'MSWin32') {
        no warnings 'redefine';
        *Fcntl::F_DUPFD = sub () { die "this platform has no F_DUPFD" };
    }
}
use Test::Mutation::Witness ();
close STDIN;
close STDOUT;
close STDERR;
my $owner = Test::Mutation::Witness::reserve($0);
exit 1 unless fileno($owner) > 2;
my @actual = stat $owner;
my @source = stat $0;
exit 2 unless $actual[0] == $source[0] && $actual[1] == $source[1];
for my $stream (0 .. 2) {
    exit 3 if open my $unexpected, '<&', $stream;
}
exit 0;
PERL
my $status = system {$^X} $^X, '-Ilib', $child;
is $status, 0, 'reserving an identity leaves all three initially closed standard streams closed';

subtest 'the driver releases its own lease before deleting the workspace' => sub {
    my $workspace = Test::Mutation::Workspace::acquire($work);
    my $lease     = $workspace->directory . '/processes';
    my $run       = {
        workspace       => $workspace,
        config          => Test::Mutation::Settings::of_call( { root => $work } ),
        task_descriptor => Test::Mutation::Witness::reserve($lease),
    };
    my $number  = fileno $run->{task_descriptor};
    my $release = \&Test::Mutation::Workspace::release;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Workspace::release = sub ( $owner, $keep ) {
        my $duplicate = POSIX::dup($number);
        ok !defined $duplicate, 'the recorded stream is closed before cleanup starts';
        POSIX::close($duplicate) if defined $duplicate;
        return $release->( $owner, $keep );
    };
    Test::Mutation::Runner::_release_workspace($run);    ## no critic (Subroutines::ProtectPrivateSubs)
    ok !-e $workspace->directory, 'the filesystem can remove the lease and its directory';
};

subtest 'the resolver checks the identity of every inherited disk handle' => sub {
    plan skip_all => 'the native suite checks inherited Windows directory handles' if $^O eq 'MSWin32';
    my $records    = "$work/records";
    my $other_task = "$work/tmp/second";
    mkdir $other_task or die "create second task: $!";
    my $key   = join '-', ( stat $task )[ 0, 1 ];
    my $other = join '-', ( stat $other_task )[ 0, 1 ];
    mkdir "$records/$key"   or die "register first task: $!";
    mkdir "$records/$other" or die "register second task: $!";
    my %paths = ( 1 => $file, 2 => "$work/tmp", 3 => $task, 4 => $task, 5 => $other_task, 6 => $other_task );
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local $INC{'Win32API/File.pm'}        = __FILE__;
    local *Win32API::File::FILE_TYPE_DISK = sub { 1 };
    local *Win32API::File::GetFileType    = sub ($number) { return $number == 6 ? 0 : 1 };
    local *Win32API::File::OsFHandleOpen  = sub ( $handle, $number, $mode ) {
        return unless exists $paths{$number};
        return sysopen $handle, $paths{$number}, Fcntl::O_RDONLY();
    };
    my $reply   = "$work/reply";
    my $resolve = sub {
        return Test::Mutation::Shim::_write_native_record_directory( $records, $reply );    ## no critic (Subroutines::ProtectPrivateSubs)
    };
    write_file( "$records/handle-$_", q{} ) for 1, 2, 6;
    ok !$resolve->(), 'a file, an unregistered directory, a stale number, and a non-disk handle supply no identity';
    write_file( "$records/handle-$_", q{} ) for 3, 4;
    ok $resolve->(), 'two handles of the same task resolve to one identity';
    open my $response, '<:raw', $reply or die "read resolver result: $!";
    is scalar readline($response), $key, 'the reply contains the registered physical directory ID';
    close $response or die "close result: $!";
    unlink $reply   or die "remove result: $!";
    write_file( "$records/handle-5", q{} );
    ok !$resolve->(), 'two distinct task directories cannot identify one observation';
    ok !-e $reply,    'an ambiguous observation writes no reply';
};
done_testing;

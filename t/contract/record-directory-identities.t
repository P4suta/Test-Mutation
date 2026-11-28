use v5.36;
use Test2::V0;
use File::Temp ();
use IO::File ();
use lib 't/e2e/lib';
use Fixture qw(write_file);
use Test::Mutation::Witness;
use Test::Mutation::Shim ();

my $work = File::Temp::tempdir( CLEANUP => 1 );
my $task = "$work/tmp/first";
my $file = write_file( "$task/marker", 'one' );
mkdir "$work/records" or die "create records: $!";
{
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local $INC{'Win32API/File.pm'} = __FILE__;
    local *Win32API::File::GENERIC_READ                = sub { 1 };
    local *Win32API::File::FILE_SHARE_READ             = sub { 2 };
    local *Win32API::File::FILE_SHARE_WRITE            = sub { 4 };
    local *Win32API::File::FILE_SHARE_DELETE           = sub { 8 };
    local *Win32API::File::OPEN_EXISTING               = sub { 3 };
    local *Win32API::File::FILE_FLAG_BACKUP_SEMANTICS  = sub { 16 };
    local *Win32API::File::HANDLE_FLAG_INHERIT         = sub { 1 };
    local *Win32API::File::CreateFileW                 = sub { 42 };
    local *Win32API::File::SetHandleInformation        = sub { 1 };
    local *Win32API::File::OsFHandleOpen               = sub ( $owner, $handle, $access ) { return open $owner, '<', $file };
    my ( $list_owner, $value ) = Test::Mutation::Witness::native_handle($task);
    is $value, 42, 'the pool receives the native handle in list context';
    ok defined fileno($list_owner), 'the pool can retain the handle for the duration of process creation';
    my $owner = Test::Mutation::Witness::native_handle($task);
    ok ref($owner) && defined fileno($owner), 'a scalar caller retains ownership of an open handle';
}
done_testing;

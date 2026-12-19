use v5.36;
use Test2::V0;
use Errno        ();
use Fcntl        ();
use File::Temp   ();
use IO::File     ();
use POSIX        ();
use Scalar::Util ();

our $failed_observation_close;     ## no critic (Variables::ProhibitPackageVars)
our $failed_observation_unlink;    ## no critic (Variables::ProhibitPackageVars)
our $failed_observation_write;     ## no critic (Variables::ProhibitPackageVars)
our $short_observation_write;      ## no critic (Variables::ProhibitPackageVars)
our $observation_identity;         ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::stat = sub : prototype(;$) (@files) {
        return $observation_identity->@* if defined $observation_identity && caller eq 'Test::Mutation::Witness';
        return @files ? CORE::stat( $files[0] ) : CORE::stat();
    };
    *CORE::GLOBAL::close = sub : prototype(;*) (@handles) {
        my $closed = @handles ? CORE::close( $handles[0] ) : CORE::close();
        return $closed unless $failed_observation_close && caller eq 'Test::Mutation::Witness';
        $! = Errno::EIO();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };
    *CORE::GLOBAL::syswrite = sub : prototype(*;$@) (@arguments) {
        return CORE::syswrite( $arguments[0], $arguments[1], $short_observation_write )
          if defined $short_observation_write && caller eq 'Test::Mutation::Witness';
        unless ( $failed_observation_write && caller eq 'Test::Mutation::Witness' ) {
            return CORE::syswrite( $arguments[0], $arguments[1] ) if @arguments == 2;
            return CORE::syswrite( $arguments[0], $arguments[1], $arguments[2] ) if @arguments == 3;
            return CORE::syswrite( $arguments[0], $arguments[1], $arguments[2], $arguments[3] );
        }
        $! = Errno::EIO();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return;
    };
    *CORE::GLOBAL::unlink = sub (@paths) {
        unless ( $failed_observation_unlink && caller eq 'Test::Mutation::Witness::MarkerLease' ) {
            return CORE::unlink(@paths);
        }
        $! = Errno::EACCES();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };
}

use lib 't/e2e/lib', 't/lib';
use PhysicalPath;
use Capability;
use Fixture qw(write_file);
use Raised;
use Wrapped;
use Test::Mutation::Witness;
use Test::Mutation::Shim ();
use Test::Mutation::Runner;
use Test::Mutation::Settings;
use Test::Mutation::Workspace;

# Parallel test processes draw the same temporary names from the date seed of Test2, so removed directories stay in a private root.
local @ENV{qw(TMPDIR TMP TEMP)} = ( PhysicalPath::temporary() ) x 3;

my $work = File::Temp::tempdir( CLEANUP => 1 );
my $task = "$work/tmp/first";
my $file = write_file( "$task/marker", 'one' );
mkdir "$work/records" or die "create records: $!";
{
    my ( @create, @flags, @closed );
    my ( $failure, $descriptor );
    local $^E = 5;
    my $denied = "$^E";
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local $INC{'Win32API/File.pm'}                    = __FILE__;
    local *Win32API::File::GENERIC_READ               = sub { 1 };
    local *Win32API::File::FILE_SHARE_READ            = sub { 2 };
    local *Win32API::File::FILE_SHARE_WRITE           = sub { 4 };
    local *Win32API::File::FILE_SHARE_DELETE          = sub { 8 };
    local *Win32API::File::OPEN_EXISTING              = sub { 3 };
    local *Win32API::File::FILE_FLAG_BACKUP_SEMANTICS = sub { 16 };
    local *Win32API::File::HANDLE_FLAG_INHERIT        = sub { 1 };
    local *Win32API::File::CreateFileW                = sub (@args) {
        push @create, \@args;
        return $failure eq 'open' ? 0 : 42;
    };
    local *Win32API::File::SetHandleInformation = sub (@args) {
        push @flags, \@args;
        return 1 unless $failure eq 'inherit';
        $^E = 5;    ## no critic (RequireLocalizedPunctuationVars)
        return 0;
    };
    local *Win32API::File::CloseHandle = sub ($handle) {
        push @closed, $handle;
        $^E = 6;    ## no critic (RequireLocalizedPunctuationVars)
        return 1;
    };
    local *Win32API::File::OsFHandleOpen = sub ( $owner, $handle, $access ) {
        if ( $failure eq 'adopt' ) {
            $^E = 5;    ## no critic (RequireLocalizedPunctuationVars)
            return 0;
        }
        sysopen $owner, $file, Fcntl::O_RDONLY() or die "open mock handle: $!";
        $descriptor = fileno $owner;
        return 1;
    };
    $failure = 'none';
    for my $name (qw(trace_package native_handle release_native_handle)) {
        my $call = Test::Mutation::Witness->can($name);
        isa_ok dies { $call->() }, ['Error::TypeTiny'], "$name rejects a missing argument";
    }
    my ( $list_owner, $value ) = Test::Mutation::Witness::native_handle($task);
    is $value, 42, 'the pool receives the native handle in list context';
    ok defined fileno($list_owner), 'the pool can retain the handle for the duration of process creation';
    ok -f $list_owner,              'the portable adoption mock owns a regular file';
    my $owner = Test::Mutation::Witness::native_handle($task);
    ok ref($owner) && defined fileno($owner), 'a scalar caller retains ownership of an open handle';
    is [ $create[0]->@[ 1, 2, 4, 5 ] ], [ 1, 14, 3, 16 ], 'the file API opens the directory with cooperative sharing';
    is $flags[0], [ 42, 1, 1 ], 'the child can inherit the registered handle';
    my $hint = "$work/records/handle-42";
    ok -f $hint, 'a live native handle publishes its candidate number';
    open my $published, '<:raw', $hint or die "read published identity: $!";
    local $/ = undef;
    my $published_identity = <$published>;
    close $published or die "close published identity: $!";
    is $published_identity, join( '-', ( stat $file )[ 0, 1 ] ),
      'the candidate binds its number to the resource adopted by the mock';
    undef $owner;
    ok -f $hint, 'another owner keeps the shared candidate number registered';
    ok lives { Test::Mutation::Witness::release_native_handle($list_owner) },
      'the last owner explicitly invalidates its candidate number';
    undef $list_owner;
    ok !-e $hint, 'the last owner removes the candidate number before it can become stale';

    for my $identity ( [], [ 1, 0, (0) x 11 ] ) {
        local $observation_identity = $identity;
        like Raised::error( sub { Test::Mutation::Witness::native_handle($task) } ),
          [ 'environment', 'test-streams-unset', qr/no stable identity/ ],
          'a failed stat or a missing inode prevents handle publication';
        ok !-e $hint, 'an unidentified handle leaves no marker';
    }

    $failure = 'open';
    like Raised::error( sub { Test::Mutation::Witness::native_handle($task) } ),
      [ 'environment', 'directory-unopenable', qr/\Q$task\E/ ], 'a missing directory does not create an open handle';
    is \@closed, [], 'a failed open yields no handle to close';

    $failure = 'adopt';
    like Raised::error( sub { Test::Mutation::Witness::native_handle($task) } ),
      [ 'environment', 'test-streams-unset', qr/\Q$denied\E/ ], 'a failed adoption preserves the system error';
    is \@closed, [42], 'the unadopted native handle is released exactly once';

    $failure = 'inherit';
    like Raised::error( sub { Test::Mutation::Witness::native_handle($task) } ),
      [ 'environment', 'test-streams-unset', qr/\Q$denied\E/ ], 'a non-inheritable handle cannot identify a child';
    my $duplicate = POSIX::dup($descriptor);
    ok !defined $duplicate, 'an adopted handle is released when setting inheritance fails';
    POSIX::close($duplicate) if defined $duplicate;
    is \@closed, [42], 'a Perl-owned handle does not use the manual release path';

    $failure = 'none';
    my $blocked = "$work/blocked";
    write_file( "$blocked/records",           q{} );
    write_file( "$blocked/tmp/fourth/marker", q{} );
    like Raised::error( sub { Test::Mutation::Witness::native_handle("$blocked/tmp/fourth") } ),
      [ 'environment', 'file-unwritable', qr/handle-42/ ], 'the child receives no unregistered measurement handle';

    local $failed_observation_close = 1;
    like Raised::error( sub { Test::Mutation::Witness::native_handle($task) } ),
      [ 'environment', 'file-unclosable', qr/handle-42/ ], 'a failed publication close rejects the observation';
    ok !-e $hint, 'a failed publication leaves no candidate number';

    local $failed_observation_close = 0;
    local $failed_observation_write = 1;
    my $write_error = POSIX::strerror( Errno::EIO() );
    like Raised::error( sub { Test::Mutation::Witness::native_handle($task) } ),
      [ 'environment', 'file-unwritable', qr/handle-42.*\Q$write_error\E/ ],
      'a failed identity write reports the system error';
    ok !-e $hint, 'a failed identity write leaves no candidate number';

    local $failed_observation_write = 0;
    {
        local $short_observation_write = 1;
        my $size = length $published_identity;
        like Raised::error( sub { Test::Mutation::Witness::native_handle($task) } ),
          [ 'environment', 'file-unwritable', qr/handle-42.*wrote 1 of \Q$size\E bytes/ ],
          'an incomplete identity write reports the actual and expected lengths';
        ok !-e $hint, 'a partial identity leaves no marker';
    }

    local $failed_observation_unlink = 1;
    my $unremovable = Test::Mutation::Witness::native_handle($task);
    my $observed_lease;
    my $release = Test::Mutation::Witness::MarkerLease->can('release');
    local *Test::Mutation::Witness::MarkerLease::release = sub ($lease) {
        $observed_lease = $lease;
        Scalar::Util::weaken($observed_lease);
        return $release->($lease);
    };
    like Raised::error( sub { Test::Mutation::Witness::release_native_handle($unremovable) } ),
      [ 'environment', 'file-unremovable', qr/handle-42/ ], 'a failed explicit release reports its marker';
    ok -e $hint,                'a failed explicit release retains the candidate for a checked retry';
    ok defined $observed_lease, 'the open handle retains the failed lease for a checked retry';
    $failed_observation_unlink = 0;
    ok lives { Test::Mutation::Witness::release_native_handle($unremovable) },
      'a later explicit release retries the marker';
    ok !defined $observed_lease, 'checked release frees the lease while the handle is still open';
    undef $unremovable;
    ok !-e $hint, 'the successful retry removes the candidate number';

    $failed_observation_unlink = 1;
    my $abandoned = Test::Mutation::Witness::native_handle($task);
    undef $abandoned;
    ok -e $hint, 'a failed destructor fallback can leave only an identity-validated stale marker';
    $failed_observation_unlink = 0;
    my $replacement = Test::Mutation::Witness::native_handle($task);
    Test::Mutation::Witness::release_native_handle($replacement);
    undef $replacement;
    ok !-e $hint, 'a replacement owner is not blocked by a ghost reference from failed fallback cleanup';
}
subtest 'released marker leases cannot remove a marker acquired by another handle' => sub {
    my $class = 'Test::Mutation::Witness::MarkerLease';
    my $path  = "$work/records/reused-handle";
    my %counts;
    my $acquire = sub {
        write_file( $path, 'identity' );
        return $class->new( path => $path, owners => \%counts );
    };
    like dies { $class->new( path => $path, owners => \%counts, handle => 42 ) }, qr/takes no argument handle/,
      'a misspelled lease option cannot register an owner';
    my $first = $acquire->();
    my $last  = $acquire->();
    for my $method (qw(release DESTROY)) {
        isa_ok dies { $first->$method('extra') }, ['Error::TypeTiny'], "$method rejects extra arguments";
    }
    $first->release;
    $first->release;
    is $counts{$path}, 1, 'repeated release leaves the other lease registered';
    ok -f $path, 'the other lease still has its marker';

    unlink $path or die "remove $path: $!";
    is dies { $last->release }, undef, 'a marker already removed from disk completes the last release';
    is \%counts, {}, 'the last release removes the shared count';
    my $retired = $acquire->();
    $last->release;
    ok -f $path, 'a completed last release leaves a newly acquired marker intact';

    delete $counts{$path};
    $retired->release;
    my $abandoned = $acquire->();
    $retired->release;
    ok -f $path, 'a lease retired without a registry entry cannot unlink a later marker';
    {
        local $failed_observation_unlink = 1;
        $abandoned->DESTROY;
        is \%counts, {}, 'best-effort cleanup releases the registration after an unlink failure';
    }
    my $replacement = $acquire->();
    $abandoned->release;
    ok -f $path, 'cleanup after a failed destructor cannot remove the replacement marker';
    $replacement->release;
    ok !-e $path, 'the current lease can remove its own marker';
};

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

subtest 'an unchanged standard descriptor cannot become the measurement lease' => sub {
    my ( $attempts, @closed ) = (0);
    my $duplicate;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *POSIX::open = sub (@) { return 1 };
    local *POSIX::dup  = sub ($number) {
        die "duplicated the same descriptor twice\n" if ++$attempts > 1;
        return $duplicate;
    };
    local *POSIX::close = sub ($number) { push @closed, $number; return 0 };
    for my $case ( [ 1, [1] ], [ 0, [ 0, 1 ] ] ) {
        $duplicate = $case->[0];
        ( $attempts, @closed ) = (0);
        like Raised::error( sub { Test::Mutation::Witness::reserve($file) } ),
          [ 'environment', 'file-unreadable', qr/standard descriptor/ ],
          'a reserved descriptor requires an owned file above stderr';
        is [ sort @closed ], $case->[1], 'the failed reservation closes each acquired descriptor once';
    }
};

subtest 'an unadoptable descriptor is released before reporting the failure' => sub {
    open my $probe, '<', $file or die "open descriptor probe: $!";
    my $invalid = fileno $probe;
    close $probe or die "close descriptor probe: $!";
    my @closed;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *POSIX::open  = sub (@) { return $invalid };
    local *POSIX::close = sub ($number) { push @closed, $number; return 0 };
    like Raised::error( sub { Test::Mutation::Witness::reserve($file) } ),
      [ 'environment', 'file-unreadable', qr/\Q$file\E/ ],
      'the driver reports the identity file that could not be opened';
    is \@closed, [$invalid], 'the failed adoption releases the descriptor exactly once';
};

subtest 'the driver releases its own lease before deleting the workspace' => sub {
    my $workspace = Test::Mutation::Workspace::acquire($work);
    my $lease     = $workspace->directory . '/processes';
    my $run       = {
        workspace       => $workspace,
        config          => Test::Mutation::Settings::of_call( { root => $work } ),
        task_descriptor => Test::Mutation::Witness::reserve($lease),
    };
    my $number = fileno $run->{task_descriptor};
    my $finish = Wrapped::inner( \*Test::Mutation::Workspace::finish_lease );
    my $closed;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Workspace::finish_lease = sub ($owner) {
        my $duplicate = POSIX::dup($number);
        $closed = !defined $duplicate;
        POSIX::close($duplicate) if defined $duplicate;
        return $finish->($owner);
    };
    Test::Mutation::Runner::_release_workspace($run);    ## no critic (Subroutines::ProtectPrivateSubs)
    ok $closed,                   'the recorded stream is closed when the original lease is checked';
    ok !-e $workspace->directory, 'the filesystem can remove the lease and its directory';
};

subtest 'the resolver checks the identity of every inherited disk handle' => sub {
    Capability::has(
        'posix-processes',
        $^O ne 'MSWin32',
        'the native suite checks inherited Windows directory handles'
    ) or return;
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
    write_file( "$records/handle-3", 'not-an-identity' );
    ok !$resolve->(), 'a malformed marker cannot authorize a current handle';
    write_file( "$records/handle-3", $other );
    ok !$resolve->(), 'a marker from an earlier handle owner cannot authorize a reused number';
    write_file( "$records/handle-$_", $key ) for 3, 4;
    ok $resolve->(), 'two handles of the same task resolve to one identity';
    open my $response, '<:raw', $reply or die "read resolver result: $!";
    is scalar readline($response), $key, 'the reply contains the registered physical directory ID';
    close $response or die "close result: $!";
    unlink $reply   or die "remove result: $!";
    write_file( "$records/handle-5", $other );
    ok !$resolve->(), 'two distinct task directories cannot identify one observation';
    ok !-e $reply,    'an ambiguous observation writes no reply';
};
done_testing;

use v5.36;
use Test2::V0;
use Encode     ();
use Fcntl      qw(LOCK_EX LOCK_NB LOCK_SH O_CREAT O_RDONLY O_RDWR);
use File::Temp ();
use IO::File   ();
use XSLoader   ();
use Test::Mutation::Report::Publication;
use Test::Mutation::Report::Windows;
use Test::Mutation::Signals;

my $adapter = 'Test::Mutation::Report::Windows';
local $INC{'Test/Mutation/Windows/Path.pm'} = __FILE__;
local $INC{'Win32API/File.pm'}              = __FILE__;
no warnings qw(once redefine);
local *Test::Mutation::Windows::Path::wide = sub ($path) { return Encode::encode( 'UTF-16LE', "$path\0" ) };
{
    my @boot;
    local *XSLoader::load = sub (@args) { push @boot, \@args; return };
    $adapter->can('_native')->();
    is \@boot, [ [ 'Test::Mutation', $Test::Mutation::Report::Windows::VERSION ] ],
      'the adapter loads the native extension on first use';
}

my ( @opens, @closes, @locks, @waits );
my ( $ready, $loads ) = ( $adapter->can('_native'), 0 );
local *Test::Mutation::Report::Windows::_native = sub { ++$loads; return $ready->() };    ## no critic (Variables::ProtectPrivateVars)
my ( $directory, $id, $close_error ) = ( 12, "\x0f\x80", 0 );
my @tokens;
local *Win32API::File::FILE_SHARE_READ            = sub () { return 1 };
local *Win32API::File::FILE_SHARE_WRITE           = sub () { return 2 };
local *Win32API::File::OPEN_EXISTING              = sub () { return 3 };
local *Win32API::File::FILE_FLAG_BACKUP_SEMANTICS = sub () { return 0x02000000 };
local *Win32API::File::CreateFileW = sub (@args) { push @opens, \@args;     return $directory };
local *Win32API::File::CloseHandle = sub ($handle) { push @closes, $handle; return $handle != $close_error };
local *Test::Mutation::Report::Windows::_directory_id = sub ($handle) { return $handle == 12 ? $id : undef };    ## no critic (Variables::ProtectPrivateVars)
local *Test::Mutation::Report::Windows::_try_lock     = sub (@args) {                                            ## no critic (Variables::ProtectPrivateVars)
    die "unexpected retry after the last native lock result\n" unless @tokens;
    push @locks, \@args;
    return shift @tokens;
};
local *Time::HiRes::sleep = sub ($time) { push @waits, $time; return };

subtest 'a directory lock holds the directory and its object until close' => sub {
    @tokens = ( 0, 19 );
    my $writer = Test::Mutation::Report::Windows::directory_lock( 'base', LOCK_EX, 'shown' );
    is $loads, 1, 'the first directory lock prepares the native extension';
    is \@opens, [ [ Encode::encode( 'UTF-16LE', "base\0" ), 0, 3, [], 3, 0x02000000, [] ] ],
      'directory access preserves paths and allows concurrent readers and writers';
    is \@locks, [ ( [ 'Global\\Test-Mutation-Report-0f80', LOCK_EX ] ) x 2 ],
      'the same volume and file identity is retried after contention';
    is \@waits, [0.01], 'a blocking request waits before retrying';
    is Test::Mutation::Report::Windows::directory_identity($writer), $id,
      'the live handle exposes the native directory identity';
    ok Test::Mutation::Report::Windows::lock_active($writer), 'the adapter reports the retained native handles';
    ok $adapter->CLONE_SKIP,                                  'the creating interpreter owns the handles';
    is \@closes, [], 'both handles remain open';
    $close_error = 19;
    ok !close($writer),                                        'the caller observes a failed release';
    ok !Test::Mutation::Report::Windows::lock_active($writer), 'a close attempt consumes every native handle';
    is \@closes, [ 19, 12 ], 'the remaining handle is closed after a release error';
    undef $writer;
    is \@closes, [ 19, 12 ], 'scope exit cannot close a reused handle';
    $close_error = 0;
    @tokens      = (21);
    my $reader = Test::Mutation::Report::Windows::directory_lock( 'base', LOCK_SH, 'shown' );
    ok close($reader), 'a successful release closes both handles';
};

subtest 'directory errors retain the operation and release each acquired handle' => sub {
    $directory = 0;
    like dies { Test::Mutation::Report::Windows::directory_lock( 'base', LOCK_SH, 'shown' ) }, qr/cannot open shown/,
      'an inaccessible directory reports its visible name';
    $directory = 12;
    $id        = undef;
    @closes    = ();
    like dies { Test::Mutation::Report::Windows::directory_lock( 'base', LOCK_EX, 'shown' ) }, qr/cannot open shown/,
      'the directory must supply its identity';
    is \@closes, [12], 'an unidentified directory closes';
    $id = "\x0f\x80";

    for my $mode ( LOCK_SH, LOCK_EX ) {
        @tokens = (undef);
        @closes = ();
        my $error = dies { Test::Mutation::Report::Windows::directory_lock( 'base', $mode, 'shown' ) };
        is $error->id, $mode == LOCK_SH ? 'file-unreadable' : 'file-unwritable', 'the lock error names the operation';
        is \@closes,   [12], 'an object error releases the directory';
    }
    @tokens = (0);
    @closes = @waits = ();
    is Test::Mutation::Report::Windows::directory_lock( 'base', LOCK_SH | LOCK_NB, 'shown' ), undef,
      'a busy nonblocking reader returns to its caller';
    is [ \@closes, \@waits, $locks[-1] ], [ [12], [], [ 'Global\\Test-Mutation-Report-0f80', 0 ] ],
      'a nonblocking read releases the directory without waiting';
    isa_ok dies { Test::Mutation::Report::Windows::directory_lock( [], LOCK_SH, 'shown' ) }, ['Error::TypeTiny'];
};

subtest 'path identity uses a separate short-lived directory handle' => sub {
    my $before = $loads;
    @opens  = ();
    @closes = ();
    is Test::Mutation::Report::Windows::path_identity( 'base', 'shown' ), $id,
      'the path resolves to its native directory identity';
    is $loads, $before + 1, 'a path lookup prepares the native extension';
    is [ \@opens, \@closes ],
      [ [ [ Encode::encode( 'UTF-16LE', "base\0" ), 0, 3, [], 3, 0x02000000, [] ] ], [12] ],
      'the identity probe closes its own directory handle';
    for my $case (
        [ 0,  0,  'directory-unopenable', [] ],
        [ 13, 0,  'directory-unopenable', [13] ],
        [ 12, 12, 'file-unclosable',      [12] ],
      )
    {
        my ( $handle, $failed_close, $error, $released ) = @$case;
        ( $directory, $close_error ) = ( $handle, $failed_close );
        @closes = ();
        is dies { Test::Mutation::Report::Windows::path_identity( 'base', 'shown' ) },
          object { call id => $error; call message => match qr/shown/ },
          'a failed path lookup identifies the operation';
        is \@closes, $released, 'the probe closes each acquired handle once';
    }
    ( $directory, $close_error ) = ( 12, 0 );
};

subtest 'a pending interruption releases a waiting directory' => sub {
    @tokens = ( 0, 19 );
    @closes = ();
    local *Test::Mutation::Signals::check = sub { die "interrupted while waiting" };
    like dies { Test::Mutation::Report::Windows::directory_lock( 'base', LOCK_SH, 'shown' ) },
      qr/interrupted while waiting/, 'a blocking reader observes the pending interruption';
    is \@closes, [12], 'the interrupted attempt holds no handle';
};

subtest 'publication uses the Windows handle and identity from the native lock' => sub {
    local $^O = 'MSWin32';
    @tokens = ( 0, 19 );
    my $busy = Test::Mutation::Report::Publication::directory_lock( 'base', LOCK_SH | LOCK_NB, 'shown' );
    is $busy, { outcome => 'Busy' }, 'a missing native token returns a busy acquisition';
    my $held = Test::Mutation::Report::Publication::blocking_directory_lock( 'base', LOCK_SH, 'shown' );
    ok Test::Mutation::Report::Publication::validate_reader( $held, 'base', 'shown' ),
      'the issued lock accepts its live Windows directory identity';
    ok Test::Mutation::Report::Publication::release_lock( $held, 'shown' ), 'the native lock releases both handles';
};

subtest 'marker access retains the opened file and rejects unknown objects' => sub {
    my $scratch = File::Temp->newdir;
    my $fixture = File::Temp->new( DIR => "$scratch" );
    my ( $raw, $convert ) = ( 17, 1 );
    my $before = $loads;
    my ( @markers, @modes );
    local *Test::Mutation::Report::Windows::_open_marker = sub (@args) { push @markers, \@args; return $raw };    ## no critic (Variables::ProtectPrivateVars)
    local *Win32API::File::OsFHandleOpen                 = sub ( $file, $handle, $mode ) {
        push @modes, [ $handle, $mode ];
        return unless $convert;
        return $file->open( $fixture->filename, $mode eq 'rb' ? '<:raw' : '+<:raw' );
    };
    for my $mode ( [ 0, 0 ], [ 1, 1 ], [ 1, 0 ] ) {
        my $file = Test::Mutation::Report::Windows::marker( 'record', @$mode );
        ok close($file), 'the converted handle can be closed by the caller';
    }
    is $loads, $before + 3, 'marker reads and writes prepare the native extension';
    is \@modes, [ [ 17, 'rb' ], [ 17, 'rwb' ], [ 17, 'rwb' ] ], 'the native file is opened in binary mode';
    is \@markers, [ map { [ Encode::encode( 'UTF-16LE', "record\0" ), @$_ ] } [ 0, 0 ], [ 1, 1 ], [ 1, 0 ] ],
      'the adapter distinguishes new records, updates, and reads';
    {
        local $^O = 'MSWin32';
        @markers = ();
        my $open = Test::Mutation::Report::Publication->can('_marker');
        for my $flags ( O_RDONLY, O_RDWR, O_RDWR | O_CREAT ) {
            my $file = $open->( 'record', $flags );
            ok close($file), 'the publication caller owns its native marker';
        }
        is \@markers, [ map { [ Encode::encode( 'UTF-16LE', "record\0" ), @$_ ] } [ 0, 0 ], [ 1, 0 ], [ 1, 1 ] ],
          'publication maps open flags to native write and creation modes';
    }
    $raw = 0;
    is Test::Mutation::Report::Windows::marker( 'record', 0, 0 ), undef,
      'an unsuitable metadata object stays untouched';
    $raw = undef;
    is dies { Test::Mutation::Report::Windows::marker( 'record', 1, 1 ) }->id, 'file-unwritable',
      'an exclusive creation error reaches the publisher';
    ( $raw, $convert ) = ( 18, 0 );
    @closes = ();

    for my $write ( 0, 1 ) {
        my $error = dies { Test::Mutation::Report::Windows::marker( 'record', $write, 0 ) };
        is $error->id, $write ? 'file-unwritable' : 'file-unreadable', 'conversion preserves the operation';
    }
    is \@closes, [ 18, 18 ], 'failed conversions close their native handles';
    isa_ok dies { Test::Mutation::Report::Windows::marker( 'record', 1, 1, 'extra' ) }, ['Error::TypeTiny'];
};

subtest 'tie and interpreter hooks reject callers without their handle type' => sub {
    isa_ok dies { $adapter->TIEHANDLE('invalid') },                    ['Error::TypeTiny'];
    isa_ok dies { Test::Mutation::Report::Windows::CLONE_SKIP( [] ) }, ['Error::TypeTiny'];
    isa_ok dies { Test::Mutation::Report::Windows::CLOSE( [] ) },      ['Error::TypeTiny'];
    isa_ok dies { Test::Mutation::Report::Windows::DESTROY( [] ) },    ['Error::TypeTiny'];
};

done_testing;

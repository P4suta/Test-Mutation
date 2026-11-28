use v5.36;
use Test2::V0;
use Encode     ();
use File::Temp ();
use Test::Mutation::Windows::FileTime;

my $epoch    = pack 'V2', 0xd53e8000,  0x019db1de;
my $older    = pack 'V2', 0xffff_ffff, 1;
my $later    = pack 'V2', 0,           2;
my $id       = pack 'V6', 4 .. 9;
my $details  = $id . pack( 'V3', 13, 0, 32 );
my $stamp    = $older . $later . $epoch . $details;
my $expected = Encode::encode( 'UTF-16LE', "C:/sample\0" );
my @requests;
{
    no warnings 'redefine';                                                       ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Windows::FileTime::_times = sub ( $path, $value ) {    ## no critic (Variables::ProtectPrivateVars)
        push @requests, [ $path, $value ];
        return defined $value ? 1 : $stamp;
    };
    is Test::Mutation::Windows::FileTime::snapshot('C:/sample'), $stamp, 'a native snapshot keeps the three file times';
    ok Test::Mutation::Windows::FileTime::apply( 'C:/sample', $stamp ),
      'the original FILETIME bytes reach the operating system';
    is \@requests, [ [ $expected, undef ], [ $expected, $stamp ] ], 'read and write use the same wide filename';
    my $file = File::Temp->new;
    local $INC{'Win32API/File.pm'}                             = __FILE__;
    local *Win32API::File::GetOsFHandle                        = sub ($fh) { return fileno $fh };
    local *Test::Mutation::Windows::FileTime::_handle_snapshot = sub ($handle) {                    ## no critic (Variables::ProtectPrivateVars)
        return $handle == fileno($file) ? $stamp : undef;
    };
    is Test::Mutation::Windows::FileTime::snapshot_handle($file), $stamp,
      'metadata follows the same handle that reads the bytes';
    ok defined fileno($file), 'the caller still owns its handle';
}
is Test::Mutation::Windows::FileTime::changed($stamp), 0, 'the Windows epoch offset is removed from change time';
is Test::Mutation::Windows::FileTime::changed( $older . $later . pack( 'V2', 0xd564a5a0, 0x019db1de ) . $details ),
  0.25,
  'the change time retains fractions of a second';
ok Test::Mutation::Windows::FileTime::modified($stamp)
  gt Test::Mutation::Windows::FileTime::modified( $later . $older . $epoch . $details ),
  'modification times compare across a low-word rollover without floating-point conversion';
is Test::Mutation::Windows::FileTime::fingerprint($stamp), unpack( 'H*', $later . $epoch . $details ),
  'cache fingerprints cover the last write, metadata change, file identity, size, and attributes';
is Test::Mutation::Windows::FileTime::identity($stamp), unpack( 'H*', $id ),
  'the volume and file ID are available independently';
is Test::Mutation::Windows::FileTime::fingerprint( $later . $later . $epoch . $details ),
  Test::Mutation::Windows::FileTime::fingerprint($stamp), 'reading the file alone preserves its cache identity';
{
    no warnings 'redefine';                                               ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Windows::FileTime::_times = sub { return };    ## no critic (Variables::ProtectPrivateVars)
    is Test::Mutation::Windows::FileTime::snapshot('missing'), undef, 'unavailable metadata supplies no cache identity';
    like dies { Test::Mutation::Windows::FileTime::apply( 'missing', $stamp ) }, qr/cannot set.*time/,
      'a rejected write identifies the destination';
}
like dies { Test::Mutation::Windows::FileTime::modified("short") }, qr/type constraint/,
  'an incomplete file-time snapshot is rejected';
done_testing;

use v5.36;
use Test2::V0;
use Digest::SHA ();
use File::Temp  ();
use lib 't/e2e/lib';
use Fixture qw(write_file);
use Test::Mutation::Store::Key;
use Test::Mutation::Windows::FileTime;

my $dir  = File::Temp::tempdir( CLEANUP => 1 );
my $path = "$dir/input";
write_file( $path, 'one' );
is warnings {
    is dies { Test::Mutation::Store::Key::file("$dir/missing") }, object { call id => 'file-unreadable' },
      'a missing file cannot supply a fingerprint';
}, [], 'missing file metadata produces one typed failure';

my $stamp = pack 'V15', 1 .. 15;
my ( @lookups, @handles );
local $^O = 'MSWin32';
no warnings 'redefine';
local *Test::Mutation::Windows::FileTime::snapshot = sub ($file) {
    push @lookups, $file;
    return $stamp;
};
local *Test::Mutation::Windows::FileTime::snapshot_handle = sub ($handle) {
    push @handles, fileno($handle);
    return $stamp;
};
is Test::Mutation::Store::Key::file($path), Digest::SHA::sha256_hex('one'), 'the first lookup hashes the open file';
is Test::Mutation::Store::Key::file($path), Digest::SHA::sha256_hex('one'), 'the old native identity can be reused';
is \@lookups,        [ ($path) x 3 ], 'named snapshots verify the path after reading and again before reuse';
is scalar(@handles), 2,               'the content read checks its handle before and after hashing';
is $handles[0],      $handles[1],     'both native observations refer to the same open file';

write_file( $path, 'two' );
substr $stamp, 8, 1, chr(42);
is Test::Mutation::Store::Key::file($path), Digest::SHA::sha256_hex('two'),
  'a new native write time changes the digest';
$stamp = undef;
write_file( $path, 'six' );
is Test::Mutation::Store::Key::file($path), Digest::SHA::sha256_hex('six'),
  'unavailable metadata still returns the file contents';
done_testing;

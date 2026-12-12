use v5.36;
use Test2::V0;
our $on_read_close;    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::close = sub : prototype(;*) (@handle) {
        my $closed = @handle ? CORE::close( $handle[0] ) : CORE::close();
        my $caller = ( caller 1 )[3] || q{};
        $on_read_close->() if $closed && $on_read_close && $caller eq 'Test::Mutation::Store::Key::file';
        return $closed;
    };
}

use Digest::SHA ();
use File::Temp  ();
use Time::HiRes ();
use lib 't/e2e/lib';
use Fixture qw(write_file);
use Test::Mutation::Store::Key;
use Test::Mutation::Tree;

my $dir  = File::Temp::tempdir( CLEANUP => 1 );
my $path = "$dir/input";
my $past = time - 60;
write_file( $path, 'one' );
my $alias = "$dir/alias";
link $path, $alias or die "link the input: $!";
my $outside = File::Temp::tempdir( CLEANUP => 1 );
my $swap    = "$dir/moved";
write_file( $swap,                 'same' );
write_file( "$outside/substitute", 'same' );
utime( $past, $past, $path, $swap, "$outside/substitute" ) == 3 or die "restore input times: $!";
Time::HiRes::sleep(2.1);
my $before;
is warnings { $before = Test::Mutation::Tree::snapshot( root => $dir, skip => [], known => {} ) }, [],
  'the native temporary directory is a valid snapshot root';
is Test::Mutation::Store::Key::file($path), Digest::SHA::sha256_hex('one'), 'an aged file contains the original bytes';
write_file( $alias, 'two' );
utime $past, $past, $path or die "preserve input time: $!";
is Test::Mutation::Store::Key::file($path), Digest::SHA::sha256_hex('two'),
  'restoring modification time after a same-size edit preserves the new digest';
rename $swap,                 "$outside/previous" or die "move the old file: $!";
rename "$outside/substitute", $swap               or die "replace the file: $!";
is Test::Mutation::Tree::changes( $before,
    Test::Mutation::Tree::snapshot( root => $dir, skip => [], known => $before ) ),
  [ 'changed alias', 'changed input', 'changed moved' ],
  'a hard-linked edit and an identical replacement change the measured tree';

for my $replacements ( 1, 2 ) {
    my $folder = File::Temp::tempdir( CLEANUP => 1 );
    my $input  = "$folder/current";
    write_file( $input,                'start' );
    write_file( "$folder/prepared-$_", "change-$_" ) for 1 .. $replacements;
    my ( $reads, $seen ) = ( 0, undef );
    my $error;
    {
        local $on_read_close = sub {
            ++$reads;
            return if $reads > $replacements;
            rename $input,                    "$folder/previous-$reads" or die "move input: $!";
            rename "$folder/prepared-$reads", $input                    or die "replace input: $!";
            return;
        };
        $error = dies { $seen = Test::Mutation::Store::Key::file($input) };
    }
    is $reads, 2, 'a replaced input gets one fresh read';
    if ( $replacements == 1 ) {
        is $error, undef,                               'a single replacement can settle';
        is $seen,  Digest::SHA::sha256_hex('change-1'), 'the digest belongs to the file still at the path';
    }
    else {
        is $error, object { call id => 'measurement-inputs-changed' },
          'persistent replacements report the changing input';
    }
    is Test::Mutation::Store::Key::file($input), Digest::SHA::sha256_hex("change-$replacements"),
      'a later read sees the stable bytes';
}

subtest 'filesystems without native identifiers retain content checks' => sub {
    my $folder = File::Temp::tempdir( CLEANUP => 1 );
    my $input  = "$folder/content";
    write_file( $input, 'old' );
    my $later = Time::HiRes::time() + 60;
    my $reads = 0;
    local $on_read_close                            = sub { ++$reads; return };
    local $INC{'Test/Mutation/Windows/FileTime.pm'} = __FILE__;
    local $^O                                       = 'MSWin32';
    no warnings qw(once redefine);
    local *Time::HiRes::time                                  = sub () { return $later };
    local *Test::Mutation::Windows::FileTime::snapshot        = sub ($name) { return };
    local *Test::Mutation::Windows::FileTime::snapshot_handle = sub ($handle) { return };

    for my $bytes (qw(old new)) {
        write_file( $input, $bytes );
        utime $past, $past, $input or die "preserve input time: $!";
        my $digest = Digest::SHA::sha256_hex($bytes);
        is Test::Mutation::Store::Key::file($input), $digest, 'each content digest comes from the file';
        my $state = Test::Mutation::Tree::snapshot( root => $folder, skip => [], known => {} );
        is( ( split /\0/, $state->{content}, 2 )[1], $digest, 'aged workspace metadata retains the content digest' );
    }
    is $reads, 2, 'a coarse or unavailable identity cannot serve a cached digest';
};

done_testing;

use v5.36;
use Test2::V0;
use Cwd         ();
use Digest::SHA ();
use Encode      ();
use File::Temp  ();
use Time::HiRes ();
use lib 't/e2e/lib', 't/lib';
use FileTimeFixture ();
use Fixture         qw(write_file);
use Test::Mutation::Build;
use Test::Mutation::Tree;

my $base   = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my $source = write_file( "$base/original/lib/Clock.pm", "1;\n" );

sub clocks ( $mode, $path, @times ) {
    return FileTimeFixture::ticks( $mode, $path, 1_600_000_000, @times );
}

my ( $access, $modified ) = $^O eq 'MSWin32' ? ( 2_500_001, 7_500_007 ) : ( 2_500_000, 7_500_000 );
clocks( 'set', $source, $access, $modified );
is dies { Test::Mutation::Tree::copy( from => "$base/original", to => "$base/copy", skip => [], link => [] ) }, undef,
  'the reference copy preserves the timestamps the platform stores';
is [ clocks( 'get', "$base/copy/lib/Clock.pm" ) ], [ $access, $modified ],
  'access and write times keep their fractional seconds';

subtest 'Windows snapshots bind copied bytes to the native change time' => sub {
    my $clock     = int( time() ) + 3_600;
    my $stamp     = pack 'x16Q<x36', ( $clock + 11_644_473_600 ) * 10_000_000;
    my $available = 1;
    my @applied;

    # A POSIX path holds UTF-8 bytes, which the native conversions would translate through the Windows code page.
    my ( $characters, $native ) =
      $^O eq 'MSWin32'
      ? ( \&Test::Mutation::Windows::Path::characters, \&Test::Mutation::Windows::Path::native )
      : (
        sub ($value) { return utf8::is_utf8($value) ? $value : Encode::decode( 'UTF-8', $value ) },
        sub ($value) { return utf8::is_utf8($value) ? Encode::encode( 'UTF-8', $value ) : $value },
      );
    local $^O = 'MSWin32';
    no warnings 'redefine';                                                         ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Windows::Path::characters = $characters;
    local *Test::Mutation::Windows::Path::native     = $native;
    local *Time::HiRes::time                         = sub { return $clock };
    local *Test::Mutation::Windows::FileTime::_times = sub ( $path, $restore ) {    ## no critic (Variables::ProtectPrivateVars)
        if ( defined $restore ) {
            push @applied, [ $path, $restore ];
            return 1;
        }
        return $available ? $stamp : undef;
    };
    my $state = Test::Mutation::Tree::snapshot( root => "$base/original", skip => [], known => {} );
    my ( $identity, $digest ) = split /\0/, $state->{'lib/Clock.pm'};
    my $fingerprint = unpack 'H*', substr $stamp, 8;
    like $identity, qr/\Afile [0-7]{4} \Q$fingerprint\E\z/, 'the native snapshot supplies the recorded identity';
    is $digest, Digest::SHA::sha256_hex("1;\n"),
      'a recent native change requires hashing even with old Perl timestamps';

    my $destination = "$base/native-copy";
    Test::Mutation::Tree::copy( from => "$base/original", to => $destination, skip => [], link => [] );
    is \@applied, [ [ Test::Mutation::Windows::Path::wide("$destination/lib/Clock.pm"), $stamp ] ],
      'the destination receives the exact timestamp record from its source';
    $available = 0;
    like
      dies { Test::Mutation::Tree::copy( from => "$base/original", to => "$base/unverified", skip => [], link => [] ) },
      object { call id => 'file-unreadable' }, 'the copy reports a missing source timestamp record';
    ok !-e "$base/unverified/lib/Clock.pm", 'the failed lookup leaves the unverified file out of the destination';
};

my $product = write_file( "$base/original/blib/lib/Clock.pm", "1;\n" );
write_file( "$base/original/Makefile.PL", "1;\n" );
clocks( 'set', $product, 2_500_000, 2_500_000 );
my %build = (
    root      => "$base/original",
    perl      => $^X,
    native    => { sources => [], objects => [] },
    libraries => ["$base/original/blib/lib"],
    targets   => ['lib/Clock.pm'],
    in_place  => 1,
    run       => sub { die 'unexpected build' }
);
like dies { Test::Mutation::Build::prepare(%build) }, qr/needs a rebuild/,
  'a product made earlier in the same second is stale';
clocks( 'set', $product, $access, $modified );
is Test::Mutation::Build::prepare(%build), [], 'an equally recent product is current';
done_testing;

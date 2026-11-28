use v5.36;
use Test2::V0;
use Cwd        ();
use File::Temp ();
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

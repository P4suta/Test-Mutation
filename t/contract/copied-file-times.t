use v5.36;
use Test2::V0;
use Cwd         ();
use File::Temp  ();
use Time::HiRes ();
use lib 't/e2e/lib';
use Fixture qw(write_file);
use Test::Mutation::Build;
use Test::Mutation::Tree;

my $base   = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my $source = write_file( "$base/original/lib/Clock.pm", "1;\n" );
my $clock  = write_file( "$base/clock.ps1",             <<'POWERSHELL' );
param([string]$Mode,[string]$Path,[int]$Access=0,[int]$Write=0)
$ErrorActionPreference='Stop'
$epoch=[DateTimeOffset]::FromUnixTimeSeconds(1600000000).UtcDateTime
if ($Mode -eq 'set') {
    [IO.File]::SetLastAccessTimeUtc($Path,$epoch.AddTicks($Access))
    [IO.File]::SetLastWriteTimeUtc($Path,$epoch.AddTicks($Write))
} else {
    Write-Output ([IO.File]::GetLastAccessTimeUtc($Path).Ticks - $epoch.Ticks)
    Write-Output ([IO.File]::GetLastWriteTimeUtc($Path).Ticks - $epoch.Ticks)
}
POWERSHELL

sub clocks ( $mode, $path, @times ) {
    if ( $^O eq 'MSWin32' ) {
        open my $out, '-|', 'powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $clock, $mode, $path,
          @times
          or die "run native clock: $!";
        chomp( my @result = <$out> );
        close $out or die "native clock failed with status $?";
        return @result;
    }
    if ( $mode eq 'set' ) {
        my @seconds = map { 1_600_000_000 + $_ / 10_000_000 } @times;
        Time::HiRes::utime( $seconds[0], $seconds[1], $path ) or die "set subsecond times: $!";
        return;
    }
    return map { sprintf '%.0f', ( $_ - 1_600_000_000 ) * 10_000_000 } ( Time::HiRes::stat($path) )[ 8, 9 ];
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

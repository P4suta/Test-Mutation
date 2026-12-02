use v5.36;
use File::Temp ();
use lib 'xt/lib';
use Test2::V0;
use ShimMeasurement ();

my $root = File::Temp::tempdir( CLEANUP => 1 );

is ShimMeasurement::copy_fixture($root), undef, 'the fixture copy completes';

for my $path (
    'lib/Test/Mutation/Shim.pm',                'lib/Test/Mutation/CompilerInputs.pm',
    'lib/Test/Mutation/Windows/LexicalPath.pm', 't/shim/lib/ShimHarness.pm',
    't/lib/BoundedProcessCapture.pm',           't/lib/BoundedLinuxProcessTree.pm',
  )
{
    ok -f "$root/$path", "the fixture contains $path";
}

ok !-e "$root/lib/Test/Mutation/CLI.pm", 'the fixture omits an unrelated driver module';

done_testing;

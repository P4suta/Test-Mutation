use v5.36;
use File::Temp ();
use lib 't/lib', 'xt/lib';
use Test2::V0;
use Gate;
use ShimMeasurement ();

my $root = File::Temp::tempdir( CLEANUP => 1 );

is ShimMeasurement::copy_fixture($root), undef, 'the fixture copy completes';

my @paths = (
    'lib/Test/Mutation/Shim.pm',                'lib/Test/Mutation/CompilerInputs.pm',
    'lib/Test/Mutation/Windows/LexicalPath.pm', 't/shim/lib/ShimHarness.pm',
    't/lib/BoundedProcessCapture.pm',           't/lib/BoundedLinuxProcessTree.pm',
);
for my $path (@paths) {
    ok -f "$root/$path", "the fixture contains $path";
}

ok !-e "$root/lib/Test/Mutation/CLI.pm", 'the fixture omits an unrelated driver module';

subtest 'the fixture rejects a destination that cannot hold its library' => sub {
    my $blocked = File::Temp::tempdir( CLEANUP => 1 );
    open my $library, '>', "$blocked/lib" or die "create blocked library: $!\n";
    close $library or die "close blocked library: $!\n";
    like dies { ShimMeasurement::copy_fixture($blocked) }, qr/(?:copy|directory|mkdir)/i,
      'a blocked destination cannot produce a partial fixture';
};

Gate::checked( 'shim fixture files', scalar @paths, at_least => 6 );
done_testing;

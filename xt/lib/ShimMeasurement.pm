package ShimMeasurement;
use v5.36;
use File::Copy ();
use File::Path ();
use Test::Mutation::Tree;

sub copy_fixture ($root) {
    File::Path::make_path("$root/lib/Test/Mutation/Windows");
    for my $file (
        'lib/Test/Mutation/Shim.pm',
        'lib/Test/Mutation/CompilerInputs.pm',
        'lib/Test/Mutation/Windows/LexicalPath.pm',
      )
    {
        File::Copy::copy( $file, "$root/$file" ) or die "copy $file: $!\n";
    }
    for my $tree (qw(t/shim t/lib)) {
        Test::Mutation::Tree::copy( from => $tree, to => "$root/$tree", skip => [], link => [] );
    }
    return;
}

1;

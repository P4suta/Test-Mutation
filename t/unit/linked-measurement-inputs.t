use v5.36;
use Test2::V0;
use Cwd         ();
use Digest::SHA ();
use File::Temp  ();
use lib 't/e2e/lib';
use Fixture qw(write_file);
use Test::Mutation::Report::Publication;
use Test::Mutation::Store::Key;
use Test::Mutation::Tree;

my $base    = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my $project = "$base/project";
my $copy    = "$base/copy";
my $library = 'vendor';
isa_ok dies { Test::Mutation::Store::Key::project( $project, [], [], 'extra' ) }, ['Error::TypeTiny'],
  'a project fingerprint requires a root and two path lists';
write_file( "$project/$library/Value.pm", "1;\n" );
write_file( "$base/other/Value.pm",       "1;\n" );
Test::Mutation::Tree::copy( from => $project, to => $copy, skip => [], link => [$library] );
my $expected = Test::Mutation::Store::Key::workspace( $project, [], [$library] );
my $observed;
is dies { $observed = Test::Mutation::Store::Key::workspace( $copy, [], [$library], $project ) }, undef,
  'the original link is accepted when the workspace is validated';
is $observed, $expected, 'the link created for a workspace retains the original input directory';
unlink "$copy/$library" or die "remove the fixture link: $!";
symlink "$base/other", "$copy/$library" or die "link the other input: $!";
is dies { Test::Mutation::Store::Key::workspace( $copy, [], [$library], $project ) },
  object { call id => 'measurement-inputs-changed' }, 'a link to identical files elsewhere is a different input';

my $reports = "$project/history";
write_file( "$reports/mutation.json", 'published' );
Test::Mutation::Report::Publication::record( $project, $reports,
    { 'mutation.json' => Digest::SHA::sha256_hex('published') } );
symlink 'history', "$project/inputs" or die "alias the published inputs: $!";
is Test::Mutation::Store::Key::published_outputs( $project, [], [] ), [],
  'the copy keeps a publication directory reachable through a directory link';
is Test::Mutation::Store::Key::project( $project, [], [] )->{digest}, Test::Mutation::Store::Key::tree( $project, [] ),
  'the input digest includes reports reached through the linked directory';
symlink $project, "$base/checkout" or die "alias the project root: $!";
is Test::Mutation::Store::Key::published_outputs( "$base/checkout", [], [] ), [],
  'the linked directory keeps its reports when the project root also has an alias';
done_testing;

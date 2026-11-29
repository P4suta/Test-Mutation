use v5.36;
use Test2::V0;
use Cwd               ();
use Digest::SHA       ();
use File::Spec::Win32 ();
use File::Temp        ();

my %native_targets;

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::readlink = sub : prototype(_) ($file) {
        return $native_targets{$file} if exists $native_targets{$file};
        return CORE::readlink($file);
    };
}

use lib 't/lib', 't/e2e/lib';
use Capability;
use Fixture qw(write_file);
use Test::Mutation::Report::Publication;
use Test::Mutation::Store::Key;
use Test::Mutation::Tree;

Capability::need(
    'directory-symlinks',
    Capability::directory_symlinks(),
    'the linked measurement fixtures require directory symbolic links'
);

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

subtest 'a workspace link retains the complete Windows directory name' => sub {
    my $name = "\x83\x5c";
    local $^O              = 'MSWin32';
    local @File::Spec::ISA = ('File::Spec::Win32');    ## no critic (Variables::ProtectPrivateVars)
    local $INC{'Win32.pm'} = __FILE__;
    no warnings qw(once redefine);
    local *Win32::GetACP = sub { return 932 };
    my $validate = sub { Test::Mutation::Store::Key::workspace( $copy, [], [$library], "Q:/original/$name" ) };
    $native_targets{"$copy/$library"} = "Q:\\original\\$name\\$library";
    is dies { $validate->() }, undef, 'the target returned by the native filesystem matches the selected input';
    $native_targets{"$copy/$library"} = "Q:\\original\\$name$library";
    is dies { $validate->() }, object { call id => 'measurement-inputs-changed' },
      'a different target with no separator after the multibyte character is refused';
};

my $reports = "$project/history";
write_file( "$reports/mutation.json", 'published' );
Test::Mutation::Report::Publication::record( $project, $reports,
    { 'mutation.json' => Digest::SHA::sha256_hex('published') } );
my $published = Test::Mutation::Store::Key::published_outputs( $project, [], [] );
is [ sort @$published ],
  [qw(history history/.test-mutation-outputs history/mutation.json)],
  'a directory containing only verified reports is itself a generated output';
symlink 'history', "$project/inputs" or die "alias the published inputs: $!";
is Test::Mutation::Store::Key::published_outputs( $project, [], [] ), [],
  'the copy keeps a publication directory reachable through a directory link';
is Test::Mutation::Store::Key::project( $project, [], [] )->{digest}, Test::Mutation::Store::Key::tree( $project, [] ),
  'the input digest includes reports reached through the linked directory';
symlink $project, "$base/checkout" or die "alias the project root: $!";
is Test::Mutation::Store::Key::published_outputs( "$base/checkout", [], [] ), [],
  'the linked directory keeps its reports when the project root also has an alias';
my $physical = Test::Mutation::Tree->can('physical');

for my $unavailable ( $project, "$project/inputs" ) {
    no warnings 'redefine';
    local *Test::Mutation::Tree::physical = sub ($path) {
        return if $path eq $unavailable;
        return $physical->($path);
    };
    is warnings {
        is Test::Mutation::Store::Key::published_outputs( $project, [], [] ), [],
          'a readable link whose final name cannot be verified keeps possible report inputs in the copy';
    }, [], 'unavailable native names produce no path comparison warnings';
}
unlink "$project/inputs" or die "remove the report alias: $!";
symlink "$base/other", "$project/inputs" or die "point the alias at external data: $!";
{
    no warnings 'redefine';
    local *Test::Mutation::Tree::physical = sub ($path) {
        return '/history' if $path eq "$project/inputs";
        return $physical->($path);
    };
    is [ sort @{ Test::Mutation::Store::Key::published_outputs( $project, [], [] ) } ], [ sort @$published ],
      'an external volume path does not preserve a same-named project output';
}
unlink "$project/inputs" or die "remove the external directory link: $!";

my $outside = "$base/other";
symlink $outside, "$project/external" or die "link the external data: $!";
my $before = Test::Mutation::Store::Key::tree( $project, ['external/Value.pm'] );
write_file( "$outside/Value.pm", "changed\n" );
isnt Test::Mutation::Store::Key::tree( $project, ['external/Value.pm'] ), $before,
  'a directory link exposes the external project data even if the copy omits a matching local name';

my $source = "$base/file-project";
my $trial  = "$base/file-copy";
write_file( "$source/input",     'original' );
write_file( "$base/replacement", 'other' );
Test::Mutation::Tree::copy( from => $source, to => $trial, skip => [], link => ['input'] );
my $original = Test::Mutation::Store::Key::workspace( $source, [], ['input'] );
my $read     = Test::Mutation::Store::Key->can('file');
{
    no warnings 'redefine';
    local *Test::Mutation::Store::Key::file = sub ($path) {
        unlink "$trial/input" or die "remove the validated link: $!";
        symlink "$base/replacement", "$trial/input" or die "replace the validated link: $!";
        return $read->($path);
    };
    is Test::Mutation::Store::Key::workspace( $trial, [], ['input'], $source ), $original,
      'after validating an explicit file link the digest reads the original file';
}
done_testing;

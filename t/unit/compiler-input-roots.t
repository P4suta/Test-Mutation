use v5.36;
use Test2::V0;
use File::Spec::Win32 ();
use File::Temp        ();
use lib 't/e2e/lib';
use Fixture qw(write_file);
use Test::Mutation::Runner;
use Test::Mutation::Windows::Path;
use Test::Mutation::Workspace;

my $directory = File::Temp::tempdir( CLEANUP => 1 );
my @observed  = ( 'C:/project/lib/Source.pm', 'C:\work\tmp\input', 'C:/project/link', 'C:\project-extra\Settings' );
write_file( "$directory/inputs", join( "\n", ( map { unpack 'H*', $_ } @observed ), '.', q{} ) );
my $workspace =
  Test::Mutation::Workspace->new( directory => 'C:/work/tmp', _lock => File::Temp->new( DIR => $directory ) );
my $run = { project => 'C:/project', workspace => $workspace };
{
    local $^O              = 'MSWin32';
    local @File::Spec::ISA = ('File::Spec::Win32');
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Cwd::abs_path                           = sub ($path) { return $path };
    local *Test::Mutation::Windows::Path::resolved = sub ($path) {
        $path =~ tr{\\}{/};
        return $path eq 'C:/project/link' ? 'D:/vendor/linked' : $path;
    };
    ## no critic (Subroutines::ProtectPrivateSubs Variables::ProtectPrivateVars)
    local *Test::Mutation::Runner::_compiler_input_digest = sub ( $, $path ) { return "digest of $path" };
    my $inputs = Test::Mutation::Runner::_compiler_inputs( $run, $directory, {} );
    is $inputs,
      {
        'D:/vendor/linked'          => 'digest of D:/vendor/linked',
        'C:/project-extra/Settings' => 'digest of C:/project-extra/Settings'
      },
      'project and workspace inputs are covered locally while an external link and a neighboring project retain their digests';
    is [ Test::Mutation::Runner::_inside( 'C:/project', 'C:\project\.mutation\cache' ) ], ['.mutation/cache'],
      'the cache in a Windows project is excluded under its project-relative name';
    is [ Test::Mutation::Runner::_inside( 'C:/project', 'D:/project/.mutation' ) ], [],
      'a different drive has no project-relative output name';
    is [ Test::Mutation::Runner::_inside( 'C:/project', 'C:/project' ) ], [],
      'a report that targets the project root does not exclude the entire tree';
    ## use critic
}

subtest 'compiler inputs resolve candidates without resolving known physical roots again' => sub {
    my $project = "$directory/project";
    my $work    = "$directory/work";
    my $physical_workspace =
      Test::Mutation::Workspace->new( directory => $work, _lock => File::Temp->new( DIR => $directory ) );
    my @candidates = ( "$project/link", "$work/input", "$directory/alias" );
    write_file( "$directory/inputs", join( "\n", ( map { unpack 'H*', $_ } @candidates ), '.', q{} ) );
    my @resolved;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    ## no critic (Subroutines::ProtectPrivateSubs Variables::ProtectPrivateVars)
    local *Test::Mutation::Tree::physical = sub ($path) {
        push @resolved, $path;
        return $path eq "$project/link" || $path eq "$directory/alias" ? "$directory/external/input" : $path;
    };
    local *Test::Mutation::Runner::_compiler_input_digest = sub ( $, $path ) { return "digest of $path" };
    my $inputs = Test::Mutation::Runner::_compiler_inputs( { project => $project, workspace => $physical_workspace },
        $directory, {} );
    is $inputs, { "$directory/external/input" => "digest of $directory/external/input" },
      'aliases share one external identity while a physical workspace input stays covered';
    is \@resolved, \@candidates, 'only recorded candidates need physical resolution';
    ## use critic
};
done_testing;

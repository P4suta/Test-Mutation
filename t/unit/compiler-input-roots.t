use v5.36;
use Test2::V0;
use File::Spec::Win32 ();
use File::Temp        ();
use lib 't/e2e/lib';
use Fixture qw(write_file);
use Test::Mutation::Runner;
use Test::Mutation::Tree;
use Test::Mutation::Windows::Path;
use Test::Mutation::Workspace;

sub compiler_binding ($path) {
    return Test::Mutation::Tree::find_root( Test::Mutation::Tree::absolute($path) );
}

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
        'C:/project/link'           => 'digest of D:/vendor/linked',
        'C:/project-extra/Settings' => 'digest of C:/project-extra/Settings'
      },
      'project and workspace inputs are covered locally while external bindings retain their logical identities';
    is [ Test::Mutation::Runner::_inside( 'C:/project', 'C:\project\.mutation\cache' ) ], ['.mutation/cache'],
      'the cache in a Windows project is excluded under its project-relative name';
    is [ Test::Mutation::Runner::_inside( 'C:/project', 'D:/project/.mutation' ) ], [],
      'a different drive has no project-relative output name';
    is [ Test::Mutation::Runner::_inside( 'C:/project', 'C:/project' ) ], [],
      'a report that targets the project root does not exclude the entire tree';
    ## use critic
}

subtest 'compiler inputs resolve candidates without resolving known physical roots again' => sub {
    my $project = compiler_binding("$directory/project");
    my $work    = compiler_binding("$directory/work");
    my $physical_workspace =
      Test::Mutation::Workspace->new( directory => $work, _lock => File::Temp->new( DIR => $directory ) );
    my @candidates = map { compiler_binding($_) } ( "$project/link", "$work/input", "$directory/alias" );
    my $external   = "$directory/external/input";
    write_file( "$directory/inputs", join( "\n", ( map { unpack 'H*', $_ } @candidates ), '.', q{} ) );
    my @resolved;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    ## no critic (Subroutines::ProtectPrivateSubs Variables::ProtectPrivateVars)
    local *Test::Mutation::Tree::physical = sub ($path) {
        push @resolved, $path;
        return $path eq $candidates[0] || $path eq $candidates[2] ? $external : $path;
    };
    my @digested;
    local *Test::Mutation::Runner::_compiler_input_digest = sub ( $, $path ) {
        push @digested, $path;
        return "digest of $path";
    };
    my $inputs = Test::Mutation::Runner::_compiler_inputs( { project => $project, workspace => $physical_workspace },
        $directory, {} );
    is $inputs,
      {
        $candidates[0] => "digest of $external",
        $candidates[2] => "digest of $external"
      },
      'each external alias retains its logical binding while a physical workspace input stays covered';
    is \@resolved, \@candidates,        'only recorded candidates need physical resolution';
    is \@digested, [ ($external) x 2 ], 'content digests inspect each current physical target';
    ## use critic
};

subtest 'compiler input identity survives an external alias retarget' => sub {
    my $retarget_project = compiler_binding("$directory/retarget-project");
    my $retarget_work    = compiler_binding("$directory/retarget-work");
    my $logical          = compiler_binding("$directory/compiler-link");
    my @physical         = ( "$directory/target-a", "$directory/target-b" );
    my $retarget_workspace =
      Test::Mutation::Workspace->new( directory => $retarget_work, _lock => File::Temp->new( DIR => $directory ) );
    write_file( "$directory/inputs", join( "\n", unpack( 'H*', $logical ), '.', q{} ) );
    my $retarget_run = { project => $retarget_project, workspace => $retarget_workspace };
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    ## no critic (Subroutines::ProtectPrivateSubs Variables::ProtectPrivateVars)
    local *Test::Mutation::Tree::physical = sub ($path) {
        is $path, $logical, 'the observer resolves the same logical binding';
        return shift @physical;
    };
    local *Test::Mutation::Runner::_compiler_input_digest = sub ( $, $path ) { return "digest of $path" };

    is Test::Mutation::Runner::_compiler_inputs( $retarget_run, $directory, {} ),
      { $logical => "digest of $directory/target-a" },
      'the initial observation keys the current target by its logical binding';
    is Test::Mutation::Runner::_compiler_inputs( $retarget_run, $directory, {} ),
      { $logical => "digest of $directory/target-b" },
      'retargeting changes the digest without changing the binding identity';
    ## use critic
};

subtest 'an external binding keeps its identity while its target lies in the project' => sub {
    my $project  = compiler_binding("$directory/covered-project");
    my $work     = compiler_binding("$directory/covered-work");
    my $external = compiler_binding("$directory/shared-settings");
    write_file( "$directory/inputs", join( "\n", unpack( 'H*', $external ), '.', q{} ) );
    my $covered_workspace =
      Test::Mutation::Workspace->new( directory => $work, _lock => File::Temp->new( DIR => $directory ) );
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    ## no critic (Subroutines::ProtectPrivateSubs Variables::ProtectPrivateVars)
    local *Test::Mutation::Tree::physical                 = sub ($path) { return "$project/settings" };
    local *Test::Mutation::Runner::_compiler_input_digest = sub ( $, $path ) { return "digest of $path" };

    is Test::Mutation::Runner::_compiler_inputs( { project => $project, workspace => $covered_workspace },
        $directory, {} ),
      { $external => "digest of $project/settings" },
      'the project tree covers the target but not the binding that a retarget can change';
    ## use critic
};

subtest 'a copied binding persists under its project path' => sub {
    my $project  = compiler_binding("$directory/copied-project");
    my $work     = compiler_binding("$directory/copied-work");
    my $external = "$directory/vendor/operand";
    my $name     = Test::Mutation::Tree::name($project);
    my @copied   = (
        "$work/tree/$name/lib/operand", "$work/slot/2/$name/lib/operand",
        "$work/tmp/operand",            "$work/tree/other-project/lib/operand"
    );
    my $copied_workspace =
      Test::Mutation::Workspace->new( directory => $work, _lock => File::Temp->new( DIR => $directory ) );
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    ## no critic (Subroutines::ProtectPrivateSubs Variables::ProtectPrivateVars)
    local *Test::Mutation::Tree::physical                 = sub ($path) { return $external };
    local *Test::Mutation::Runner::_compiler_input_digest = sub ( $, $path ) { return "digest of $path" };
    my $observe = sub ($binding) {
        write_file( "$directory/inputs", join( "\n", unpack( 'H*', compiler_binding($binding) ), '.', q{} ) );
        return Test::Mutation::Runner::_compiler_inputs( { project => $project, workspace => $copied_workspace },
            $directory, {} );
    };

    is $observe->( $copied[0] ), { compiler_binding("$project/lib/operand") => "digest of $external" },
      'the reference copy maps back to the project binding';
    is $observe->( $copied[1] ), { compiler_binding("$project/lib/operand") => "digest of $external" },
      'a job copy maps back to the same project binding';
    is $observe->( $copied[2] ), undef, 'a workspace binding outside every copy leaves the inputs unknown';
    is $observe->( $copied[3] ), undef, 'a binding beside the project copy leaves the inputs unknown';
    ## use critic
};
done_testing;

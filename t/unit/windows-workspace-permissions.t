use v5.36;
use Test2::V0;
use lib 't/lib';
use Capability;
use File::Temp ();
use Test::Mutation::Tree;

Capability::need( 'windows-native', $^O eq 'MSWin32', 'Windows file security descriptors require native Windows' );

my $parent = File::Temp::tempdir( CLEANUP => 1 );
my $shell  = "$ENV{SystemRoot}/System32/WindowsPowerShell/v1.0/powershell.exe";
my @check  = ( $shell, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 't/unit/fixtures/workspace-access.ps1' );
is system( @check, 'prepare', $parent ), 0, 'the test parent holds an inheritable marker grant'
  or bail_out 'could not prepare the test directory';
mkdir "$parent/control" or die "mkdir: $!";
is system( @check, 'control', "$parent/control" ), 0, 'an ordinary directory inherits the grant';

my $workspace = Test::Mutation::Tree::temporary( $parent, 'run-' );
is system( @check, 'directory', $workspace ), 0, 'the caller alone has access to the private workspace';
mkdir "$workspace/nested" or die "mkdir: $!";
open my $file, '>', "$workspace/nested/data" or die "open: $!";
close $file or die "close: $!";
is system( @check, 'file', "$workspace/nested/data" ), 0, 'a file inherits only the workspace user grant';

open my $source, '>', "$parent/control/input" or die "open: $!";
close $source or die "close: $!";
Test::Mutation::Tree::copy( from => "$parent/control", to => "$workspace/reference", skip => [], link => [] );
is system( @check, 'file', "$workspace/reference/input" ), 0, 'a project copy inherits the private workspace grant';

done_testing;

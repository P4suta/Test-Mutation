use v5.36;
use Test2::V0;
use lib 't/lib', 'xt/discovery/lib';
use Capability;
use Discovery::Engine;
use Discovery::Project;
use Gate;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'owned process groups require POSIX' );

my $project = Discovery::Project->new;
my $script  = $project->write(
    'emit.pl',
    <<'PERL'
use v5.36;
print STDOUT 'O' x 20;
print STDERR 'E' x 20;
PERL
);
my $run = Discovery::Engine->new( command => $script )->execute(
    $project,
    $project->directory('temporary'),
    deadline     => 1,
    output_limit => 32,
);

is $run->{overflowed}, 1, 'the discovery runner reports output beyond its capture limit';
is length( $run->{stdout} ) + length( $run->{stderr} ), 32,
  'the discovery runner retains no more than one shared limit';

Gate::checked( 'discovery output capture cases', 2, at_least => 2 );
done_testing;

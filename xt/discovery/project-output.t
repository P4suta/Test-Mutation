use v5.36;
use Test2::V0;
use lib 't/lib', 'xt/discovery/lib';
use BoundedProcessCapture ();
use Capability;
use Discovery::Project;
use Gate;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'owned process groups require POSIX' );

local $BoundedProcessCapture::DELIVER = sub {    ## no critic (Variables::ProhibitPackageVars)
    my ( $signal, $target ) = @_;
    return CORE::kill $signal, $target < 0 ? -$target : $target;
};

subtest 'the project rejects a partial verdict beyond the shared output bound' => sub {
    my $project = Discovery::Project->new( prove_output_limit => 8 );
    $project->write( 't/long-test-name.t', "1..1\nok 1 - passes\n" );
    is $project->proves('t/long-test-name.t'), {}, 'prove output beyond the shared limit supplies no partial verdict';
};

Gate::checked( 'discovery prove capture cases', 1, at_least => 1 );
done_testing;

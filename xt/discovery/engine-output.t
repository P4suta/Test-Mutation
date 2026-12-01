use v5.36;
use Test2::V0;
use lib 't/lib', 'xt/discovery/lib';
use Capability;
use Discovery::Check;
use Discovery::Engine;
use Discovery::Project;
use Gate;
use BoundedProcessCapture ();

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'owned process groups require POSIX' );

my $project = Discovery::Project->new;
my @signals;
local $BoundedProcessCapture::DELIVER = sub {    ## no critic (Variables::ProhibitPackageVars)
    my ( $signal, $target ) = @_;
    push @signals, [ $signal, $target ];
    return CORE::kill $signal, $target < 0 ? -$target : $target;
};

my $waiting = $project->write(
    'waiting.pl',
    <<'PERL'
use v5.36;
print STDERR "ready\n";
sleep 1 while 1;
PERL
);
my $signaled = Discovery::Engine->new( command => $waiting )->execute(
    $project,
    $project->directory('temporary'),
    deadline => 1,
    during   => sub ($at) { return $at->{stderr} eq "ready\n" ? 'TERM' : undef },
);
is [ $signaled->@{qw(stderr signal hung)} ], [ "ready\n", 15, 0 ],
  'the discovery observer requests a signal from a bounded output snapshot';
is $signals[0][0], 'TERM', 'the observer names the requested signal';
cmp_ok $signals[0][1], '>', 1, 'the observer signal names the exact positive child';

subtest 'the discovery runner rejects output beyond its shared bound' => sub {
    @signals = ();
    my $emitting = $project->write(
        'emit.pl',
        <<'PERL'
use v5.36;
print STDOUT 'O' x 20;
print STDERR 'E' x 20;
PERL
    );
    my $run = Discovery::Engine->new( command => $emitting )->execute(
        $project,
        $project->directory('temporary'),
        deadline     => 1,
        output_limit => 32,
    );

    is $run->{overflowed}, 1, 'the discovery runner reports output beyond its capture limit';
    is length( $run->{stdout} ) + length( $run->{stderr} ), 32,
      'the discovery runner retains no more than one shared limit';
    is [ Discovery::Check::findings( ['completes'], run => Discovery::Engine->new->normalize($run) ) ],
      ['the run exceeds its output limit'], 'an overflow cannot become a valid discovery result';
};

subtest 'a deadline finding retains the pending cache sample' => sub {
    my $run = {
        exit              => 0,
        signal            => 0,
        hung              => 1,
        stderr            => "Cache verification sample abc123: 3 verdicts (a, b, c)\n",
        overflowed        => 0,
        baseline_failures => [],
        reported          => 0,
    };
    is [ Discovery::Check::findings( ['completes'], run => $run ) ],
      ['the run exceeds its deadline after cache verification sample abc123: 3 verdicts (a, b, c)'],
      'the timeout names the exact reproducible verification context';
};

Gate::checked( 'discovery output capture cases', 7, at_least => 7 );
done_testing;

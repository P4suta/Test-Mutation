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
    return CORE::kill $signal, $target;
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
is [ grep { $_->[0] eq 'TERM' } @signals ], [], 'the observer request stays on the supervisor channel';
my @unsafe_cleanup = grep { $_->[0] ne 'KILL' || $_->[1] >= -1 } @signals;
ok @signals && !@unsafe_cleanup, 'direct delivery remains limited to an owned cleanup group';

subtest 'the discovery observer forwards its polling interval' => sub {
    my %arguments;
    no warnings 'redefine';
    local *Discovery::Engine::capture_command = sub (%given) {    ## no critic (Variables::ProtectPrivateVars)
        %arguments = %given;
        return {
            exit                       => 0,
            signal                     => 0,
            stdout                     => q{},
            stderr                     => q{},
            overflowed                 => 0,
            timed_out                  => 0,
            descendant_cleanup_signals => 0,
            cleanup_errors             => [],
        };
    };
    Discovery::Engine->new->execute(
        $project,
        $project->directory('temporary'),
        during => sub { return },
        poll   => 0.001,
    );
    is $arguments{signal_interval}, 0.001, 'the bounded capture receives the discovery polling interval';
};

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

subtest 'a deadline finding retains only bounded latest progress' => sub {
    my $progress = '[ 2/20] ' . ( '1 killed, ' x 30 ) . '| 50s elapsed';
    my $run      = {
        exit              => 0,
        signal            => 0,
        hung              => 1,
        stderr            => "untrusted diagnostic payload\nCache verification sample old: 1 verdict (a)\n$progress\n",
        overflowed        => 0,
        baseline_failures => [],
        reported          => 0,
    };
    my ($finding) = Discovery::Check::findings( ['completes'], run => $run );

    like $finding, qr/\Athe run exceeds its deadline after \[ 2\/20\]/,
      'the timeout names the most recent recognized progress line';
    unlike $finding, qr/untrusted diagnostic payload/, 'the timeout excludes arbitrary standard error';
    cmp_ok length($finding), '<=', length('the run exceeds its deadline after ') + 200,
      'the retained progress context has a fixed byte bound';
    like $finding, qr/[.][.][.]\z/, 'truncated progress is explicit';
};

Gate::checked( 'discovery output capture cases', 11, at_least => 11 );
done_testing;

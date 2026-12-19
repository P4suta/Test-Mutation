use v5.36;
use Test2::V0;
use CPAN::Meta::YAML ();
use TOML::Tiny       ();
use lib 't/lib', 't/e2e/lib';
use PhysicalPath;
use Fixture qw(write_file);
use Gate;
use Library;
use Test::Mutation::Source ();

my $WARNING_SWITCHES = '-Mlib=t/lib -MNoUncapturedWarnings -MNoVanishedSharedTemporaries -MNoLostWrappers';
my $WARNING_CHECK    = "HARNESS_PERL_SWITCHES=$WARNING_SWITCHES";
my $workflow         = CPAN::Meta::YAML->read('.github/workflows/check.yml')->[0];
my $gate             = $workflow->{jobs}{gate} || {};
my @gate_steps       = @{ $gate->{steps} || [] };
my ($fast_gate)      = grep { ( $_->{name} || q{} ) eq 'fast gate' } $gate->{strategy}{matrix}{include}->@*;
is $fast_gate->{task}, 'check-hosted-policy',
  'the hosted fast gate leaves runtime and architecture matrices to their dedicated checks';
my ($discovery_gate) = grep { ( $_->{name} || q{} ) eq 'discovery oracles' } $gate->{strategy}{matrix}{include}->@*;
is $discovery_gate->{task}, 'check-discovery-oracles', 'the discovery oracles have an independent hosted time budget';
my ($qemu) = grep { ( $_->{uses} || q{} ) =~ m{\Adocker/setup-qemu-action@[0-9a-f]{40}\z} } @gate_steps;
ok !defined $qemu, 'the hosted fast gate does not repeat the local architecture matrix';

my $windows = $workflow->{jobs}{windows} || {};
is $windows->{'runs-on'}, 'windows-2025', 'the installed Windows driver runs on a native host';
my @windows_steps = @{ $windows->{steps} || [] };
ok scalar( grep { ( $_->{with}{distribution} || q{} ) eq 'strawberry' } @windows_steps ),
  'the native build uses Strawberry Perl';
cmp_ok $windows->{'timeout-minutes'} || 0, '>=', 25, 'the Windows job has room for a slower runner';
my $smoke = join "\n", map { $_->{run} || q{} } @windows_steps;
like $smoke, qr/\bgmake install\b/,                      'the Windows smoke installs its compiled driver';
like $smoke, qr{\bperl xt/bin/check-installed-driver\b}, 'the installed command and API run the consumer example';
like $smoke, qr/\bgmake test TEST_FILES=/,               'the Windows smoke runs focused source tests';
like $smoke, qr/a space and an apostrophe's.*\.ShortPath.*\bgmake test TEST_FILES=/s,
  'the Windows tests take a short temporary name whose long name holds a space and an apostrophe';

# The test harness of MakeMaker expands each pattern of the list, so a test runs when a name or a pattern matches its path.
my ($listed)    = $smoke =~ /\bTEST_FILES="([^"]*)"/;
my $patterns    = join '|', map { quotemeta =~ s{\\[*]}{[^/]*}gr } split q{ }, $listed // q{};
my $listed_test = qr/\A(?:$patterns)\z/;
ok 't/contract/messages.t' =~ $listed_test && 't/contract/lib/Space.pm' !~ $listed_test,
  'a pattern of the smoke matches the tests of one directory';

my @native = grep {
    Test::Mutation::Source::read_bytes($_) =~ /Capability::(?:need|has)\(\s*(?:'windows-native'|"windows-native")/
} Library::tests('t')->@*;
Gate::checked( 'native Windows tests', scalar @native, at_least => 1 );
my @maintained = qw(
  t/unit/bounded-windows-process-policy.t
  t/unit/bounded-command-capture.t
  t/unit/windows-events.t
  t/unit/build.t
  t/unit/native-path.t
  t/unit/command-outcome.t
  t/unit/runner-transitions.t
  t/unit/publication-capability.t
  t/unit/publication-transaction.t
  t/unit/publication-diagnostics.t
  t/unit/publication-lock-outcomes.t
  t/unit/previous-report-lock.t
  t/unit/merge-report-lock.t
  t/unit/windows-publication.t
  t/unit/compiler-input-roots.t
  t/unit/project.t
  t/unit/runner-work.t
  t/unit/signals.t
  t/shim/compiler-absolute-paths.t
  t/shim/compiler-inputs.t
  t/shim/harness.t
  t/shim/load-state.t
  t/e2e/changed-directory.t
  t/e2e/cli-errors.t
  t/e2e/journeys.t
);

for my $test (@maintained) {
    ok -f $test, "the maintained Windows test exists: $test";
}
for my $test ( @native, @maintained ) {
    like $test, $listed_test, "the Windows smoke includes $test";
}
my $tasks = TOML::Tiny::from_toml( Test::Mutation::Source::read_bytes('mise.toml') )->{tasks};
is $tasks->{'check-ci-interpreters'}{run}, 'perl xt/bin/check-ci-interpreters',
  'the interpreter checks are available locally';
ok scalar( grep { $_ eq 'mise run check-ci-interpreters' } $tasks->{'release-compatibility'}{run}->@* ),
  'recording a release includes the interpreter matrix';

my $driver            = $workflow->{jobs}{driver} || {};
my $driver_step       = $driver->{steps}[-1]      || {};
my ($driver_checkout) = grep { ( $_->{uses} || q{} ) =~ m{\Aactions/checkout@} } $driver->{steps}->@*;
is $driver_checkout->{with}{'fetch-depth'}, 0, 'the hosted driver bundle includes every commit object';
is $driver_step->{run}, 'perl xt/bin/check-ci-interpreters driver "$CHECK_PERL"',
  'the hosted driver uses the isolated interpreter runner';
is $driver_step->{env}{CHECK_COMMAND},
  'sh xt/bin/run-in-quoted-temporary-directory perl -S prove -lr -j2 t/unit t/shim t/assumptions t/contract t/discovery t/e2e xt/release-archive.t',
  'the hosted driver supplies the command that runs inside the private PID namespace under a quoted temporary directory';
my ($shim_step) = grep { ( $_->{run} || q{} ) =~ /\bprove\b/ } $workflow->{jobs}{shim}{steps}->@*;
is $shim_step->{run}, 'sh xt/bin/run-in-quoted-temporary-directory prove -l t/shim',
  'the hosted shim tests run under a quoted temporary directory on every old series';

my $scratch = PhysicalPath::temporary();
my $docker  = write_file( "$scratch/docker", <<'SH' );
#!/bin/sh
set -eu
printf '%s\t' "$@" >> "$CHECK_LOG"
printf '\n' >> "$CHECK_LOG"
case "$1" in
    build) printf 'sha256:%064d\n' 1 ;;
    run) exit "${CHECK_EXIT:-0}" ;;
    *) exit 2 ;;
esac
SH
chmod oct '755', $docker or die "make the test Docker executable: $!";
local $ENV{PATH}      = "$scratch:$ENV{PATH}";
local $ENV{CHECK_LOG} = "$scratch/commands";
write_file( $ENV{CHECK_LOG}, q{} );
is system( $^X, 'xt/bin/check-ci-interpreters' ), 0, 'all interpreter checks ran';

my @commands = map { [ split /\t/ ] } split /\n/, Test::Mutation::Source::read_bytes( $ENV{CHECK_LOG} );
my %matrix   = map { $_ => $workflow->{jobs}{$_}{strategy}{matrix} } qw(driver shim);
my @cases    = ( map { [ 'driver', $_->{perl}, $_->{require} ] } $matrix{driver}{include}->@* );
push @cases, map { [ 'shim', $_, 'toolchain' ] } $matrix{shim}{perl}->@*;
my $dockerfile = Test::Mutation::Source::read_bytes('xt/realworld/Dockerfile');
is scalar @commands, 2 * @cases, 'each hosted interpreter has a local build and a local run';
Gate::checked( 'Linux interpreter runs', scalar( grep { $_->[0] eq 'run' } @commands ), at_least => 8 );
for my $case (@cases) {
    my ( $kind, $version, $require ) = @$case;
    my $base = 'perl' . ( $version =~ s/[.]//gr );
    like $dockerfile, qr/^FROM (?:perl:\Q$version\E\@sha256:[0-9a-f]{64}|\Q$base\E[0-9]+) AS \Q$base\E$/m,
      "the $kind image selects Perl $version";
    my $build = shift @commands || [];
    my $run   = shift @commands || [];
    is $build->[0], 'build', "build the $kind on Perl $version";
    ok scalar( grep { $_ eq "CHECK_PERL=$base" } @$build ), 'build the selected interpreter';
    ok scalar( grep { $_ eq "check-$kind" } @$build ),      'select the driver or shim dependencies';
    is $run->[0], 'run', 'execute the built image';
    ok scalar( grep { $_ eq '--init' } @$run ), 'reap orphaned test processes as a hosted runner does';
    ok scalar( grep { $_ eq 'TEST_MUTATION_CAPTURE_ISOLATED=1' } @$run ), 'declare the private PID namespace';
    ok scalar( grep { $_ eq "TEST_MUTATION_REQUIRE=$require" } @$run ),   'require every hosted capability';
    ok scalar( grep { $_ eq $WARNING_CHECK } @$run ),                     'fail a test file on an uncaptured warning';
    my $step      = $workflow->{jobs}{$kind}{steps}[-1];
    my $script    = $step->{env}{CHECK_COMMAND} || $step->{run};
    my @arguments = split q{ }, $script;
    is [ @$run[ -@arguments .. -1 ] ], \@arguments, 'run the hosted test command';
}
write_file( $ENV{CHECK_LOG}, q{} );
is system( $^X, 'xt/bin/check-ci-interpreters', 'driver', '5.42' ), 0,
  'one hosted interpreter can use the same isolated runner';
my @selected = map { [ split /\t/ ] } split /\n/, Test::Mutation::Source::read_bytes( $ENV{CHECK_LOG} );
is scalar @selected, 2, 'the filtered runner builds and runs only the selected interpreter';
ok scalar( grep { $_ eq 'CHECK_PERL=perl542' } $selected[0]->@* ), 'the filtered runner builds the selected Perl';
ok scalar( grep { $_ eq 'TEST_MUTATION_CAPTURE_ISOLATED=1' } $selected[1]->@* ),
  'the filtered runner declares the private PID namespace';
subtest 'the matrix rejects a failing interpreter' => sub {
    local $ENV{CHECK_EXIT} = 9;
    write_file( $ENV{CHECK_LOG}, q{} );
    isnt system( $^X, 'xt/bin/check-ci-interpreters' ), 0, 'one failing interpreter fails the local gate';
    my @attempts = split /\n/, Test::Mutation::Source::read_bytes( $ENV{CHECK_LOG} );
    is scalar @attempts, 2, 'the first failed interpreter stops the remaining work';
};
subtest 'every test runner fails a test file on an uncaptured warning' => sub {
    for my $wrapper (qw(xt/bin/run-in-private-container xt/bin/check-capture-isolation)) {
        like Test::Mutation::Source::read_bytes($wrapper), qr/--env "\Q$WARNING_CHECK\E"/,
          "$wrapper passes the warning check into its container";
    }
    for my $job (qw(shim windows)) {
        my @steps = grep { exists( ( $_->{env} || {} )->{HARNESS_PERL_SWITCHES} ) } $workflow->{jobs}{$job}{steps}->@*;
        is [ map { $_->{env}{HARNESS_PERL_SWITCHES} } @steps ], [$WARNING_SWITCHES],
          "the hosted $job tests load the warning check";
    }

    # Every task that the local CI checks reach runs its tests in a checked wrapper or loads the check itself.
    my @pending = ('check-ci');
    my %reached;
    while ( defined( my $label = shift @pending ) ) {
        next if $reached{$label}++;
        my $entry = $tasks->{$label} or die "unknown task $label\n";
        my @lines = grep { defined } ref $entry->{run} ? $entry->{run}->@* : $entry->{run};
        push @pending, ( $entry->{depends} || [] )->@*, map { /\bmise run ([\w-]+)/g } @lines;
        my @direct =
          grep { /\bprove\b/ && !m{\Ash xt/bin/(?:run-in-private-container|check-capture-isolation) } } @lines;
        is( ( $entry->{env} || {} )->{HARNESS_PERL_SWITCHES},
            $WARNING_SWITCHES, "the $label task loads the warning check" )
          if @direct;
    }
    ok $reached{'test-release-tools'}, 'the local CI checks reach the native release tool tests';
};
done_testing;

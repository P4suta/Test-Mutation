use v5.36;
use Test2::V0;
use Archive::Tar           ();
use Carton::Snapshot       ();
use IO::Uncompress::Gunzip ();
use Config                 qw(%Config);
use Cwd                    ();
use File::Path             ();
use JSON::PP               ();
use Module::CPANfile;
use lib 't/lib', 't/e2e/lib';
use PhysicalPath;
use Fixture qw(write_file);
use Gate;
use Test::Mutation;
use Test::Mutation::Source ();

# The gate builds the distribution in a scratch copy and checks what an installation would receive.

my $BUILD_OUTPUT = qr{\A/(?:local|blib|[.]git|[.]mutation|mutation-report)(?:/|\z)|[.]log\z};

sub build_output ( $prefix, @members ) {
    return [ grep { substr( $_, length $prefix ) =~ $BUILD_OUTPUT } sort @members ];
}

subtest 'the gate rejects an archive that holds build output' => sub {
    is build_output( 'P-1', 'P-1/lib/A.pm', 'P-1/t/unit/a.t', 'P-1/localize.pm' ), [], 'sources and tests stay';
    is build_output( 'P-1', 'P-1/lib/A.pm', 'P-1/local/lib/perl5/B.pm', 'P-1/build.log', 'P-1/.git/HEAD', 'P-1/blib' ),
      [ 'P-1/.git/HEAD', 'P-1/blib', 'P-1/build.log', 'P-1/local/lib/perl5/B.pm' ],
      'installed dependencies, build output, repository data, and logs are named';
};

subtest 'native dependencies are declared in their installation phase and locked' => sub {
    for my $platform (qw(MSWin32 linux)) {
        my $spec = do { local $^O = $platform; Module::CPANfile->load('cpanfile')->prereq_specs };
        is $spec->{runtime}{requires}{'DateTime::TimeZone::Local::Win32'},
          $platform eq 'MSWin32' ? '2.06' : undef,
          "only the Windows runtime requests native time-zone discovery on $platform";
        ok !exists $spec->{test}{requires}{'DateTime::TimeZone::Local::Win32'},
          "the $platform tests do not own the runtime dependency";
        is exists $spec->{test}{requires}{'Win32::Process'} ? 1 : 0, $platform eq 'MSWin32' ? 1 : 0,
          "only Windows tests request the process module on $platform";
        ok !exists $spec->{runtime}{requires}{'Win32::Process'}, "the $platform driver has no test-only dependency";
    }
    my $snapshot = Carton::Snapshot->new( path => 'cpanfile.snapshot' );
    $snapshot->load;
    for my $module (
        'DateTime::TimeZone::Local::Win32', 'Win32::TieRegistry',
        'Win32::WinError',                  'Win32API::Registry',
        'Win32::Process',
      )
    {
        ok $snapshot->find($module), "$module has a locked distribution";
    }
};

# The matchers of a rule in one string, so a narrower rule differs from the rule for the whole manager.
sub matchers ($rule) {
    my @named = sort grep { /\Amatch/ } keys %{$rule};
    return join q{ }, map { "$_=" . join q{,}, ref $rule->{$_} ? @{ $rule->{$_} } : $rule->{$_} } @named;
}

# Renovate leaves cpanfile.snapshot alone, so its own merge would put an unlocked version on main.
sub holds_prerequisites ($rule) {
    return matchers($rule) eq 'matchManagers=cpanfile' && exists $rule->{automerge} && !$rule->{automerge} ? 1 : 0;
}

# A held update inside the shared group would keep the other updates of that group from their merge.
# The slug names the branch, and the shared preset already sets one for every minor and patch update.
sub groups_prerequisites ($rule) {
    return 0 if matchers($rule) ne 'matchManagers=cpanfile matchUpdateTypes=minor,patch';
    return $rule->{groupName} && $rule->{groupSlug} ? 1 : 0;
}

subtest 'an update of a Perl prerequisite waits for its locked version' => sub {
    my $updates = JSON::PP::decode_json( Test::Mutation::Source::read_bytes('.github/renovate.json') );
    my @rules   = @{ $updates->{packageRules} };
    is scalar( grep { holds_prerequisites($_) } @rules ), 1, 'one rule keeps every update of cpanfile for a person';
    is scalar( grep { groups_prerequisites($_) } @rules ), 1,
      'one rule gives its minor and patch updates their own branch';
    is [ grep { $_->{automerge} } @rules ], [], 'no rule of the repository merges an update by itself';

    my %held = ( matchManagers => ['cpanfile'], automerge => JSON::PP::false );
    ok holds_prerequisites( \%held ), 'a rule without an automatic merge holds the updates';
    ok !holds_prerequisites( { %held, automerge => JSON::PP::true } ), 'the gate rejects an automatic merge';
    ok !holds_prerequisites( { matchManagers => ['cpanfile'] } ),
      'the gate rejects a rule that leaves the merge to the preset';
    ok !holds_prerequisites( { %held, matchDepNames => ['PPI'] } ),  'the gate rejects a rule for one prerequisite';
    ok !holds_prerequisites( { %held, matchManagers => ['mise'] } ), 'the gate rejects a rule for another manager';

    my %grouped = (
        matchManagers    => ['cpanfile'],
        matchUpdateTypes => [ 'minor', 'patch' ],
        groupName        => 'Perl',
        groupSlug        => 'perl',
    );
    ok groups_prerequisites( \%grouped ), 'a rule with a name and a slug groups the updates';
    ok !groups_prerequisites( { %grouped, matchUpdateTypes => ['minor'] } ),
      'the gate rejects a group without the patch updates';

    for my $key (qw(groupName groupSlug)) {
        my %partial = %grouped;
        delete $partial{$key};
        ok !groups_prerequisites( \%partial ), "the gate rejects a group without $key";
    }
};

my $root    = Cwd::getcwd();
my $scratch = PhysicalPath::temporary();

open my $list, q{-|}, 'git', 'ls-files', '--cached', '--others', '--exclude-standard', '-z' or die "git: $!";
my @files = split /\0/, do { local $/ = undef; readline $list };
close $list or die 'git ls-files failed';

for my $file (@files) {
    next if !-f "$root/$file";
    my ($directory) = "$scratch/$file" =~ m{\A(.*)/};
    File::Path::make_path($directory);
    open my $in,  '<:raw', "$root/$file"    or die "read $file: $!";
    open my $out, '>:raw', "$scratch/$file" or die "write $file: $!";
    print {$out} do { local $/ = undef; readline $in }
      or die "copy $file: $!";
    close $out or die "close $file: $!";
}

sub in_scratch (@command) {
    my $pid = fork;
    die "fork: $!" if !defined $pid;
    if ( !$pid ) {
        chdir $scratch or die "chdir: $!";
        open STDOUT, '>',  "$scratch/build.log" or die "stdout: $!";
        open STDERR, '>&', \*STDOUT             or die "stderr: $!";
        exec @command or die "exec: $!";
    }
    waitpid $pid, 0;
    return $? == 0;
}

sub build_log {
    open my $log, '<', "$scratch/build.log" or return 'no build log';
    local $/ = undef;
    return scalar readline $log;
}

ok in_scratch( 'git', 'init', '--quiet' ), 'the source copy has a Git index' or diag build_log();
my @tracked = grep { -f "$scratch/$_" } @files;
ok in_scratch( 'git', 'add', '--force', '--', @tracked ), 'the index contains the distribution inputs'
  or diag build_log();

ok in_scratch( $^X, 'Makefile.PL' ), 'Makefile.PL runs' or diag build_log();
my @compiler = $^O eq 'MSWin32' ? () : qw(CC=missing-compiler LD=missing-linker);
ok in_scratch( $Config{make}, @compiler ), 'the build only needs a compiler on Windows' or diag build_log();

ok -x "$scratch/blib/script/mutation",                                                   'the command is built';
ok -f "$scratch/blib/lib/Test/Mutation.pm",                                              'the main module is built';
ok -f "$scratch/blib/lib/Test/Mutation/Report/resources/mutation-test-elements.js",      'the bundled viewer is built';
ok -f "$scratch/blib/lib/Test/Mutation/Report/resources/mutation-test-elements.LICENSE", 'with its license text';

open my $handle, '<:raw', "$scratch/MYMETA.json" or die "read MYMETA.json: $!";
my $meta = JSON::PP->new->utf8->decode( do { local $/ = undef; readline $handle } );
close $handle or die "close MYMETA.json: $!";

my $declared = Module::CPANfile->load("$root/cpanfile")->prereq_specs;
is $meta->{name},                       'Test-Mutation',                           'the distribution name';
is $meta->{version},                    Test::Mutation->VERSION,                   'the version of the main module';
is $meta->{license},                    [ 'mit', 'apache_2_0' ],                   'the licenses of the repository';
is $meta->{author},                     ['Yasunobu Sakashita'],                    'the author';
is $meta->{resources}{repository}{web}, 'https://github.com/P4suta/Test-Mutation', 'the repository';
is $meta->{resources}{bugtracker}{web}, 'https://github.com/P4suta/Test-Mutation/issues', 'the issue tracker';
is $meta->{no_index}, { directory => [ 't', 'xt' ], package => ['DB'] },
  'the index leaves out the tests and the debugger package that the shim extends';
is $meta->{prereqs}{runtime}{requires}, $declared->{runtime}{requires}, 'runtime requirements match cpanfile';
is $meta->{prereqs}{test}{requires},    $declared->{test}{requires},    'test requirements match cpanfile';

# A list of arguments keeps each path whole, whatever spaces the scratch directory holds.
open my $built, '-|', $^X, "-I$scratch/blib/lib", "$scratch/blib/script/mutation", '--version'
  or die "run the built command: $!";
my $version = do { local $/ = undef; readline $built };
close $built;
is $version, 'mutation ' . Test::Mutation->VERSION . "\n", 'the built command runs';

sub test_files {
    open my $makefile, '<', "$scratch/Makefile" or die "read Makefile: $!";
    my ($line) = grep { /\ATEST_FILES = / } readline $makefile;
    return $line;
}
is test_files(), "TEST_FILES = t/unit/*.t t/shim/*.t t/assumptions/*.t\n", 'an installation runs the quick tests';
{
    local $ENV{EXTENDED_TESTING} = 1;
    ok in_scratch( $^X, 'Makefile.PL' ), 'Makefile.PL runs for extended testing' or diag build_log();
    is test_files(), "TEST_FILES = t/unit/*.t t/shim/*.t t/assumptions/*.t t/e2e/*.t\n",
      'extended testing adds the end-to-end tests';
}
ok in_scratch( $^X, 'Makefile.PL' ), 'Makefile.PL runs again' or diag build_log();

ok in_scratch( $Config{make}, 'test' ), 'the configured make runs the tests' or diag build_log();
my ($test_files) = build_log() =~ /^Files=(\d+), Tests=\d+/m;
ok( defined $test_files && $test_files >= 25, 'and runs the unit, assumption, and shim tests' ) || diag build_log();

my @private =
  qw(.claude/worktrees/topic/lib/Unpublished.pm .env.local lib/Unpublished.pm lib/.DS_Store lib/._Module.pm);
write_file( "$scratch/$_", "local build data\n" ) for @private;
my @release_tools = qw(
  release-please-config.json xt/release-please/package.json xt/release-please/node_modules/dependency/index.js
  xt/release-publish/draft.rs xt/release-workflow.t xt/publication-workflow.t xt/release-archive.t xt/bin/verify-release-archive
  xt/local-release-check.t xt/bin/record-release-check xt/bin/verify-local-release-check
  xt/ci-interpreters.t xt/bin/check-ci-interpreters
);
my @compiled = qw(Mutation.bs Mutation.c Mutation.def Mutation.o Mutation.obj Mutation.xsc);
write_file( "$scratch/$_", "generated by the Windows build\n" ) for @compiled;
is [ grep { !in_scratch( 'git', 'check-ignore', '--quiet', $_ ) } @compiled ], [],
  'Git ignores generated native files before a build can stage them';
write_file( "$scratch/$_", "release automation\n" ) for grep { !-e "$scratch/$_" } @release_tools;
ok in_scratch( 'git', 'add', '--force', '--', @release_tools, @compiled ), 'the fixture tracks release and build files'
  or diag build_log();

symlink "$scratch/lib", "$scratch/.claude/worktrees/topic/lib-link" or die "link the shared library: $!";
write_file( "$scratch/MANIFEST", "MANIFEST\nlib/Unpublished.pm\n" );
ok in_scratch( $^X, 'xt/bin/distribution-manifest' ), 'the release regenerates the manifest from tracked sources'
  or diag build_log();
ok in_scratch( $Config{make}, 'dist' ), 'the configured make packs the distribution' or diag build_log();

my $prefix = 'Test-Mutation-' . Test::Mutation->VERSION;
my %packed = map { $_ => 1 } Archive::Tar->list_archive("$scratch/$prefix.tar.gz");
my @wanted = qw(
  Makefile.PL cpanfile META.json native/Mutation.xs.MSWin32 native/job.h native/report.xsi .perlcriticrc .perltidyrc README.md Changes LICENSE-MIT LICENSE-APACHE THIRD_PARTY_NOTICES.md bin/mutation
  lib/Test/Mutation.pm lib/Test/Mutation/Shim.pm lib/Test/Mutation/Witness/MarkerLease.pm lib/Test/Mutation/Report/resources/mutation-test-elements.js
  t/unit/tap.t t/shim/serve.t t/fixtures/calc/lib/Calc.pm
  t/e2e/confirm-detectors.t xt/bin/check-installed-driver xt/bin/confirm-self-measurement xt/lib/SelfMeasurement.pm
);
is [ grep { !$packed{"$prefix/$_"} } @wanted ], [], 'the archive holds the sources, the tests, and the notices';
is build_output( $prefix, keys %packed ),       [], 'and leaves out installed dependencies, build output, and reports';
is [ grep { $packed{"$prefix/$_"} } @private ], [],
  'worktrees, local settings and filesystem metadata stay out of the archive';
is [ grep { $packed{"$prefix/$_"} } @release_tools ], [],
  'the CPAN archive leaves out publication tools and their dependencies';
is [ grep { $packed{"$prefix/$_"} } @compiled ], [], 'the source archive leaves out generated native code and objects';
Gate::checked( 'members of the archive', scalar( keys %packed ), at_least => 150 );

IO::Uncompress::Gunzip::gunzip( "$scratch/$prefix.tar.gz" => \my $bytes ) or die 'cannot read the archive';
ok $bytes !~ /(?:LIBARCHIVE|SCHILY)[.]xattr/, 'the archive carries no extended attribute of the build machine';
is [ grep { m{/[.]_} } sort keys %packed ], [], 'and no resource fork file';

done_testing;

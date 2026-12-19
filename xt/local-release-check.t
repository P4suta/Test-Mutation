use v5.36;
use Test2::V0;
use Cwd         ();
use Time::HiRes ();
use TOML::Tiny  ();
use lib 't/lib', 't/e2e/lib';
use PhysicalPath;
use Fixture qw(write_file);
use Gate;
use Test::Mutation::Source ();

my $scratch     = PhysicalPath::temporary();
my $project     = "$scratch/project";
my $log         = "$scratch/events";
my $require_log = "$scratch/required-capabilities";
my $runner      = Cwd::abs_path('xt/bin') . '/record-release-check';

sub tool ( $name, $source ) {
    my $path = write_file( "$scratch/bin/$name", "#!/bin/sh\nset -eu\n$source" );
    chmod oct '755', $path or die "make $path executable: $!";
    return;
}

tool( 'gh', <<'SH' );
case "$1" in
    repo) printf '%s\n' 'fixture/distribution' ;;
    api) printf 'github %s\n' "$*" >> "$CHECK_LOG" ;;
    *) exit 2 ;;
esac
SH
tool( 'mise', <<'SH' );
case "$*" in
    'run check'|'run check-ci-interpreters')
        printf '%s\n' "$*" >> "$CHECK_LOG"
        if [ "$*" = 'run check' ]; then
            printf '%s\n' "${TEST_MUTATION_REQUIRE:-}" > "$CHECK_REQUIRE_LOG"
        fi
        if [ "${EDIT_AFTER:-}" = "$*" ]; then printf 'changed\n' >> source; fi
        if [ "${COMMIT_AFTER:-}" = "$*" ]; then
            git -c core.hooksPath=/dev/null -c commit.gpgsign=false -c user.name=Fixture \
                -c user.email=check@example.invalid commit --quiet --allow-empty -m 'Another commit'
        fi
        exit "${GATE_EXIT:-0}" ;;
    'run release-gate')
        printf 'run %s\n' "$(git rev-parse HEAD)" >> "$CHECK_LOG"
        if [ -n "${CHANGE_FILE:-}" ]; then printf 'changed\n' >> source; fi
        exit "${GATE_EXIT:-0}" ;;
    *) exit 2 ;;
esac
SH

write_file( "$project/source", "tracked\n" );
my @git = (
    'git',                      '-C', $project,               '-c',
    'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false', '-c',
    'user.name=Release check',  '-c', 'user.email=check@example.invalid'
);
system( @git, 'init', '-q' ) == 0     or die 'initialize the fixture';
system( @git, 'add',  'source' ) == 0 or die 'stage the source';
system( @git, 'commit', '-qm', 'source' ) == 0 or die 'commit the source';
open my $head, q{-|}, @git, 'rev-parse', 'HEAD' or die 'read the fixture commit';
chomp( my $commit = readline $head );
close $head or die 'resolve the fixture commit';

sub run_in_project (@command) {
    write_file( $log,         q{} );
    write_file( $require_log, q{} );
    my $previous = Cwd::getcwd();
    chdir $project or die "enter $project: $!";
    local $ENV{PATH}              = "$scratch/bin:$ENV{PATH}";
    local $ENV{CHECK_LOG}         = $log;
    local $ENV{CHECK_REQUIRE_LOG} = $require_log;
    my $status = system(@command);
    chdir $previous or die "return to $previous: $!";
    return [ $status >> 8, Test::Mutation::Source::read_bytes($log) ];
}

sub record () { return run_in_project( 'sh', $runner ) }

sub run_mounts ($arguments) {
    my $options = run_arguments($arguments);
    my @options = split /\n/, $options;
    my @mounts;
    while (@options) {
        my $option = shift @options;
        if ( $option =~ /\A(?:--(?:mount|tmpfs|volume|volumes-from)|-v)\z/ ) {
            die "missing Docker option value for $option" if !@options;
            push @mounts, "$option=" . shift @options;
        }
        elsif ( $option =~ /\A(--(?:mount|tmpfs|volume|volumes-from))=(.*)\z/ || $option =~ /\A(-v)(.+)\z/ ) {
            push @mounts, "$1=$2";
        }
    }
    return \@mounts;
}

sub run_arguments ($arguments) {
    my ($options) = $arguments =~ /^run\n(.*?)^sha256:[a-f0-9]{64}\n/ms;
    die 'missing Docker run image' unless defined $options;
    return $options;
}

sub expected_mounts ($hints) {
    return bag {
        item('--tmpfs=/work:exec,size=3g,uid=1000,gid=1000,mode=0755');
        item('--tmpfs=/tmp:exec,size=512m,mode=1777');
        item(
            match(
                qr{\A--mount=type=bind,source=\Q$project\E/mutation-report/[.]self-measurement[.][^/,]+/candidate[.]bundle,target=/candidate[.]bundle,readonly\z}
            )
        );
        item("--mount=type=bind,source=$hints,target=/hints,readonly") if defined $hints;
        end;
    };
}

my ( $status, $events ) = record()->@*;
is $status, 0, 'the checked release can record success';
my @events = split /\n/, $events;
is scalar @events, 3, 'one gate runs between two status updates';
Gate::checked( 'commit status updates', scalar( grep { /\Agithub / } @events ), at_least => 2 );
like $events[0], qr{repos/fixture/distribution/statuses/$commit\b.*state=pending\b.*context=release/local\b},
  'the pending status identifies the checked commit';
is $events[1], "run $commit", 'the full local release gate checks that commit';
like $events[2], qr{repos/fixture/distribution/statuses/$commit\b.*state=success\b.*context=release/local\b},
  'success follows the completed gate';

subtest 'the recording command rejects a failed release gate' => sub {
    local $ENV{GATE_EXIT} = 19;
    my $failed = record();
    isnt $failed->[0], 0, 'a failed gate fails the command';
    like $failed->[1],   qr/state=failure\b/, 'a failure supersedes any earlier success';
    unlike $failed->[1], qr/state=success\b/, 'a failed gate cannot record success';
};
subtest 'the pre-push gate checks the same clean commit on every interpreter' => sub {
    my $task       = TOML::Tiny::from_toml( Test::Mutation::Source::read_bytes('mise.toml') )->{tasks}{'check-ci'}{run};
    my $program    = ref $task eq 'ARRAY' ? join( "\n", @$task ) : $task;
    my $workflow   = Test::Mutation::Source::read_bytes('.github/workflows/check.yml');
    my ($required) = $workflow =~ /^\h*TEST_MUTATION_REQUIRE:\h*([^\r\n]+)$/m;
    ok defined $required, 'the hosted fast gate declares every required capability' or return;
    my $check = sub { return run_in_project( 'sh', '-ec', $program ) };
    my $clean = $check->();
    is $clean, [ 0, "run check\nrun check-ci-interpreters\n" ], 'the clean commit receives both checks';
    is Test::Mutation::Source::read_bytes($require_log), "$required\n",
      'the local check receives the hosted capability contract';
    my $untracked = write_file( "$project/local-only.t", "uncommitted test\n" );
    my $dirty     = $check->();
    isnt $dirty->[0], 0,   'an uncommitted test fails the pre-push check';
    is $dirty->[1],   q{}, 'the mismatched checkout starts no expensive checks';
    unlink $untracked or die "remove the temporary test: $!";

    for my $stage ( 'run check', 'run check-ci-interpreters' ) {
        local $ENV{EDIT_AFTER} = $stage;
        my $changed = $check->();
        isnt $changed->[0], 0, "an edit during $stage invalidates the result";
        is $changed->[1], "run check\n", 'a change during fast checks stops the remaining work'
          if $stage eq 'run check';
        write_file( "$project/source", "tracked\n" );
    }
    local $ENV{COMMIT_AFTER} = 'run check-ci-interpreters';
    isnt $check->()->[0], 0, 'a different clean commit cannot inherit the local result';
};
{
    local $ENV{CHANGE_FILE} = 1;
    my $changed = record();
    isnt $changed->[0], 0, 'a source edit during measurement fails the command';
    like $changed->[1], qr/state=failure\b/, 'changed sources invalidate the measurement';
}
my $dirty = record();
isnt $dirty->[0], 0,   'a dirty checkout is refused before testing';
is $dirty->[1],   q{}, 'a dirty checkout starts no gate and changes no status';
subtest 'a memory event invalidates a successful self measurement' => sub {
    my $dockerfile = Test::Mutation::Source::read_bytes('xt/realworld/Dockerfile');
    like $dockerfile, qr{perl xt/bin/run-with-memory-check .*perl xt/bin/confirm-self-measurement},
      'the container checks memory events around the measurement';
    like $dockerfile,
      qr{perl xt/bin/run-with-memory-check .*prlimit --as=1073741824:1073741824 -- perl xt/bin/confirm-self-measurement},
      'each measurement process inherits an address-space limit below the container boundary';
    like $dockerfile, qr{if \[ .*?\$memory_checked.*? = checked \] && \[ -f mutation-report/mutation.json \]},
      'only a memory check can authorize the container to return a report';
    my $guard    = Cwd::abs_path('xt/bin') . '/run-with-memory-check';
    my $counters = "$scratch/memory.events";
    my $run      = sub ( $before, $after, $status ) {
        write_file( $counters, $before );
        my $command = 'printf "%s" "$2" > "$1.next" && mv "$1.next" "$1"; printf "checked\\n"; exit "$3"';
        return run_in_project( 'sh', '-c', 'log=$1; shift; "$@" > "$log"',
            'fixture', $log, $^X, $guard, $counters, 'sh', '-c', $command, 'child', $counters, $after, $status );
    };
    my $normal = "oom 0\noom_kill 0\nmax 0\n";
    is $run->( $normal, "max 2\noom 0\noom_kill 0\n", 0 ), [ 0, "checked\n" ],
      'reclaim without exhaustion permits a clean result';
    is $run->( $normal, $normal, 19 ), [ 19, "checked\n" ],
      'an ordinary measurement failure can still return a diagnostic report';
    is $run->( $normal,        "oom 1\noom_kill 0\n", 0 ), [ 1, q{} ], 'an allocation failure withholds the report';
    is $run->( $normal,        "oom 0\noom_kill 1\n", 0 ), [ 1, q{} ], 'a killed child withholds the report';
    is $run->( "oom_kill 0\n", "oom_kill 1\n",        0 ), [ 1, q{} ], 'the legacy memory controller reports OOM kills';
    is $run->( "oom\noom_kill 0\n", $normal, 0 ), [ 1, q{} ], 'a malformed counter cannot authorize a report';
    is $run->( "max 1\n",           $normal, 0 ), [ 1, q{} ], 'a missing counter refuses to start the measurement';
    is Test::Mutation::Source::read_bytes($counters), "max 1\n", 'the child cannot run without memory accounting';

    write_file( $counters, $normal );
    my $completed = "$scratch/memory-command-completed";
    my $command   = 'printf "%s" "$2" > "$1.next" && mv "$1.next" "$1"; sleep 3; printf done > "$3"';
    my $started   = Time::HiRes::time();
    my $aborted   = run_in_project( 'sh', '-c', 'log=$1; shift; "$@" > "$log"',
        'fixture', $log, $^X, $guard, $counters, 'sh', '-c', $command, 'child', $counters,
        "oom 1\noom_kill 0\nmax 0\n", $completed );
    my $elapsed = Time::HiRes::time() - $started;
    is $aborted->[0], 1, 'a memory event fails a running measurement';
    cmp_ok $elapsed, '<', 2.5, 'the memory event stops the measurement before its command finishes';
    ok !-e $completed, 'the stopped measurement cannot complete later work';
};
subtest 'the local release tasks run a cold measurement in a bounded container' => sub {
    my $config = TOML::Tiny::from_toml( Test::Mutation::Source::read_bytes('mise.toml') );
    my $tasks  = $config->{tasks};
    my $inside = 'sh xt/bin/run-in-private-container ';
    my $quoted = $inside . 'sh xt/bin/run-in-quoted-temporary-directory ';
    is $tasks->{test}{run}, $quoted . 'prove -lr t/unit t/assumptions t/contract t/discovery',
      'component tests use the private campaign launcher and a quoted temporary directory';
    is $tasks->{'test-shim'}{run}, $quoted . 'prove -l t/shim',
      'shim tests use the private campaign launcher and a quoted temporary directory';
    is $tasks->{e2e}{run}, $quoted . 'prove -l -j2 t/e2e',
      'end-to-end tests use the private campaign launcher and a quoted temporary directory';
    is $tasks->{gate}{run}, $inside . 'prove -l -j3 xt', 'author tests use the private campaign launcher';
    is [ sort( ( $tasks->{gate}{depends} || [] )->@* ) ], [qw(discover-fast test test-shim)],
      'the author tests wait for the campaigns that their distribution checks repeat or compete with';
    is $tasks->{'discover-fast'}{depends}, ['test'], 'fast discovery waits for its overlapping component tests';
    is $tasks->{'discover-fast'}{run}, $inside . 'prove -l xt/discovery',
      'fast discovery owns the campaign resources until every file finishes';
    is $tasks->{discover}{run}, $inside . 'prove -l -j4 xt/discovery',
      'full discovery uses the private campaign launcher';
    is $tasks->{coverage}{run}, $inside . 'perl xt/bin/measure-coverage', 'coverage uses the private campaign launcher';
    is $tasks->{'verify-install'}{run}, 'prove -lv xt/install',
      'native installed-driver verification runs on the selected host';
    is $tasks->{'verify-install-linux'}{run}, $inside . 'prove -lv xt/install',
      'Linux installed-driver verification uses the private campaign launcher';
    is $tasks->{'record-release-check'}{run}, 'sh xt/bin/record-release-check',
      'the recording task executes the checked release script';
    is $tasks->{'campaign-architectures'}{run}, 'sh xt/bin/check-campaign-architectures',
      'one maintained task builds every campaign package architecture';
    ok scalar grep( { $_ eq 'campaign-architectures' } $tasks->{'check-components'}{depends}->@* ),
      'the local pull-request gate checks both campaign architectures';
    is $tasks->{'check-hosted-policy'}{run}, $inside . 'prove -l -j3 xt',
      'the hosted fast gate runs the author policy in isolation';
    is $tasks->{'check-discovery-oracles'}{run}, $tasks->{'discover-fast'}{run},
      'the hosted gate uses the same discovery oracle command without the local component dependency';
    is [ sort( $tasks->{'check-hosted-policy'}{depends}->@* ) ],
      [qw(audit capture-isolation secrets test-release-tools test-viewer)],
      'the hosted policy gate omits matrices and discovery covered by dedicated checks';
    is $tasks->{check}{run}, [ 'mise run check-components', 'mise run e2e' ],
      'one local machine runs the separately hosted CI jobs without resource contention';
    my @release = $tasks->{'release-gate'}{run}->@*;
    is $release[-1], 'mise run mutation-gate', 'the full inventory runs after compatibility and installation checks';
    my @steps = $tasks->{'mutation-gate'}{run}->@*;
    is [ @steps[ 0, 2 ] ], [ 'mise run discover-mutants', 'prove -l xt/release' ],
      'the corpus runs before the full inventory and the resulting report is verified';
    is $steps[1], 'sh xt/bin/measure-self-in-container', 'self-measurement runs through the container launcher';
    is $tasks->{mutation}{run},           $steps[1],                       'the developer task uses the same isolation';
    is $tasks->{'discover-mutants'}{run}, "$steps[1] prove -l xt/mutants", 'the corpus also runs in isolation';
    tool( 'docker', <<'SH' );
if [ "$1" = run ]; then
    printf 'distribution=%s\n' "${TEST_MUTATION_DISTRIBUTION:-}" >> "$CHECK_LOG"
fi
printf '%s\n' "$@" >> "$CHECK_LOG"
case "$1" in
    build) printf 'sha256:%064d\n' 1 ;;
    run)
        if [ -z "${MISSING_REPORT:-}" ]; then printf '%s\n' '{}'; fi
        exit "${MEASURE_EXIT:-0}" ;;
    *) exit 2 ;;
esac
SH
    my $directory = "$scratch/prior reports";
    write_file( "$directory/one.json",      q{} );
    write_file( "$directory/two days.json", q{} );
    local $ENV{TEST_MUTATION_DETECTOR_DIR} = $directory;
    write_file( "$project/source", "tracked\n" );
    my $script = Cwd::abs_path('xt/bin') . '/measure-self-in-container';
    my ( $exit, $arguments ) = run_in_project( 'sh', $script )->@*;
    is $exit, 0, 'the container supplies a report';

    for my $setting (
        '--pid=',                           '--network=none',
        '--read-only',                      '--cap-drop=ALL',
        '--security-opt=no-new-privileges', '--user=1000:1000',
        '--cpus=3',                         '--memory=4g',
        '--pids-limit=1024'
      )
    {
        like $arguments, qr/^\Q$setting\E$/m, "self-measurement passes $setting to Docker";
    }
    is run_mounts($arguments), expected_mounts($directory),
      'only the read-only bundle and detector hints come from the host';
    for my $extra ( "--mount\ntype=bind,source=$scratch,target=/extra", "-v$scratch:/extra", '--volumes-from=extra' ) {
        my $changed = $arguments =~ s/(?=^sha256:)/$extra\n/rm;
        isnt run_mounts($changed), expected_mounts($directory), 'an additional mount fails the isolation check';
    }
    is Test::Mutation::Source::read_bytes("$project/mutation-report/mutation.json"), "{}\n",
      'the release reads the new report from the container';

    local $ENV{TEST_MUTATION_DETECTOR_DIR} = q{};
    my $fresh = run_in_project( 'sh', $script );
    is $fresh->[0],               0,                      'the full measurement can run without earlier reports';
    is run_mounts( $fresh->[1] ), expected_mounts(undef), 'a fresh run mounts only the read-only bundle from the host';

    {
        local $ENV{MISSING_REPORT} = 1;
        isnt run_in_project( 'sh', $script )->[0], 0, 'a missing report rejects the run despite an earlier report';
        my $corpus = run_in_project( 'sh', $script, qw(prove -l xt/mutants) );
        is $corpus->[0], 0, 'the corpus requires its own test exit and no self-measurement report';
        is run_mounts( $corpus->[1] ), expected_mounts(undef),
          'the corpus mounts only the read-only bundle from the host';
        like $corpus->[1], qr/^prove\n-l\nxt\/mutants\n\z/m, 'the test command reaches the isolated runtime';
        like $corpus->[1], qr/^--cpus=2\n--memory=8g\n--memory-swap=8g$/m,
          'the corpus keeps its larger working set under a fixed memory limit';
    }
    my $unknown = run_in_project( 'sh', $script, 'unsupported' );
    isnt $unknown->[0], 0,   'the launcher rejects an unsupported check';
    is $unknown->[1],   q{}, 'the invalid check starts no container';
    local $ENV{MEASURE_EXIT} = 19;
    is run_in_project( 'sh', $script )->[0], 19, 'the gate rejects the container failure';
};

subtest 'the quoted temporary directory holds a space and an apostrophe' => sub {
    my $wrapper = Cwd::abs_path('xt/bin') . '/run-in-quoted-temporary-directory';
    my $base    = PhysicalPath::temporary();
    local $ENV{TMPDIR} = $base;
    open my $child, q{-|}, 'sh', $wrapper, $^X, '-e', 'print $ENV{TMPDIR}' or die "run the wrapper: $!";
    my $named = do { local $/ = undef; readline $child };
    close $child or die "the wrapper failed: $?";
    is $named, "$base/a space and an apostrophe's",
      'the command gets the quoted directory below the temporary directory';
    ok -d $named, 'and the directory exists before the command starts';
    is system( 'sh', $wrapper ) >> 8, 2, 'the wrapper refuses to run without a command';
};

subtest 'the private campaign launcher denies host authority' => sub {
    my $launcher = Test::Mutation::Source::read_bytes('xt/bin/run-in-private-container');
    my $image    = Test::Mutation::Source::read_bytes('xt/realworld/Dockerfile');
    my $architecture_check =
      -f 'xt/bin/check-campaign-architectures'
      ? Test::Mutation::Source::read_bytes('xt/bin/check-campaign-architectures')
      : q{};
    like $launcher, qr/docker build --quiet --target campaign\b/, 'the launcher selects the campaign image';
    like $image,    qr/^FROM measure-self AS campaign$/m,         'the campaign extends the measured environment';
    like $image, qr/^FROM perl\@sha256:[0-9a-f]{64} AS hosted-gate-tools$/m,
      'the package check is independent of the Perl dependency build';
    like $image, qr/^FROM hosted-gate-tools AS tool$/m, 'every hosted test image inherits the checked packages';
    like $architecture_check, qr/for platform in linux\/amd64 linux\/arm64/,
      'the package check names both supported container architectures';
    like $architecture_check,
      qr/docker build --quiet --platform "\$\{platform\}" --target campaign --file xt\/realworld\/Dockerfile [.]$/m,
      'each architecture builds the complete campaign dependencies';
    like $image, qr/^COPY xt\/bin\/base-apt-snapshot \/usr\/local\/bin\/base-apt-snapshot$/m,
      'the campaign includes the checked snapshot selector';
    like $image, qr/\bbase-apt-snapshot \/etc\/apt\/sources[.]list[.]d\/debian[.]sources\b/,
      'the campaign restores the repositories recorded by its base image';
    my $apt_sources = '-o Dir::Etc::sourcelist=/etc/apt/sources.list.d/debian.sources -o Dir::Etc::sourceparts=-';
    is scalar( () = $image =~ /\bapt-get \Q$apt_sources\E (?:update|install)\b/g ), 2,
      'APT reads only the checked snapshot file for both operations';
    like $image, qr/apt-get \Q$apt_sources\E install .*\bjq\b.*\btime\b/, 'the campaign supplies the hosted gate tools';
    unlike $image, qr/apt-get install [^\n]*\b(?:jq|time)=/,
      'the immutable snapshot selects the binary build for each architecture';
    unlike $launcher, qr/Linux\)\s*exec/,                   'Linux campaigns cannot bypass the outer PID namespace';
    like $launcher,   qr/Linux\s*\|\s*Darwin\)\s*;;/,       'Linux and macOS share the container boundary';
    unlike $launcher, qr/--pid(?:=|\s)/,                    'the container keeps the default private PID namespace';
    like $launcher,   qr/--network=none\b/,                 'the container has no network';
    like $launcher,   qr/--read-only\b/,                    'the container root is read only';
    like $launcher,   qr/--cap-drop=ALL\b/,                 'the container has no ambient capabilities';
    like $launcher,   qr/--security-opt=no-new-privileges/, 'the container cannot gain privileges';
    like $launcher,   qr/--user=1000:1000\b/,               'the container does not run as root';
    like $launcher,   qr/--cpus=3\b/,                       'the container has a CPU limit';
    like $launcher,   qr/--memory=4g\b/,                    'the container has a memory limit';
    like $launcher,   qr/--pids-limit=1024\b/,              'the container has a process limit';
    like $launcher,   qr/target=\/repo,readonly/,           'the source checkout is mounted read only';
    like $launcher, qr/git config --global --add safe[.]directory \/repo; exec/,
      'the container trusts the exact read-only checkout before running a command';
    unlike $launcher, qr/safe[.]directory\s+(?:["'])?[*]/, 'the container never trusts every Git checkout';
    unlike $launcher, qr/--privileged\b/,                  'privileged containers are forbidden';
    unlike $launcher, qr{docker\.sock},                    'the Docker control socket is forbidden';
};
subtest 'the isolated Linux install uses bundled dependencies' => sub {
    my $image     = Test::Mutation::Source::read_bytes('xt/realworld/Dockerfile');
    my $installer = Test::Mutation::Source::read_bytes('xt/install/example.t');
    like $image, qr/carton install --deployment .*--without develop/,
      'the image installs the locked non-development dependencies while it has network access';
    like $image, qr/carton bundle/, 'the image creates a cpanm-compatible dependency bundle';
    like $image, qr/^ENV TEST_MUTATION_CPAN_MIRROR=file:\/\/\/opt\/release\/vendor\/cache$/m,
      'the offline runtime names its read-only dependency bundle';
    like $installer, qr/\$ENV\{TEST_MUTATION_CPAN_MIRROR\}.*https:\/\/cpan[.]metacpan[.]org/,
      'native installs retain CPAN as the default source';
    like $installer, qr/\$installer, '--notest', '--from', \$mirror, '-L', \$prefix, \$archive/,
      'the clean installation skips upstream tests and reads dependencies from the selected source';
};
subtest 'the private campaign launcher forwards declared control environment' => sub {
    my $launcher = Cwd::abs_path('xt/bin') . '/run-in-private-container';
    my $injected = "$scratch/injected";
    my %forward  = (
        TEST_MUTATION_REQUIRE      => "class; touch $injected",
        DISCOVERY_TIER             => 'full',
        DISCOVERY_SEED             => '112358',
        TEST_MUTATION_DISTRIBUTION => 'candidate archive.tar.gz',
    );
    local @ENV{ keys %forward } = values %forward;
    my ( $launch_status, $arguments ) = run_in_project( 'sh', $launcher, qw(prove -l xt/discovery) )->@*;
    is $launch_status, 0, 'the launcher accepts declared control environment';
    for my $name ( sort keys %forward ) {
        like $arguments,                  qr/^--env\n\Q$name\E$/m, "$name is copied by name";
        unlike run_arguments($arguments), qr/\Q$forward{$name}\E/, "$name is not expanded into an argument";
    }
    like $arguments, qr/^distribution=\Q$forward{TEST_MUTATION_DISTRIBUTION}\E$/m,
      'a relative distribution path keeps its checkout-relative meaning';
    is run_mounts($arguments), bag {
        item('--tmpfs=/work:exec,size=3g,uid=1000,gid=1000,mode=0755');
        item('--tmpfs=/tmp:exec,size=512m,mode=1777');
        item("--mount=type=bind,source=$project,target=/repo,readonly");
        end;
    }, 'the private launcher mounts only the read-only checkout and private scratch filesystems';
    ok !-e $injected, 'an environment value cannot add a host command';

    my $checkout_archive = write_file( "$project/release candidate.tar.gz", "candidate\n" );
    local $ENV{TEST_MUTATION_DISTRIBUTION} = $checkout_archive;
    ( $launch_status, $arguments ) = run_in_project( 'sh', $launcher, qw(prove -l xt/install) )->@*;
    is $launch_status, 0, 'the launcher accepts an absolute archive in the checkout';
    like $arguments, qr{^distribution=/repo/release candidate[.]tar[.]gz$}m,
      'a checkout archive resolves through the read-only checkout mount';
    is run_mounts($arguments), bag {
        item('--tmpfs=/work:exec,size=3g,uid=1000,gid=1000,mode=0755');
        item('--tmpfs=/tmp:exec,size=512m,mode=1777');
        item("--mount=type=bind,source=$project,target=/repo,readonly");
        end;
    }, 'a checkout archive needs no additional host mount';

    my $external_archive = write_file( "$scratch/external candidate.tar.gz", "candidate\n" );
    local $ENV{TEST_MUTATION_DISTRIBUTION} = $external_archive;
    ( $launch_status, $arguments ) = run_in_project( 'sh', $launcher, qw(prove -l xt/install) )->@*;
    is $launch_status, 0, 'the launcher accepts an absolute archive outside the checkout';
    like $arguments, qr{^distribution=/distribution[.]tar[.]gz$}m,
      'an external archive receives one fixed container path';
    is run_mounts($arguments), bag {
        item('--tmpfs=/work:exec,size=3g,uid=1000,gid=1000,mode=0755');
        item('--tmpfs=/tmp:exec,size=512m,mode=1777');
        item("--mount=type=bind,source=$project,target=/repo,readonly");
        item("--mount=type=bind,source=$external_archive,target=/distribution.tar.gz,readonly");
        end;
    }, 'an external archive adds exactly one read-only file mount';

    delete local @ENV{ keys %forward };
    ( $launch_status, $arguments ) = run_in_project( 'sh', $launcher, qw(prove -l xt/discovery) )->@*;
    is $launch_status, 0, 'the launcher also accepts absent optional controls';
    unlike $arguments, qr/^--env\n(?:DISCOVERY_|TEST_MUTATION_(?:DISTRIBUTION|REQUIRE))/m,
      'absent controls add no Docker environment option';
};
done_testing;

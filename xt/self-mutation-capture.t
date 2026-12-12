use v5.36;
use Test2::V0;
use File::Path ();
use File::Temp ();
use lib 't/lib', 'xt/lib';
use Gate;
use SelfMutationCaptureGate;
use Test::Mutation::Settings;

sub violations ($code) {
    return SelfMutationCaptureGate::violations( 't/example.t', $code );
}

sub write_source ( $root, $path, $source ) {
    my ($directory) = "$root/$path" =~ m{\A(.*)/};
    File::Path::make_path($directory);
    open my $handle, '>:encoding(UTF-8)', "$root/$path" or die "write $path: $!";
    print {$handle} $source or die "write $path: $!";
    close $handle           or die "close $path: $!";
    return;
}

subtest 'the gate rejects unbounded capture around mutant-loaded subprocesses' => sub {
    is violations("open STDOUT, '>', 'stdout.txt' or die \$!;\n"),
      ['t/example.t:1 redirects STDOUT to an unbounded regular file'], 'a regular file';
    is violations("open STDERR, '>', \\my \$errors or die \$!;\n"),
      ['t/example.t:1 redirects STDERR to an unbounded scalar'], 'an in-memory scalar';
    is violations("open STDOUT, '>>', 'stdout.log' or die \$!;\n"),
      ['t/example.t:1 redirects STDOUT to an unbounded regular file'], 'an appended regular file';
    is violations("open my \$output, '-|', \$^X, 'child.pl' or die \$!; local \$/; readline \$output;\n"),
      ['t/example.t:1 captures a child through an unbounded single pipe'], 'a single-pipe slurp';
    is violations("open my \$output, q{-|}, \$^X, 'child.pl' or die \$!; local \$/; readline \$output;\n"),
      ['t/example.t:1 captures a child through an unbounded single pipe'], 'a quote-like single-pipe mode';
    is violations("open my \$output, q{-|}, \$^X, 'child.pl' or die \$!; my \@all = readline \$output;\n"),
      ['t/example.t:1 captures a child through an unbounded single pipe'], 'a list-context pipe slurp';
    is violations("open my \$child, '-|', \$^X, 'child.pl' or die \$!; readline \$child;\n"),
      ['t/example.t:1 captures a child through an unbounded single pipe'], 'a line without a byte bound';
    is violations(
        "open my \$child, '-|', \$^X, 'child.pl' or die \$!;\nwhile (sysread \$child, my \$chunk, 8192) { \$all .= \$chunk }\n"
      ), ['t/example.t:1 captures a child through an unbounded single pipe'],
      'a sysread loop has no cumulative byte bound';
    is violations(
        "open my \$child, '-|', \$^X, 'child.pl' or die \$!;\nwhile (read \$child, my \$chunk, 8192) { \$all .= \$chunk }\n"
      ), ['t/example.t:1 captures a child through an unbounded single pipe'],
      'a read loop has no cumulative byte bound';
    is violations(
        "open my \$child, '-|', \$^X, 'child.pl' or die \$!;\nmy \$reader = \$child;\nwhile (sysread \$reader, my \$chunk, 8192) { \$all .= \$chunk }\n"
      ), ['t/example.t:1 captures a child through an unbounded single pipe'],
      'an aliased child pipe has no cumulative byte bound';
    is violations(
        "open my \$output, q{-|}, 'ps', '-axo', 'pid=,command=', \$^X, 'child.pl' or die \$!; local \$/; readline \$output;\n"
      ), ['t/example.t:1 captures a child through an unbounded single pipe'],
      'an external probe prefix does not exempt an appended child';
    is violations("open STDOUT, '>', File::Spec->devnull . '.log' or die \$!;\n"),
      ['t/example.t:1 redirects STDOUT to an unbounded regular file'], 'a devnull prefix is not an exemption';
    is violations("open STDERR, '>', '/dev/null.log' or die \$!;\n"),
      ['t/example.t:1 redirects STDERR to an unbounded regular file'], 'a literal null prefix is not an exemption';
    is violations("sub run { if (1) { open STDOUT, '>', 'stdout.txt' or die \$! } }\n"),
      ['t/example.t:1 redirects STDOUT to an unbounded regular file'], 'a nested capture site is reported once';
    is violations("open my \$memory, '>', \\my \$bytes or die \$!; local *STDOUT = \$memory;\n"),
      ['t/example.t:1 binds STDOUT to an unbounded handle'], 'a lexical scalar handle';
    is violations("open my \$file, '>', 'capture.log' or die \$!;\nopen STDOUT, '>&', \$file or die \$!;\n"),
      ['t/example.t:2 binds STDOUT to an unbounded handle'], 'a duplicated regular-file handle';
    my $split_limits = <<'PERL';
my $one = BoundedOutput->new(limit => 1024);
my ($stdout, $unused_error) = $one->handles;
my $two = BoundedOutput->new(limit => 1024);
my ($unused_output, $stderr) = $two->handles;
local *STDOUT = $stdout;
local *STDERR = $stderr;
PERL
    is violations($split_limits),
      [ 't/example.t:5 binds STDOUT to an unbounded handle', 't/example.t:6 binds STDERR to an unbounded handle' ],
      'separate per-stream limits are not a shared limit';
    my $nested_split_limits = <<'PERL';
my $one = BoundedOutput->new(limit => 1024);
my ($stdout, $unused_error) = $one->handles;
local *STDOUT = $stdout;
{
    my $two = BoundedOutput->new(limit => 1024);
    my ($unused_output, $stderr) = $two->handles;
    local *STDERR = $stderr;
}
PERL
    is violations($nested_split_limits),
      [ 't/example.t:3 binds STDOUT to an unbounded handle', 't/example.t:7 binds STDERR to an unbounded handle' ],
      'overlapping nested stream bindings must share one limit';
    is violations("my \$output = qx{perl child.pl 2>&1};\n"),
      ['t/example.t:1 captures a command through an unbounded command substitution'], 'command substitution';
    is violations("my \$output = readpipe \$command;\n"),
      ['t/example.t:1 captures a command through unbounded readpipe'], 'builtin readpipe';
    is violations("my \$output = CORE::readpipe(\$command);\n"),
      ['t/example.t:1 captures a command through unbounded readpipe'], 'qualified readpipe';
    my $open3 = <<'PERL';
use IPC::Open3 ();
my $errors = Symbol::gensym();
my $pid = IPC::Open3::open3(my $in, my $out, $errors, $^X, 'child.pl');
my $stdout = do { local $/; readline $out };
my $stderr = do { local $/; readline $errors };
PERL
    is violations($open3), ['t/example.t:3 captures a child through unbounded open3 pipes'],
      'sequential stdout and stderr reads';
    my $open2 = <<'PERL';
use IPC::Open2 ();
my $pid = IPC::Open2::open2(my $out, my $in, $^X, 'child.pl');
readline $out;
PERL
    is violations($open2), ['t/example.t:2 captures a child through unbounded open2 pipes'],
      'a bidirectional child pipe';
};

subtest 'the gate accepts bounded capture and narrowly fixed output' => sub {
    my $bounded = <<'PERL';
my $result = capture_owned_process(
    code => sub { exec $^X, 'child.pl' },
    output_limit => 4 * 1024 * 1024,
    timeout => 300,
);
PERL
    is violations($bounded), [], 'the authoritative bounded capture boundary';
    is violations("open STDOUT, '>', File::Spec->devnull or die \$!;\n"), [], 'discarded output';
    is violations("open STDERR, '>', '/dev/null' or die \$!;\n"),         [], 'a literal POSIX null sink';
    is violations("system \$^X, 'child.pl';\n"),                          [], 'output inherited from a bounded parent';
    is violations("my \$version = qx{git --version};\n"),                 [], 'a fixed-output external probe';
    is violations("# qx{perl child.pl}\nmy \$description = 'open3';\n"),  [], 'comments and strings';
    is violations("open my \$probe, '-|', 'git', '--version' or die \$!; readline \$probe;\n"), [],
      'a single bounded read from an external probe';
    is violations("my \$description = 'open my child pipe; local \$/; readline child';\n"), [],
      'a string cannot introduce a child pipe';
    is violations("my \$version = qx{git --version 2>/dev/null};\n"), [], 'a silenced fixed-output probe';
    is violations("open my \$ps, q{-|}, 'ps', '-axo', 'pid=,command=' or die \$!; my \@rows = <\$ps>;\n"), [],
      'a bounded external process snapshot';
    my $bounded_handles = <<'PERL';
my $capture = BoundedOutput->new(limit => 4 * 1024 * 1024);
my ($stdout, $stderr) = $capture->handles;
local *STDOUT = $stdout;
local *STDERR = $stderr;
PERL
    is violations($bounded_handles), [], 'two handles share one explicit in-process byte limit';
    my $one_bounded_handle = <<'PERL';
my $capture = BoundedOutput->new(limit => 1024);
my ($stdout) = $capture->handles;
local *STDOUT = $stdout;
PERL
    is violations($one_bounded_handle), [], 'one bounded stream inherits the other stream from its bounded parent';
};

subtest 'the gate rejects capture in reachable support without scanning unrelated helpers' => sub {
    my $root = File::Temp::tempdir( CLEANUP => 1 );
    write_source( $root, 't/a.t',             "use Used; use External;\n" );
    write_source( $root, 't/fixtures/skip.t', "use Unused;\n" );
    write_source( $root, 't/lib/Used.pm',     "package Used; use Nested; open STDERR, '>', \\my \$errors; 1;\n" );
    write_source( $root, 't/lib/Nested.pm',   "package Nested; 1;\n" );
    write_source( $root, 't/lib/Unused.pm',   "package Unused; open STDOUT, '>', 'unused.out'; 1;\n" );
    write_source( $root, 'xt/support/lib/External.pm', "package External; 1;\n" );
    my $files = SelfMutationCaptureGate::reachable_files( $root, ['t/**/*.t'], ['t/fixtures/**'] );
    is $files, [ 't/a.t', 't/lib/Nested.pm', 't/lib/Used.pm', 'xt/support/lib/External.pm' ],
      'only selected tests and their support modules';
    my @found;

    for my $file (@$files) {
        open my $handle, '<:encoding(UTF-8)', "$root/$file" or die "read $file: $!";
        my $code = do { local $/ = undef; readline $handle };
        close $handle or die "close $file: $!";
        push @found, SelfMutationCaptureGate::violations( $file, $code )->@*;
    }
    is \@found, ['t/lib/Used.pm:1 redirects STDERR to an unbounded scalar'], 'reachable capture is rejected';
};

subtest 'literal require statements reach support files through declared library roots' => sub {
    my $root = File::Temp::tempdir( CLEANUP => 1 );
    write_source( $root, 't/a.t',                 "use lib 't/lib'; require 'Used.pm';\n" );
    write_source( $root, 't/lib/Used.pm',         "package Used; require 'ChildCapture.pm'; 1;\n" );
    write_source( $root, 't/lib/ChildCapture.pm', "package ChildCapture; open STDERR, '>', \\my \$errors; 1;\n" );
    my $files = SelfMutationCaptureGate::reachable_files( $root, ['t/**/*.t'], [] );
    is $files, [ 't/a.t', 't/lib/ChildCapture.pm', 't/lib/Used.pm' ],
      'the declared support root remains available to nested literal requirements';
    my @found;
    for my $file (@$files) {
        open my $handle, '<:encoding(UTF-8)', "$root/$file" or die "read $file: $!";
        my $code = do { local $/ = undef; readline $handle };
        close $handle or die "close $file: $!";
        push @found, SelfMutationCaptureGate::violations( $file, $code )->@*;
    }
    is \@found, ['t/lib/ChildCapture.pm:1 redirects STDERR to an unbounded scalar'],
      'the nested support capture reaches the gate';
};

subtest 'explicit relative require statements reach support files from the project root' => sub {
    my $root = File::Temp::tempdir( CLEANUP => 1 );
    write_source( $root, 't/a.t',                 "require './t/lib/ChildCapture.pm';\n" );
    write_source( $root, 't/lib/ChildCapture.pm', "package ChildCapture; open STDERR, '>', \\my \$errors; 1;\n" );
    my $files = SelfMutationCaptureGate::reachable_files( $root, ['t/**/*.t'], [] );
    is $files, [ 't/a.t', 't/lib/ChildCapture.pm' ], 'a project-relative requirement reaches the indexed support file';
    my @found;
    for my $file (@$files) {
        open my $handle, '<:encoding(UTF-8)', "$root/$file" or die "read $file: $!";
        my $code = do { local $/ = undef; readline $handle };
        close $handle or die "close $file: $!";
        push @found, SelfMutationCaptureGate::violations( $file, $code )->@*;
    }
    is \@found, ['t/lib/ChildCapture.pm:1 redirects STDERR to an unbounded scalar'],
      'the project-relative support capture reaches the gate';
};

subtest 'the gate rejects stale and nonexact capture exceptions' => sub {
    my $exceptions = { 't/safe.t:4 fixed probe' => 'the external command returns one fixed line' };
    is SelfMutationCaptureGate::apply_exceptions(
        [ 't/safe.t:4 fixed probe', 't/risky.t:9 unbounded capture' ], $exceptions
      ),
      ['t/risky.t:9 unbounded capture'], 'only the exact finding is excepted';
    is SelfMutationCaptureGate::apply_exceptions( [], $exceptions ),
      ['stale capture exception: t/safe.t:4 fixed probe (the external command returns one fixed line)'],
      'an exception that no finding needs is rejected';
};

my $config = Test::Mutation::Settings::configure(
    root  => q{.},
    given => { origin     => 'call', name => undef, entries => {} },
    facts => { processors => 1, env => {} },
);
is $config->test_exclude,
  [
    't/fixtures/**',                         't/discovery/process-registration.t',
    't/isolation/bounded-process-capture.t', 't/unit/bounded-process-capture.t',
  ],
  'self measurement leaves process-fixture containment to its private gates';
my $files = SelfMutationCaptureGate::reachable_files( $config->root, $config->test, $config->test_exclude );
my @found;
for my $file (@$files) {
    open my $handle, '<:encoding(UTF-8)', $config->root . "/$file" or die "read $file: $!";
    my $code = do { local $/ = undef; readline $handle };
    close $handle or die "close $file: $!";
    push @found, SelfMutationCaptureGate::violations( $file, $code )->@*;
}
my $exceptions = {
    't/e2e/repeated-verdicts.t:217 captures a child through an unbounded single pipe' =>
      'the child loads no project module and prints one hash key from eight single-byte literals',
    't/unit/git.t:29 captures a child through an unbounded single pipe' =>
      'Git prints one object identifier from the temporary test repository',
    't/unit/launch.t:70 captures a child through an unbounded single pipe' =>
      'the child loads a temporary fixture module and prints one digit',
    't/unit/since-diff-settings.t:65 captures a child through an unbounded single pipe' =>
      'Git prints one object identifier from the temporary test repository',
    't/unit/pool-edges.t:160 redirects STDOUT to an unbounded scalar' =>
      'the pool owns task output, and the driver scalar remains undefined',
    't/unit/pool-edges.t:161 redirects STDERR to an unbounded scalar' =>
      'the pool owns task diagnostics, and the driver scalar remains undefined',
    't/unit/pool-edges.t:88 captures a command through an unbounded command substitution' =>
      'the generated POSIX descriptor probe loads no project module and prints one bounded line',
};
Gate::findings( 'self-mutation capture', SelfMutationCaptureGate::apply_exceptions( \@found, $exceptions ) );
Gate::checked( 'self-mutation files', scalar @$files, at_least => 250 );
Gate::checked( 'capture patterns',    31,             at_least => 31 );

done_testing;

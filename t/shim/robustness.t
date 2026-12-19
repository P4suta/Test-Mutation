use strict;
use warnings;
use Test::More;
use lib 't/shim/lib';
use ShimHarness qw(project write_file write_spec run_perl records all_records lib_dir);

sub module {
    my ( $package, $value ) = @_;
    return "package $package;\nsub value { return $value }\n1;\n";
}

sub shim_run {
    my ( $root, %run ) = @_;
    return run_perl(
        root => $root,
        env  => { TEST_MUTATION_SPEC => "$root/spec", TEST_MUTATION_RECORD => "$root/records", %{ $run{env} || {} } },
        args => [ '-I' . lib_dir(), @{ $run{before} || [] }, '-MTest::Mutation::Shim', '-Ilib', 'script.pl' ],
    );
}

subtest 'an empty line in the spec does not end it' => sub {
    my $root = project();
    write_file( "$root/lib/One.pm", module( 'One', 1 ) );
    write_file( "$root/mutant.pm",  module( 'One', 2 ) );
    write_file( "$root/script.pl",  "use One;\nprint One::value();\n" );
    write_file( "$root/spec",       "trace\t0\n\ntarget\t$root/lib/One.pm\t$root/mutant.pm\n" );
    is shim_run($root)->{stdout}, '2', 'the target after the empty line is served';
};

subtest 'targets keep the optional original pathname' => sub {
    require Test::Mutation::Shim;
    my $root = project();
    write_spec( "$root/spec", targets => [ [ 'a.pm', 'served.pm' ], [ 'b.pm', 'copy.pm', 'project.pm' ] ] );
    is_deeply Test::Mutation::Shim::read_spec("$root/spec")->{targets},
      [
        { original => 'a.pm', serve => 'served.pm' },
        { original => 'b.pm', serve => 'copy.pm', outside => 'project.pm' },
      ],
      'only a target in a copy has an outside pathname';
};

subtest 'another loader can supply a missing target' => sub {
    my $root = project();
    my $path = write_file( "$root/lib/Tracked.pm", module( 'Tracked', 1 ) );
    write_spec( "$root/spec", targets => [ [ $path, $path ] ] );
    write_file( "$root/script.pl", <<'PERL' );
my @resolved;
my $resolve = \&Test::Mutation::Shim::_resolve;
{
    no warnings 'redefine';
    local *Test::Mutation::Shim::_resolve = sub { push @resolved, $_[0]; return $resolve->(@_) };
    my $code = "1;\n";
    push @INC, sub { return unless $_[1] eq 'Missing/Tracked.pm' || $_[1] eq 'UntrackedPlugin.pm';
        open my $in, '<', \$code or die $!; return $in };
    require UntrackedPlugin;
    require Missing::Tracked;
}
print join(q{,}, @resolved);
PERL
    my $run = shim_run($root);
    is $run->{status}, 0,                    'both modules reach their loader';
    is $run->{stdout}, 'Missing/Tracked.pm', 'only a candidate with a matching basename requires a filesystem search';
    is $run->{stderr}, q{},                  'a candidate without a filesystem path raises no warning';
};

subtest 'each of several targets keeps its own identity' => sub {
    my $root = project();
    write_file( "$root/lib/$_.pm", module( $_, 1 ) ) for qw(Aa Bb Cc);
    write_file( "$root/script.pl", "use Bb;\nprint Bb::value();\n" );
    write_spec(
        "$root/spec",
        trace   => 1,
        targets => [ map { [ "$root/lib/$_.pm", "$root/lib/$_.pm" ] } qw(Aa Bb Cc) ]
    );
    my $run = shim_run($root);
    is $run->{stdout}, '1', 'the program runs';
    my %by_kind;
    push @{ $by_kind{ $_->[0] eq 'seen' && defined $_->[2] ? "seen $_->[2]" : $_->[0] } }, $_->[1]
      for @{ records($root) };
    is_deeply $by_kind{'seen opened'}, ["$root/lib/Bb.pm"], 'the loaded target is served';
    is_deeply $by_kind{seen},          ["$root/lib/Bb.pm"], 'the compiled record names the same target';
    is_deeply $by_kind{lines}, ["$root/lib/Bb.pm"], 'a target after one that was never loaded still reports its lines';
};

subtest 'a different file of the same name and size is left alone' => sub {
    my $root = project();
    write_file( "$root/lib/Same.pm",   module( 'Same', 1 ) );
    write_file( "$root/other/Same.pm", module( 'Same', 5 ) );
    write_file( "$root/mutant.pm",     module( 'Same', 2 ) );
    write_file( "$root/script.pl",     "use Same;\nprint Same::value();\n" );
    write_spec( "$root/spec", targets => [ [ "$root/lib/Same.pm", "$root/mutant.pm" ] ] );
    my $run = run_perl(
        root => $root,
        env  => { TEST_MUTATION_SPEC => "$root/spec", TEST_MUTATION_RECORD => "$root/records" },
        args => [ '-I' . lib_dir(), '-MTest::Mutation::Shim', '-Iother', 'script.pl' ],
    );
    is $run->{stdout}, '5', 'the other file runs unmodified';
    is_deeply [ map { $_->[0] } @{ records($root) } ], ['end'], 'nothing is served and nothing bypasses the hook';
};

subtest 'two targets with one name and the same text keep their own replacements' => sub {
    my $root = project();
    write_file( "$root/lib/$_/Twin.pm",     "1;\n" ) for qw(One Two);
    write_file( "$root/second/Two/Twin.pm", "1;\n" );
    write_file( "$root/$_.pm",              "print '$_';\n1;\n" ) for qw(one two second);
    write_spec(
        "$root/spec",
        targets => [
            [ "$root/lib/One/Twin.pm",    "$root/one.pm" ],
            [ "$root/lib/Two/Twin.pm",    "$root/two.pm" ],
            [ "$root/second/Two/Twin.pm", "$root/second.pm" ],
        ]
    );
    write_file( "$root/script.pl", "require Two::Twin;\n" );
    is shim_run( $root, before => ['-Isecond'] )->{stdout}, 'second',
      'a target with the name and the text of an earlier target gets its own replacement';
    write_file( "$root/blib/lib/$_/Twin.pm", "1;\n" ) for qw(One Two);

    for my $name (qw(One Two)) {
        write_file( "$root/script.pl", "require $name\::Twin;\n" );
        is shim_run($root)->{stdout}, lc $name, "the file of $name gets the replacement of $name";
        is shim_run( $root, before => ['-Iblib/lib'] )->{stdout}, lc $name, "and so does its copy in blib";
    }
    write_file( "$root/blib/lib/Other/Twin.pm", "1;\n" );
    write_file( "$root/script.pl",              "require Other::Twin;\n" );
    is shim_run( $root, before => ['-Iblib/lib'] )->{stdout}, 'one',
      'a copy under a third name gets the replacement of the first target in the spec';
};

subtest 'a replacement that cannot be opened leaves the original and an error record' => sub {
    my $root = project();
    write_file( "$root/lib/One.pm", module( 'One', 1 ) );
    write_file( "$root/script.pl",  "use One;\nprint One::value();\n" );
    write_spec( "$root/spec", targets => [ [ "$root/lib/One.pm", "$root/missing.pm" ] ] );
    my $run = shim_run($root);
    is $run->{stdout}, '1', 'the original runs';
    my ($error) = grep { $_->[0] eq 'error' } @{ records($root) };
    is $error->[1], "$root/lib/One.pm", 'the error record names the target';
    like $error->[2], qr/\Acannot open \Q$root\E\/missing[.]pm: /, 'and the reason';
};

subtest 'a compiled target records file coverage when tracing is unavailable' => sub {
    require POSIX;
    require Test::Mutation::Shim;
    my $root   = project();
    my $path   = write_file( "$root/lib/One.pm",   module( 'One', 1 ) );
    my $script = write_file( "$root/no-tracer.pl", <<'PERL' );
use POSIX ();
use Test::Mutation::Shim ();
my ($target, $records) = @ARGV;
{
    no warnings qw(once redefine);
    local *DB::DB = sub { return };
    Test::Mutation::Shim::activate( { trace => 1, targets => [ { original => $target, serve => $target } ] }, $records );
}
Test::Mutation::Shim::mark_compiled(0);
POSIX::_exit(0);
PERL
    my $run = run_perl( root => $root, args => [ '-I' . lib_dir(), $script, $path, "$root/records" ] );
    is $run->{status}, 0, 'the process completed before END' or diag $run->{stderr};
    is_deeply [ grep { $_->[0] eq 'blind' } @{ all_records($root) } ], [ [ 'blind', $path ] ],
      'the unavailable tracer leaves a file witness before normal shutdown';
};

subtest 'another debugger keeps its hook and tracing stays off' => sub {
    my $root = project();
    write_file( "$root/lib/One.pm",         module( 'One', 1 ) );
    write_file( "$root/lib/OwnDebugger.pm", "package OwnDebugger;\nsub DB::DB { return }\n1;\n" );
    write_file( "$root/script.pl",          "use One;\nprint One::value();\n" );
    write_spec( "$root/spec", trace => 1, targets => [ [ "$root/lib/One.pm", "$root/lib/One.pm" ] ] );
    my $run = shim_run( $root, before => [ '-Ilib', '-MOwnDebugger' ] );
    is $run->{stdout}, '1', 'the program runs';
    my @all = @{ all_records($root) };
    is_deeply [ map { $_->[1] } grep { $_->[0] eq 'begin' } @all ], [0], 'the record marks the process as untraced';
    is scalar( grep { $_->[0] eq 'hit' || $_->[0] eq 'lines' } @all ), 0, 'no line is recorded';
    is_deeply [ grep { $_->[0] eq 'blind' } @all ], [ [ 'blind', "$root/lib/One.pm" ] ],
      'the target still records compilation when the debugger owns the line hook';
};

subtest 'a debugger that takes over after an outer shim turns tracing off' => sub {
    my $root = project();
    open my $handle, '<', lib_dir() . '/Test/Mutation/Shim.pm' or die "read the shim: $!";
    my $outer = do { local $/ = undef; <$handle> };
    close $handle or die "close the shim: $!";

    # The copy takes a generation that no run around this test uses.
    my $number = 500 + ( $ENV{TEST_MUTATION_GENERATION} || 0 );
    $outer =~ s/^package Test::Mutation::Shim;/package Test::Mutation::Shim::G$number;/m or die 'no package line';
    $outer =~ s/^my \$GENERATION = 0;/my \$GENERATION = $number;/m                       or die 'no generation line';
    write_file( "$root/gen/Test/Mutation/Shim/G$number.pm", $outer );
    write_file( "$root/gen/Takeover.pm", "package Takeover;\nno warnings;\n*DB::DB = sub { return };\n1;\n" );
    write_file( "$root/lib/One.pm",      module( 'One', 1 ) );
    write_file( "$root/script.pl",       "use One;\nprint One::value();\n" );
    write_spec( "$root/spec", trace => 1, targets => [ [ "$root/lib/One.pm", "$root/lib/One.pm" ] ] );
    mkdir "$root/outer" or die "mkdir: $!";
    my $run = shim_run(
        $root,
        env    => { "TEST_MUTATION_SPEC_G$number" => "$root/spec", "TEST_MUTATION_RECORD_G$number" => "$root/outer" },
        before => [ "-I$root/gen", "-MTest::Mutation::Shim::G$number", '-MTakeover' ],
    );
    is $run->{stdout}, '1', 'the program runs' or diag $run->{stderr};
    my @all = @{ all_records($root) };
    is_deeply [ map { $_->[1] } grep { $_->[0] eq 'begin' } @all ], [0], 'the record marks the process as untraced';
    is scalar( grep { $_->[0] eq 'hit' } @all ), 0, 'no line is recorded';
};

subtest 'the records at the end follow the order of the spec' => sub {
    my $root = project();
    write_file( "$root/lib/$_.pm", module( $_, 1 ) ) for qw(Aa Bb Cc);
    write_file( "$root/script.pl", "use Cc;\nuse Aa;\nprint Aa::value();\n" );
    write_spec(
        "$root/spec",
        trace   => 1,
        targets => [ map { [ "$root/lib/$_.pm", "$root/lib/$_.pm" ] } qw(Aa Bb Cc) ]
    );
    my $run = shim_run($root);
    is $run->{stdout}, '1', 'the program runs';
    is_deeply [ map { $_->[1] } grep { $_->[0] eq 'lines' } @{ records($root) } ],
      [ "$root/lib/Aa.pm", "$root/lib/Cc.pm" ],
      'the first target of the spec reports first, whatever the load order';
};

subtest 'use lib keeps other hooks and directories in place' => sub {
    my $root = project();
    write_file( "$root/lib/One.pm", module( 'One', 1 ) );
    write_file( "$root/mutant.pm",  module( 'One', 2 ) );
    write_file( "$root/script.pl",  <<'PERL' );
my $other;
BEGIN { $other = sub { return }; push @INC, $other }
use lib 'extra';
use One;
print join ',', One::value(), scalar( grep { ref && $_ == $other } @INC ), scalar( grep { !ref && $_ eq 'extra' } @INC ),
  scalar( grep { ref } @INC ) - $ENV{OUTER_HOOKS};
PERL
    write_spec( "$root/spec", targets => [ [ "$root/lib/One.pm", "$root/mutant.pm" ] ] );
    is shim_run($root)->{stdout}, '2,1,1,2', 'the mutant, the other hook once, the directory, and two hooks in all';
};

subtest 'a project file outside the copy is identified by its device and inode' => sub {
    my $root    = project();
    my $copy    = write_file( "$root/lib/One.pm",     module( 'One', 1 ) );
    my $outside = write_file( "$root/outside/One.pm", module( 'One', 1 ) );
    my $mutant  = write_file( "$root/mutant.pm",      module( 'One', 2 ) );
    write_spec( "$root/spec", targets => [ [ $copy, $mutant, $outside ] ] );
    write_file( "$root/script.pl", "use POSIX ();\nuse lib 'outside';\nuse One;\nPOSIX::_exit(One::value());\n" );
    my $run = shim_run($root);
    is $run->{status}, 1, 'the test loaded the project file despite its matching bytes';
    is_deeply records($root), [ [ 'outside', $copy ] ], 'the outside load is recorded before END runs';

    my $bare = project();
    write_spec( "$bare/spec", targets => [ [ $copy, $mutant, $outside ] ] );
    write_file( "$bare/script.pl", "require q{$outside}; print One::value();\n" );
    my $absolute = shim_run($bare);
    is $absolute->{stdout}, '1', 'an absolute require loads the project file directly';
    is_deeply [ map { $_->[0] } @{ records($bare) } ], [ 'outside', 'end' ], 'END identifies the same outside inode';
};

subtest 'a child whose record cannot be opened leaves the parent record intact' => sub {
    my $root   = project();
    my $module = write_file( "$root/lib/One.pm", module( 'One', 1 ) );
    write_spec( "$root/spec", targets => [ [ $module, $module ] ] );
    write_file( "$root/unavailable", q{} );
    write_file( "$root/child.pl",    "require One; print One::value();\n" );
    write_file( "$root/script.pl",   <<'PERL' );
my ($shim) = @ARGV;
local $ENV{TEST_MUTATION_RECORD} = 'unavailable';
system { $^X } $^X, "-I$shim", '-MTest::Mutation::Shim', '-Ilib', 'child.pl';
die "child failed: $?\n" if $?;
PERL
    my $run = run_perl(
        root => $root,
        env  => { TEST_MUTATION_SPEC => "$root/spec", TEST_MUTATION_RECORD => "$root/records" },
        args => [ '-I' . lib_dir(), '-MTest::Mutation::Shim', '-Ilib', 'script.pl', lib_dir() ],
    );
    is $run->{status}, 0,   'the child finishes independently' or diag $run->{stderr};
    is $run->{stdout}, '1', 'the child still loads the module';
    like $run->{stderr}, qr/cannot open record/, 'the failed write is diagnosed';
    is_deeply [ map { $_->[0] } @{ all_records($root) } ], [ 'begin', 'end' ],
      'the child did not append target observations to the parent record';
};

subtest 'a path with whitespace stays inside its record field' => sub {
    my $root   = project();
    my $name   = $^O eq 'MSWin32' ? 'Odd Name.pm' : "Odd\tName.pm";
    my $path   = write_file( "$root/lib/$name", module( 'Odd', 1 ) );
    my $script = write_file( "$root/script.pl", <<'PERL' );
use Test::Mutation::Shim ();
my ($module, $path) = @ARGV;
Test::Mutation::Shim::activate( { trace => 0, targets => [ { original => $path, serve => $path } ] },
    $ENV{TEST_MUTATION_RECORD} );
require $module;
print Odd::value();
PERL
    my $run = run_perl(
        root => $root,
        env  => { TEST_MUTATION_RECORD => "$root/records" },
        args => [ '-I' . lib_dir(), '-Ilib', $script, $name, $path ],
    );
    is $run->{stdout}, '1', 'the program runs' or diag $run->{stderr};
    my ($served) = grep { $_->[0] eq 'seen' && !defined $_->[2] } @{ records($root) };
    is_deeply $served, [ 'seen', "$root/lib/Odd Name.pm" ], 'the record keeps the whitespace within two fields';
};

subtest 'a failed load of another module raises no warning at the end' => sub {
    my $root = project();
    write_file( "$root/lib/One.pm",    module( 'One', 1 ) );
    write_file( "$root/lib/Broken.pm", "package Broken;\nsub x { 1 +* }\n1;\n" );
    write_file( "$root/script.pl",     "my \$ok = eval { require Broken; 1 };\nprint \$ok ? 'loaded' : 'failed';\n" );
    write_spec( "$root/spec", targets => [ [ "$root/lib/One.pm", "$root/lib/One.pm" ] ] );
    my $run = shim_run($root);
    is $run->{stdout}, 'failed', 'the program runs';
    unlike $run->{stderr}, qr/uninitialized|Shim/, 'no warning from the shim';
};

subtest 'the start is visible before the test loads a target or registers an END block' => sub {
    my $root = project();
    write_file( "$root/script.pl", "use POSIX (); POSIX::_exit(0);\n" );
    write_spec( "$root/spec", targets => [] );
    my $run = shim_run($root);
    is $run->{status}, 0, 'the program exits directly';
    is_deeply all_records($root), [ [ 'begin', 0 ] ], 'the process left its start even without an ending';
    my $lost = shim_run( $root, env => { TEST_MUTATION_RECORD => "$root/missing" } );
    like $lost->{stderr}, qr/\Amutation: cannot open record .*\n\z/, 'an unavailable record directory is reported once';
};

# A symbolic name reads an apostrophe or a double colon of a path as a package separator.
subtest 'the lines of a path that the interpreter has not compiled leave the symbol table alone' => sub {
    my $root   = project();
    my $script = write_file( "$root/script.pl", <<'PERL' );
use strict;
use warnings;
use Test::Mutation::Shim ();
my %before = map { $_ => 1 } keys %main::;
for my $path ( "/nowhere/o'neil/target.pl", '/nowhere/A::B/target.pl' ) {
    print scalar @{ Test::Mutation::Shim::_source_lines($path) }, "\n";
}
print join( ',', sort grep { !$before{$_} } keys %main:: ), "\n";
PERL
    my $run = run_perl( root => $root, args => [ '-I' . lib_dir(), $script ] );
    is $run->{stdout}, "0\n0\n\n", 'such a path has no lines, and the lookup adds no glob or package to main'
      or diag $run->{stderr};
};

done_testing;

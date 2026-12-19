use v5.36;
use Test2::V0;
use Cwd        ();
use File::Copy ();
use lib 't/lib';
use PhysicalPath;
use BoundedCommandCapture qw(capture_command);
use Gate;

# The harness loads NoLostWrappers into each test process, so a wrapper that leaves the glob of a checked sub fails its file.
# The check reads how the installed Type::Params builds its stub, so this test stays with the maintainer tests, which no installation runs.
# Each fixture declares a real checked sub: a release of Type::Params that builds another stub turns the first subtest red.

my $helper = Cwd::abs_path('t/lib');

# A checked sub that never ran is the stub of Type::Params.
my $CHECKED = <<'PERL';
use v5.36;
use Wrapped;

package Checked {
    use Type::Params    qw(signature_for);
    use Types::Standard qw(Int);
    signature_for twice => ( positional => [Int] );
    sub twice ($number) { return 2 * $number }
}

my $calls = 0;

sub wrap_and_call ($inner) {
    no warnings 'redefine';
    local *Checked::twice = sub { $calls++; return $inner->(@_) };
    Checked::twice(1);
    Checked::twice(2);
    return;
}
PERL

# A fixture finds Type::Params through the environment of this test, without the switches of the harness.
sub run_test_process ( $code, %environment ) {
    return capture_command(
        command      => [ $^X, "-I$helper", '-MNoLostWrappers', '-e', $CHECKED . $code ],
        cwd          => Cwd::getcwd(),
        environment  => { %ENV, HARNESS_PERL_SWITCHES => undef, %environment },
        output_limit => 64 * 1024,
        timeout      => 30,
    );
}

subtest 'the check rejects a wrapper that calls a plain reference to a stub' => sub {
    my $result = run_test_process(q{wrap_and_call( \&Checked::twice ); print "$calls\n"});
    is $result->{exit},   255,   'the process fails';
    is $result->{stdout}, "1\n", 'the wrapper met the first of its two calls alone';
    like $result->{stderr}, qr/^# A call of Checked::twice took the sub of -e line 15 out of the glob[.]$/m,
      'the log names the checked sub and the place of the wrapper';
    like $result->{stderr}, qr/^# A wrapper calls the sub that Wrapped::inner returns[.]$/m, 'the log names the remedy';
};

subtest 'a wrapper that leaves its glob in each of its scopes gives one line' => sub {
    my $result = run_test_process(q{wrap_and_call( \&Checked::twice ) for 1 .. 3; print "$calls\n"});
    is [ $result->@{qw(exit stdout)} ], [ 255, "3\n" ],           'the wrapper met the first call of each scope alone';
    is scalar( () = $result->{stderr} =~ /took the sub of/g ), 1, 'the log names the place once';
};

subtest 'a stub with a prefix and a suffix in its name is watched too' => sub {
    my $result = run_test_process(
        q{wrap_and_call( \&Checked::twice ); print "$calls\n"},
        PERL_TYPE_PARAMS_SUBNAME_PREFIX => 1,
        PERL_TYPE_PARAMS_SUBNAME_SUFFIX => 1
    );
    is [ $result->@{qw(exit stdout)} ], [ 255, "1\n" ], 'the process fails';
    like $result->{stderr}, qr/^# A call of Checked::twice took the sub of -e line 15 out of the glob[.]$/m,
      'the log names the checked sub without the prefix and the suffix';
};

subtest 'a wrapper that calls the sub of Wrapped::inner passes' => sub {
    my $result = run_test_process(q{wrap_and_call( Wrapped::inner( \*Checked::twice ) ); print "$calls\n"});
    is [ $result->@{qw(exit stdout stderr)} ], [ 0, "2\n", q{} ], 'the wrapper met both calls';
};

subtest 'a wrapper around a sub that ran before passes' => sub {
    my $result = run_test_process(q{Checked::twice(0); wrap_and_call( \&Checked::twice ); print "$calls\n"});
    is [ $result->@{qw(exit stdout stderr)} ], [ 0, "2\n", q{} ],
      'the reference names the compiled sub, which leaves the glob alone';
};

subtest 'a call without a wrapper passes' => sub {
    my $result =
      run_test_process(q{my $stub = \&Checked::twice; print $stub->(1) + Checked::twice(2) + $stub->(3), "\n"});
    is [ $result->@{qw(exit stdout stderr)} ], [ 0, "12\n", q{} ],
      'a stub that finds its own sub in the glob loses nothing';
};

subtest 'a failing test keeps its own exit status' => sub {
    my $result = run_test_process(q{wrap_and_call( \&Checked::twice ); exit 3});
    is $result->{exit}, 3, 'the earlier failure stays the reported status';
};

subtest 'a forked child keeps its own exit status' => sub {
    my $result = run_test_process(
        q{my $pid = fork; die "fork: $!" if !defined $pid; if (!$pid) { wrap_and_call( \&Checked::twice ); exit 0 } waitpid $pid, 0; print $? >> 8, "\n"}
    );
    is [ $result->@{qw(exit stdout stderr)} ], [ 0, "0\n", q{} ],
      'the child exits as it chose, and the parent lost no wrapper';
};

subtest 'an interpreter without Type::Params loads the check' => sub {
    my $absent = PhysicalPath::temporary();
    mkdir "$absent/Type" or die "create $absent/Type: $!";
    open my $module, '>', "$absent/Type/Params.pm" or die "open the module: $!";
    print {$module} qq{die "no such module\\n";\n} or die "print the module: $!";
    close $module                                  or die "close the module: $!";
    my $result = capture_command(
        command      => [ $^X, "-I$absent", "-I$helper", '-MNoLostWrappers', '-e', q{print "ran\n"} ],
        cwd          => Cwd::getcwd(),
        environment  => { HARNESS_PERL_SWITCHES => undef },
        output_limit => 64 * 1024,
        timeout      => 30,
    );
    is [ $result->@{qw(exit stdout stderr)} ], [ 0, "ran\n", q{} ],
      'a shim test runs without the library of the checks';
};

subtest 'processes that the test starts run without the check' => sub {
    my $own = run_test_process(
        q{print defined $ENV{HARNESS_PERL_SWITCHES} ? "kept\n" : "removed\n"},
        HARNESS_PERL_SWITCHES => "-Mlib=$helper -MNoLostWrappers"
    );
    is $own->{stdout}, "removed\n", 'a nested harness no longer loads the check';
    my $other = run_test_process( q{print defined $ENV{HARNESS_PERL_SWITCHES} ? "kept\n" : "removed\n"},
        HARNESS_PERL_SWITCHES => '-MDevel::Cover' );
    is $other->{stdout}, "kept\n", 'switches that name another module stay';
    my $mixed = run_test_process( q{print $ENV{HARNESS_PERL_SWITCHES}, "\n"},
        HARNESS_PERL_SWITCHES => "-MDevel::Cover -Mlib=$helper -MNoLostWrappers -w" );
    is $mixed->{stdout}, "-MDevel::Cover -w\n",
      'a nested harness keeps the other switches without the check or its library';

    my $spaced = PhysicalPath::temporary() . '/helper library';
    mkdir $spaced                                            or die "create $spaced: $!";
    File::Copy::copy( "$helper/NoLostWrappers.pm", $spaced ) or die "copy the helper: $!";
    my $from_spaced = capture_command(
        command      => [ $^X, "-I$spaced", '-MNoLostWrappers', '-e', q{print $ENV{HARNESS_PERL_SWITCHES}, "\n"} ],
        cwd          => Cwd::getcwd(),
        environment  => { HARNESS_PERL_SWITCHES => "-MDevel::Cover -Mlib=$spaced -MNoLostWrappers -w" },
        output_limit => 64 * 1024,
        timeout      => 30,
    );
    is $from_spaced->{stdout}, "-MDevel::Cover -w\n", 'a library path with a space leaves the switches whole';
};

# The check learns of a checked sub from the stub that signature_for builds.
# A release of Type::Params that builds its stubs another way leaves the check without a sub to watch, so the count has a floor.
my $library = Cwd::abs_path('lib');
my $loaded  = capture_command(
    command => [
        $^X, "-I$helper", "-I$library", '-MNoLostWrappers', '-MTest::Mutation::CLI', '-e',
        q{print NoLostWrappers::watched(), "\n"}
    ],
    cwd          => Cwd::getcwd(),
    environment  => { %ENV, HARNESS_PERL_SWITCHES => undef },
    output_limit => 64 * 1024,
    timeout      => 60,
);
my ($watched) = $loaded->{stdout} =~ /\A([0-9]+)\n\z/;
Gate::checked( 'checked subs of the command line under the check', defined $watched ? $watched : 0, at_least => 190 );

done_testing;

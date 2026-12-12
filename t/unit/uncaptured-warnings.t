use v5.36;
use Test2::V0;
use Cwd        ();
use File::Copy ();
use File::Temp ();
use lib 't/lib';
use BoundedCommandCapture qw(capture_command);

# The harness loads NoUncapturedWarnings into each test process, so a warning that a test leaves uncaptured fails its file.

my $helper = Cwd::abs_path('t/lib');

sub run_test_process ( $code, %environment ) {
    return capture_command(
        command      => [ $^X, "-I$helper", '-MNoUncapturedWarnings', '-e', $code ],
        cwd          => Cwd::getcwd(),
        environment  => { HARNESS_PERL_SWITCHES => undef, %environment },
        output_limit => 64 * 1024,
        timeout      => 30,
    );
}

subtest 'an uncaptured warning fails the test process' => sub {
    my $result = run_test_process(q{warn "the mock read an undefined channel\n"; print "ran\n"});
    is $result->{exit},   255,     'the process fails';
    is $result->{stdout}, "ran\n", 'the test body ran to its end';
    like $result->{stderr}, qr/^the mock read an undefined channel$/m, 'the warning still reaches the log';
    like $result->{stderr}, qr/^# The test process printed 1 uncaptured warning[.]$/m, 'the log names the cause';
};

subtest 'a warning that the test captures leaves the process passing' => sub {
    my $result = run_test_process(q{{ local $SIG{__WARN__} = sub {}; warn "expected\n" } print "ran\n"});
    is [ $result->@{qw(exit stdout stderr)} ], [ 0, "ran\n", q{} ], 'the captured warning is the test assertion';
};

subtest 'a failing test keeps its own exit status' => sub {
    my $result = run_test_process(q{warn "noise\n"; exit 3});
    is $result->{exit}, 3, 'the earlier failure stays the reported status';
};

subtest 'a forked child keeps its own exit status' => sub {
    my $result = run_test_process(
        q{my $pid = fork; die "fork: $!" if !defined $pid; if (!$pid) { warn "child\n"; exit 0 } waitpid $pid, 0; print $? >> 8, "\n"}
    );
    is [ $result->@{qw(exit stdout)} ], [ 0, "0\n" ], 'the child exits as it chose, and the parent printed no warning';
};

subtest 'processes that the test starts run without the check' => sub {
    my $own = run_test_process(
        q{print defined $ENV{HARNESS_PERL_SWITCHES} ? "kept\n" : "removed\n"},
        HARNESS_PERL_SWITCHES => "-Mlib=$helper -MNoUncapturedWarnings"
    );
    is $own->{stdout}, "removed\n", 'a nested harness no longer loads the check';
    my $other = run_test_process( q{print defined $ENV{HARNESS_PERL_SWITCHES} ? "kept\n" : "removed\n"},
        HARNESS_PERL_SWITCHES => '-MDevel::Cover' );
    is $other->{stdout}, "kept\n", 'switches that name another module stay';
    my $mixed = run_test_process( q{print $ENV{HARNESS_PERL_SWITCHES} // 'removed', "\n"},
        HARNESS_PERL_SWITCHES => "-MDevel::Cover -Mlib=$helper -MNoUncapturedWarnings -w" );
    is $mixed->{stdout}, "-MDevel::Cover -w\n",
      'a nested harness keeps the other switches without the check or its library';

    my $spaced = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) ) . '/helper library';
    mkdir $spaced                                                  or die "create $spaced: $!";
    File::Copy::copy( "$helper/NoUncapturedWarnings.pm", $spaced ) or die "copy the helper: $!";
    my $from_spaced = capture_command(
        command     => [ $^X, "-I$spaced", '-MNoUncapturedWarnings', '-e', q{print $ENV{HARNESS_PERL_SWITCHES}, "\n"} ],
        cwd         => Cwd::getcwd(),
        environment => { HARNESS_PERL_SWITCHES => "-MDevel::Cover -Mlib=$spaced -MNoUncapturedWarnings -w" },
        output_limit => 64 * 1024,
        timeout      => 30,
    );
    is $from_spaced->{stdout}, "-MDevel::Cover -w\n", 'a library path with a space leaves the switches whole';
};

done_testing;

use v5.36;
use Test2::V0;
use Cwd        ();
use File::Temp ();
use lib 't/e2e/lib', 't/lib';
use BoundedProcessCapture qw(capture_owned_process);
use Capability;
use Fixture qw(copy_of leftovers ran run_fixture);
use Test::Mutation::Settings;
use Test::Mutation::Runner;
use Test::Mutation::Signals;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the cases deliver POSIX signals to a running tool' );

# A signal ends the work of a run wherever it meets the run, and the run releases what it holds on the way.
# The cases of interrupt.t send a signal while a test runs, and these cases meet the steps around the tests.

my $library      = Cwd::abs_path('lib');
my $command      = Cwd::abs_path('bin') . '/mutation';
my $OUTPUT_LIMIT = 4 * 1024 * 1024;
my $TIMEOUT      = 30;

# What ends a piece of code that a signal waits for: the name of the signal, the text of another error, or nothing.
sub ended_by ( $signal, $code ) {
    my $lived = eval {
        Test::Mutation::Signals::watch( sub { kill $signal, $$; $code->(); return 1 } );
        1;
    };
    return 'nothing' if $lived;
    my $error = $@;
    return ref $error && $error->isa('Test::Mutation::Interrupted') ? $error->signal : "$error";
}

subtest 'a signal ends the analysis between two files' => sub {
    my $root   = copy_of('calc');
    my $config = Test::Mutation::Settings::of_call( { root => $root } );
    is ended_by( 'TERM', sub { Test::Mutation::Runner::analyze($config) } ), 'TERM',
      'the analysis dies with the interruption';
    is scalar Test::Mutation::Runner::analyze($config)->{mutants}->@*, 21,
      'and the same analysis without a signal ends';
};

subtest 'a signal ends the copy of the project, and the run removes what it copied' => sub {
    for my $signal (qw(HUP INT QUIT PIPE TERM)) {
        my $root = copy_of('calc');
        is ended_by( $signal, sub { run_fixture($root) } ), $signal,
          "SIG$signal ends the run as an interruption, and never as a copy that failed";
    }
};

subtest 'a signal ends a run in the project before its first test' => sub {
    my $root = copy_of('calc');
    is ended_by( 'INT', sub { run_fixture( $root, in_place => 1 ) } ), 'INT', 'the run dies with the interruption';
    ok !-e "$root/.mutation", 'and it leaves no work directory';
};

subtest 'a signal for the tool ends exec with its status when the command has ended' => sub {
    my $root = copy_of('calc');
    my ($identifier) = ran( 0, $root, 'list' )->{stdout} =~ /\A([0-9a-f]{12})  /;
    my ( $scratch, $temporary ) = map { Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) ) } 1 .. 2;
    my $script = 'open my $out, q{>}, $ARGV[0] or die; close $out; select undef, undef, undef, 1; exit 7';

    my $observed;
    my $run = capture_owned_process(
        output_limit => $OUTPUT_LIMIT,
        timeout      => $TIMEOUT,
        signal_when  => sub {
            return if $observed || !-e "$scratch/started";
            $observed = 1;
            return 'TERM';
        },
        code => sub {
            chdir $root or die "chdir: $!";
            local $ENV{TMPDIR} = $temporary;
            exec {$^X} $^X, "-I$library", $command, 'exec', $identifier, q{--}, $^X, '-e', $script, "$scratch/started"
              or die "exec: $!";
        },
    );
    ok $observed, 'the command of exec runs before the signal';
    is [ $run->@{qw(exit signal overflowed timed_out cleanup_errors)} ], [ 143, 0, 0, 0, [] ],
      'the contained tool ends cleanly with the status of the signal';
    is $run->{stderr}, "mutation: interrupted by SIGTERM\n", 'and with its line';
    unlink "$scratch/started" or die "unlink: $!";
    is leftovers( $temporary, $root ), [], 'and it leaves no work directory';
};

done_testing;

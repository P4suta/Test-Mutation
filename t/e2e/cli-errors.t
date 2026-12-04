use v5.36;
use Test2::V0;
use Cwd ();
use lib 't/e2e/lib', 't/lib';
use BoundedOutput;
use Fixture qw(copy_of);
use Test::Mutation::CLI;
use Test::Mutation::Error;
use Test::Mutation::Interrupted;
use Test::Mutation::Runner;

# The command ends every error with one line, also an error that no code of the command raises on purpose.

my $root = copy_of('calc');

sub command ( $failure, @arguments ) {
    my $here    = Cwd::getcwd();
    my $capture = BoundedOutput->new( limit => 4_194_304 );
    my ( $output, $errors ) = $capture->handles;
    chdir $root or die "chdir: $!";
    my ( $status, $error );
    my $ran = eval {
        $status = do {
            no warnings 'redefine';
            local *Test::Mutation::Select::resolve = $failure;
            local *STDOUT                          = $output;
            local *STDERR                          = $errors;
            Test::Mutation::CLI::main(@arguments);
        };
        1;
    };
    $error = $@ if !$ran;
    chdir $here or die "chdir: $!";
    die $error if !$ran;
    return [ $status, $capture->stderr, $capture->stdout ];
}

is command( sub { die 'the analysis broke' }, 'list' ), [ 6, "mutation: internal error: the analysis broke\n", q{} ],
  'an error with the place of its source loses the place';
is command( sub { die "first line\nsecond line\n" }, 'list' ), [ 6, "mutation: internal error: first line\n", q{} ],
  'an error of several lines keeps the first';
is command( sub { die { code => 7 } }, 'list' ), [ 6, "mutation: internal error: HASH\n", q{} ],
  'an error that is no text and no object ends the command too';
is command( sub { Test::Mutation::Error::raise( 'file-unreadable', path => 'lib/Calc.pm', reason => 'gone' ) },
    'list' ),
  [ 5, "mutation: cannot read lib/Calc.pm: gone\n", q{} ], 'an error of the environment gives its message and status 5';
is command( sub { die Test::Mutation::Interrupted->new( signal => 'HUP' ) }, 'list' ),
  [ 129, "mutation: interrupted by SIGHUP\n", q{} ], 'an interruption gives the status of its signal';

# A signal that arrives where the command offers no check still ends the command with its status.
my $quiet = Test::Mutation::Select::resolve(
    config    => Test::Mutation::Settings::of_call( { root => $root } ),
    paths     => {},
    read_only => 1
);
is command( sub { kill 'TERM', $$; return $quiet }, 'list' ),
  [ 143, "mutation: interrupted by SIGTERM\n", "0 mutants\n" ],
  'a signal during the last step of a command ends it with the status of the signal';
is command( sub { return $quiet }, 'list' ),
  [ 0, q{}, "0 mutants\n" ], 'and the same command without a signal succeeds';

# A signal outranks every other outcome, so a signal that arrives while the command plans ends it before a refusal.
sub signalled_in_plan ( $signal, @arguments ) {
    no warnings 'redefine';
    my $jobs = \&Test::Mutation::Project::default_jobs;
    local *Test::Mutation::Project::default_jobs = sub (@values) { kill $signal, $$; return $jobs->(@values) };
    return command( sub { die "the analysis ran\n" }, @arguments );
}
is signalled_in_plan( 'TERM', 'run', 'surplus' ), [ 143, "mutation: interrupted by SIGTERM\n", q{} ],
  'a signal during a plan that the command refuses ends it with the status of the signal';
is signalled_in_plan( 'INT', 'list' ), [ 130, "mutation: interrupted by SIGINT\n", q{} ],
  'and a signal during a plan that the command carries out ends it before its work';

done_testing;

use v5.36;
use Test2::V0;
use Cwd        ();
use File::Copy ();
use File::Temp ();

# A close that fails means lost data or an unread error, so the run and the command check every close.
# The override below closes the handle and then reports a failure to the subroutine that the pattern names.
our $failing;    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::close = sub : prototype(;*) (@handle) {
        my $closed = @handle ? CORE::close( $handle[0] ) : CORE::close();
        my $caller = ( caller 1 )[3] || 'main';
        return $closed if !defined $failing || $caller !~ $failing;
        $! = 5;    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return !1;
    };
}

use lib 't/e2e/lib', 't/lib';
use BoundedOutput;
use Fixture qw(copy_of leftovers run_fixture with_driver_shims);
use Test::Mutation::CLI;
use Test::Mutation::Settings;
use Test::Mutation::Runner;

sub failing_in ( $pattern, $code ) {
    local $failing = $pattern;
    return $code->();
}

my $root = copy_of('calc');

like dies {
    failing_in( qr/::Source::read_bytes\z/,
        sub { Test::Mutation::Runner::analyze( Test::Mutation::Settings::of_call( { root => $root } ) ) } )
},
  qr/\Acannot close \Q$root\E\/lib\/Calc[.]pm: /,
  'a source file that does not close stops the analysis';
like dies {
    failing_in( qr/::Runner::_spew\z/, sub { run_fixture($root) } )
}, qr/\Acannot close \S+: /, 'a work file that does not close stops the run';
like dies {
    failing_in( qr/::Runner::_first_line\z/, sub { run_fixture($root) } )
}, qr/\Acannot close t\/\w+[.]t: /, 'a test file that does not close stops the run';

my $analysis = Test::Mutation::Runner::analyze( Test::Mutation::Settings::of_call( { root => $root } ) );
my $mutant   = $analysis->{mutants}[0];
like dies {
    failing_in(
        qr/::Runner::_spew\z/,
        sub {
            Test::Mutation::Runner::run_command(
                Test::Mutation::Settings::of_call( { root => $root } ),
                $analysis->{sources}{ $mutant->path },
                $mutant, [ $^X, '-e', '1' ]
            );
        }
    )
}, qr/\Acannot close \S+: /, 'a work file that does not close stops a command with a mutant';
is leftovers( File::Temp::tempdir( CLEANUP => 1 ), $root ), [], 'and the command leaves no work directory';

sub command (@arguments) {
    my $here    = Cwd::getcwd();
    my $capture = BoundedOutput->new( limit => 4_194_304 );
    my ( $output, $errors ) = $capture->handles;
    chdir $root or die "chdir: $!";
    my ( $status, $error );
    my $ran = eval {
        $status = do {
            local *STDOUT = $output;
            local *STDERR = $errors;
            with_driver_shims( sub { Test::Mutation::CLI::main(@arguments) } );
        };
        1;
    };
    $error = $@ if !$ran;
    chdir $here or die "chdir: $!";
    die $error if !$ran;
    return ( $status, $capture->stderr, $capture->stdout );
}

for my $part ( 1, 2 ) {
    my ($status) = command( 'run', '--shard', "$part/2", '--report-dir', "part$part", '--format', 'json', '--jobs', 2 );
    is $status, 0, "part $part runs";
}
my @reports = ( 'part1/mutation.json', 'part2/mutation.json' );
{
    mkdir "$root/invalid-report"               or die $!;
    mkdir "$root/invalid-report/mutation.json" or die $!;
    my ( $exit, $diagnostic, $output ) =
      command( 'merge', @reports, '--format', 'terminal', '--format', 'json', '--report-dir', 'invalid-report' );
    is [ $exit, $output ], [ 5, q{} ], 'an unusable merge output is refused before publishing the terminal report';
    like $diagnostic, qr/cannot write .*mutation[.]json/, 'the refusal names the destination';
}

my ( $status, $errors ) = failing_in( qr/::CLI::_read_report_file\z/, sub { command( 'merge', @reports ) } );
is [ $status, $errors =~ s/: [^:\n]+\n\z//r ], [ 5, 'mutation: cannot close part1/mutation.json' ],
  'a report that does not close is an error of the environment';

{
    mkdir "$root/scoped"                                                          or die $!;
    File::Copy::copy( "$root/part1/mutation.json", "$root/scoped/mutation.json" ) or die $!;
    my $cli_close = qr/\ATest::Mutation::CLI::/;
    my ( $read_status, $read_error, $read_output ) =
      failing_in( $cli_close, sub { command( 'show', $mutant->id, '--no-cache', '--report-dir', 'scoped' ) } );
    is [ $read_status, $read_output ], [ 5, q{} ], 'show withholds a result if the prior report fails to close';
    like $read_error, qr{\Amutation: cannot close [^\n]*scoped/mutation[.]json: [^\n]+\n\z},
      'show identifies the prior report whose close failed';

    my ( $exit, $diagnostic ) = failing_in( $cli_close,
        sub { command( 'run', '--mutant', $mutant->id, '--format', 'json', '--report-dir', 'scoped', '--jobs', 1 ) } );
    is $exit, 0, 'a narrow measurement can replace an earlier report without reading it';
    unlike $diagnostic, qr/cannot close/, 'publication only opens the output';

    mkdir "$root/nonfile"               or die $!;
    mkdir "$root/nonfile/mutation.html" or die $!;
    my ($published) = failing_in( $cli_close,
        sub { command( 'run', '--mutant', $mutant->id, '--format', 'json', '--report-dir', 'nonfile', '--jobs', 1 ) } );
    is $published, 0, 'a directory named like a report is skipped without opening it';

}

( $status, $errors ) =
  failing_in( qr/::Publication::_prepare\z/,
    sub { command( 'merge', @reports, '--format', 'json', '--report-dir', 'whole' ) } );
is $status, 5, 'a report file that does not close after the write fails the command';
like $errors,
  qr{\Amutation: cannot close whole/mutation[.]json: [^\n]+\nmutation: report publication left the preceding generation unchanged\n\z},
  'the close failure remains the headline above the unchanged outcome';

{
    my $release = \&Test::Mutation::Report::Publication::release_lock;
    no warnings 'redefine';
    local *Test::Mutation::Report::Publication::release_lock = sub ( $lock, $display ) {
        Test::Mutation::Error::raise( 'file-unclosable', path => $display, reason => 'injected failure' )
          if $display eq 'whole';
        return $release->( $lock, $display );
    };
    my ( $exit, $diagnostic, $output ) = command( 'merge', @reports, '--format', 'json', '--report-dir', 'whole' );
    is [ $exit, $diagnostic, $output ],
      [
        5,
        "mutation: cannot close whole: injected failure\nmutation: report publication committed the new generation\n",
        q{}
      ],
      'the command reports a failed release and the committed state before announcing the files';
}

{
    local $ENV{GITHUB_STEP_SUMMARY} = "$root/summary.md";
    ( $status, $errors ) = failing_in( qr/::CLI::_report_to_github\z/,
        sub { command( 'merge', @reports, '--format', 'terminal', '--github' ) } );
    is [ $status, $errors =~ s/: [^:\n]+\n\z//r ], [ 5, "mutation: cannot close $root/summary.md" ],
      'a job summary that does not close fails the command';
}

done_testing;

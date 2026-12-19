use v5.36;
use Test2::V0;
use lib 't/e2e/lib', 't/lib';
use PhysicalPath;
use Fixture qw(copy_of run_fixture statuses write_file);
use Test::Mutation::Merge;
use Test::Mutation::Source;

# Both lines run while the file loads and name no read, so they leave every compiler input known.
# A version line holds a literal value, and a table line runs code beyond plain declarations.
my %LINE = (
    version => "our \$VERSION = '0.01';\n",
    table   => "our %WEIGHT = map { \$_ => 1 } qw(small large);\n",
);

# A copy of a fixture project whose module gets a line below its last sub, so the line moves no mutant.
sub with_line ( $kind, $fixture, $module ) {
    my $root   = copy_of($fixture);
    my $source = Test::Mutation::Source::read_bytes("$root/$module");
    is $source =~ s/^1;$/$LINE{$kind}1;/mg, 1, "$module gets one $kind line";
    write_file( "$root/$module", $source );
    return $root;
}

sub directory () {
    return PhysicalPath::temporary();
}

for my $kind ( sort keys %LINE ) {
    subtest "a second run reuses every verdict of a module with a $kind line" => sub {
        my $root    = with_line( $kind, 'calc', 'lib/Calc.pm' );
        my ($first) = run_fixture( $root, cache => 1 );
        my ($again) = run_fixture( $root, cache => 1 );
        is $first->unknown_compiler_inputs, undef,            'the run names the compiler inputs of the module';
        is $first->warnings,                [],               'and prints no warning about them';
        is $again->reused,                  21,               'the second run reuses each verdict of the first one';
        is statuses($again),                statuses($first), 'and gives the same verdicts';
    };

    subtest "the shards of a module with a $kind line merge into one result" => sub {
        my $root = with_line( $kind, 'calc', 'lib/Calc.pm' );
        my @parts;
        for my $part ( 1, 2 ) {
            my ($result) = run_fixture( $root, cache => 0, shard => "$part/2" );
            push @parts, { name => "part $part", result => $result };
        }
        my ($whole) = run_fixture( $root, cache => 0 );
        is statuses( Test::Mutation::Merge::merge( \@parts ) ), statuses($whole),
          'the merge gives the verdicts of one run';
    };

    subtest "a run after a change tries each recorded detector of a module with a $kind line" => sub {
        my $root   = directory();
        my $module = "package Number;\nsub next_number { return \$_[0] + 1 }\n$LINE{$kind}1;\n";
        my $call   = "use Test::More tests => 1;\nuse Number;\nmy \$number = Number::next_number(2);\n";
        write_file( "$root/lib/Number.pm", $module );
        write_file( "$root/t/a.t",         $call . "pass 'the call completed';\n" );
        write_file( "$root/t/z.t",         $call . "is \$number, 3, 'the next number';\n" );
        my ($first) = run_fixture( $root, cache => 1, jobs => 1 );
        is [ map { $_->{by} } $first->entries->@* ], [ ('t/z.t') x 3 ], 'the last test detects each mutant';
        write_file( "$root/lib/Number.pm", $module . "# changed\n" );
        my ($tried) = run_fixture( $root, cache => 1, jobs => 1 );
        is [ $tried->reused, $tried->stats->@{qw(trials trial_kills tests_ahead)} ], [ 0, 3, 3, 3 ],
          'the recorded test runs alone on each mutant of the changed module';
    };

    subtest "a library module with a $kind line stays a compiler input of the module that loads it" => sub {
        my $area = directory();
        my $root = "$area/project";
        local $ENV{TEST_PROJECT_LIBRARY} = "$area/library";
        my $library = "package Defaults;\n$LINE{$kind}sub count () { 3 }\n1;\n";
        write_file( "$area/library/Defaults.pm", $library );
        write_file( "$root/t/pass.t",            "use Test::More tests => 1;\npass 'ready';\n" );
        write_file( "$root/lib/Idle.pm",         <<'PERL' );
package Idle;
use lib $ENV{TEST_PROJECT_LIBRARY};
use Defaults;
sub small { return $_[0] < Defaults::count() }
1;
PERL
        my ($cold) = run_fixture( $root, cache => 1 );
        my ($warm) = run_fixture( $root, cache => 1 );
        is $cold->unknown_compiler_inputs, undef, 'the run names the library module among the compiler inputs';
        is $warm->reused,                  scalar $cold->entries->@*, 'the unchanged library permits reuse';
        write_file( "$area/library/Defaults.pm", $library =~ s/3/7/r );
        my ($changed) = run_fixture( $root, cache => 1 );
        is $changed->reused, 0, 'a change of the library module asks for a new measurement';
    };
}

subtest 'a mutant with the same code leaves the score of a module with a version line' => sub {
    my ($result) = run_fixture( with_line( 'version', 'equivalent', 'lib/Fold.pm' ) );
    is [ sort map { $_->{reason} } grep { $_->{status} eq 'Ignored' } $result->entries->@* ],
      [qw(same-code-as-mutant same-code-as-original)], 'the run compares the code of both mutants';
    is $result->tally->{score}, 6 / 8 * 100, 'and the score counts the other mutants alone';
};

subtest 'a table line keeps each undetected mutant a survivor' => sub {
    my ($result) = run_fixture( with_line( 'table', 'equivalent', 'lib/Fold.pm' ) );
    is [ map { $_->{status} } grep { $_->{status} ne 'Killed' } $result->entries->@* ], [ ('Survived') x 4 ],
      'the run compares no code that a setting of a test could change';
};

done_testing;

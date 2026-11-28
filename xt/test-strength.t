use v5.36;
use Test2::V0;
use lib 't/lib', 'xt/lib';
use Gate;
use TestStrength;
use Test::Mutation::Source;

my $suite    = Test::Mutation::Source::read_bytes('t/unit/attribution.t');
my $boundary = 'an invalid bareword at the replacement remains a generator defect';
my $original = 'Perl reports standalone for []';
my $faults   = { 'inclusive-boundary' => $boundary, 'accept-original' => $original };
my @observed_mutations;

is TestStrength::missed( $suite, $faults ), [], 'the current suite distinguishes both defects from the reference';
is TestStrength::observed($suite),          [], 'the checked-in test passes against the installed implementation';

subtest 'the gate rejects an assertion removed from the actual test' => sub {
    my $weaker = TestStrength::change_assertion( $suite, $boundary, sub { return q{} } );
    is TestStrength::missed( $weaker, $faults ), ['inclusive-boundary'], 'the equality boundary becomes untested';
    push @observed_mutations, $weaker;
};

subtest 'the gate rejects an expected outcome changed to match the defect' => sub {
    my $inverted = TestStrength::change_assertion( $suite, $boundary,
        sub ($text) { $text =~ s/'parse'/'compile-phase'/ or die 'missing expected parse'; return $text } );
    is TestStrength::observed( $inverted, 'reference' ),          [$boundary], 'the independent reference fails';
    is TestStrength::observed( $inverted, 'inclusive-boundary' ), [],          'the broken program now passes';
    like dies { TestStrength::missed( $inverted, $faults ) }, qr/reference failed/,
      'the gate distinguishes a wrong expectation from a missing assertion';
    push @observed_mutations, $inverted;
};

subtest 'the gate rejects a test that drops the failed original from its input domain' => sub {
    my $narrow  = $suite;
    my $changes = $narrow =~ s/for my \$case \(\@cases\)/for my \$case (grep { \$_->[0] } \@cases)/g;
    is $changes,                                 1,                   'one loop exercises the compiler cases';
    is TestStrength::missed( $narrow, $faults ), ['accept-original'], 'the unsupported original escapes detection';
    push @observed_mutations, $narrow;
};

subtest 'the gate rejects a merge test that only counts compiled duplicates' => sub {
    my $tests   = Test::Mutation::Source::read_bytes('t/unit/merge.t');
    my $group   = 'a compiled duplicate names the first undetected mutant in its own file';
    my $fault   = { 'self-reference' => $group };
    my $adapter = [ '-Ixt/controls', '-MTestStrengthMerge' ];
    is TestStrength::missed( $tests, $fault, $adapter ), [], 'the merge suite checks which mutant represents each copy';
    my $weaker =
      TestStrength::change_assertion( $tests, 'the report identifies the earlier change', sub { return q{} } );
    is TestStrength::missed( $weaker, $fault, $adapter ), ['self-reference'],
      'checking the score and reason alone misses a report that points to itself';
    push @observed_mutations, $weaker;
};

Gate::checked( 'controlled test mutations', scalar @observed_mutations, at_least => 4 );
done_testing;

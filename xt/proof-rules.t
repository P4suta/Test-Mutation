use v5.36;
use utf8;
use Test2::V0;
use lib 't/lib', 'xt/lib';
use Gate;
use ProofRules;
use Test::Mutation::Source;

my %source = map { $_ => Test::Mutation::Source::read_bytes("lib/Test/Mutation/$_.pm") } qw(Select Merge Runner);
my $rules  = ProofRules::lean( \%source );
like $rules, qr/position % width == part - 1/, 'the one-based shard filter determines the lane';
like $rules, qr/¬ \(outstanding ≥ jobs\)/,     'the returned capacity guard prevents one more admission at the limit';

subtest 'the checked rules reject changes to the production decisions' => sub {
    my %changed = %source;
    $changed{Runner} =~ s/keys %unfinished >=/keys %unfinished >/ or die 'missing admission guard';
    like ProofRules::lean( \%changed ), qr/¬ \(outstanding > jobs\)/, 'an inclusive admission changes the proof input';
    $changed{Select} =~ s/\$_ % \$parts ==/\$_ % \$parts !=/ or die 'missing shard filter';
    like ProofRules::lean( \%changed ), qr/position % width != part - 1/, 'the opposite shard assignment reaches Lean';
    $changed{Merge} =~ s/defined \} mesh_longest/defined } mesh_shortest/ or die 'missing interleave';
    like dies { ProofRules::lean( \%changed ) }, qr/interleave/, 'a join that drops ragged rows needs a new proof';
};

Gate::checked( 'production modules linked to the proof', scalar keys %source, at_least => 3 );
done_testing;

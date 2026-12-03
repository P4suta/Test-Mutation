use v5.36;
use Test2::V0;
use lib 't/lib', 'xt/lib';
use Gate;
use ProofCounterexampleGate;

my $checked         = 0;
my $valid_rejection = sub (@arguments) {
    ++$checked;
    return ProofCounterexampleGate::valid_rejection(@arguments);
};

subtest 'every required proof failure must be present' => sub {
    ok !$valid_rejection->( 1 << 8, [qw(first)], [qw(first second)], [qw(first second)], ),
      'a missing second failure rejects the counterexample';

    ok $valid_rejection->( 1 << 8, [qw(first second allowed)], [qw(first second)], [qw(first second allowed)], ),
      'all required and allowed failures accept the counterexample';
};

subtest 'unexpected proof failures reject a counterexample' => sub {
    ok !$valid_rejection->( 1 << 8, [qw(first unexpected)], [qw(first)], [qw(first)], ),
      'an unexpected failure rejects the counterexample';
};

Gate::checked( 'counterexample rejections', $checked, at_least => 3 );

done_testing;

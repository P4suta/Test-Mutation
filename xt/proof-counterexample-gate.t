use v5.36;
use Test2::V0;
use lib 'xt/lib';
use ProofCounterexampleGate;

subtest 'every required proof failure must be present' => sub {
    ok !ProofCounterexampleGate::valid_rejection(
        1 << 8,
        [qw(first)],
        [qw(first second)],
        [qw(first second)],
      ),
      'a missing second failure rejects the counterexample';

    ok ProofCounterexampleGate::valid_rejection(
        1 << 8,
        [qw(first second allowed)],
        [qw(first second)],
        [qw(first second allowed)],
      ),
      'all required and allowed failures accept the counterexample';
};

subtest 'unexpected proof failures reject a counterexample' => sub {
    ok !ProofCounterexampleGate::valid_rejection(
        1 << 8,
        [qw(first unexpected)],
        [qw(first)],
        [qw(first)],
      ),
      'an unexpected failure rejects the counterexample';
};

done_testing;

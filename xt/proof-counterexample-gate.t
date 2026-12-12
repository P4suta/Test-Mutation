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

subtest 'the workers share every counterexample exactly once' => sub {
    my @shares = map { ProofCounterexampleGate::share( 5, 2, $_ ) } 0, 1;
    is \@shares, [ [ 0, 2, 4 ], [ 1, 3 ] ], 'two workers split five counterexamples';
    like dies { ProofCounterexampleGate::share( 5, 2, 2 ) }, qr/invalid worker 2 of 2/, 'a third worker has no share';
};

subtest 'a worker copies the compiled modules with the models' => sub {
    is [
        ProofCounterexampleGate::private_inputs(
            qw(. .. VerdictCore.lean VerdictCore.olean Verdict.lean counterexamples-0.json check.pl Rules.olean))
      ],
      [qw(Rules.olean Verdict.lean VerdictCore.lean VerdictCore.olean)],
      'a model that imports a module without rules finds its compiled form in the copy';
};

subtest 'a counterexample that stops failing fails the merged result' => sub {
    my $merged = ProofCounterexampleGate::merge(
        3,
        {
            results => [ [ 0, 'Rejected First at first' ], [ 2, 'Rejected Third at third' ] ],
            spent   => { A => { runs => 2, ticks => 30 } }
        },
        {
            results => [ [ 1, 'Unexpected Second at ', "unexpected result for Second (0)\n" ] ],
            spent   => { A => { runs => 1, ticks => 12 }, B => { runs => 1, ticks => 5 } }
        },
    );
    is $merged->{lines}, [ 'Rejected First at first', 'Unexpected Second at ', 'Rejected Third at third' ],
      'the lines keep the queue order';
    is $merged->{failures}, ["unexpected result for Second (0)\n"], 'the accepted counterexample reaches the gate';
    is $merged->{spent}, { A => { runs => 3, ticks => 42 }, B => { runs => 1, ticks => 5 } },
      'the time of each module adds up over the workers';
};

subtest 'a lost or repeated result fails the merge' => sub {
    like dies { ProofCounterexampleGate::merge( 2, { results => [ [ 0, 'Rejected First at first' ] ], spent => {} } ) },
      qr/counterexamples without a result: 1/, 'a counterexample that no worker checked fails';
    like dies {
        ProofCounterexampleGate::merge(
            1,
            { results => [ [ 0, 'Rejected First at first' ] ], spent => {} },
            { results => [ [ 0, 'Rejected First at first' ] ], spent => {} }
        )
    }, qr/counterexample 0 has more than one result/, 'a counterexample that two workers checked fails';
    like dies { ProofCounterexampleGate::merge( 1, { results => [ [ 1, 'Rejected Extra at extra' ] ], spent => {} } ) },
      qr/counterexample 1 is outside the queue/, 'a result outside the queue fails';
};

Gate::checked( 'counterexample rejections', $checked, at_least => 3 );

done_testing;

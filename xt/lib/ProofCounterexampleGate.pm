package ProofCounterexampleGate;
use v5.36;

sub valid_rejection ( $status, $found, $required, $allowed ) {
    return 0 if $status != ( 1 << 8 ) || !@$found || !@$required;

    my %found   = map { $_ => 1 } @$found;
    my %allowed = map { $_ => 1 } @$allowed;
    return 0 if grep { !$allowed{$_} } keys %found;
    return 0 if grep { !$found{$_} } @$required;
    return 1;
}

1;

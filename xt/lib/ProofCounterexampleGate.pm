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

# A private copy holds the models and their compiled modules, since a model can import a module that no rule rewrites.
sub private_inputs (@names) {
    my @inputs = sort grep { /[.]o?lean\z/ } @names;
    return @inputs;
}

# Worker N checks every counterexample whose position leaves the remainder N.
sub share ( $count, $workers, $worker ) {
    die "invalid worker $worker of $workers\n" if $workers < 1 || $worker < 0 || $worker >= $workers;
    return [ grep { $_ % $workers == $worker } 0 .. $count - 1 ];
}

# The merged result keeps the queue order, and each counterexample needs exactly one result.
sub merge ( $count, @reports ) {
    my ( @lines, @failures, %spent );
    for my $report (@reports) {
        for my $row ( $report->{results}->@* ) {
            my ( $index, $line, $failure ) = @$row;
            die "counterexample $index is outside the queue\n"     if $index < 0 || $index >= $count;
            die "counterexample $index has more than one result\n" if defined $lines[$index];
            $lines[$index]    = $line;
            $failures[$index] = $failure if defined $failure;
        }
        for my $module ( keys $report->{spent}->%* ) {
            $spent{$module}{$_} += $report->{spent}{$module}{$_} for qw(runs ticks);
        }
    }
    my @missing = grep { !defined $lines[$_] } 0 .. $count - 1;
    die 'counterexamples without a result: ' . join( ', ', @missing ) . "\n" if @missing;
    return { lines => \@lines, failures => [ grep { defined } @failures ], spent => \%spent };
}

1;

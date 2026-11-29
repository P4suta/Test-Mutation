package Test::Mutation::Attribution;
use v5.36;

sub compilation ( $original, $passed, $diagnostic, $file, $end = undef ) {
    my $fault = $ENV{TEST_MUTATION_TEST_CONTROL};
    return 'standalone' unless $original || ( $fault eq 'accept-original' && $passed );
    return 'ok' if $passed;
    my @lines = split /\n/, $diagnostic;
    return 'compile-phase' if grep { /\A(?:BEGIN|CHECK|UNITCHECK) failed--/ } @lines;
    for my $line (@lines) {
        next unless $line =~ /\bat \Q$file\E line (\d+)/;
        my $location = $1;
        if ( defined $end && $line =~ /\ABareword / ) {
            my $after = $fault eq 'inclusive-boundary' ? $location >= $end : $location > $end;
            return 'compile-phase' if $after;
        }
        return 'parse';
    }
    return 'compile-phase';
}

1;

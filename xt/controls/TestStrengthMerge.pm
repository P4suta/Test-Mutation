package TestStrengthMerge;
use v5.36;
use Test2::Tools::Exception qw(dies);
use Test::Mutation::Merge   ();

sub import ($class) {
    my $empty = dies { Test::Mutation::Merge::merge( [] ) };
    die 'expected an empty merge to be refused' unless ref $empty && $empty->id eq 'merge-empty';
    my $merge = Test::Mutation::Merge->can('merge');
    no warnings 'redefine';
    *Test::Mutation::Merge::merge = sub {
        my $result = $merge->(@_);
        my @earlier;
        for my $entry ( $result->entries->@* ) {
            if ( ( $entry->{reason} || q{} ) eq 'same-code-as-mutant' ) {
                my ($first) = grep {
                         $_->{mutant}->path eq $entry->{mutant}->path
                      && defined $_->{compiled_digest}
                      && $_->{compiled_digest} eq $entry->{compiled_digest}
                      && ( $_->{status} eq 'Survived' || $_->{status} eq 'NoCoverage' )
                } @earlier;
                die 'a duplicate needs an earlier undetected mutant' unless $first;
                my $representative = $ENV{TEST_MUTATION_TEST_CONTROL} eq 'self-reference' ? $entry : $first;
                $entry->{detail} = 'compiles to the same code as mutant ' . $representative->{mutant}->id;
            }
            push @earlier, $entry;
        }
        return $result;
    };
    return;
}

1;

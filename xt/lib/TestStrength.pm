package TestStrength;
use v5.36;
use File::Temp  ();
use PPI         ();
use TAP::Parser ();

sub observed ( $source, $control = undef ) {
    my $file = File::Temp->new( SUFFIX => '.t' );
    print {$file} $source or die "write test: $!";
    close $file           or die "close test: $!";
    local $ENV{TEST_MUTATION_TEST_CONTROL} = $control;
    my @library = defined $control ? ('-Ixt/controls/compilation') : ();
    my $tap     = TAP::Parser->new( { exec => [ $^X, @library, '-Ilib', $file->filename ], merge => 1 } );
    my @failures;
    while ( my $event = $tap->next ) {
        die 'test bailed out' if $event->is_bailout;
        next unless $event->is_test;
        die 'control test skipped an assertion' if $event->has_skip || $event->has_todo;
        push @failures, $event->description =~ s/\A-\s*//r unless $event->is_ok;
    }
    die 'incomplete control test' if $tap->parse_errors || !$tap->tests_run || $tap->tests_run != $tap->tests_planned;
    die 'unexpected test process status' if $tap->exit != @failures || ( $tap->wait & 127 );
    return \@failures;
}

sub missed ( $source, $faults ) {
    die 'reference failed' if observed( $source, 'reference' )->@*;
    my @missed;
    for my $fault ( sort keys %$faults ) {
        my $failed = observed( $source, $fault );
        push @missed, $fault unless @$failed;
        die "unexpected assertion for $fault" if grep { $_ ne $faults->{$fault} } @$failed;
    }
    return \@missed;
}

sub change_assertion ( $source, $description, $edit ) {
    my $document = PPI::Document->new( \$source ) or die 'unreadable test';
    my @matches  = grep { $_->string eq $description } @{ $document->find('PPI::Token::Quote') || [] };
    die "expected one assertion named $description" unless @matches == 1;
    my $assertion = $matches[0]->statement->content;
    my $start     = index $source, $assertion;
    die 'ambiguous test assertion' if $start < 0 || index( $source, $assertion, $start + 1 ) >= 0;
    substr $source, $start, length($assertion), $edit->($assertion);
    return $source;
}

1;

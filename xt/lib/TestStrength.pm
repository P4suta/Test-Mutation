package TestStrength;
use v5.36;
use File::Temp  ();
use PPI         ();
use TAP::Parser ();

sub observed ( $source, $control = undef, $adapter = ['-Ixt/controls/compilation'] ) {
    my $file = File::Temp->new( SUFFIX => '.t' );
    print {$file} $source or die "write test: $!";
    close $file           or die "close test: $!";
    local $ENV{TEST_MUTATION_TEST_CONTROL} = $control;
    my @library = defined $control ? @$adapter : ();
    my $tap     = TAP::Parser->new( { exec => [ $^X, @library, '-Ilib', $file->filename ], merge => 1 } );
    my @failures;
    while ( my $event = $tap->next ) {
        die 'test bailed out' if $event->is_bailout;
        next unless $event->is_test;
        die 'control test skipped an assertion' if $event->has_skip || $event->has_todo;
        next                                    if $event->is_ok;
        my $name = $event->description =~ s/\A-\s*//r;
        $name =~ s/\s+\{\z//;
        push @failures, $name;
    }
    die 'incomplete control test' if $tap->parse_errors || !$tap->tests_run || $tap->tests_run != $tap->tests_planned;
    die 'unexpected test process status' if $tap->exit != @failures || ( $tap->wait & 127 );
    return \@failures;
}

sub missed ( $source, $faults, @adapter ) {
    die 'reference failed' if observed( $source, 'reference', @adapter )->@*;
    my @missed;
    for my $fault ( sort keys %$faults ) {
        my $failed = observed( $source, $fault, @adapter );
        push @missed, $fault unless @$failed;
        my @unexpected = grep { $_ ne $faults->{$fault} } @$failed;
        die "unexpected assertion for $fault: " . join( ', ', @unexpected ) if @unexpected;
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

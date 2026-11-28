package ProofRules;
use v5.36;
use utf8;
use PPI;

sub compact ($node) {
    return join q{}, map { $_->content } grep { $_->significant } $node->tokens;
}

sub statements ( $document, $name, $first ) {
    my ($sub) = grep { ( $_->name || q{} ) eq $name } @{ $document->find('PPI::Statement::Sub') || [] };
    die "missing implementation of $name" unless $sub;
    return @{ $sub->find( sub { $_[1]->isa('PPI::Statement') && $_[1]->schild(0)->content eq $first } ) || [] };
}

sub lean ($source) {
    my %doc    = map { $_ => PPI::Document->new( \$source->{$_} ) || die "cannot parse $_" } keys %$source;
    my @shards = map { compact($_) =~ /\A\@mutants=\@mutants\[grep\{\$_%\$parts(==|!=)\$part-1\}0\.\.\$\#mutants\];\z/ }
      statements( $doc{Select}, 'resolve', '@mutants' );
    die 'expected one modulo shard filter' unless @shards == 1;

    my @guards =
      grep { compact($_) =~ /\Areturnifkeys%unfinished/ } statements( $doc{Runner}, '_execute_jobs', 'return' );
    die 'expected one unfinished work guard' unless @guards == 1;
    my ($stop) = compact( $guards[0] ) =~ /\Areturnifkeys%unfinished(>=|>|<=|<|==|!=)\$run->\{jobs\};\z/;
    my %order = ( '>=' => '≥', '<=' => '≤', '>' => '>', '<' => '<', '==' => '=', '!=' => '≠' );
    die 'unknown work admission rule'
      unless defined $stop && compact( $guards[0]->snext_sibling ) eq 'my$job=$next_job->()orreturn;';

    my @merges = map { compact($_) } statements( $doc{Merge}, 'merge',  'my' );
    my @writes = map { compact($_) } statements( $doc{Merge}, '_parts', '$parts' );
    my @parts  = map { compact($_) } statements( $doc{Merge}, '_parts', 'return' );
    die 'unknown shard order'
      unless ( grep { $_ eq 'my@parts=_parts($reports);' } @merges )
      && ( grep { $_ eq 'my@results=map{$_->{result}}@parts;' } @merges )
      && ( grep { $_ eq '$parts[$part-1]=$report;' } @writes )
      && ( grep { $_ eq 'return@partsif!@missing;' } @parts );
    die 'unknown shard interleave'
      unless grep { $_ eq 'my@entries=grep{defined}mesh_longestmap{$_->entries}@results;' } @merges;
    my $conclude = 'Test::Mutation::Verdict::conclude_inventory(\@entries)';
    my @runner   = map { compact($_) } statements( $doc{Runner}, '_mutants', 'return' );
    my @merge    = map { compact($_) } statements( $doc{Merge},  'merge',    'return' );
    die 'unknown whole-run verdict rule' unless grep { $_ eq "return$conclude;" } @runner;
    die 'unknown merged verdict rule'    unless grep { /\Qentries=>$conclude,\E/ } @merge;
    return join "\n", 'namespace Measurement',
      "def selected (position width part : Nat) : Bool := position % width $shards[0] part - 1",
      "def room (outstanding jobs : Nat) : Prop := ¬ (outstanding $order{$stop} jobs)",
      'end Measurement', q{};
}

1;

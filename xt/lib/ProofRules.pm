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

sub process_rules ( $types, $pool, $workspace, $signals ) {
    my ($minimum) = compact($types) =~ /declarePosixChildPid,asIntRange\[([0-9]+),POSIX::INT_MAX\(\)\];/;
    die 'unknown child identifier range' unless defined $minimum;
    for my $consumer ( $pool, $workspace, $signals ) {
        die 'missing shared child identifier type'
          unless compact($consumer) =~ /useTest::Mutation::Typesqw\(PosixChildPid\);/;
    }
    my @wait = map { compact($_) } statements( $pool, '_waited', 'my' );
    push @wait, grep { /\A\$waited=(?!=)/ } map { compact($_) } statements( $pool, '_waited', '$waited' );
    my @pid_writes = grep { /\A\$pid=(?!=)/ } map { compact($_) } statements( $pool, '_waited', '$pid' );
    die "unknown process wait target: @wait"
      if @pid_writes
      || join( q{}, @wait ) ne
      'my$pid=PosixChildPid->assert_return($slot->{pid});my$waited;$waited=waitpid($pid,$flags);';
    my @signal =
      map { compact($_) } statements( $pool, '_signal_processes', 'my' ),
      statements( $pool, '_signal_processes', 'kill' );
    die 'unknown process targets'
      unless join( q{}, @signal ) eq
      'my@children=map{PosixChildPid->assert_return($_)}@pids;kill$signal,map{(-$_,$_)}@childrenif@children;';
    my @workspace_checks = map { compact($_) } statements( $workspace, 'finish', 'my' );
    my @workspace_calls  = map { compact($_) } statements( $workspace, 'finish', 'kill' );
    die 'unknown workspace process targets'
      unless ( grep { $_ eq 'my@children=map{PosixChildPid->assert_return($_)}@holders;' } @workspace_checks )
      && "@workspace_calls" eq q{kill'KILL',@childrenif@children;};
    my @recipients = map { compact($_) } statements( $signals, '_recipient', 'return' );
    my @relays     = map { compact($_) } statements( $signals, '_arrived',   'my' ),
      statements( $signals, '_arrived', 'kill' );
    die 'unknown inherited signal target'
      unless ( grep { $_ eq q{returnPosixChildPid->assert_return($$)unless$^Oeq'MSWin32';} } @recipients )
      && ( grep { $_ eq 'my$pid=_recipient();' } @relays )
      && ( grep { $_ eq 'kill$signal,$pid;' } @relays );
    my @calls =
      sort map { $_->content }
      grep { $_->isa('PPI::Token::Word') && $_->content =~ /\A(?:kill|waitpid)\z/ } $pool->tokens, $workspace->tokens,
      $signals->tokens;
    die 'unverified process call' unless "@calls" eq 'kill kill kill waitpid';
    return (
        "def child (pid limit : Int) : Prop := $minimum ≤ pid ∧ pid ≤ limit",
        'def waitTarget (pid : Int) : Int := pid',
        'def groupTarget (pid : Int) : Int := -pid',
    );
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
      process_rules( @doc{qw(Types Pool Workspace/Processes Signals)} ),
      'end Measurement', q{};
}

1;

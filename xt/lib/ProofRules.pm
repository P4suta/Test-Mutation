package ProofRules;
use v5.36;
use utf8;
use PPI;
use Library;
use Test::Mutation::Source ();

sub sources () {
    my %required = map { $_ => 1 } qw(Select Merge Runner Pool Pool/Posix Types Workspace/Processes Signals Try);
    my %source;
    for my $path ( Library::modules()->@* ) {
        my $name = $path =~ s{\Alib/(?:Test/Mutation/)?}{}r =~ s{[.]pm\z}{}r;
        my $text = Test::Mutation::Source::read_bytes($path);
        $source{$name} = $text if $required{$name} || $text =~ /\b(?:kill|waitpid)\b|Pool::Posix::/;
    }
    return \%source;
}

sub process_calls ($document) {
    return grep {
        ( $_->isa('PPI::Token::Word') || $_->isa('PPI::Token::Symbol') )
          && $_->content =~ /\A&?(?:(?:CORE(?:::GLOBAL)?|POSIX)::)?(?:kill|waitpid)\z/
    } $document->tokens;
}

sub compact ($node) {
    return join q{}, map { $_->content } grep { $_->significant } $node->tokens;
}

sub subroutine ( $document, $name ) {
    my ($sub) = grep { ( $_->name || q{} ) eq $name } @{ $document->find('PPI::Statement::Sub') || [] };
    die "missing implementation of $name" unless $sub;
    return $sub;
}

sub statements ( $document, $name, $first ) {
    my $sub = subroutine( $document, $name );
    return @{ $sub->find( sub { $_[1]->isa('PPI::Statement') && $_[1]->schild(0)->content eq $first } ) || [] };
}

sub body ( $document, $name ) {
    return compact( subroutine( $document, $name )->block );
}

sub in_order ( $body, @fragments ) {
    my $at = 0;
    for my $fragment (@fragments) {
        my $found = index $body, $fragment, $at;
        return 0 if $found < 0;
        $at = $found + length $fragment;
    }
    return 1;
}

sub check_supervisor_callers ($document) {
    my %callers = (
        _serve        => { start      => 1 },
        _supervise    => { _serve     => 1 },
        _drive        => { _supervise => 1 },
        _force        => { _supervise => 1, _drive => 1 },
        _signal_group => { _serve     => 1, _drive => 1 },
        _wait         => { _drive     => 1, _force => 1 },
    );
    for my $word ( grep { $_->isa('PPI::Token::Word') } $document->tokens ) {
        my $name = $word->content =~ s/\ATest::Mutation::Pool::Posix:://r;
        next unless exists $callers{$name};
        my $previous = $word->sprevious_sibling;
        next if $previous && $previous->content eq 'sub';
        my $scope = $word->parent;
        $scope = $scope->parent while $scope && !( $scope->isa('PPI::Statement::Sub') && $scope->name );
        my $from = $scope ? $scope->name : 'module load';
        die "unknown supervisor call path from $from to $name" unless $callers{$name}{$from};
    }
    return;
}

sub supervisor_guards ($posix) {
    my $start = body( $posix, 'start' );
    my $serve = body( $posix, '_serve' );
    my $group = body( $posix, '_signal_group' );
    die 'unknown supervisor channel'
      unless in_order(
        $start,         'socketpairmy$host,my$worker,Socket::AF_UNIX(),Socket::SOCK_STREAM(),0',
        'my$pid=fork;', 'if($pid){', 'return{pid=>$pid,channel=>$host};}',
        'close$host',   '_serve($worker,$command,'
      );
    my ($session_check) =
      $serve =~
      /\A\{my\$session=POSIX::setsid\(\);return_reply\([^;]*\)unlessdefined\$session&&\$session(==|!=)\$\$;Test::Mutation::Try::with_cleanup\(/;
    die 'unknown dedicated session' unless defined $session_check;
    my ($group_check) =
      $group =~
      /\A\{my\$pid=PosixChildPid->assert_return\(\$\$\);kill\$signal,-\$pidifgetpgrp\(0\)(==|!=)\$pid;return;\}\z/;
    die 'unknown supervisor group target' unless defined $group_check;

    die 'unknown session cleanup'
      unless in_order(
        $serve, 'POSIX::setsid()',
        'Test::Mutation::Try::with_cleanup(sub{_supervise(',
        q!sub{return_signal_group('KILL')}!
      );
    return ( $session_check, $group_check );
}

sub check_command_custody ($posix) {
    my $supervise = body( $posix, '_supervise' );
    my $drive     = body( $posix, '_drive' );
    my $force     = body( $posix, '_force' );
    my $wait      = body( $posix, '_wait' );
    my $pending   = 'while(1){my($waited,$status)=_wait($pid,POSIX::WNOHANG());';
    die 'unknown direct command custody'
      unless in_order(
        $supervise,                         'my$child=fork;',
        'unlessdefined$child;if(!$child){', '$command->();',
        'POSIX::_exit(127);}',              'my$pid=PosixChildPid->assert_return($child);',
        '_drive($channel,$wake,$pid)',      'if(exists$attempt->{error}){_force($pid);'
      )
      && in_order(
        $drive,
        $pending . 'return($waited,$status,$requested)if$waited;for',
        q!if(_receive($channel,1)eq'T'){($waited,$status)=_wait($pid,POSIX::WNOHANG());return($waited,$status,$requested)if$waited;_signal_group('TERM');!,
        '_force($pid);'
      )
      && $force eq
      q!{my$pid=PosixChildPid->assert_return($child);my($waited,$status)=_wait($pid,POSIX::WNOHANG());return($waited,$status,0)if$waited;kill'KILL',$pid;($waited,$status)=_wait($pid,0);return($waited,$status,1);}!
      && $wait =~ /\A\{my\$waited;do\{\$waited=waitpid\(\$pid,\$flags\)\}while\$waited<0&&\$!==Errno::EINTR\(\);/;
    return;
}

sub controller_targets ($posix) {
    my $request = body( $posix, 'request' );
    my $finish  = body( $posix, 'finish' );
    my $checked = 'my$pid=PosixChildPid->assert_return($supervisor->{pid});my$waited;do{$waited=waitpid($pid,0)}';
    die 'unknown supervisor wait target' if index( $finish, $checked ) < 0;
    my $from_caller =
        $request eq '{_send($supervisor->{channel},$request);return;}' ? 'none'
      : $request eq q!{kill'TERM',$supervisor->{pid};return;}!         ? 'some _pid'
      :                                                                  die 'unknown controller signal target';
    my $after_wait = index( $finish, q{kill'KILL',$pid;if(length($reply)!=$REPLY_SIZE)} ) >= 0 ? 'some _pid' : 'none';
    my $signals_expected = 2 + ( $from_caller ne 'none' ) + ( $after_wait ne 'none' );
    my @operations       = sort map { $_->content } process_calls($posix);
    die 'unverified supervisor process call'
      unless join( q{ }, @operations ) eq join( q{ }, ('kill') x $signals_expected, ('waitpid') x 2 );

    return ( $from_caller, $after_wait );
}

sub check_signal_recipient ($signals) {
    my @recipients     = map { compact($_) } statements( $signals, '_recipient', 'return' );
    my $relay          = q!my$pid=_recipient();$SIG{$signal}='DEFAULT';kill$signal,$pid;return;!;
    my $relays_to_self = index( body( $signals, '_arrived' ), $relay ) >= 0;
    die 'unknown inherited signal target'
      unless ( grep { $_ eq q{returnPosixChildPid->assert_return($$)unless$^Oeq'MSWin32';} } @recipients )
      && $relays_to_self
      && join( q{ }, map { $_->content } process_calls($signals) ) eq 'kill';
    return;
}

sub check_cleanup_owner ($try) {
    my $capture = q!my$owner=$$;my$attempt=attempt($code,'interruption');!;
    my $cleanup = q!Test::Mutation::Signals::deferred(sub{return[$cleanup->()]})if$$==$owner;!;
    my $result  = q!die$attempt->{error}ifexists$attempt->{error};return$attempt->{value};!;
    die 'unknown supervisor cleanup owner'
      unless body( $try, 'with_cleanup' ) eq '{' . $capture . $cleanup . $result . '}';
    return;
}

sub process_rules ( $types, $posix, $signals ) {
    check_supervisor_callers($posix);
    my ($minimum) = compact($types) =~ /declarePosixChildPid,asIntRange\[([0-9]+),POSIX::INT_MAX\(\)\];/;
    die 'unknown child identifier range' unless defined $minimum;
    for my $source ( $posix, $signals ) {
        die 'missing shared child identifier type'
          unless compact($source) =~ /useTest::Mutation::Typesqw\(PosixChildPid\);/;
    }

    my ( $session_check, $group_check ) = supervisor_guards($posix);
    check_command_custody($posix);
    my ( $from_caller, $after_wait ) = controller_targets($posix);
    check_signal_recipient($signals);
    my %equality = ( '==' => '=', '!=' => '≠' );
    return (
        "def child (pid limit : Int) : Prop := $minimum ≤ pid ∧ pid ≤ limit",
        'def waitTarget (pid : Int) : Int := pid',
        'def groupTarget (pid : Int) : Int := -pid',
        "def callerTarget (_pid : Int) : Option Int := $from_caller",
        "def collectedTarget (_pid : Int) : Option Int := $after_wait",
        'def leaseTarget (_pid : Int) : Option Int := none',
        "def ownGroup (pid session group limit : Int) : Option Int := if $minimum ≤ pid ∧ pid ≤ limit ∧ session $equality{$session_check} pid ∧ group $equality{$group_check} pid then some (groupTarget pid) else none",
        "def directCommand (pending : Option Int) (limit : Int) : Option Int := pending.bind fun pid => if $minimum ≤ pid ∧ pid ≤ limit then some pid else none",
    );
}

sub lean ($source) {
    my %doc = map { $_ => PPI::Document->new( \$source->{$_} ) || die "cannot parse $_" } keys %$source;
    check_cleanup_owner( $doc{Try} );
    for my $name ( keys %doc ) {
        next if $name eq 'Pool/Posix';
        die "private supervisor operation in $name"
          if grep { $_->isa('PPI::Token::Word') && $_->content =~ /\bPool::Posix::_/ } $doc{$name}->tokens;
        die "unverified process call in $name" if $name ne 'Signals' && process_calls( $doc{$name} );
    }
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
      process_rules( @doc{qw(Types Pool/Posix Signals)} ),
      'end Measurement', q{};
}

1;

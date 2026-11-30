package ProofRules;
use v5.36;
use utf8;
use PPI;
use Library;
use Test::Mutation::Source ();

sub sources () {
    my %required =
      map { $_ => 1 } qw(Select Merge Runner Pool Pool/Posix Pool/Linux Types Workspace/Processes Signals Try);
    my %source;
    for my $path ( Library::modules()->@* ) {
        my $name = $path =~ s{\Alib/(?:Test/Mutation/)?}{}r =~ s{[.]pm\z}{}r;
        my $text = Test::Mutation::Source::read_bytes($path);
        $source{$name} = $text if $required{$name} || $text =~ /\b(?:kill|waitpid|syscall)\b|Pool::(?:Posix|Linux)::/;
    }
    return \%source;
}

sub process_calls ($document) {
    return grep {
        ( $_->isa('PPI::Token::Word') || $_->isa('PPI::Token::Symbol') )
          && $_->content =~ /\A&?(?:(?:CORE(?:::GLOBAL)?|POSIX)::)?(?:kill|waitpid|syscall)\z/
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

sub uses_match ( $sub, $symbol, $through, @expected ) {
    my @uses;
    for my $statement ( $sub->block->schildren ) {
        for my $token ( $statement->tokens ) {
            next
              unless ( $token->isa('PPI::Token::Symbol') && $token->symbol eq $symbol )
              || ( $token->isa('PPI::Token::ArrayIndex') && $token->content =~ s/\A\$\#/@/r eq $symbol );
            push @uses, compact( $token->statement );
        }
        last if defined $through && compact($statement) eq $through;
    }
    return join( "\n", @uses ) eq join( "\n", @expected );
}

sub check_shard_order ($document) {
    my $merge   = subroutine( $document, 'merge' );
    my $parts   = 'my@parts=_parts($reports);';
    my $results = 'my@results=map{$_->{result}}@parts;';
    my $entries = 'my@entries=grep{defined}mesh_longestmap{$_->entries}@results;';
    die 'unknown shard interleave' unless grep { compact($_) eq $entries } $merge->block->schildren;

    my $repeated = q!'merge-repeated-part',first=>$parts[$part-1]{name},name=>$name,part=>$part,parts=>$of!;
    die 'unknown shard order'
      unless uses_match(
        subroutine( $document, '_parts' ),
        '@parts', undef, '@parts,$whole', $repeated, "Test::Mutation::Error::raise($repeated)" . 'if$parts[$part-1];',
        '$parts[$part-1]=$report;', '!$parts[$_-1]', 'return@partsif!@missing;'
      )
      && uses_match( $merge, '@parts', $results, $parts, $results )
      && uses_match(
        $merge, '@results', $entries, $results,
        'my$count=$results[0]->inventory->{mutants};',
        'map{$_->entries->@*}@results',
        'my$held=scalar$results[$index]->entries->@*;', $entries
      )
      && uses_match( $merge, '@entries', undef, $entries, 'join"\n",map{$_->{mutant}->id}@entries', '\@entries' );
    return;
}

sub check_job_slots ( $document, $guard ) {
    my $execute   = subroutine( $document, '_execute_jobs' );
    my $publish   = subroutine( $document, '_publish_finished' );
    my $arguments = '$run,$cache,_finish($run,$job),$entries,\%unfinished';
    my $finish =
        'my$finish=sub($job){_release($run,$job);my$publish=_publish_finished('
      . $arguments
      . ');if($cache){push@checkpoints,$publish}else{$publish->(1)}return;};';
    my $follow = 'my$follow=_scheduled_result($run,$baseline,$schedule,$task,$result);'
      . 'if($follow){push$schedule->{ready}->@*,$follow}else{$finish->($task->{payload}{job})}return;';
    my $stored = '{my$id=$entry->{mutant}->id;returnsub($may_wait){return1if$entries->{$id};'
      . 'return0if$cache&&!_save_observation($run,$cache,$entry,$may_wait);$entries->{$id}=$entry;delete$unfinished->{$id};';
    die 'unknown unfinished job lifetime'
      unless uses_match(
        $execute, '%unfinished', undef, '%unfinished,@checkpoints', $arguments, $guard,
        '$unfinished{$job->{mutant}->id}=$job;',
        '$next_job,$entries,values%unfinished'
      )
      && uses_match( $execute, '$finish', undef, $finish, '$finish->($job)', '$finish->($task->{payload}{job})' )
      && in_order( compact( $execute->block ),
        'if($task){push$schedule->{ready}->@*,$task}else{$finish->($job)}', $follow )
      && uses_match( $publish, '$unfinished', undef, 'delete$unfinished->{$id};' )
      && index( compact( $publish->block ), $stored ) == 0;
    return;
}

sub check_supervisor_callers ($document) {
    my %callers = (
        _serve                                      => { start         => 1 },
        _supervise                                  => { _serve        => 1 },
        _drive                                      => { _supervise    => 1 },
        _force                                      => { _supervise    => 1, _drive => 1 },
        _signal_group                               => { _serve        => 1, _drive => 1 },
        _observed                                   => { _drive        => 1 },
        _signal_command                             => { _drive        => 1, _observed => 1, _force => 1 },
        _reap_adopted                               => { _serve        => 1 },
        _wait                                       => { _observed     => 1, _force => 1, _reap_adopted => 1 },
        'Test::Mutation::Pool::Linux::adopt'        => { start         => 1 },
        'Test::Mutation::Pool::Linux::exited'       => { _observed     => 1, _signal_command => 1 },
        'Test::Mutation::Pool::Linux::has_children' => { _reap_adopted => 1 },
        'Test::Mutation::Pool::Linux::children'     => { _reap_adopted => 1 },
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
    my @entry =
      grep { $_->isa('PPI::Token::Word') && $_->content =~ /\A(?:_serve|Test::Mutation::Pool::Linux::adopt)\z/ }
      subroutine( $posix, 'start' )->block->tokens;
    die 'unknown supervisor channel'
      unless @entry == 2 && in_order(
        $start,
        'socketpairmy$host,my$worker,Socket::AF_UNIX(),Socket::SOCK_STREAM(),0',
        'my$pid=fork;',
        'if($pid){',
        'return{pid=>$pid,channel=>$host};}',
        'close$host',
        '_serve($worker,$command,$streams,Test::Mutation::Pool::Linux::adopt());'
      );
    my ($session_check) =
      $serve =~ /\A\{my\$session=POSIX::setsid\(\);return_reply\([^;]*\)unlessdefined\$session&&\$session(==|!=)\$\$;/;
    die 'unknown dedicated session' unless defined $session_check;
    my ($group_check) =
      $group =~
      /\A\{my\$pid=PosixChildPid->assert_return\(\$\$\);kill\$signal,-\$pidifgetpgrp\(0\)(==|!=)\$pid;return;\}\z/;
    die 'unknown supervisor group target' unless defined $group_check;

    my $linux = 'if($linux){my$outcome=Test::Mutation::Try::with_cleanup('
      . 'sub{return_supervise($channel,$command,$streams,1)},sub{return_reap_adopted()},);return_reply($channel,@$outcome);}';
    my $portable =
        'Test::Mutation::Try::with_cleanup(sub{_reply($channel,_supervise($channel,$command,$streams,0)->@*);return1},'
      . q!sub{return_signal_group('KILL')});return;}!;
    die 'unknown session cleanup' if index( $serve, '$$;' . $linux . $portable ) < 0;
    return ( $session_check, $group_check );
}

sub check_command_custody ($posix) {
    my $supervise = body( $posix, '_supervise' );
    my $drive     = body( $posix, '_drive' );
    my $force     = body( $posix, '_force' );
    my $wait      = body( $posix, '_wait' );
    my $pending   = 'while(1){my($waited,$status)=_observed($pid,$linux);';
    my $block     = '{pipemy$wake,my$wokenorreturn[0,0,0+$!];my$previous=POSIX::SigSet->new;'
      . 'return[0,0,0+$!]unlessdefinedPOSIX::sigprocmask(POSIX::SIG_BLOCK(),POSIX::SigSet->new(POSIX::SIGTERM()),$previous);';
    my $fork = q!local$SIG{CHLD}=sub{syswrite$woken,q{.};return};local$SIG{TERM}=sub{return};my$child=fork;!
      . 'return[0,0,0+$!]unlessdefined$child;if(!$child){close$_orPOSIX::_exit(127)for$channel,$wake,$woken;';
    my $ready =
        'POSIX::_exit(127)if$linux&&!setpgrp(0,0);'
      . q!local$SIG{TERM}='DEFAULT';!
      . 'POSIX::_exit(127)unlessdefinedPOSIX::sigprocmask(POSIX::SIG_SETMASK(),$previous);$command->();POSIX::_exit(127);}';
    my @masks = grep { $_->isa('PPI::Token::Word') && $_->content eq 'POSIX::sigprocmask' } $posix->tokens;
    die 'unknown command signal mask' unless @masks == 2 && index( $supervise, $block . $fork . $ready ) == 0;
    die 'unknown direct command custody'
      unless in_order(
        $supervise, 'my$pid=PosixChildPid->assert_return($child);',
        'setpgrp($pid,$pid)if$linux;',
        '_drive($channel,$wake,$pid,$linux)',
        'if(exists$attempt->{error}){_force($pid,$linux);'
      )
      && in_order(
        $drive,
        $pending . 'return($waited,$status,$requested)if$waited;for',
        q!if(_receive($channel,1)eq'T'){($waited,$status)=_observed($pid,$linux);return($waited,$status,$requested)if$waited;!,
        q!if($linux){my$acted=_signal_command($pid,'TERM');$requested||=$acted;}else{_signal_group('TERM');$requested=1;}!,
        '_force($pid,$linux);'
      )
      && $force eq
      q!{my$pid=PosixChildPid->assert_return($child);if($linux){my$requested=_signal_command($pid,'KILL');my($waited,$status)=_wait($pid,0);return($waited,$status,$requested);}!
      . q!my($waited,$status)=_wait($pid,POSIX::WNOHANG());return($waited,$status,0)if$waited;kill'KILL',$pid;($waited,$status)=_wait($pid,0);return($waited,$status,1);}!
      && body( $posix, '_observed' ) eq
      q!{return_wait($pid,POSIX::WNOHANG())unless$linux;return(0,0)unlessTest::Mutation::Pool::Linux::exited($pid);_signal_command($pid,'KILL');return_wait($pid,0);}!
      && $wait eq
      '{my$waited;do{$waited=waitpid($pid,$flags)}while$waited<0&&$!==Errno::EINTR();return($waited,$waited<0?0+$!:$?);}';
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
    my $signals_expected = 5 + ( $from_caller ne 'none' ) + ( $after_wait ne 'none' );
    my @operations       = sort map { $_->content } process_calls($posix);
    die 'unverified supervisor process call'
      unless join( q{ }, @operations ) eq join( q{ }, ('kill') x $signals_expected, ('waitpid') x 2 );

    return ( $from_caller, $after_wait );
}

sub check_signal_recipient ($signals) {
    my $recipient = subroutine( $signals, '_recipient' )->block->schild(0);
    my $relay     = q!{my$watch=$HELD{watch};if(decide($watch,$$)eq'default'){!
      . q!my$pid=_recipient();$SIG{$signal}='DEFAULT';kill$signal,$pid;return;}!;
    die 'unknown inherited signal target'
      unless $recipient
      && compact($recipient) eq q{returnPosixChildPid->assert_return($$)unless$^Oeq'MSWin32';}
      && index( body( $signals, '_arrived' ), $relay ) == 0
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

sub linux_wait_rules ($linux) {
    my $adapter = compact($linux);
    my $calls   = body( $linux, '_calls' );
    die 'unknown Linux syscall ABI'
      unless in_order( $adapter, 'my%CALLS=(x86_64=>[157,247],aarch64=>[167,95]);',
        'my$SET_CHILD_SUBREAPER=36;', 'my$GET_CHILD_SUBREAPER=37;', 'my$POLL_EXIT=0x01000000|4|1;' )
      && $calls eq
      q!{returnunless$^Oeq'linux'&&$Config{ptrsize}==8&&$Config{longsize}==8&&$Config{intsize}==4;my($cpu)=split/-/,$Config{archname};return$CALLS{$cpu};}!;
    my @operations = map { $_->content } process_calls($linux);
    die 'unknown Linux syscall' unless join( ' ', @operations ) eq 'syscall syscall syscall syscall';
    my $wait = body( $linux, '_waitid' );
    die 'unknown non-consuming Linux wait'
      unless $wait eq join( q{},
        '{return(0,Errno::ENOSYS())unless$calls;',
        'while(1){my$info="\0"x128;',
        q!return(unpack('x16l',$info),0)ifsyscall($calls->[1],$kind,0+$pid,$info,$POLL_EXIT,0)==0;!,
        'my$error=0+$!;return(0,$error)unless$error==Errno::EINTR();}return;}' );
    my $adopt = body( $linux, 'adopt' );
    die 'unknown Linux subreaper registration'
      unless $adopt eq join( q{},
        '{my$calls=_calls();return0unless$calls&&defined_children();my$prctl=$calls->[0];',
        'my(undef,$error)=_waitid(0,0,$calls);return0if$error&&$error!=Errno::ECHILD();',
        q~return0ifsyscall($prctl,$SET_CHILD_SUBREAPER,1,0,0,0)!=0;my$active=pack'i',0;~,
        q!return1ifsyscall($prctl,$GET_CHILD_SUBREAPER,$active,0,0,0)==0&&unpack('i',$active)==1;!,
        q~syscall($prctl,$SET_CHILD_SUBREAPER,0,0,0,0)==0orTest::Mutation::Error::raise('process-unstartable',reason=>"$!");return0;}~
      );
    my $candidates = body( $linux, '_children' );
    die 'unknown child enumeration namespace'
      unless in_order(
        $candidates,
        q!my$status=_read_proc('/proc/self/status');!,
        'returnunlessdefined$status&&$status=~/^NStgid:[ \t]+\Q$$\E[ \t]*$/m;',
        'my$raw=_read_proc("/proc/self/task/$$/children");returnunlessdefined$raw;',
        'PosixChildPid->check($pid);returnif$pid==$$;',
        'return\@pids;'
      );
    die 'unknown Linux wait error'
      unless body( $linux, '_wait_error' ) eq
      q~{local$!=$error;returnTest::Mutation::Error::raise('process-wait-failed',reason=>"$!");}~;
    my $exited = body( $linux, 'exited' );
    my ($identity) = $exited =~
      /\A\{my\(\$reported,\$error\)=_waitid\(1,\$pid\);return_wait_error\(\$error\)if\$error;return0unless\$reported;return1if\$reported(==|!=)\$pid;returnTest::Mutation::Error::raise\(/;
    my $children = body( $linux, 'has_children' );
    my ($empty) = $children =~
      /\A\{my\(undef,\$error\)=_waitid\(0,0\);return1unless\$error;return0if\$error(==|!=)Errno::ECHILD\(\);return_wait_error\(\$error\);\}\z/;
    die 'unknown Linux wait identity or child state' unless defined $identity && defined $empty;
    return ( $identity, $empty );
}

sub linux_target_rules ( $linux, $posix ) {
    my ( $identity, $empty ) = linux_wait_rules($linux);
    my $command = body( $posix, '_signal_command' );
    my $target =
      q!{my$pid=PosixChildPid->assert_return($child);my$ended=Test::Mutation::Pool::Linux::exited($pid);return0if$ended&&$signaleq'TERM';!
      . 'kill$signal,-$pid;kill$signal,$pidif!$ended&&getpgrp($pid)!=$pid;return$ended?0:1;}';
    die 'unknown Linux command group signal target' unless $command eq $target;
    my $drain = body( $posix, '_reap_adopted' );
    my ($wait_condition) = $drain =~ /kill'KILL',\$pidif(!\$waited|\$waited<=0);\}/;
    die 'unknown adopted child signal target'
      unless defined $wait_condition && in_order(
        $drain,
        q!{local$SIG{CHLD}='DEFAULT';!,
        'while(Test::Mutation::Pool::Linux::has_children()){formy$child(Test::Mutation::Pool::Linux::children()->@*){'
          . 'my$pid=PosixChildPid->assert_return($child);my($waited)=_wait($pid,POSIX::WNOHANG());'
          . "kill'KILL',\$pidif$wait_condition;}lastunlessTest::Mutation::Pool::Linux::has_children();",
        q!returnTest::Mutation::Error::raise('process-wait-failed',!,
        'Time::HiRes::sleep(0.005);}return;}'
      );
    my @returns = map { compact($_) } statements( $posix, '_reap_adopted', 'return' );
    my @breaks  = map { compact($_) } statements( $posix, '_reap_adopted', 'last' );
    die 'unknown Linux cleanup completion'
      unless @returns == 2
      && $returns[-1] eq 'return;'
      && @breaks == 1
      && $breaks[0] eq 'lastunlessTest::Mutation::Pool::Linux::has_children();';
    my %comparison = ( '==' => '=', '!=' => '≠', '!$waited' => '=', '$waited<=0' => '≤' );
    return (
        "def linuxGroup (pid limit reported : Int) (ok term : Bool) : Option Int := if child pid limit ∧ ok = true ∧ (reported = 0 ∨ reported $comparison{$identity} pid ∧ term = false) then some (groupTarget pid) else none",
        'def linuxDirect (pid limit reported group : Int) (ok : Bool) : Option Int := if child pid limit ∧ ok = true ∧ reported = 0 ∧ group ≠ pid then some pid else none',
        "def adoptedTarget (pid limit waited : Int) : Option Int := if child pid limit ∧ waited $comparison{$wait_condition} 0 then some pid else none",
        "def linuxDrained (error noChild : Int) (_listing : List Int) : Prop := error ≠ 0 ∧ error $comparison{$empty} noChild",
    );
}

sub process_rules ( $types, $posix, $signals, $linux ) {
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
        "instance (pid limit : Int) : Decidable (child pid limit) := inferInstanceAs (Decidable ($minimum ≤ pid ∧ pid ≤ limit))",
        'def waitTarget (pid : Int) : Int := pid',
        'def groupTarget (pid : Int) : Int := -pid',
        "def callerTarget (_pid : Int) : Option Int := $from_caller",
        "def collectedTarget (_pid : Int) : Option Int := $after_wait",
        'def leaseTarget (_pid : Int) : Option Int := none',
        "def ownGroup (pid session group limit : Int) : Option Int := if $minimum ≤ pid ∧ pid ≤ limit ∧ session $equality{$session_check} pid ∧ group $equality{$group_check} pid then some (groupTarget pid) else none",
        "def directCommand (pending : Option Int) (limit : Int) : Option Int := pending.bind fun pid => if $minimum ≤ pid ∧ pid ≤ limit then some pid else none",
        linux_target_rules( $linux, $posix ),
    );
}

sub count_fragment ( $text, $fragment ) {
    my $count = 0;
    my $at    = 0;
    while ( ( $at = index $text, $fragment, $at ) >= 0 ) {
        ++$count;
        $at += length $fragment;
    }
    return $count;
}

sub capture_budget_rules ($capture) {
    my $read = body( $capture, '_capture_read' );
    my ($keep) =
      $read =~
      /my\$kept=length\(\$chunk\)(<=|>=|==|!=|<|>)\$state->\{remaining\}\?length\(\$chunk\):\$state->\{remaining\};/;
    my ($spend)    = $read =~ /\$state->\{remaining\}(-=|\+=)\$kept;/;
    my ($overflow) = $read =~ /returnlength\(\$chunk\)(<=|>=|==|!=|<|>)\$kept\?1:0;/;
    die 'unknown bounded capture accounting'
      unless defined $keep
      && defined $spend
      && defined $overflow
      && in_order( $read, 'my$kept=length($chunk)',
        '$state->{bytes}{$state->{stream}{fileno($handle)}}.=substr$chunk,0,$keptif$kept;',
        '$state->{remaining}', 'returnlength($chunk)' );

    my $drain        = body( $capture, '_drain' );
    my $drain_handle = body( $capture, '_drain_handle' );
    die 'unknown shared capture budget'
      unless in_order(
        $drain, 'remaining=>$control->{limit},',
        'overflowed=>0,',
        '_drain_handle($ready,$_,$state,$control)for@readable;',
        '$state->{bytes}{overflowed}=$state->{overflowed};',
        'return$state->{bytes};'
      )
      && in_order( $drain_handle, 'returnif!_capture_read($ready,$handle,$state)||$state->{overflowed};',
        '$state->{overflowed}=1;', '_begin_cleanup($state,$control);' );

    my $clock = body( $capture, '_now' );
    die 'unknown capture deadline clock'
      unless $clock eq '{returnTime::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC());}'
      || $clock eq '{returnTime::HiRes::time();}';
    my $monotonic = $clock =~ /CLOCK_MONOTONIC/ ? 1 : 0;

    my $begin  = body( $capture, '_begin_cleanup' );
    my $expire = body( $capture, '_expire_cleanup' );
    my $wait   = body( $capture, '_next_wait' );
    die 'unknown capture cleanup deadline'
      unless in_order( $begin, '$control->{stop}->();', 'return;}' )
      && in_order(
        $expire,
        'return0if!defined$state->{cleanup_deadline}||$state->{cleanup_deadline}>_now();',
        'formy$handle($ready->handles){',
        '$ready->remove($handle);', '$state->{cleanup_expired}=1;', 'return1;}'
      )
      && in_order(
        $wait,
        'my$next=defined$state->{cleanup_deadline}?$state->{cleanup_deadline}:$state->{deadline};',
        'my$wait=defined$next?$next-_now():undef;',
        'return$wait;}'
      )
      && in_order(
        $drain,
        'lastif_expire_cleanup($ready,$state,$control);',
        '$state->{bytes}{cleanup_expired}=$state->{cleanup_expired}?1:0;'
      );
    my $bounded_cleanup =
      count_fragment( $begin,
        '$state->{cleanup_deadline}=_now()+$CLEANUP_TIMEOUTif!defined$state->{cleanup_deadline};' ) == 1;

    my %operator = ( '<'  => '<', '>'  => '>', '<=' => '≤', '>=' => '≥', '==' => '=', '!=' => '≠' );
    my %update   = ( '-=' => '-', '+=' => '+' );
    return (
        "def keepBytes (count remaining : Nat) : Nat := if count $operator{$keep} remaining then count else remaining",
        "def remainingBytes (remaining kept : Nat) : Nat := remaining $update{$spend} kept",
        "def readOverflow (count kept : Nat) : Bool := count $operator{$overflow} kept",
        'def monotonicDeadline : Bool := ' .   ( $monotonic       ? 'true' : 'false' ),
        'def boundedCleanupDrain : Bool := ' . ( $bounded_cleanup ? 'true' : 'false' ),
    );
}

sub capture_group_decision ($capture) {
    my $group = body( $capture, '_owned_group_target' );
    my ( $ready_guard, $reaped_guard, $negative ) = $group =~
      /\A\{my\(\$pid,\$ready,\$reaped\)=\@_;returnif!defined\$pid\|\|(!?\$ready)\|\|(!?\$reaped)\|\|\$pid<2\|\|\$pid>POSIX::INT_MAX\(\);return(-?)\$pid;\}\z/;
    die 'unknown owned capture group target' unless defined $negative;

    my $child_target = body( $capture, '_owned_child_target' );
    die 'unknown owned capture child target'
      unless $child_target eq
      '{my($pid,$ready,$reaped)=@_;returnif!defined$pid||!$ready||$reaped||$pid<2||$pid>POSIX::INT_MAX();return$pid;}';

    my $ready  = $ready_guard eq '!$ready'  ? 'true'   : 'false';
    my $reaped = $reaped_guard eq '$reaped' ? 'false'  : 'true';
    my $target = $negative eq q{-}          ? '(-pid)' : 'pid';
    return ( $ready, $reaped, $target );
}

sub capture_observation_rule ($capture) {
    my $observe = body( $capture, '_observe_child' );
    my ($live) = $observe =~
      /my\$waited=waitpid\$capture->\{pid\},POSIX::WNOHANG\(\);return1if(!\$waited|\$waited==\$capture->\{pid\});/;
    die 'unknown nonblocking capture observation' unless defined $live;
    die 'unknown observed capture exit'
      unless in_order(
        $observe,
        '{my($capture)=@_;return0if$capture->{reaped};while(1){',
        'my$waited=waitpid$capture->{pid},POSIX::WNOHANG();',
        "return1if$live;",
        'if($waited==$capture->{pid}){$capture->{supervisor_status}=$?;$capture->{reaped}=1;return0;}',
        'nextif$waited<0&&$!==Errno::EINTR();',
        'push@{$capture->{cleanup_errors}},"observe capture child: $!";',
        'return0;}return;}'
      );
    my $condition = $live eq '!$waited' ? 'observed = 0' : 'observed = pid';
    return 'def activeCleanupGroup (pid limit observed : Int) (ready reaped : Bool) : Option Int := '
      . "if $condition then ownedGroup pid limit ready reaped else none";
}

sub capture_startup_target_rule ($capture) {
    my $startup = body( $capture, '_startup_target' );
    my ( $confirmed, $fallback ) = $startup =~
      /return\$owned\?(_owned_(?:group|child)_target)\(\$capture->\{pid\},\$owned,\$capture->\{reaped\}\):(_owned_(?:group|child)_target)\(\$capture->\{pid\},1,\$capture->\{reaped\}\);/;
    die 'unknown startup capture target'
      unless defined $confirmed
      && defined $fallback
      && in_order(
        $startup, '{my($capture)=@_;', 'returnif!_observe_child($capture);',
        'my$owned=$capture->{owned};',
        'my$group=eval{getpgrp$capture->{pid}};',
        '$owned=1ifdefined$group&&$group==$capture->{pid};',
        'return$owned?'
      );
    my %target = ( _owned_group_target => 'ownedGroup', _owned_child_target => 'ownedRoot' );
    return 'def startupTarget (pid limit : Int) (live confirmed reaped : Bool) : Option Int := '
      . "if live = true then if confirmed = true then $target{$confirmed} pid limit true reaped else $target{$fallback} pid limit true reaped else none";
}

sub capture_startup_lifecycle_rules ($capture) {
    my $confirm = body( $capture, '_confirm_owned' );
    die 'unknown worker ownership handshake'
      unless in_order(
        $confirm,
        'my($worker)=$record=~/\A([1-9][0-9]*)\n\z/;',
        'if!defined$worker||$worker>POSIX::INT_MAX();',
        '$capture->{owned}=1;', '$capture->{root_pid}=0+$worker;',
        'return$capture->{owned};}'
      );

    my $start    = body( $capture, '_start' );
    my @boundary = map { index( $start, $_ ) } (
        'my$previous=_block_signals();',                'my$pid=fork;',
        '$ACTIVE{$pid}={owner=>$$,capture=>$capture};', '_restore_start_signals($capture);',
        '_confirm_owned($ready,$capture)'
    );
    die 'unknown startup capture registration' if grep { $_ < 0 } @boundary;
    my $registered = 1;
    for my $index ( 1 .. $#boundary ) {
        $registered = 0 if $boundary[ $index - 1 ] >= $boundary[$index];
    }
    die 'unknown startup capture state'
      unless in_order(
        $start,                    'pid=>$pid,',
        'owned=>0,',               'status_pipe=>$status,',
        'reaped=>0,',              'starting=>1,',
        'signal_mask=>$previous,', 'startup_handles=>[',
        '$capture->{starting}=0;', 'delete$capture->{startup_handles};',
        '_abort_start($capture,$@,'
      );

    my $abort = body( $capture, '_abort_start' );
    die 'unknown startup capture cleanup'
      unless in_order(
        $abort,                             'eval{_restore_start_signals($capture);1}',
        'eval{_stop_starting($capture);1}', '_close_capture($capture->{cleanup_errors},@handles);',
        'if(!$capture->{reaped}){',         'delete$ACTIVE{$capture->{pid}}if$capture->{reaped};',
        'die$primary;}'
      );
    my $reaps = in_order(
        $abort,                  '$capture->{supervisor_status}=_wait_child($capture->{pid});',
        '$capture->{reaped}=1;', 'delete$ACTIVE{$capture->{pid}}if$capture->{reaped};'
    );

    return (
        'def startupRegisteredBeforeSignals : Bool := ' . ( $registered ? 'true' : 'false' ),
        'def startupFailureReaps : Bool := ' .            ( $reaps      ? 'true' : 'false' ),
    );
}

sub check_capture_identity_operations ($capture) {
    my $child = body( $capture, '_become_supervisor' );
    die 'unknown dedicated capture session'
      unless in_order(
        $child,
        '{my($child)=@_;',
        'my$session=POSIX::setsid();',
        'POSIX::_exit(125)if!defined$session||$session!=$$||getpgrp(0)!=$$;',
        'my$worker=fork;',
        '_become_worker($child)if!$worker;',
        '_write_record($child->{ready_writer},"$worker\n")',
        'eval{_restore_signals($child->{signal_mask});1}',
        '_write_record($child->{status_writer},"$status\n")'
      ) && count_fragment( $child, "CORE::kill'KILL',-\$\$" ) == 6;

    my $wait = body( $capture, '_wait_child' );
    die 'unknown exact capture child wait'
      unless in_order( $wait, '{my($pid)=@_;', 'my$waited=waitpid$pid,0;', 'return$?if$waited==$pid;',
        'nextif$waited<0&&$!==Errno::EINTR();' );

    my @operations = sort map { $_->content } process_calls($capture);
    die 'unverified capture process call: ' . join( q{ }, @operations )
      unless join( q{ }, @operations ) eq join( q{ }, ('CORE::kill') x 7, ('waitpid') x 2 );
    die 'unknown capture signal adapter'
      if index( compact($capture), 'our$DELIVER=sub{returnCORE::kill$_[0],$_[1]};' ) < 0;
    return;
}

sub check_capture_signal_paths ($capture) {
    my $stop = body( $capture, '_stop' );
    die 'unknown capture group stop'
      unless in_order(
        $stop,
        '{my($capture)=@_;returnif$capture->{stopped};',
        'my$target=_owned_group_target(',
        'returnif!defined$target;', q{my$sent=$DELIVER->('KILL',$target);}, 'return;}'
      )
      && $stop =~ /_owned_group_target\(\@\{\$capture\}\{qw\(pid\s+owned\s+reaped\)\}\)/
      && count_fragment( $stop, '$DELIVER->' ) == 1;
    my $keeps_token = count_fragment( $stop, '_observe_child($capture)' ) == 0
      && index( $stop, '$capture->{reaped}=1;' ) < 0;

    my $signal_root = body( $capture, '_signal_root' );
    die 'unknown explicit capture root signal'
      unless in_order( $signal_root, '{my($capture,$signal)=@_;', 'my$target=_owned_child_target(',
        'returnif!defined$target;', '$DELIVER->($signal,$target);', 'return;}' )
      && $signal_root =~ /_owned_child_target\(\@\{\$capture\}\{qw\(root_pid\s+owned\s+worker_done\)\}\)/
      && count_fragment( $signal_root, '$DELIVER->' ) == 1;
    return $keeps_token;
}

sub check_active_capture_cleanup ($capture) {
    my $entry = body( $capture, 'capture_owned_process' );
    die 'unknown active capture lifetime release'
      unless in_order(
        $entry, 'my$capture=_start(\%arg);',
        '$result=_finish($capture,\%arg);',
        'delete$ACTIVE{$capture->{pid}}if$capture->{reaped};',
        'die$errorif!$finished;', 'return$result;}'
      );

    my $cleanup = body( $capture, '_cleanup_active' );
    die 'unknown interrupted capture cleanup'
      unless in_order(
        $cleanup,                                   'formy$pid(sort{$a<=>$b}keys%ACTIVE){',
        'my$active=$ACTIVE{$pid};',                 'nextif$active->{owner}!=$$;',
        'my$capture=$active->{capture};',           'my$stop=$capture->{starting}?\&_stop_starting:\&_stop;',
        'eval{_restore_start_signals($capture);1}', 'eval{$stop->($capture);1}',
        'if(!$capture->{reaped}){',                 '$capture->{supervisor_status}=_wait_child($capture->{pid});',
        '$capture->{reaped}=1;',                    'delete$ACTIVE{$pid};',
        'return;}'
      ) && count_fragment( $cleanup, '$stop->($capture)' ) == 1;
    die 'unknown active capture exit hook'
      if index( compact($capture), 'END{my$status=$?;_cleanup_active();$?=$status;}' ) < 0;
    return;
}

sub capture_supervisor_rules ($capture) {
    my $supervisor  = body( $capture, '_become_supervisor' );
    my $worker_wait = in_order(
        $supervisor,
        'my$status=eval{_wait_child($worker)};',
        '_write_record($child->{status_writer},"$status\n")'
    );
    my $holds_token = in_order(
        $supervisor,
        '_write_record($child->{status_writer},"$status\n")',
        'close$child->{status_writer}',
        'POSIX::pause()while1;'
    );

    my $drain        = body( $capture, '_drain' );
    my $drain_handle = body( $capture, '_drain_handle' );
    die 'unknown worker status capture'
      unless in_order(
        $drain,
        '{my($output,$errors,$status,$control)=@_;',
        'status_handle=>fileno($status),',
        '_drain_handle($ready,$_,$state,$control)for@readable;',
        '$state->{bytes}{worker_status}=$state->{worker_status};'
      )
      && in_order(
        $drain_handle,
        'if(fileno($handle)==$state->{status_handle}){',
        '_capture_status($ready,$handle,$state)',
        '_begin_cleanup($state,$control);', 'return;}'
      );
    my $status_independent = index( $drain, 'IO::Select->new($output,$errors,$status);' ) >= 0;

    my $begin = body( $capture, '_begin_cleanup' );
    my $worker_stops =
      in_order( $drain_handle, '$control->{complete}->($state->{worker_status});', '_begin_cleanup($state,$control);' )
      && in_order( $begin, '$control->{stop}->();', '$state->{cleanup_deadline}=' );

    my $finish = body( $capture, '_finish' );
    die 'unknown confirmed supervisor reap'
      unless in_order(
        $finish,                                               '$bytes=_drain(',
        'my$supervisor_status=$capture->{supervisor_status};', 'if(!$capture->{reaped}&&!$cleanup_expired){',
        '$supervisor_status=_wait_child($capture->{pid});',    '$capture->{supervisor_status}=$supervisor_status;',
        '$capture->{reaped}=1;'
      ) && count_fragment( $finish, '$capture->{reaped}=1;' ) == 1;
    my $drain_at         = index( $finish, '$bytes=_drain(' );
    my $wait_at          = index( $finish, '_wait_child($capture->{pid})' );
    my $reaps_after_stop = $worker_stops && $drain_at >= 0 && $wait_at > $drain_at;

    return (
        'def workerStatusAfterExactWait : Bool := ' .      ( $worker_wait        ? 'true' : 'false' ),
        'def supervisorHoldsLifetimeToken : Bool := ' .    ( $holds_token        ? 'true' : 'false' ),
        'def workerStatusIndependentOfOutput : Bool := ' . ( $status_independent ? 'true' : 'false' ),
        'def workerStatusStopsGroup : Bool := ' .          ( $worker_stops       ? 'true' : 'false' ),
        'def supervisorReapedAfterGroupStop : Bool := ' .  ( $reaps_after_stop   ? 'true' : 'false' ),
    );
}

sub capture_process_rules ($capture) {
    my ( $ready, $reaped, $target ) = capture_group_decision($capture);
    capture_observation_rule($capture);
    my $startup   = capture_startup_target_rule($capture);
    my @lifecycle = capture_startup_lifecycle_rules($capture);
    check_capture_identity_operations($capture);
    my $keeps_token = check_capture_signal_paths($capture);
    check_active_capture_cleanup($capture);
    my @supervisor = capture_supervisor_rules($capture);
    return (
        'def captureChild (pid limit : Int) : Prop := 2 ≤ pid ∧ pid ≤ limit',
        'instance (pid limit : Int) : Decidable (captureChild pid limit) := '
          . 'inferInstanceAs (Decidable (2 ≤ pid ∧ pid ≤ limit))',
        "def ownedGroup (pid limit : Int) (ready reaped : Bool) : Option Int := if captureChild pid limit ∧ ready = $ready ∧ reaped = $reaped then some $target else none",
        'def ownedRoot (pid limit : Int) (ready reaped : Bool) : Option Int := '
          . 'if captureChild pid limit ∧ ready = true ∧ reaped = false then some pid else none',
        $startup,
        @lifecycle,
        @supervisor,
        'def groupStopKeepsSupervisorToken : Bool := ' . ( $keeps_token ? 'true' : 'false' ),
    );
}

sub capture_lean ($source) {
    my $capture = PPI::Document->new( \$source ) || die 'cannot parse bounded process capture';
    die 'unknown bounded process capture package'
      unless index( compact($capture), 'packageBoundedProcessCapture;' ) == 0;
    return join "\n", 'namespace BoundedProcessCapture', capture_budget_rules($capture),
      capture_process_rules($capture), 'end BoundedProcessCapture', q{};
}

sub windows_budget_rules ($capture) {
    my $retain = body( $capture, '_retain' );
    my ($keep) =
      $retain =~
      /my\$kept=length\(\$chunk\)(<=|>=|==|!=|<|>)\$state->\{remaining\}\?length\(\$chunk\):\$state->\{remaining\};/;
    my ($spend)    = $retain =~ /\$state->\{remaining\}(-=|\+=)\$kept;/;
    my ($overflow) = $retain =~ /returnlength\(\$chunk\)(<=|>=|==|!=|<|>)\$kept\?1:0;/;
    die 'unknown Windows shared output budget'
      unless defined $keep
      && defined $spend
      && defined $overflow
      && in_order( $retain, 'my$kept=length($chunk)', '$state->{bytes}[$index].=substr$chunk,0,$keptif$kept;',
        '$state->{remaining}', 'returnlength($chunk)' );

    my $drain = body( $capture, '_drain_streams' );
    die 'unknown Windows stream budget consumer'
      unless in_order(
        $drain, 'formy$index(0,1){',
        'my@read=$process->read_stream($index);',
        '$state->{overflowed}=1if_retain($state,$index,$read[0]);', 'return;}'
      );

    my %operator = ( '<'  => '<', '>'  => '>', '<=' => '≤', '>=' => '≥', '==' => '=', '!=' => '≠' );
    my %update   = ( '-=' => '-', '+=' => '+' );
    return (
        "def keepBytes (count remaining : Nat) : Nat := if count $operator{$keep} remaining then count else remaining",
        "def remainingBytes (remaining kept : Nat) : Nat := remaining $update{$spend} kept",
        "def readOverflow (count kept : Nat) : Bool := count $operator{$overflow} kept",
    );
}

sub windows_end_rules ($capture) {
    my $body = body( $capture, '_capture' );
    my ( $overflow, $deadline ) =
      $body =~ /if\(!\$ended_job&&\((!?\$state->\{overflowed\})\|\|\$remaining(<=|>=|==|!=|<|>)0\)\)\{/;
    my ($root) = $body =~ /if\((!?defined)\$exit&&!\$ended_job\)\{/;
    die 'unknown Windows capture end policy'
      unless defined $overflow
      && defined $deadline
      && defined $root
      && in_order(
        $body,
        "if(!\$ended_job&&($overflow||\$remaining${deadline}0)){",
        '$state->{timed_out}=1if!$state->{overflowed};',
        '$process->end_job;',
        '$ended_job=1;}',
        '_drain_streams($process,$state);',
        '$exit=$process->exit_codeif!defined$exit;',
        "if($root\$exit&&!\$ended_job){",
        '$process->end_job;',
        '$ended_job=1;}',
        'if(!$completed&&!$ended_job){eval{$process->end_job;1}'
      )
      && count_fragment( $body, '$process->end_job;' ) == 3;
    my $source = compact($capture);
    my ($clock) =
      $source =~ /our\$NOW=sub\{returnTime::HiRes::(clock_gettime\(Time::HiRes::CLOCK_MONOTONIC\(\)\)|time\(\))\};/;
    die 'unknown Windows capture deadline clock' unless defined $clock;
    my $monotonic = $clock =~ /CLOCK_MONOTONIC/ ? 1 : 0;
    return (
        'def monotonicDeadline : Bool := ' .   ( $monotonic                          ? 'true' : 'false' ),
        'def overflowRequestsEnd : Bool := ' . ( $overflow eq '$state->{overflowed}' ? 'true' : 'false' ),
        'def deadlineRequestsEnd : Bool := ' . ( $deadline eq '<='                   ? 'true' : 'false' ),
        'def rootExitRequestsEnd : Bool := ' . ( $root eq 'defined'                  ? 'true' : 'false' ),
    );
}

sub native_compact ($source) {
    $source =~ s{/\*.*?\*/}{}gs;
    $source =~ s{//[^\r\n]*}{}g;
    $source =~ s/\s+//g;
    return $source;
}

sub windows_native_rules ( $job_source, $xs_source ) {
    my $job = native_compact($job_source);
    die 'unknown Windows Job assignment at creation'
      unless count_fragment( $job, 'PROC_THREAD_ATTRIBUTE_JOB_LIST' ) == 1
      && in_order(
        $job,
        'limits.BasicLimitInformation.LimitFlags=JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;',
        'SetInformationJobObject(process->job,JobObjectExtendedLimitInformation,&limits,sizeof(limits))',
        'UpdateProcThreadAttribute(startup.lpAttributeList,0,PROC_THREAD_ATTRIBUTE_JOB_LIST,&process->job,sizeof(HANDLE),NULL,NULL)',
        'CreateProcessW('
      );
    my ($create_flags) = $job =~ /CreateProcessW\(application,command,NULL,NULL,TRUE,(.*?),environment,cwd,/;
    die 'unknown Windows process creation flags' unless defined $create_flags;
    my $extended           = index( $create_flags, 'EXTENDED_STARTUPINFO_PRESENT' ) >= 0;
    my $breakaway_disabled = index( $create_flags, 'CREATE_BREAKAWAY_FROM_JOB' ) < 0;

    my ($stop) = $job =~ /staticDWORDtm_stop\(tm_process\*process\)\{(.*)\}staticvoidtm_release/s;
    die 'missing Windows whole-Job stop' unless defined $stop;
    my ($active) = $stop =~ /if\((!?accounting\.ActiveProcesses)\)\{process->stopped=TRUE;returnERROR_SUCCESS;\}/;
    my $waits_for_root = in_order(
        $stop,
        'started=GetTickCount64();',
        'waited=WaitForSingleObject(process->root,TM_STOP_TIMEOUT_MILLISECONDS);',
        'if(waited==WAIT_FAILED)returnGetLastError();',
        'if(waited==WAIT_TIMEOUT)returnERROR_TIMEOUT;',
        'if(waited!=WAIT_OBJECT_0)returnERROR_GEN_FAILURE;'
    );
    die 'unknown Windows whole-Job stop'
      unless defined $active
      && in_order(
        $stop,
        'TerminateJobObject(process->job,1)',
        'WaitForSingleObject(process->root,TM_STOP_TIMEOUT_MILLISECONDS)',
        'QueryInformationJobObject(process->job,JobObjectBasicAccountingInformation,&accounting,sizeof(accounting),NULL)',
        "if($active){process->stopped=TRUE;returnERROR_SUCCESS;}"
      )
      && $waits_for_root;
    my $active_retry = in_order(
        $stop,
        'QueryInformationJobObject(process->job,JobObjectBasicAccountingInformation,&accounting,sizeof(accounting),NULL)',
        "if($active){process->stopped=TRUE;returnERROR_SUCCESS;}",
        'Sleep(1);'
    );
    my ($release) = $job =~ /staticvoidtm_release\(tm_process\*process\)\{(.*)\}staticDWORDtm_standard/s;
    die 'unknown Windows Job release'
      unless defined $release && in_order( $release, 'tm_stop(process);', 'tm_close(process->job);' );

    my $xs = native_compact($xs_source);
    my ($end_job) = $xs =~ /voidend_job\(object\)(.*)voidDESTROY\(object\)/s;
    die 'unknown end_job native boundary'
      unless defined $end_job && count_fragment( $end_job, 'tm_stop(tm_pointer(object,TM_PROCESS))' ) == 1;
    my ($destroy) = $xs =~ /voidDESTROY\(object\)(.*)MODULE=Test::MutationPACKAGE=Test::Mutation::Pool::Windows::Port/s;
    die 'unknown Windows Process release boundary'
      unless defined $destroy && count_fragment( $destroy, 'tm_release(tm_pointer(object,TM_PROCESS))' ) == 1;

    return (
        'def jobAssignedAtCreation : Bool := true',
        'def extendedStartupInfoPresent : Bool := ' . ( $extended           ? 'true' : 'false' ),
        'def jobBreakawayDisabled : Bool := ' .       ( $breakaway_disabled ? 'true' : 'false' ),
        'def endJobCallsNativeStop : Bool := true',
        'def stopTerminatesJob : Bool := true',
        'def stopWaitsForRoot : Bool := ' . ( $waits_for_root ? 'true' : 'false' ),
        'def stopWaitsForNoActiveProcesses : Bool := '
          . ( $active eq '!accounting.ActiveProcesses' ? 'true' : 'false' ),
        'def activeProcessesRetry : Bool := ' . ( $active_retry ? 'true' : 'false' ),
    );
}

sub windows_capture_lean ( $capture_source, $job_source, $xs_source ) {
    my $capture = PPI::Document->new( \$capture_source ) || die 'cannot parse bounded Windows process capture';
    die 'unknown bounded Windows process capture package'
      unless index( compact($capture), 'packageBoundedWindowsProcessCapture;' ) == 0;
    return join "\n", 'namespace BoundedWindowsProcessCapture', windows_budget_rules($capture),
      windows_end_rules($capture), windows_native_rules( $job_source, $xs_source ),
      'end BoundedWindowsProcessCapture', q{};
}

sub lean ($source) {
    my %doc = map { $_ => PPI::Document->new( \$source->{$_} ) || die "cannot parse $_" } keys %$source;
    check_cleanup_owner( $doc{Try} );
    for my $name ( keys %doc ) {
        next if $name eq 'Pool/Posix' || $name eq 'Pool/Linux';
        die "private supervisor operation in $name"
          if grep { $_->isa('PPI::Token::Word') && $_->content =~ /\bPool::(?:Posix::_|Linux::)/ } $doc{$name}->tokens;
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
    check_job_slots( $doc{Runner}, compact( $guards[0] ) );

    check_shard_order( $doc{Merge} );
    my $conclude = 'Test::Mutation::Verdict::conclude_inventory(\@entries)';
    my @runner   = map { compact($_) } statements( $doc{Runner}, '_mutants', 'return' );
    my @merge    = map { compact($_) } statements( $doc{Merge},  'merge',    'return' );
    die 'unknown whole-run verdict rule' unless grep { $_ eq "return$conclude;" } @runner;
    die 'unknown merged verdict rule'    unless grep { /\Qentries=>$conclude,\E/ } @merge;
    return join "\n", 'namespace Measurement',
      "def selected (position width part : Nat) : Bool := position % width $shards[0] part - 1",
      "def room (outstanding jobs : Nat) : Prop := ¬ (outstanding $order{$stop} jobs)",
      process_rules( @doc{qw(Types Pool/Posix Signals Pool/Linux)} ),
      'end Measurement', q{};
}

1;

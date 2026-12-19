use v5.36;
use utf8;
use Test2::V0;
use File::Glob        ();
use CPAN::Meta::YAML  ();
use Cwd               ();
use ExtUtils::ParseXS ();
use File::Basename    ();
use File::Spec        ();
use File::Temp        ();
use JSON::PP          ();
use PPI               ();
use TOML::Tiny        ();
use lib 't/lib', 'xt/lib';
use Gate;
use ProofRules;
use Test::Mutation::Source;
use Test::Mutation::Tap ();

my %source = ProofRules::sources()->%*;
my $rules  = ProofRules::lean( \%source );
my @VERDICT_VARIANTS =
  qw(OneTimeoutTried NoTimeoutTried ThirdTimeoutWaits UnguardedDecidedState SurvivedWithoutLoad ServedBeforeLoadCheck UnservedTimeoutIgnored LoadFailureAfterFail SwappedConflictWait LaterTimeoutReplacesWaiting UncountedTimeout PlanRevivesFailedStream DeadlineBeforeStop DetectedDuplicatesGrouped RecordedDetectorTrial InvalidCallBeforeBypass ReadCheckBeforeInvalidCall LimitBeforeReadCheck SwappedCoverageReasons SwappedLimitReasons BailOutForgotten OverflowBeforeTimeout InvertedDetectorRelease DuplicateKeptBesideIgnored);

sub windows_xsubpp_output ( $xs, $report, $additional = {} ) {
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    my %file      = ( 'Mutation.xs.MSWin32' => $xs, 'report.xsi' => $report, %$additional );
    for my $name ( sort keys %file ) {
        open my $output, '>:raw', "$directory/$name" or die "create $name: $!";
        print {$output} $file{$name} or die "write $name: $!";
        close $output                or die "close $name: $!";
    }

    my $working_directory = Cwd::getcwd();
    my $error;
    eval {
        ExtUtils::ParseXS->new->process_file(
            filename     => "$directory/Mutation.xs.MSWin32",
            output       => "$directory/Mutation.c",
            die_on_error => 1
        );
        1;
    } or $error = $@;
    chdir $working_directory or die "restore working directory: $!";
    die $error if defined $error;
    return Test::Mutation::Source::read_bytes("$directory/Mutation.c");
}

like $rules, qr/position % width == part - 1/, 'the one-based shard filter determines the lane';
like $rules, qr/¬ \(outstanding ≥ jobs\)/,     'the returned capacity guard prevents one more admission at the limit';
like $rules, qr/def readinessRetrySafe : Bool := true/,
  'the supervisor retries observation after a nonblocking readiness read';
like $rules, qr/def lostWakeObservationBounded : Bool := true/,
  'a silent self-pipe wait stays bounded before child reobservation';

subtest 'source-bound mutations resolve one structured scope' => sub {
    my $perl_replacer = ProofRules->can('replace_in_perl_subroutine');
    ok $perl_replacer, 'the proof rules expose the Perl subroutine replacer';
    if ($perl_replacer) {
        my $outside = "sub target { return 'unchanged'; }\nsub later { return 'needle'; }\n";
        like dies { $perl_replacer->( $outside, 'target', 'needle', 'changed' ) }, qr/exactly one.*target/,
          'a fragment in a later Perl subroutine cannot satisfy the target scope';
        my $inside = "sub target { return 'needle'; }\nsub later { return 'needle'; }\n";
        is $perl_replacer->( $inside, 'target', 'needle', 'changed' ),
          "sub target { return 'changed'; }\nsub later { return 'needle'; }\n",
          'the Perl replacer changes one fragment inside the resolved subroutine';
    }

    my $native_replacer = ProofRules->can('replace_in_native_function');
    ok $native_replacer, 'the proof rules expose the native function replacer';
    if ($native_replacer) {
        my $outside = "static int target(void) { return 0; }\nstatic int later(void) { return needle; }\n";
        like dies { $native_replacer->( $outside, 'target(void)', 'needle', 'changed' ) }, qr/exactly one.*target/,
          'a fragment in a later native function cannot satisfy the target scope';
        my $inside = "static int target(void) { return needle; }\nstatic int later(void) { return needle; }\n";
        is $native_replacer->( $inside, 'target(void)', 'needle', 'changed' ),
          "static int target(void) { return changed; }\nstatic int later(void) { return needle; }\n",
          'the native replacer changes one fragment inside the resolved function';
        my $camouflaged =
          "const char *name = \"target(void)\";\n/* target(void) */\nstatic int target(void) { return needle; }\n";
        is $native_replacer->( $camouflaged, 'target(void)', 'needle', 'changed' ),
          "const char *name = \"target(void)\";\n/* target(void) */\nstatic int target(void) { return changed; }\n",
          'native signatures inside comments and literals do not resolve a function';
    }

    my $xs_replacer = ProofRules->can('replace_in_xs_scope');
    ok $xs_replacer, 'the proof rules expose the XS scope replacer';
    if ($xs_replacer) {
        my $outside =
          "SV *\n_target()\n    CODE:\n        value = 0;\nSV *\n_later()\n    CODE:\n        value = needle;\n";
        like dies { $xs_replacer->( $outside, '_target()', 'needle', 'changed' ) }, qr/exactly one.*_target/,
          'a fragment in a later XS entry cannot satisfy the target scope';
        my $inside =
          "SV *\n_target()\n    CODE:\n        value = needle;\nSV *\n_later()\n    CODE:\n        value = needle;\n";
        is $xs_replacer->( $inside, '_target()', 'needle', 'changed' ),
          "SV *\n_target()\n    CODE:\n        value = changed;\nSV *\n_later()\n    CODE:\n        value = needle;\n",
          'the XS replacer changes one fragment inside the resolved entry';
    }
};

subtest 'native control skeleton markers cannot alias source text' => sub {
    my $skeleton = ProofRules->can('_native_top_level_skeleton')
      or die 'missing native control skeleton helper';
    my $one_control = 'while(first){body;}tail';
    ok !defined $skeleton->( $one_control, [ 'while(first){', q{} ] ), 'an empty marker fails closed';

    my $two_controls = 'while(first){one;}while(second){two;}tail';
    ok !defined $skeleton->( $two_controls, [ 'while(first){', "\0SAME\0" ], [ 'while(second){', "\0SAME\0" ] ),
      'duplicate markers fail closed';

    my $source_marker = '__SOURCE_MARKER__';
    ok !defined $skeleton->( $source_marker . q{;} . $one_control, [ 'while(first){', $source_marker ] ),
      'a source-authored marker fails closed';
};

subtest 'native preprocessing tokens have one canonical representation' => sub {
    my $canonicalize = ProofRules->can('native_token_sequence');
    ok $canonicalize, 'the proof rules expose native token canonicalization';
    return unless $canonicalize;

    my $source = <<'NATIVE';
const char *message = "/* retained */ // retained";
char marker = '/';
/* removed { target(void) { } */
int/**/value = 1; // removed
L"wide"; u8"utf8"; U'x';
++count; + +count;
else retry; elseretry;
1e+2 .5 0x1p-2
NATIVE
    my $canonical =
        'const char * message = "/* retained */ // retained" ; char marker = \'/\' ; int value = 1 ; '
      . 'L"wide" ; u8"utf8" ; U\'x\' ; ++ count ; + + count ; else retry ; elseretry ; 1e+2 .5 0x1p-2';
    is $canonicalize->($source), $canonical,
      'canonical tokens preserve comments as separators, literals, numbers, and longest punctuators';
    is $canonicalize->($canonical), $canonical, 'native token canonicalization is idempotent';
    isnt $canonicalize->('++count;'), $canonicalize->('+ +count;'),
      'one increment token differs from two addition tokens';
    isnt $canonicalize->('else retry = process;'), $canonicalize->('elseretry = process;'),
      'two identifiers differ from one combined identifier';
    like dies { $canonicalize->("value\\\ncontinued") }, qr/line splicing/,
      'unsupported backslash-newline input fails closed';
    like dies { $canonicalize->('??=define VALUE 1') }, qr/trigraph/, 'unsupported trigraph input fails closed';

    my $lex    = ProofRules->can('_native_lex') or die 'missing native lexer';
    my $tokens = $lex->('  alpha + beta')->{tokens};
    is [ map { [ @{$_}{qw(text start end)} ] } @$tokens ],
      [ [ 'alpha', 2, 7 ], [ '+', 8, 9 ], [ 'beta', 10, 14 ] ],
      'native tokens retain their raw source offsets';
};

subtest 'native macro directives exclude comment and literal camouflage' => sub {
    my $declarations = ProofRules->can('_native_macro_declarations_match')
      or die 'missing native macro declaration helper';
    my $integer = ProofRules->can('_native_macro_integer_value')
      or die 'missing native macro value helper';
    my $source = <<'NATIVE';
/*
#define TM_DEFERRED_RETRY_LIMIT 0
*/
static const char *camouflage = "#define TM_STOP_TIMEOUT_MILLISECONDS 0";
#ifndef TM_STOP_TIMEOUT_MILLISECONDS
#define TM_STOP_TIMEOUT_MILLISECONDS 5000
#endif
#ifndef TM_DEFERRED_RETRY_LIMIT
#define TM_DEFERRED_RETRY_LIMIT /* retained separator */ 32
#endif
NATIVE
    ok $declarations->( $source, qw(TM_STOP_TIMEOUT_MILLISECONDS TM_DEFERRED_RETRY_LIMIT) ),
      'only source directives contribute macro declarations';
    is $integer->( $source, 'TM_DEFERRED_RETRY_LIMIT' ), 32,
      'comment and literal camouflage cannot replace the integer macro value';
    my $duplicate = $source . "#define TM_DEFERRED_RETRY_LIMIT 0\n";
    ok !defined $integer->( $duplicate, 'TM_DEFERRED_RETRY_LIMIT' ), 'a duplicate integer macro value fails closed';
};

subtest 'the checked rules reject changes to the production decisions' => sub {
    my %changed = %source;
    $changed{Runner} =~ s/keys %unfinished >=/keys %unfinished >/ or die 'missing admission guard';
    like ProofRules::lean( \%changed ), qr/¬ \(outstanding > jobs\)/, 'an inclusive admission changes the proof input';
    $changed{Select} =~ s/\$_ % \$parts ==/\$_ % \$parts !=/ or die 'missing shard filter';
    like ProofRules::lean( \%changed ), qr/position % width != part - 1/, 'the opposite shard assignment reaches Lean';
    $changed{Merge} =~ s/return \@parts if/return reverse \@parts if/ or die 'missing ordered parts';
    like dies { ProofRules::lean( \%changed ) }, qr/shard order/,
      'reversing completed lanes invalidates the proof input';
    $changed{Merge} = $source{Merge};
    $changed{Merge} =~ s/map \{ \$_->\{result\} \} \@parts/map { \$_->{result} } reverse \@parts/
      or die 'missing ordered results';
    like dies { ProofRules::lean( \%changed ) }, qr/shard order/, 'interleaving reversed results needs a new proof';
    $changed{Merge} = $source{Merge};
    $changed{Merge} =~ s/defined \} mesh_longest/defined } mesh_shortest/ or die 'missing interleave';
    like dies { ProofRules::lean( \%changed ) }, qr/interleave/, 'a join that drops ragged rows needs a new proof';
    $changed{Merge} = $source{Merge};
    $changed{Merge} =~ s/map \{ \$_->entries \} \@results;/map { \$_->entries } \@results[ 1 .. \$#results ];/
      or die 'missing interleaved parts';
    like dies { ProofRules::lean( \%changed ) }, qr/unknown shard interleave/,
      'an interleave that drops a part needs a new proof';
};

subtest 'an unfinished job keeps its admission slot until publication' => sub {
    for my $case (
        [
            'if ($follow) { push',
            'if ($follow) { delete $unfinished{ $task->{payload}{job}{mutant}->id }; push',
            'removing a job while an isolated retry is queued'
        ],
        [
            'if ($follow) { push',
            'if ($follow) { $finish->( $task->{payload}{job} ); push',
            'publishing a job before its follow-up runs'
        ],
        [
            'my $durable = !$cache || _save_observation',
            'delete $unfinished->{$id}; my $durable = !$cache || _save_observation',
            'releasing a slot before its checkpoint can be saved'
        ],
      )
    {
        my ( $from, $to, $change ) = @$case;
        my %variant = %source;
        $variant{Runner} =~ s/\Q$from\E/$to/ or die "missing work transition: $from";
        like dies { ProofRules::lean( \%variant ) }, qr/unfinished job/, "$change invalidates the work bound";
    }
};

subtest 'lane order is preserved from numbered reports through the verdict' => sub {
    for my $case (
        [ '_parts($reports);', '_parts($reports); @parts = reverse @parts;', 'reversing the returned shards' ],
        [
            'return @parts if !@missing;',
            '@parts = reverse @parts; return @parts if !@missing;',
            'reordering numbered reports'
        ],
        [
            'my @entries = grep { defined } mesh_longest',
            '$#results--; my @entries = grep { defined } mesh_longest',
            'dropping the last lane before interleaving'
        ],
        [
            'my ( %duration, %active );',
            '@entries = reverse @entries; my ( %duration, %active );',
            'reversing entries after checking their digest'
        ],
      )
    {
        my ( $from, $to, $change ) = @$case;
        my %variant = %source;
        $variant{Merge} =~ s/\Q$from\E/$to/ or die "missing shard operation: $from";
        like dies { ProofRules::lean( \%variant ) }, qr/shard order/, "$change invalidates the proof input";
    }
};

subtest 'the source check follows the supervisor and its direct child' => sub {
    like $rules, qr/2 ≤ pid ∧ pid ≤ limit/, 'the source supplies the lower bound on a child identifier';
    my %changed = %source;
    $changed{Types} =~ s/IntRange \[ 2,/IntRange [ 1,/ or die 'missing child identifier range';
    like ProofRules::lean( \%changed ), qr/1 ≤ pid ∧ pid ≤ limit/, 'a wider identifier range reaches Lean';
    for my $case (
        [ 'getpgrp($pid) == $pid',         'getpgrp($pid) != $pid', qr/group ≠ pid/ ],
        [ q{$member || $signal eq 'KILL'}, q{$member || 0},         qr/group = pid ∨ False/ ],
        [ '$session == $$',                '$session != $$',        qr/session ≠ pid/ ],
      )
    {
        my ( $from, $to, $model ) = @$case;
        my %variant = %source;
        $variant{'Pool/Posix'} =~ s/\Q$from\E/$to/ or die "missing supervisor guard: $from";
        like ProofRules::lean( \%variant ), $model, 'the operating-system identity check supplies the proof input';
    }
    for my $case (
        [ '_signal_portable',         q{kill $signal, -$pid},                   q{kill $signal, $pid} ],
        [ '_wake_observation',        q{_signal_portable( $pid, 'KILL' );},     q{} ],
        [ '_custodian',               q{PosixChildPid->assert_return($child)},  q{PosixChildPid->assert_return($$)} ],
        [ '_stop_session_supervisor', q{if $waited;},                           q{if $waited < 0;} ],
        [ '_guard_terminal_release',  q{$events->can_read(0.01)},               q{$events->can_read()} ],
        [ '_advance_lifecycle', q{$lifecycle->{state} = $transition->{state};}, q{$lifecycle->{state} = $state;} ],
        [ 'start',              q@if ($pid) {@,                                 q@if (!$pid) {@ ],
      )
    {
        my ( $subroutine, $from, $to ) = @$case;
        my %variant = (
            %source,
            'Pool/Posix' => ProofRules::replace_in_perl_subroutine( $source{'Pool/Posix'}, $subroutine, $from, $to )
        );
        ok dies { ProofRules::lean( \%variant ) },
          'changing the origin or lifetime of a signal target rejects the source';
    }
    $changed{'Workspace/Processes'} =~ s/(?=^sub finish\b)/sub stop (\$seen) { kill 'KILL', \$seen }\n\n/m
      or die 'missing lease release';
    like dies { ProofRules::lean( \%changed ) }, qr{unverified process call in Workspace/Processes},
      'a lease lookup cannot authorize a signal';
    $changed{'Workspace/Processes'} = $source{'Workspace/Processes'};
    $changed{Signals} =~ s/kill \$signal, \$pid/kill \$signal, \$\$/ or die 'missing signal recipient';
    like dies { ProofRules::lean( \%changed ) }, qr/inherited signal target/,
      'an inherited handler must signal the checked recipient';
};

subtest 'the READY session protocol has one deadline and a total terminal result' => sub {
    for my $rule (
        qw(custodianOwnsStartDeadline expiredStartChecksQueue sessionEofHasTypedFailure closedStopDrainsReply sessionFailurePublishPrecedesExit sessionFailureRejectsLostReap sessionFailureRejectsFailedReply failedStartHasTypedFailure)
      )
    {
        like $rules, qr/def \Q$rule\E : Bool := true/, "$rule is bound to the production protocol";
    }

    my @counterexample = (
        [
            'SessionStartDeadline', '_serve',
            'my $start = _receive( $channel, 1 );',
            'my $start = _message_before( $channel, Test::Mutation::Clock->new, $STARTUP_SECONDS, 1, \&_receive );',
            'custodianOwnsStartDeadline'
        ],
        [
            'DroppedExpiredStartQueueCheck',      '_message_before',
            '$ready = [ $select->can_read(0) ];', '$ready = [];',
            'expiredStartChecksQueue'
        ],
        [
            'DroppedSessionEofReply',                                  '_guard_running',
            'return _guard_unreported_session_exit( $driver, $pid );', 'return 0;',
            'sessionEofHasTypedFailure'
        ],
        [
            'LostReplyAfterClosedStop',
            '_guard_driver_request',
            'return if $error == Errno::EPIPE() || $error == Errno::ECONNRESET();',
            'return 0 if $error == Errno::EPIPE() || $error == Errno::ECONNRESET();',
            'closedStopDrainsReply'
        ],
        [
            'DroppedSessionFailureRelease',         '_guard_report_session_failure',
            'return _guard_release( $driver, 0 );', 'return 0;',
            'sessionFailurePublishPrecedesExit'
        ],
        [
            'CleanExitAfterLostSessionReap',                   '_guard_report_session_failure',
            q{return 127 unless $reaped->{kind} eq 'reaped';}, q{return unless $reaped->{kind} eq 'reaped';},
            'sessionFailureRejectsLostReap'
        ],
        [
            'CleanExitAfterFailedSessionReply',
            '_guard_report_session_failure',
            q{return 127 unless _reply( $driver, 2, 0, Errno::EIO() );},
            q{return unless _reply( $driver, 2, 0, Errno::EIO() );},
            'sessionFailureRejectsFailedReply'
        ],
        [
            'DroppedStartFailureReply',
            '_guard_start_request',
            q{return { kind => 'done', status => _guard_report_session_failure( $driver, $stopped ) };},
            q{return { kind => 'done', status => $stopped->{kind} eq 'reaped' ? 0 : 127 };},
            'failedStartHasTypedFailure'
        ],
    );
    for my $case (@counterexample) {
        my ( $name, $subroutine, $from, $to, $rule ) = @$case;
        my %variant = (
            %source,
            'Pool/Posix' => ProofRules::replace_in_perl_subroutine( $source{'Pool/Posix'}, $subroutine, $from, $to )
        );
        like ProofRules::lean( \%variant ), qr/def \Q$rule\E : Bool := false/,
          "$name reaches its source-bound formal rule";
    }
};

subtest 'false readiness cannot enter a blocking read' => sub {
    my %changed = %source;
    $changed{'Pool/Posix'} =~ s/_nonblocking\(\$handle\)/defined fileno(\$handle)/
      or die 'missing readiness boundary';
    like ProofRules::lean( \%changed ), qr/def readinessRetrySafe : Bool := false/,
      'a blocking readiness read reaches the formal counterexample';

    %changed = %source;
    $changed{'Pool/Posix'} =~ s/Errno::EAGAIN\(\), Errno::EWOULDBLOCK\(\)/Errno::EAGAIN(), Errno::EIO()/
      or die 'missing channel retry errors';
    like ProofRules::lean( \%changed ), qr/def readinessRetrySafe : Bool := false/,
      'the retry rule rejects both a missing conflict and an unrelated I/O error';
};

subtest 'a lost child wake cannot block reobservation' => sub {
    my %early = %source;
    $early{'Pool/Posix'} = ProofRules::replace_in_perl_subroutine(
        $early{'Pool/Posix'}, '_observed',
        'return unless Test::Mutation::Pool::Linux::exited($pid);',
        'return if Test::Mutation::Pool::Linux::exited($pid);'
    );
    like dies { ProofRules::lean( \%early ) }, qr/direct command runtime custody/,
      'observing a live command cannot enter terminal cleanup';

    my %changed = %source;
    $changed{'Pool/Posix'} =~ s/\$events->can_read\(\$CHILD_OBSERVATION_INTERVAL\)/\$events->can_read/
      or die 'missing bounded child observation wait';
    like ProofRules::lean( \%changed ), qr/def lostWakeObservationBounded : Bool := false/,
      'an unbounded readiness wait reaches the lost-wake counterexample';

    %changed = %source;
    $changed{'Pool/Posix'} =~ s/\$events->can_read\(\$CHILD_OBSERVATION_INTERVAL\)/\$events->can_read(); $&/
      or die 'missing bounded child observation wait';
    like ProofRules::lean( \%changed ), qr/def lostWakeObservationBounded : Bool := false/,
      'an unbounded wait before the bounded wait reaches the lost-wake counterexample';
};

subtest 'the POSIX handler reaches its checked recipient before relaying the signal' => sub {
    for my $case (
        [ 'sub _recipient () {',                         q!die 'recipient unavailable' unless $^O eq 'MSWin32';! ],
        [ q!if ( decide( $watch, $$ ) eq 'default' ) {!, 'return;' ],
      )
    {
        my ( $before, $exit ) = @$case;
        my %variant = %source;
        $variant{Signals} =~ s/\Q$before\E/$before $exit/ or die "missing signal branch: $before";
        like dies { ProofRules::lean( \%variant ) }, qr/inherited signal target/,
          'the source cannot exit before reaching the POSIX signal relay';
    }
};

subtest 'the command inherits blocked termination until it is ready' => sub {
    my $block = <<'PERL';
return [ 0, 0, 0 + $! ]
      unless defined POSIX::sigprocmask( POSIX::SIG_BLOCK(), POSIX::SigSet->new( POSIX::SIGTERM() ), $previous );
PERL
    chomp $block;
    my $restore = 'POSIX::_exit(127) unless defined POSIX::sigprocmask( POSIX::SIG_SETMASK(), $previous );';
    for my $case (
        [ $block, 'my $child = fork;', 'after', 'blocking after the fork' ],
        [
            $restore, q{POSIX::_exit(127) unless defined $permission && $permission eq 'S';},
            'before', 'unblocking before start permission'
        ],
        [ $restore, q!local $SIG{TERM} = 'DEFAULT';!, 'before', 'unblocking before the disposition' ],
        [ $restore, '$command->();',                  'after',  'unblocking after the command starts' ],
      )
    {
        my ( $moved, $anchor, $where, $label ) = @$case;
        my $changed = $source{'Pool/Posix'};
        $changed =~ s/\Q$moved\E// or die 'missing signal mask operation';
        my $unsafe = $where eq 'before' ? "$moved $anchor" : "$anchor $moved";
        $changed =~ s/\Q$anchor\E/$unsafe/ or die "missing fork boundary: $anchor";
        like dies { ProofRules::check_command_custody( PPI::Document->new( \$changed ) ) }, qr/command signal mask/,
          "$label invalidates the source contract";
    }

    my $extra = $source{'Pool/Posix'};
    $extra =~ s/my \$pid = PosixChildPid->assert_return\(\$child\);/$restore $&/ or die 'missing supervisor branch';
    like dies { ProofRules::check_command_custody( PPI::Document->new( \$extra ) ) }, qr/command signal mask/,
      'restoring the supervisor mask invalidates the source contract';

    my $dispatch = 'delete $SIG{CHLD};';
    my $raise    = q{die $attempt->{error} if exists $attempt->{error};};
    for my $case ( [ q{}, 'skipping' ], [ "$dispatch $raise", 'postponing' ] ) {
        my ( $moved, $label ) = @$case;
        my $changed = ProofRules::replace_in_perl_subroutine( $source{'Pool/Posix'}, '_supervise', $dispatch, q{} );
        $changed = ProofRules::replace_in_perl_subroutine( $changed, '_supervise', $raise, $moved ) if $moved;
        like dies { ProofRules::check_command_custody( PPI::Document->new( \$changed ) ) }, qr/command signal mask/,
          "$label the pending child notification dispatch invalidates the source contract";
    }
};

subtest 'new process operations in the driver must have a source-bound rule' => sub {
    for my $operation (
        q{kill 'TERM', $received},
        q{CORE::kill 'TERM', $received},
        q{POSIX::waitpid($received, 0)},
        q{CORE::syscall($number, $received)}
      )
    {
        my %changed = %source;
        $changed{Runner} =~ s/(?=^sub _execute_jobs\b)/sub request (\$received) { $operation }\n\n/m
          or die 'missing runner entry point';
        like dies { ProofRules::lean( \%changed ) }, qr/unverified process call in Runner/,
          'the source check rejects an operation outside the process supervisor';
    }
    my %extra = ( %source, 'Another/Module' => q{package Another::Module; sub request ($pid) { waitpid $pid, 0 } 1;} );
    like dies { ProofRules::lean( \%extra ) }, qr{unverified process call in Another/Module},
      'an additional module cannot introduce its own process wait';
};

subtest 'Linux child identity and final wait state supply the proof input' => sub {
    ok exists $source{'Pool/Linux'}, 'the syscall adapter is included';
    for my $case (
        [
            'Pool/Posix',
            q{return _signal_descendant( $pid, $clock, $until ) unless $waited},
            q{return _signal_descendant( $pid, $clock, $until ) if $waited},
            qr/waited ≠ 0/
        ],
        [ 'Pool/Linux', 'return 1 if $reported == $pid', 'return 1 if $reported != $pid', qr/reported ≠ pid/ ],
        [
            'Pool/Linux',
            q{return { kind => 'empty' } if $error == Errno::ECHILD()},
            q{return { kind => 'empty' } if $error != Errno::ECHILD()},
            qr/error ≠ noChild/
        ],
      )
    {
        my ( $module, $before, $after, $rule ) = @$case;
        my %changed = %source;
        $changed{$module} =~ s/\Q$before\E/$after/ or die "missing child ownership check in $module";
        like ProofRules::lean( \%changed ), $rule, 'changing the observed kernel fact changes the formal rule';
    }
    for my $case (
        [ 'Pool/Linux', '0x01000000 | 4 | 1',                    '4 | 1' ],
        [ 'Pool/Linux', '_waitid( 1, $pid )',                    '_waitid( 0, 0 )' ],
        [ 'Pool/Linux', 'my $calls = _calls();',                 'return 1; my $calls = _calls();' ],
        [ 'Pool/Linux', 'my $info = "\0" x 128;',                'return (0, 0); my $info = "\0" x 128;' ],
        [ 'Pool/Linux', '$! = Errno::EIO();',                    '$! ||= Errno::EIO();' ],
        [ 'Pool/Posix', q{my $signaled     = kill 'KILL', $pid}, q{$pid = $other; my $signaled = kill 'KILL', $pid} ],
        [ 'Pool/Posix', q{_signal_command( $pid, 'KILL' );}, q{_wait( $pid, 0 ); _signal_command( $pid, 'KILL' );} ],
        [ 'Pool/Posix', 'my $child = fork;',     'Test::Mutation::Pool::Linux::adopt(); my $child = fork;' ],
        [ 'Pool/Posix', 'POSIX::SA_NOCLDSTOP()', '0' ],
        [
            'Pool/Posix',
            'my $completed = Test::Mutation::Try::with_cleanup(',
            'return _reply( $channel, 1, 0, 0 ); my $completed = Test::Mutation::Try::with_cleanup('
        ],
      )
    {
        my ( $module, $before, $after ) = @$case;
        my %changed = %source;
        $changed{$module} =~ s/\Q$before\E/$after/ or die "missing supervision operation in $module";
        ok dies { ProofRules::lean( \%changed ) }, 'a different probe, lifetime or completion order needs a new proof';
    }
};

subtest 'the host cannot enter the signal path through a private helper' => sub {
    for my $operation (
        q{_stop_session_supervisor($supervisor->{pid})},
        q{_force($supervisor->{pid}, 0)},
        q{_signal_command($supervisor->{pid}, 'TERM')},
        q{_signal_portable($supervisor->{pid}, 'TERM')},
        q{_reap_adopted()}
      )
    {
        my %changed = %source;
        $changed{'Pool/Posix'} =~ s/my \( \$received, \$reaped \);/my ( \$received, \$reaped ); $operation;/
          or die 'missing controller receive';
        like dies { ProofRules::lean( \%changed ) }, qr/supervisor call path/,
          'a private termination helper requires the dedicated supervisor';
    }
};

subtest 'validated identifiers reach their operating-system call unchanged' => sub {
    for my $case (
        [ 'Signals',    'kill $signal, $pid;', q{$pid = $watch->{owner}; kill $signal, $pid;} ],
        [ 'Pool/Posix', 'my $waited;',         q{$pid = $supervisor->{pid}; my $waited;} ],
      )
    {
        my ( $name, $before, $after ) = @$case;
        my %changed = %source;
        $changed{$name} =~ s/\Q$before\E/$after/ or die "missing validated identifier in $name";
        ok dies { ProofRules::lean( \%changed ) }, 'an assignment cannot replace the validated identifier';
    }
};

subtest 'a command cannot unwind into its supervisor cleanup' => sub {
    my $original = Test::Mutation::Source::read_bytes('lib/Test/Mutation/Try.pm');
    for my $case (
        [ 'if $$ == $owner',                     'if $$ != $owner' ],
        [ q{_outcome( $code, 'interruption' );}, q{_outcome( $code, 'interruption' ); $owner = $$;} ],
      )
    {
        my ( $before, $after ) = @$case;
        my %changed = ( %source, Try => $original );
        $changed{Try} =~ s/\Q$before\E/$after/ or die 'missing cleanup owner';
        like dies { ProofRules::lean( \%changed ) }, qr/supervisor cleanup owner/,
          'the process that entered the cleanup scope retains its authority across fork';
    }
};

subtest 'bounded process capture supplies independent proof rules' => sub {
    my $capture       = Test::Mutation::Source::read_bytes('t/lib/BoundedProcessCapture.pm');
    my $tree          = Test::Mutation::Source::read_bytes('t/lib/BoundedLinuxProcessTree.pm');
    my $capture_rules = ProofRules::capture_lean( $capture, $tree );

    like $capture_rules, qr/namespace BoundedProcessCapture/, 'the test boundary has a separate namespace';
    like $capture_rules,
      qr/def keepBytes \(count remaining : Nat\) : Nat := if count < remaining then count else remaining/,
      'the smaller of one read and the shared remainder is retained';
    like $capture_rules, qr/def remainingBytes \(remaining kept : Nat\) : Nat := remaining - kept/,
      'one read spends the shared remainder';
    like $capture_rules, qr/def readOverflow \(count kept : Nat\) : Bool := count > kept/,
      'discarding a byte reports overflow';
    like $capture_rules, qr/def captureChild \(pid limit : Int\) : Prop := 2 ≤ pid ∧ pid ≤ limit/,
      'the capture child has a specific positive identifier';
    like $capture_rules, qr/ready = true ∧ reaped = false/, 'only a confirmed unreaped child owns a target';
    like $capture_rules, qr/def activeCleanupGroup .* observed = 0/,
      'active cleanup targets a group only while the supervisor remains observable';
    like $capture_rules, qr/some \(-pid\)/, 'the stop target is the owned process group';
    like $capture_rules,
      qr/def startupTarget \(pid limit : Int\) \(live confirmed reaped : Bool\) : Option Int := if live = true then if confirmed = true then ownedGroup pid limit true reaped else ownedRoot pid limit true reaped else none/,
      'startup cleanup uses a confirmed group or the exact child';
    like $capture_rules, qr/def startupRegisteredBeforeSignals : Bool := true/,
      'the forked child is registered before signals are restored';
    like $capture_rules, qr/def startupFailureReaps : Bool := true/,
      'startup failure waits for the exact child before releasing registration';
    like $capture_rules, qr/def groupStopKeepsSupervisorToken : Bool := true/,
      'group stop does not reap the supervisor before using its identifier';
    like $capture_rules, qr/def workerStatusStopsGroup : Bool := true/, 'worker completion starts whole-group cleanup';
    like $capture_rules, qr/def workerStatusIndependentOfOutput : Bool := true/,
      'worker status stays observable after output closes';
    like $capture_rules, qr/def supervisorReapedAfterGroupStop : Bool := true/,
      'the supervisor lifetime token is reaped only after group stop';
    like $capture_rules, qr/def workerStatusAfterExactWait : Bool := true/,
      'the supervisor publishes status after waiting for the worker';
    like $capture_rules, qr/def supervisorHoldsLifetimeToken : Bool := true/,
      'the supervisor remains alive after publishing worker status';
    like $capture_rules, qr/def guardianWaitsForReleaseAfterStatus : Bool := true/,
      'the status-publishing guardian waits for a release record or EOF';
    like $capture_rules, qr/def monotonicDeadline : Bool := true/,   'capture deadlines use the monotonic clock';
    like $capture_rules, qr/def boundedCleanupDrain : Bool := true/, 'post-stop output draining has a finite deadline';
    like $capture_rules, qr/def signalRequestEdgeTriggered : Bool := true/,
      'one stable observation requests one signal and clearing it rearms the request';
    like $capture_rules, qr/def observerSnapshotDetached : Bool := true/,
      'observer arguments are detached from captured output state';
    like $capture_rules, qr/def startupHandshakeFinite : Bool := true/, 'the ownership handshake has a finite deadline';
    like $capture_rules, qr/def reapUsesNonblockingWait : Bool := true/,
      'capture cleanup polls the exact supervisor without blocking';
    like $capture_rules, qr/def reapUsesMonotonicDeadline : Bool := true/,
      'capture cleanup computes its remaining time from the monotonic clock';
    like $capture_rules, qr/def reapChecksDeadlineAfterInterrupt : Bool := true/,
      'interrupted reap polling still checks the deadline';
    like $capture_rules, qr/def startupObservationChecksDeadline : Bool := true/,
      'interrupted startup observation still checks the shared deadline';
    like $capture_rules, qr/def startupFailureSharesDeadline : Bool := true/,
      'startup failure cleanup shares one deadline';
    like $capture_rules, qr/def operationPhasesShareDeadline : Bool := true/,
      'startup and output capture spend one operation deadline';
    my $refreshed_operation_deadline = $capture;
    $refreshed_operation_deadline =~
      s/my \$capture  = _start\( \\%arg, \$deadline \);/my \$capture = _start( \\%arg, \$deadline ); \$deadline = _now() + \$arg{timeout};/
      or die 'missing operation deadline boundary';
    like ProofRules::capture_lean( $refreshed_operation_deadline, $tree ),
      qr/def operationPhasesShareDeadline : Bool := false/,
      'phase aliases cannot refresh the operation deadline';
    like $capture_rules, qr/def finishSharesDeadline : Bool := true/,
      'normal and exceptional finish cleanup share one deadline';
    like $capture_rules, qr/def activeCleanupSharesDeadline : Bool := true/,
      'END cleanup shares one deadline across every active capture';
    like $capture_rules, qr/def startupStopRetriesDeliveryFailure : Bool := true/,
      'failed startup signal delivery remains retryable';
    like $capture_rules, qr/def workerStartsAfterOwnershipConfirmation : Bool := true/,
      'captured code stays blocked until the parent confirms ownership';
    like $capture_rules, qr/def subreaperRegisteredBeforeWorkerFork : Bool := true/,
      'the supervisor registers descendant custody before the worker exists';
    like $capture_rules, qr/def treeStopUsesSupervisorChannel : Bool := true/,
      'tree cleanup asks the live supervisor to stop the worker';
    like $capture_rules, qr/def treeCleanupCannotBeBypassed : Bool := true/,
      'confirmed tree custody always drains descendants';
    like $capture_rules, qr/def descendantSignalsUseDirectChildren : Bool := true/,
      'descendant cleanup signals only enumerated direct children';
    like $capture_rules, qr/def descendantDrainWaitsForNoChildren : Bool := true/,
      'descendant cleanup completes only after ECHILD';
    like $capture_rules, qr/def descendantDrainUsesMonotonicDeadline : Bool := true/,
      'descendant cleanup uses one monotonic deadline';
    like $capture_rules, qr/def descendantReapIterationChecksDeadline : Bool := true/,
      'every descendant reap iteration checks the cleanup deadline';
    like $capture_rules, qr/def descendantEintrRetryChecksDeadline : Bool := true/,
      'an interrupted descendant reap retries through the deadline check';
    like $capture_rules, qr/def descendantProcReadIterationChecksDeadline : Bool := true/,
      'every procfs read iteration checks the cleanup deadline';
    like $capture_rules, qr/def descendantPidValidationChecksDeadline : Bool := true/,
      'every observed descendant PID checks the cleanup deadline';
    like $capture_rules, qr/def descendantSignalIterationChecksDeadline : Bool := true/,
      'every descendant signal iteration checks the cleanup deadline';
    like $capture_rules, qr/def statusPublishedAfterDescendantDrain : Bool := true/,
      'the supervisor publishes status after draining adopted descendants';
    like $capture_rules, qr/def descendantCleanupSignalsCounted : Bool := true/,
      'descendant cleanup counts every successful signal request';
    like $capture_rules, qr/def cleanupCountPreservedAfterReap : Bool := true/,
      'the guardian preserves cleanup signals across reap retries';
    like $capture_rules, qr/def cleanupCountPreservedAfterParse : Bool := true/,
      'the status parser preserves a numeric cleanup count';
    like $capture_rules, qr/def cleanupCountPreservedBeforeResult : Bool := true/,
      'the public result preserves the parsed cleanup count';
    like $capture_rules, qr/def unverifiedCleanupEncodedUnknown : Bool := true/,
      'unverified custody emits an unknown cleanup observation';
    like $capture_rules, qr/def unknownCleanupParsedAsUndef : Bool := true/,
      'the parser preserves an unknown observation as undef';
    like $capture_rules, qr/def verifiedCustodyRejectsUnknown : Bool := true/,
      'verified custody rejects an unknown cleanup record';
    like $capture_rules, qr/def unverifiedCustodyRejectsNumeric : Bool := true/,
      'unverified custody rejects a numeric cleanup record';
    like $capture_rules, qr/def cleanupParserRejectsOversized : Bool := true/,
      'the parser rejects cleanup counts beyond the public range';
    like $capture_rules, qr/def cleanupRangeUsesIntMax : Bool := true/,
      'cleanup parsing uses the process identifier integer bound';
    like $capture_rules, qr/def guardianRetriesAfterCleanupFailure : Bool := true/,
      'the guardian retries transient cleanup failures';
    like $capture_rules, qr/def guardianRetainsCustodyAcrossRetry : Bool := true/,
      'the same guardian retains custody across retries';
    like $capture_rules, qr/def guardianReleaseFailureRetriesAutonomously : Bool := true/,
      'the guardian retries release observation without an external wake';
    like $capture_rules, qr/def statusReleaseFollowsDescendantDrain : Bool := true/,
      'the first status byte releases the parent only after descendant drain';
    like $capture_rules, qr/def supervisionFailureRetainsCustody : Bool := true/,
      'a failed supervisor loop keeps verified descendant custody';
    like $capture_rules, qr/def terminalCleanupExitRequiresDrain : Bool := true/,
      'terminal guardian cleanup exits only after descendant drainage';
    like $capture_rules, qr/def terminalCleanupFailureRetainsCustody : Bool := true/,
      'failed terminal cleanup keeps verified custody in the guardian';
    like $capture_rules, qr/def forcedStopRequiresReleasedCustody : Bool := true/,
      'the parent can force-stop a verified guardian only after release';
    like $capture_rules, qr/def activeRemovalRequiresReleasedCustody : Bool := true/,
      'active custody remains registered until release and reap';
    my $moved_release_guard = $capture;
    $moved_release_guard =~
      s/delete \$ACTIVE\{\$pid\} if _active_releasable\(\$capture\);/delete \$ACTIVE{\$pid}; 1 if _active_releasable(\$capture);/
      or die 'missing active release guard';
    like ProofRules::capture_lean( $moved_release_guard, $tree ),
      qr/def activeRemovalRequiresReleasedCustody : Bool := false/,
      'each active deletion carries its own release guard';
    like $capture_rules, qr/def controlReaderCoversDescendantCleanup : Bool := true/,
      'the supervisor retains its control reader through descendant cleanup';
    like $capture_rules, qr/def rootSignalsUseSupervisorChannel : Bool := true/,
      'the parent routes worker signals through the owning supervisor';

    for my $case (
        [ 'length($chunk) < $state->{remaining}', 'length($chunk) > $state->{remaining}', qr/count > remaining/ ],
        [ '$state->{remaining} -= $kept',         '$state->{remaining} += $kept',         qr/remaining \+ kept/ ],
        [ 'length($chunk) > $kept',               'length($chunk) < $kept',               qr/count < kept/ ],
        [
            'return 0 if defined $state->{requested_signal} && $state->{requested_signal} eq $signal;',
            'return 0 if 0;',
            qr/signalRequestEdgeTriggered : Bool := false/,
            '_signal_requested'
        ],
        [
            'delete $state->{requested_signal};',
            '$state->{requested_signal} = $signal;',
            qr/signalRequestEdgeTriggered : Bool := false/,
            '_signal_requested'
        ],
        [ 'return -$pid;',      'return $pid;',        qr/some pid/ ],
        [ '!$ready || $reaped', '$ready || $reaped',   qr/ready = false/, '_owned_group_target' ],
        [ '!$ready || $reaped', '!$ready || !$reaped', qr/reaped = true/, '_owned_group_target' ],
        [
            'return 1 if !$waited;',
            'return 1 if $waited == $capture->{pid};',
            qr/def activeCleanupGroup .* observed = pid/,
            '_observe_child'
        ],
        [ '? _owned_group_target', '? _owned_child_target', qr/confirmed = true then ownedRoot/, '_startup_target' ],
        [ ': _owned_child_target', ': _owned_group_target', qr/else ownedGroup/,                 '_startup_target' ],
        [
            'my $waited = eval { _reap_until( $capture, $deadline ); 1 };',
            'my $waited = 1;',
            qr/startupFailureReaps : Bool := false/,
            '_abort_start'
        ],
        [
            'return if $capture->{stopped};',
            'return if $capture->{stopped}; return if !_observe_child($capture);',
            qr/groupStopKeepsSupervisorToken : Bool := false/, '_stop'
        ],
        [
            'IO::Select->new( $output, $errors, $status )',
            'IO::Select->new( $output, $errors )',
            qr/workerStatusIndependentOfOutput : Bool := false/,
            '_drain'
        ],
        [
            '$control->{complete}'
              . "\n              "
              . '->( $state->{worker_status}, $state->{descendant_cleanup_signals}, $state->{descendant_cleanup_retry} );',
            '$state->{worker_status} = undef;',
            qr/workerStatusStopsGroup : Bool := false/,
            '_drain_handle'
        ],
        [
            'my $drained = eval {',
            '$capture->{supervisor_status} = _wait_child( $capture->{pid} ); my $drained = eval {',
            qr/supervisorReapedAfterGroupStop : Bool := false/, '_finish'
        ],
        [
            'my $waited = waitpid $pid, POSIX::WNOHANG();',
            'my $waited = $pid;',
            qr/workerStatusAfterExactWait : Bool := false/,
            '_supervise_worker'
        ],
        [
            'my $released = eval { _await_supervisor_release( $child->{stop} ); 1 };',
            'my $released = 1;',
            qr/supervisorHoldsLifetimeToken : Bool := false/,
            '_become_supervisor'
        ],
        [
            'my $released = eval { _await_supervisor_release( $child->{stop} ); 1 };',
            'my $released = 1;',
            qr/guardianWaitsForReleaseAfterStatus : Bool := false/,
            '_become_supervisor'
        ],
        [
            'return ( $?, $stopping );',
            'close $stop; return ( $?, $stopping );',
            qr/controlReaderCoversDescendantCleanup : Bool := false/,
            '_supervise_worker'
        ],
        [
            '_write_record( $capture->{stop_writer}, $record )',
            '$DELIVER->( $signal, $capture->{root_pid} )',
            qr/rootSignalsUseSupervisorChannel : Bool := false/,
            '_signal_root'
        ],
        [
            'my @readable = $select->can_read($remaining);',
            'my @readable = $select->can_read;',
            qr/startupHandshakeFinite : Bool := false/,
            '_confirm_owned'
        ],
        [
            'waitpid $pid, POSIX::WNOHANG()',
            'waitpid $pid, 0',
            qr/reapUsesNonblockingWait : Bool := false/,
            '_wait_child_until'
        ],
        [
            '_reap_until( $capture, $deadline )',
            '_reap_until( $capture, _now() + $CLEANUP_TIMEOUT )',
            qr/startupFailureSharesDeadline : Bool := false/,
            '_abort_start'
        ],
        [
            'deadline   => $deadline,',
            'deadline   => _now() + $arg->{timeout},',
            qr/operationPhasesShareDeadline : Bool := false/,
            '_finish'
        ],
        [
            '_reap_until( $capture, $cleanup_deadline )',
            '_reap_until( $capture, _now() + $CLEANUP_TIMEOUT )',
            qr/finishSharesDeadline : Bool := false/,
            '_finish'
        ],
        [
            '_reap_until( $capture, $deadline )',
            '_reap_until( $capture, _now() + $CLEANUP_TIMEOUT )',
            qr/activeCleanupSharesDeadline : Bool := false/,
            '_cleanup_active'
        ],
        [
            '$capture->{stopped} = 1 if $sent || $! == Errno::ESRCH();',
            '$capture->{stopped} = 1;',
            qr/startupStopRetriesDeliveryFailure : Bool := false/,
            '_stop_starting'
        ],
        [
            "_write_record( \$start_writer, 'G' )",                     '1',
            qr/workerStartsAfterOwnershipConfirmation : Bool := false/, '_start'
        ],
        [
            'my $tree_owned = adopt_descendants();',
            'my $tree_owned = 0;',
            qr/subreaperRegisteredBeforeWorkerFork : Bool := false/,
            '_become_supervisor'
        ],
        [ '$tree_owned,', '0,', qr/treeCleanupCannotBeBypassed : Bool := false/, '_become_supervisor' ],
      )
    {
        my ( $before, $after, $model, $scope ) = @$case;
        my $changed = $capture;
        my $start   = defined $scope ? index( $changed, "sub $scope {" ) : 0;
        my $at      = index $changed, $before, $start;
        die "missing capture decision: $before" if $start < 0 || $at < 0;
        substr $changed, $at, length($before), $after;
        like ProofRules::capture_lean( $changed, $tree ), $model, 'a changed capture decision reaches the formal rule';
    }

    my $aliased_observer = $capture;
    my $snapshot_copy    = 'my ( $stdout, $stderr ) = @{$bytes}{qw(stdout stderr)};';
    $aliased_observer =~ s/\Q$snapshot_copy\E// or die 'missing observer snapshot copy';
    my $snapshot_call = '$observe->( $stdout, $stderr )';
    my $aliased_call  = '$observe->( @{$bytes}{qw(stdout stderr)} )';
    $aliased_observer =~ s/\Q$snapshot_call\E/$aliased_call/ or die 'missing observer snapshot call';
    like ProofRules::capture_lean( $aliased_observer, $tree ), qr/observerSnapshotDetached : Bool := false/,
      'passing captured output aliases to the observer reaches the formal rule';

    my $misplaced_rearm = $capture;
    my $rearm           = 'delete $state->{requested_signal};';
    my $request_start   = index( $misplaced_rearm, 'sub _signal_requested {' );
    my $rearm_at        = index $misplaced_rearm, $rearm, $request_start;
    die 'missing signal rearm' if $request_start < 0 || $rearm_at < 0;
    substr $misplaced_rearm, $rearm_at, length($rearm), q{};
    my $undefined_return = "        return 0;\n    }";
    my $return_at        = index $misplaced_rearm, $undefined_return, $request_start;
    die 'missing undefined signal return' if $return_at < 0;
    substr $misplaced_rearm, $return_at, length($undefined_return), "$undefined_return\n    $rearm";
    like ProofRules::capture_lean( $misplaced_rearm, $tree ), qr/signalRequestEdgeTriggered : Bool := false/,
      'a signal rearm outside the undefined-observation branch reaches the formal rule';

    my $late_registration = $capture;
    my $registration      = '$ACTIVE{$pid} = { owner => $$, capture => $capture };';
    $late_registration =~ s/\Q$registration\E// or die 'missing startup registration';
    my $registration_start = index( $late_registration, 'sub _start {' );
    my $registration_at    = index $late_registration, '_restore_start_signals($capture);', $registration_start;
    die 'missing startup signal restoration' if $registration_start < 0 || $registration_at < 0;
    substr $late_registration, $registration_at, length('_restore_start_signals($capture);'),
      "_restore_start_signals(\$capture); $registration";
    like ProofRules::capture_lean( $late_registration, $tree ), qr/startupRegisteredBeforeSignals : Bool := false/,
      'late startup registration reaches the formal rule';

    my $wall_clock = $capture;
    $wall_clock =~ s/Time::HiRes::clock_gettime\( Time::HiRes::CLOCK_MONOTONIC\(\) \)/Time::HiRes::time()/
      or die 'missing monotonic capture clock';
    like ProofRules::capture_lean( $wall_clock, $tree ), qr/monotonicDeadline : Bool := false/,
      'a wall-clock deadline reaches the formal rule';
    like ProofRules::capture_lean( $wall_clock, $tree ), qr/reapUsesMonotonicDeadline : Bool := false/,
      'a wall-clock reap deadline reaches the formal rule';

    my $unbounded_cleanup = $capture;
    $unbounded_cleanup =~
      s/\$control->\{cleanup_deadline\} = _now\(\) \+ \$CLEANUP_TIMEOUT if !defined \$control->\{cleanup_deadline\};/\$control->{cleanup_deadline} = undef if !defined \$control->{cleanup_deadline};/
      or die 'missing cleanup deadline';
    like ProofRules::capture_lean( $unbounded_cleanup, $tree ), qr/boundedCleanupDrain : Bool := false/,
      'removing one cleanup deadline reaches the formal rule';

    my $dropped_cleanup_report = $capture;
    $dropped_cleanup_report =~ s/descendant_cleanup_signals => \$capture->\{descendant_cleanup_signals\},//
      or die 'missing descendant cleanup report';
    like ProofRules::capture_lean( $dropped_cleanup_report, $tree ),
      qr/cleanupCountPreservedBeforeResult : Bool := false/,
      'dropping the observed cleanup count reaches the formal rule';

    my $early_status       = $capture;
    my $drain_call         = q!my ( $descendant_cleanup_signals, $cleanup_retry ) = _complete_descendant_cleanup(!;
    my $early_publication  = q!_write_record( $child->{status_writer}, "$status\tU\tX\n" );!;
    my $publication_offset = index $early_status, $drain_call;
    die 'missing descendant cleanup drain' if $publication_offset < 0;
    substr $early_status, $publication_offset, 0, "$early_publication\n    ";
    like ProofRules::capture_lean( $early_status, $tree ), qr/statusPublishedAfterDescendantDrain : Bool := false/,
      'an early status record reaches the publication-order rule';
    like ProofRules::capture_lean( $early_status, $tree ), qr/statusReleaseFollowsDescendantDrain : Bool := false/,
      'an early status record reaches the custody-release rule';

    my $pre_released_guardian = $capture;
    $pre_released_guardian =~ s/my \$stopping       = 0;/my \$stopping       = 1;/
      or die 'missing guardian release observation flag';
    like ProofRules::capture_lean( $pre_released_guardian, $tree ),
      qr/guardianWaitsForReleaseAfterStatus : Bool := false/,
      'a guardian cannot begin with release already observed';

    my $blocking_release_retry = $capture;
    $blocking_release_retry =~ s/Time::HiRes::sleep\(0\.005\) if !\$released;/POSIX::pause() while !\$released;/
      or die 'missing guardian release retry backoff';
    like ProofRules::capture_lean( $blocking_release_retry, $tree ),
      qr/guardianReleaseFailureRetriesAutonomously : Bool := false/,
      'a blocking release retry reaches the guardian liveness rule';

    my $preceding_blocking_release_retry = $capture;
    $preceding_blocking_release_retry =~
      s/Time::HiRes::sleep\(0\.005\) if !\$released;/POSIX::pause(); Time::HiRes::sleep(0.005) if !\$released;/
      or die 'missing guardian release retry backoff';
    like ProofRules::capture_lean( $preceding_blocking_release_retry, $tree ),
      qr/guardianReleaseFailureRetriesAutonomously : Bool := false/,
      'a blocking operation before the backoff reaches the guardian liveness rule';

    my $escaped_release_retry = $capture;
    $escaped_release_retry =~
      s/(\$released = eval \{ _await_supervisor_release\(\$stop\); 1 \};)/$1\n            last unless \$released;/
      or die 'missing guardian release attempt';
    like ProofRules::capture_lean( $escaped_release_retry, $tree ),
      qr/guardianReleaseFailureRetriesAutonomously : Bool := false/,
      'a failed release observation cannot leave its retry loop';

    my $unclosed_release_guardian = $capture;
    my $retain_start              = index $unclosed_release_guardian, 'sub _retain_descendant_custody {';
    my $status_close              = index $unclosed_release_guardian, 'close $status_writer;', $retain_start;
    die 'missing terminal guardian status close' if $retain_start < 0 || $status_close < 0;
    substr $unclosed_release_guardian, $status_close, length('close $status_writer;'), 'defined fileno $status_writer;';
    like ProofRules::capture_lean( $unclosed_release_guardian, $tree ),
      qr/guardianReleaseFailureRetriesAutonomously : Bool := false/,
      'an open terminal status channel reaches the guardian liveness rule';

    my $premature_terminal_exit = $capture;
    $premature_terminal_exit =~ s/POSIX::_exit\(0\);/POSIX::_exit(125) unless \$drained; POSIX::_exit(0);/
      or die 'missing terminal guardian exit';
    like ProofRules::capture_lean( $premature_terminal_exit, $tree ),
      qr/terminalCleanupExitRequiresDrain : Bool := false/,
      'an alternate undrained exit spelling reaches the terminal rule';
    like ProofRules::capture_lean( $premature_terminal_exit, $tree ),
      qr/terminalCleanupFailureRetainsCustody : Bool := false/,
      'an alternate undrained exit spelling cannot retain custody';

    my $escaped_terminal_retry = $capture;
    $escaped_terminal_retry =~ s/(last if \$drained;)/last unless \$drained;\n        $1/
      or die 'missing terminal drain success exit';
    like ProofRules::capture_lean( $escaped_terminal_retry, $tree ),
      qr/terminalCleanupExitRequiresDrain : Bool := false/,
      'a failed terminal drain cannot reach the final exit';
    like ProofRules::capture_lean( $escaped_terminal_retry, $tree ),
      qr/terminalCleanupFailureRetainsCustody : Bool := false/,
      'a failed terminal drain cannot leave guardian custody';

    my $blocking_terminal_retry = ProofRules::replace_in_perl_subroutine(
        $capture, '_retain_descendant_custody',
        "last if \$drained;\n        Time::HiRes::sleep(0.005);",
        "last if \$drained;\n        POSIX::pause();"
    );
    like ProofRules::capture_lean( $blocking_terminal_retry, $tree ),
      qr/terminalCleanupExitRequiresDrain : Bool := true/,
      'a blocking retry still reserves the final exit for a successful drain';
    like ProofRules::capture_lean( $blocking_terminal_retry, $tree ),
      qr/terminalCleanupFailureRetainsCustody : Bool := false/,
      'a blocking retry cannot continue terminal cleanup';

    for my $case (
        [
            'return ( $signals, $retry )',
            'return ( 0, $retry )',
            qr/cleanupCountPreservedAfterReap : Bool := false/,
            '_drain_descendants'
        ],
        [
            "return ( 0 + \$status, \$cleanup eq 'U' ? undef : 0 + \$cleanup, \$retry );",
            "return ( 0 + \$status, \$cleanup eq 'U' ? undef : 0, \$retry );",
            qr/cleanupCountPreservedAfterParse : Bool := false/,
            '_decode_status_record'
        ],
        [
            "return ( 0 + \$status, \$cleanup eq 'U' ? undef : 0 + \$cleanup, \$retry );",
            "return ( 0 + \$status, \$cleanup eq 'U' ? 0 : 0 + \$cleanup, \$retry );",
            qr/unknownCleanupParsedAsUndef : Bool := false/,
            '_decode_status_record'
        ],
        [
            "defined \$descendant_cleanup_signals ? \$descendant_cleanup_signals : 'U'",
            'defined $descendant_cleanup_signals ? $descendant_cleanup_signals : 0',
            qr/unverifiedCleanupEncodedUnknown : Bool := false/,
            '_become_supervisor'
        ],
        [
            q{$tree_owned  && ( $cleanup eq 'U' || $cleanup > POSIX::INT_MAX() )},
            q{$tree_owned && $cleanup > POSIX::INT_MAX()},
            qr/verifiedCustodyRejectsUnknown : Bool := false/,
            '_decode_status_record'
        ],
        [
            q{!$tree_owned && ( $cleanup ne 'U' || $retry ne 'N' )},
            q{!$tree_owned && $retry ne 'N'},
            qr/unverifiedCustodyRejectsNumeric : Bool := false/,
            '_decode_status_record'
        ],
        [
            q{$tree_owned  && ( $cleanup eq 'U' || $cleanup > POSIX::INT_MAX() )},
            q{$tree_owned && ( $cleanup eq 'U' || $cleanup <= POSIX::INT_MAX() )},
            qr/cleanupParserRejectsOversized : Bool := false/,
            '_decode_status_record'
        ],
        [
            'reap_descendants_until( $deadline, \$signals )',
            'reap_descendants_until( $deadline )',
            qr/cleanupCountPreservedAfterReap : Bool := false/,
            '_drain_descendants'
        ],
        [
            '$started->()                           if $started;',
            '$started->()                           if 0;',
            qr/statusReleaseFollowsDescendantDrain : Bool := false/,
            '_capture_status'
        ],
        [
            "my \$drained = eval { _drain_descendants( 1, 'X' ); 1 };",
            'my $drained = 1;',
            qr/terminalCleanupExitRequiresDrain : Bool := false/,
            '_retain_descendant_custody'
        ],
        [
            "last if \$drained;\n        Time::HiRes::sleep(0.005);",
            "last if \$drained;\n        POSIX::_exit(125);",
            qr/terminalCleanupFailureRetainsCustody : Bool := false/,
            '_retain_descendant_custody'
        ],
        [
            "last if \$drained;\n        Time::HiRes::sleep(0.005);",
            "last if \$drained;\n        POSIX::pause();",
            qr/guardianRetainsCustodyAcrossRetry : Bool := false/,
            '_retain_descendant_custody'
        ],
        [
            'while (1) {', 'if (1) {', qr/guardianRetainsCustodyAcrossRetry : Bool := false/,
            '_retain_descendant_custody'
        ],
        [
            'last if $drained;',
            'last if !$drained;',
            qr/terminalCleanupExitRequiresDrain : Bool := false/,
            '_retain_descendant_custody'
        ],
      )
    {
        my ( $before, $after, $model, $scope ) = @$case;
        my $changed = $capture;
        my $start   = index( $changed, "sub $scope {" );
        my $at      = index $changed, $before, $start;
        die "missing cleanup observation decision: $before" if $start < 0 || $at < 0;
        substr $changed, $at, length($before), $after;
        like ProofRules::capture_lean( $changed, $tree ), $model,
          'a changed cleanup observation decision reaches the formal rule';
    }

    my $alter_tree = sub ( $scope, $before, $after ) {
        my $changed = $tree;
        my $start   = defined $scope ? index( $changed, "sub $scope {" ) : 0;
        my $at      = index $changed, $before, $start;
        die "missing descendant decision: $before" if $start < 0 || $at < 0;
        substr $changed, $at, length($before), $after;
        return $changed;
    };
    for my $case (
        [
            "CORE::kill 'KILL', \$pid",
            "CORE::kill 'KILL', -\$pid",
            qr/descendantSignalsUseDirectChildren : Bool := false/,
            'reap_descendants_until'
        ],
        [
            '$! == Errno::ECHILD()',
            '$! == Errno::EINTR()',
            qr/descendantDrainWaitsForNoChildren : Bool := false/,
            '_reap_exited'
        ],
        [
            'waitpid -1, POSIX::WNOHANG()',
            'waitpid -1, 0',
            qr/descendantDrainUsesNonblockingWait : Bool := false/,
            '_reap_exited'
        ],
        [
            'Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() )', 'Time::HiRes::time()',
            qr/descendantDrainUsesMonotonicDeadline : Bool := false/,       '_remaining'
        ],
        [ '_remaining($deadline);', q{}, qr/descendantReapIterationChecksDeadline : Bool := false/, '_reap_exited' ],
        [ '_remaining($deadline);', q{}, qr/descendantProcReadIterationChecksDeadline : Bool := false/, '_read_proc' ],
        [ '_remaining($deadline);', q{}, qr/descendantPidValidationChecksDeadline : Bool := false/,     '_children' ],
        [
            '++$signals;',                                       '$signals += 0;',
            qr/descendantCleanupSignalsCounted : Bool := false/, 'reap_descendants_until'
        ],
        [
            '_remaining($deadline);',                                    q{},
            qr/descendantSignalIterationChecksDeadline : Bool := false/, 'reap_descendants_until'
        ],
      )
    {
        my ( $before, $after, $model, $scope ) = @$case;
        my $changed = $alter_tree->( $scope, $before, $after );
        like ProofRules::capture_lean( $capture, $changed ), $model,
          'a changed descendant decision reaches the formal rule';
    }

    my $blocking_descendant_wait = $alter_tree->( '_reap_exited', 'waitpid -1, POSIX::WNOHANG()', 'waitpid -1, 0' );
    like ProofRules::capture_lean( $capture, $blocking_descendant_wait ),
      qr/descendantDrainWaitsForNoChildren : Bool := true/,
      'a blocking wait retains the independent ECHILD observation rule';

    my $unbounded_eintr = $alter_tree->(
        '_reap_exited',
        'my $waited = waitpid -1, POSIX::WNOHANG();',
        'RETRY: my $waited = waitpid -1, POSIX::WNOHANG();'
    );
    my $eintr_retry = 'next                                 if $waited < 0 && $! == Errno::EINTR();';
    my $retry_at    = index $unbounded_eintr, $eintr_retry, index( $unbounded_eintr, 'sub _reap_exited {' );
    die 'missing descendant EINTR retry' if $retry_at < 0;
    substr $unbounded_eintr, $retry_at, length($eintr_retry),
      'goto RETRY                           if $waited < 0 && $! == Errno::EINTR();';
    like ProofRules::capture_lean( $capture, $unbounded_eintr ),
      qr/descendantEintrRetryChecksDeadline : Bool := false/,
      'an EINTR retry that jumps past the deadline check reaches the formal rule';

    for my $case (
        [ 'my $session = POSIX::setsid();', 'my $session = $$;', qr/dedicated capture session/ ],
        [
            'waitpid $capture->{pid}, POSIX::WNOHANG()',
            'waitpid $capture->{pid}, 0',
            qr/nonblocking capture observation/
        ],
        [
            'my $waited = eval {',
            '$capture->{reaped} = 1; my $waited = eval {',
            qr/confirmed supervisor reap/,
            '_finish'
        ],
      )
    {
        my ( $before, $after, $failure, $scope ) = @$case;
        my $changed = $capture;
        my $start   = defined $scope ? index( $changed, "sub $scope {" ) : 0;
        my $at      = index $changed, $before, $start;
        die "missing capture operation: $before" if $start < 0 || $at < 0;
        substr $changed, $at, length($before), $after;
        like dies { ProofRules::capture_lean( $changed, $tree ) }, $failure, 'an unbound process operation is rejected';
    }
};

subtest 'bounded Windows capture supplies Job source rules' => sub {
    my $capture            = Test::Mutation::Source::read_bytes('t/lib/BoundedWindowsProcessCapture.pm');
    my $native             = Test::Mutation::Source::read_bytes('native/job.h');
    my $xs                 = Test::Mutation::Source::read_bytes('native/Mutation.xs.MSWin32');
    my $report             = Test::Mutation::Source::read_bytes('native/report.xsi');
    my $test_directory     = File::Basename::dirname( Cwd::abs_path(__FILE__) );
    my $baseline_directory = File::Spec->catdir( $test_directory, 'proofs', 'baselines', 'native' );
    my $xs_baseline =
      Test::Mutation::Source::read_bytes( File::Spec->catfile( $baseline_directory, 'Mutation.xs.MSWin32' ) );
    my $report_baseline =
      Test::Mutation::Source::read_bytes( File::Spec->catfile( $baseline_directory, 'report.xsi' ) );
    my $windows_capture_lean = sub ( $capture_source, $job_source, $xs_source, $report_source ) {
        return ProofRules::windows_capture_lean( $capture_source, $job_source, $xs_source, $report_source,
            $xs_baseline, $report_baseline );
    };
    my $windows_rules = $windows_capture_lean->( $capture, $native, $xs, $report );

    like $windows_rules, qr/namespace BoundedWindowsProcessCapture/, 'the Windows boundary has a separate namespace';
    like $windows_rules,
      qr/def keepBytes \(count remaining : Nat\) : Nat := if count < remaining then count else remaining/,
      'both Windows streams share the smaller retained prefix';
    like $windows_rules, qr/def remainingBytes \(remaining kept : Nat\) : Nat := remaining - kept/,
      'each Windows stream spends one shared budget';
    like $windows_rules, qr/def overflowRequestsEnd : Bool := true/, 'overflow requests end_job';
    like $windows_rules, qr/def deadlineRequestsEnd : Bool := true/, 'the deadline requests end_job';
    like $windows_rules, qr/def monotonicDeadline : Bool := true/,   'the Windows deadline uses a monotonic clock';
    like $windows_rules, qr/def rootExitRequestsEnd : Bool := true/, 'root exit requests end_job';
    like $windows_rules, qr/def jobAssignedAtCreation : Bool := true/,
      'the root joins the non-breakaway Job at creation';
    like $windows_rules, qr/def extendedStartupInfoPresent : Bool := true/,
      'CreateProcess activates the Job attribute list';
    like $windows_rules, qr/def jobBreakawayDisabled : Bool := true/, 'the child cannot opt out of its Job';
    like $windows_rules, qr/def stopWaitsForNoActiveProcesses : Bool := true/,
      'native Job cleanup waits for every assigned process';
    like $windows_rules, qr/def activeProcessesRetry : Bool := true/,
      'positive active process counts retry the Job query';
    like $windows_rules, qr/def boundedStreamCleanup : Bool := true/,
      'stream draining after Job termination has a finite deadline';
    like $windows_rules, qr/def releaseUnregisterUsesCompletionEvent : Bool := true/,
      'native release unregisters through a completion event';
    like $windows_rules, qr/def releaseCallbackWaitIsBounded : Bool := true/,
      'native release bounds callback completion waits';
    like $windows_rules, qr/def releaseObservationIsNonblocking : Bool := true/,
      'native release observes overlapped completion without blocking';
    like $windows_rules, qr/def releaseStreamsWaitIsBounded : Bool := true/, 'native release bounds stream event waits';
    like $windows_rules, qr/def releaseSharesDeadline : Bool := true/,
      'native release shares one deadline across callback and streams';
    like $windows_rules, qr/def quiesceFailureRetainsStorage : Bool := true/,
      'failed quiescence closes the Job and retains callback storage';
    like $windows_rules, qr/def captureSuccessReleasesOwner : Bool := true/,
      'successful capture releases native ownership explicitly';
    like $windows_rules, qr/def captureFailureReleasesOwner : Bool := true/,
      'failed capture still attempts native ownership release';
    like $windows_rules, qr/def captureFailurePreservesPrimary : Bool := true/,
      'cleanup diagnostics do not replace the capture failure';
    like $windows_rules, qr/def unregisterEventSurvivesIncompleteWait : Bool := true/,
      'an incomplete callback wait keeps its completion event';
    like $windows_rules, qr/def nativeReleaseReportsOwnership : Bool := true/,
      'native release reports whether storage was freed';
    like $windows_rules, qr/def explicitReleaseKeepsPointerUntilReleased : Bool := true/,
      'explicit release keeps the Perl pointer while native ownership remains';
    like $windows_rules, qr/def destructorDefersIncompleteRelease : Bool := true/,
      'destruction moves incomplete cleanup to a native owner';
    like $windows_rules, qr/def deferredRetryKeepsIncompleteOwner : Bool := true/,
      'a failed deferred retry remains owned';
    like $windows_rules, qr/def deferredRetryBatchIsBounded : Bool := true/,
      'deferred cleanup retries one counted bounded batch';
    like $windows_rules, qr/def deferredRetryBatchLimitPositive : Bool := true/,
      'the native deferred retry batch accepts at least one entry';
    like $windows_rules, qr/def deferredRetryRunsAtLifecycleBoundaries : Bool := true/,
      'later native lifecycle boundaries retry deferred cleanup';
    like $windows_rules, qr/def deferredOwnerIsUnique : Bool := true/,
      'one incomplete process enters the deferred owner once';
    like $windows_rules, qr/def cleanupWarningPreservesException : Bool := true/,
      'native cleanup warnings preserve the active exception';
    like $windows_rules, qr/def newPortRetriesDeferredCleanup : Bool := true/, 'port creation retries deferred cleanup';
    like $windows_rules, qr/def launchRetriesDeferredCleanup : Bool := true/, 'process launch retries deferred cleanup';
    like $windows_rules, qr/def portDestroyRetriesDeferredCleanup : Bool := true/,
      'port destruction retries deferred cleanup';
    like $windows_rules, qr/def processRetainsPortCleanupBoundary : Bool := true/,
      'a live process keeps the port destruction retry boundary';

    for my $case (
        [
            'perl',
            'length($chunk) < $state->{remaining}',
            'length($chunk) > $state->{remaining}',
            qr/count > remaining/
        ],
        [ 'perl', '$state->{remaining} -= $kept', '$state->{remaining} += $kept', qr/remaining \+ kept/ ],
        [
            'perl',                'Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() )',
            'Time::HiRes::time()', qr/monotonicDeadline : Bool := false/
        ],
        [ 'perl', '$state->{overflowed} ||', '!$state->{overflowed} ||', qr/overflowRequestsEnd : Bool := false/ ],
        [
            'perl',
            '$state->{overflowed} || $remaining <= 0',
            '$state->{overflowed} || $remaining > 0',
            qr/deadlineRequestsEnd : Bool := false/
        ],
        [
            'perl',       '_cleanup_wait( $remaining, $cleanup_deadline )',
            '$remaining', qr/boundedStreamCleanup : Bool := false/
        ],
        [ 'perl', "\$process->release;\n    return {", 'return {', qr/captureSuccessReleasesOwner : Bool := false/ ],
        [
            'perl',
            'my $released = eval { $process->release; 1 };',
            'my $released = 1;',
            qr/captureFailureReleasesOwner : Bool := false/
        ],
        [
            'perl',                                    'Carp::croak($primary);',
            'Carp::croak(join q{}, @cleanup_errors);', qr/captureFailurePreservesPrimary : Bool := false/
        ],
        [
            'perl',
            'defined $exit && !$ended_job',
            '!defined $exit && !$ended_job',
            qr/rootExitRequestsEnd : Bool := false/
        ],
        [
            'native',
            'if (!accounting.ActiveProcesses)',
            'if (accounting.ActiveProcesses)',
            qr/stopWaitsForNoActiveProcesses : Bool := false/
        ],
        [
            'native',
            'EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT',
            '0 | CREATE_UNICODE_ENVIRONMENT',
            qr/extendedStartupInfoPresent : Bool := false/
        ],
        [ 'native', 'Sleep(1);', 'return ERROR_BUSY;', qr/activeProcessesRetry : Bool := false/ ],
        [
            'native',
            'UnregisterWaitEx(process->root_wait, process->unregister_event)',
            'UnregisterWaitEx(process->root_wait, INVALID_HANDLE_VALUE)',
            qr/releaseUnregisterUsesCompletionEvent : Bool := false/
        ],
        [
            'native',
            'WaitForSingleObject(process->unregister_event, tm_remaining(started))',
            'WaitForSingleObject(process->unregister_event, INFINITE)',
            qr/releaseCallbackWaitIsBounded : Bool := false/
        ],
        [
            'native',
            'GetOverlappedResult(stream->pipe, &stream->read, &size, FALSE)',
            'GetOverlappedResult(stream->pipe, &stream->read, &size, TRUE)',
            qr/releaseObservationIsNonblocking : Bool := false/
        ],
        [
            'native',
            'WaitForSingleObject(stream->read.hEvent, tm_remaining(started))',
            'WaitForSingleObject(stream->read.hEvent, INFINITE)',
            qr/releaseStreamsWaitIsBounded : Bool := false/
        ],
        [
            'native',
            'tm_quiesce(&process->streams[i], started)',
            'tm_quiesce(&process->streams[i], GetTickCount64())',
            qr/releaseSharesDeadline : Bool := false/
        ],
        [
            'native',
            "current = tm_unregister(process, started);\n    if (current) {\n        if (!error)\n            error = current;",
            "current = tm_unregister(process, started);\n    if (current) {\n        HeapFree(GetProcessHeap(), 0, process);\n        if (!error)\n            error = current;",
            qr/quiesceFailureRetainsStorage : Bool := false/
        ],
        [
            'native',
            "current = tm_quiesce(&process->streams[i], started);\n        if (current) {\n            if (!error)\n                error = current;",
            "current = tm_quiesce(&process->streams[i], started);\n        if (current) {\n            HeapFree(GetProcessHeap(), 0, process);\n            if (!error)\n                error = current;",
            qr/quiesceFailureRetainsStorage : Bool := false/
        ],
        [
            'native',
            'EXTENDED_STARTUPINFO_PRESENT |',
            'EXTENDED_STARTUPINFO_PRESENT | CREATE_BREAKAWAY_FROM_JOB |',
            qr/jobBreakawayDisabled : Bool := false/
        ],
      )
    {
        my ( $source, $before, $after, $model ) = @$case;
        my ( $changed_capture, $changed_native ) = ( $capture, $native );
        my $changed = $source eq 'perl' ? \$changed_capture : \$changed_native;
        $$changed =~ s/\Q$before\E/$after/ or die "missing Windows capture decision: $before";
        like $windows_capture_lean->( $changed_capture, $changed_native, $xs, $report ), $model,
          'a changed Windows decision reaches the formal rule';
    }

    my $unassigned = $native;
    $unassigned =~ s/PROC_THREAD_ATTRIBUTE_JOB_LIST/PROC_THREAD_ATTRIBUTE_HANDLE_LIST/
      or die 'missing Windows Job assignment';
    like dies { $windows_capture_lean->( $capture, $unassigned, $xs, $report ) },
      qr/Job assignment at creation/,
      'creation without the Job attribute is rejected';

    for my $case (
        [
            EarlyReturnBeforeWindowsRemainingDeadline => 'tm_remaining(ULONGLONG started)',
            '    ULONGLONG elapsed = GetTickCount64() - started;',
            "    if (started == 0)\n        return ERROR_TIMEOUT;\n    ULONGLONG elapsed = GetTickCount64() - started;"
        ],
        [
            EarlyReturnBeforeWindowsJobStop => 'tm_stop_started(tm_process *process, ULONGLONG started)',
            '    JOBOBJECT_BASIC_ACCOUNTING_INFORMATION accounting;',
            "    if (started == 0)\n        return ERROR_TIMEOUT;\n    JOBOBJECT_BASIC_ACCOUNTING_INFORMATION accounting;"
        ],
        [
            EarlyReturnBeforeWindowsCallbackUnregister => 'tm_unregister(tm_process *process, ULONGLONG started)',
            '    DWORD error, waited;',
            "    if (started == 0)\n        return ERROR_TIMEOUT;\n    DWORD error, waited;"
        ],
        [
            EarlyReturnBeforeWindowsStreamQuiesce => 'tm_quiesce(tm_stream *stream, ULONGLONG started)',
            '    DWORD size, error, waited;',
            "    if (started == 0)\n        return ERROR_TIMEOUT;\n    DWORD size, error, waited;"
        ],
        [
            EarlyReturnBeforeWindowsNativeRelease =>
              'tm_release_started(tm_process *process, BOOL *released, ULONGLONG started)',
            '    DWORD error = ERROR_SUCCESS;',
            "    if (started == 0)\n        return ERROR_TIMEOUT;\n    DWORD error = ERROR_SUCCESS;"
        ],
        [
            EarlyReturnBeforeWindowsProcessSpawn =>
              'tm_spawn(tm_process *process, HANDLE port, WCHAR *program, WCHAR *search, WCHAR *command, WCHAR *environment, WCHAR *cwd, HANDLE witness, BOOL relay, const char *input, size_t input_length, BOOL *command_failed)',
            '    STARTUPINFOEXW startup = {0};',
            "    if (relay)\n        return ERROR_ACCESS_DENIED;\n    STARTUPINFOEXW startup = {0};"
        ],
      )
    {
        my ( $name, $signature, $before, $after ) = @$case;
        my $changed = ProofRules::replace_in_native_function( $native, $signature, $before, $after );
        like $windows_capture_lean->( $capture, $changed, $xs, $report ),
          qr/criticalNativeSourceBound : Bool := false/,
          "$name reaches the critical native source rule";
    }

    for my $case (
        [ ChangedWindowsNativeReturnType   => "static DWORD\ntm_remaining", "static BOOL\ntm_remaining" ],
        [ ChangedWindowsNativeStorageClass => "static DWORD\ntm_remaining", "extern DWORD\ntm_remaining" ],
        [
            PrefixedWindowsNativeDeclaration => "static DWORD\ntm_remaining",
            "__declspec(noinline) static DWORD\ntm_remaining"
        ],
      )
    {
        my ( $name, $before, $after ) = @$case;
        my $changed = $native;
        $changed =~ s/\Q$before\E/$after/ or die "missing native function declaration for $name";
        like $windows_capture_lean->( $capture, $changed, $xs, $report ),
          qr/criticalNativeSourceBound : Bool := false/,
          "$name reaches the complete native source rule";
    }

    my $short_circuited_job_attribute = ProofRules::replace_in_native_function(
        $native,
        'tm_spawn(tm_process *process, HANDLE port, WCHAR *program, WCHAR *search, WCHAR *command, WCHAR *environment, WCHAR *cwd, HANDLE witness, BOOL relay, const char *input, size_t input_length, BOOL *command_failed)',
        '        || !UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST,',
        "        || TRUE\n        || !UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST,"
    );
    my $short_circuited_rules = $windows_capture_lean->( $capture, $short_circuited_job_attribute, $xs, $report );
    like $short_circuited_rules, qr/jobAssignedAtCreation : Bool := false/,
      'a short-circuited Job attribute reaches the creation rule';
    like $short_circuited_rules, qr/criticalNativeSourceBound : Bool := false/,
      'a short-circuited Job attribute reaches the critical native source rule';

    my $decoy_extended_startup = ProofRules::replace_in_native_function(
        $native,
        'tm_spawn(tm_process *process, HANDLE port, WCHAR *program, WCHAR *search, WCHAR *command, WCHAR *environment, WCHAR *cwd, HANDLE witness, BOOL relay, const char *input, size_t input_length, BOOL *command_failed)',
        "    if (!CreateProcessW(application, command, NULL, NULL, TRUE,\n"
          . '                        EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT',
        "    (void)EXTENDED_STARTUPINFO_PRESENT;\n"
          . "    if (!CreateProcessW(application, command, NULL, NULL, TRUE,\n"
          . '                        0 | CREATE_UNICODE_ENVIRONMENT'
    );
    my $decoy_extended_rules = $windows_capture_lean->( $capture, $decoy_extended_startup, $xs, $report );
    like $decoy_extended_rules, qr/extendedStartupInfoPresent : Bool := false/,
      'a decoy extended-startup flag cannot satisfy the creation rule';
    like $decoy_extended_rules, qr/criticalNativeSourceBound : Bool := false/,
      'a decoy extended-startup flag reaches the critical native source rule';

    my $unlinked = $xs;
    $unlinked =~ s/error = tm_stop\(tm_pointer\(object, TM_PROCESS\)\);/error = ERROR_SUCCESS;/
      or die 'missing end_job native boundary';
    like dies { $windows_capture_lean->( $capture, $native, $unlinked, $report ) },
      qr/end_job native boundary/,
      'the Perl end_job method remains linked to whole-Job cleanup';

    my $unreported_release = $native;
    my $release_start      = index( $unreported_release, "static DWORD\ntm_release_started" );
    my $free_at            = index $unreported_release, 'HeapFree(GetProcessHeap(), 0, process)', $release_start;
    my $released_at        = index $unreported_release, '*released = TRUE;',                      $free_at;
    die 'missing native release ownership result' if $release_start < 0 || $free_at < 0 || $released_at < 0;
    substr $unreported_release, $released_at, length('*released = TRUE;'), '*released = FALSE;';
    like $windows_capture_lean->( $capture, $unreported_release, $xs, $report ),
      qr/nativeReleaseReportsOwnership : Bool := false/,
      'release that frees storage without reporting completion reaches the formal rule';

    my $closed_event = $native;
    my $unregister   = index( $closed_event, "static DWORD\ntm_unregister" );
    my $timeout      = "if (waited == WAIT_TIMEOUT)\n        return ERROR_TIMEOUT;";
    my $timeout_at   = index $closed_event, $timeout, $unregister;
    die 'missing callback timeout' if $unregister < 0 || $timeout_at < 0;
    substr $closed_event, $timeout_at, length($timeout),
      "if (waited == WAIT_TIMEOUT) {\n        tm_close(process->unregister_event);\n        return ERROR_TIMEOUT;\n    }";
    like $windows_capture_lean->( $capture, $closed_event, $xs, $report ),
      qr/unregisterEventSurvivesIncompleteWait : Bool := false/,
      'closing an unsignaled unregister event reaches the formal rule';

    my $early_closed_event = $native;
    $early_closed_event =~ s/waited = WaitForSingleObject\(process->unregister_event, tm_remaining\(started\)\);/
      tm_close(process->unregister_event);\n    waited = WaitForSingleObject(process->unregister_event, tm_remaining(started));/
      or die 'missing callback completion wait';
    like $windows_capture_lean->( $capture, $early_closed_event, $xs, $report ),
      qr/unregisterEventSurvivesIncompleteWait : Bool := false/,
      'closing the unregister event before its wait reaches the formal rule';

    for my $case (
        [ 'tm_stop_started(process, started)',         'IgnoredWindowsStopReleaseFailure' ],
        [ 'tm_unregister(process, started)',           'IgnoredWindowsUnregisterReleaseFailure' ],
        [ 'tm_quiesce(&process->streams[i], started)', 'IgnoredWindowsStreamReleaseFailure' ],
      )
    {
        my ( $call, $name ) = @$case;
        my $ignored = $native;
        my $start   = index $ignored, "current = $call;";
        my $guard   = index $ignored, 'if (current) {', $start;
        die "missing release failure guard for $name" if $start < 0 || $guard < 0;
        substr $ignored, $guard, length('if (current) {'), 'if (FALSE) {';
        like $windows_capture_lean->( $capture, $ignored, $xs, $report ),
          qr/quiesceFailureRetainsStorage : Bool := false/,
          "$name reaches the formal rule";
    }

    my $dropped_retry = $native;
    $dropped_retry =~ s/retry_tail = process;/retry_tail = NULL;/
      or die 'missing deferred cleanup retention';
    like $windows_capture_lean->( $capture, $dropped_retry, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'dropping an incomplete deferred owner reaches the formal rule';

    my $dropped_retry_head = $native;
    $dropped_retry_head =~ s/retry = process;/retry = NULL;/
      or die 'missing deferred retry head assignment';
    like $windows_capture_lean->( $capture, $dropped_retry_head, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'dropping the first incomplete deferred owner reaches the formal rule';

    my $merged_retry_else = ProofRules::build_merged_windows_retry_else($native);
    like $windows_capture_lean->( $capture, $merged_retry_else, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'an independent elseretry assignment cannot satisfy the retry else branch';

    my $uncounted_retry = $native;
    $uncounted_retry =~ s/\+\+count;/count += 0;/
      or die 'missing deferred retry batch increment';
    like $windows_capture_lean->( $capture, $uncounted_retry, $xs, $report ),
      qr/deferredRetryBatchIsBounded : Bool := false/,
      'an uncounted deferred retry reaches the formal rule';

    my $split_retry_increment = $native;
    $split_retry_increment =~ s/\+\+count;/+ +count;/
      or die 'missing deferred retry batch increment';
    like $windows_capture_lean->( $capture, $split_retry_increment, $xs, $report ),
      qr/deferredRetryBatchIsBounded : Bool := false/,
      'two addition tokens cannot satisfy the deferred retry increment';

    my $unreachable_retry_count = $native;
    $unreachable_retry_count =~ s/\+\+count;/if (FALSE) ++count;/
      or die 'missing deferred retry batch increment';
    like $windows_capture_lean->( $capture, $unreachable_retry_count, $xs, $report ),
      qr/deferredRetryBatchIsBounded : Bool := false/,
      'an unreachable deferred retry count reaches the formal rule';

    my $unreachable_detach_loop = $native;
    $unreachable_detach_loop =~
      s/(while \(tm_cleanup_pending && count < TM_DEFERRED_RETRY_LIMIT\) \{)/if (FALSE)\n        $1/
      or die 'missing deferred retry detach loop';
    like $windows_capture_lean->( $capture, $unreachable_detach_loop, $xs, $report ),
      qr/deferredRetryBatchIsBounded : Bool := false/,
      'an unreachable deferred detach loop reaches the formal rule';

    my $unreachable_detach_lock = $native;
    $unreachable_detach_lock =~
      s/(size_t count = 0;\n\n    )(AcquireSRWLockExclusive\(&tm_cleanup_lock\);)/$1if (FALSE)\n        $2/
      or die 'missing deferred retry detach lock';
    like $windows_capture_lean->( $capture, $unreachable_detach_lock, $xs, $report ),
      qr/deferredRetryBatchIsBounded : Bool := false/,
      'an unreachable deferred detach lock reaches the formal rule';

    my $early_released_detach_lock = $native;
    $early_released_detach_lock =~
      s/(size_t count = 0;\n\n    AcquireSRWLockExclusive\(&tm_cleanup_lock\);)/$1\n    ReleaseSRWLockExclusive(&tm_cleanup_lock);/
      or die 'missing deferred retry detach lock';
    like $windows_capture_lean->( $capture, $early_released_detach_lock, $xs, $report ),
      qr/deferredRetryBatchIsBounded : Bool := false/,
      'an early deferred detach unlock reaches the formal rule';

    my $early_return_before_detach = $native;
    $early_return_before_detach =~ s/(size_t count = 0;)/$1\n    return error;/
      or die 'missing deferred retry counter';
    like $windows_capture_lean->( $capture, $early_return_before_detach, $xs, $report ),
      qr/deferredRetryBatchIsBounded : Bool := false/,
      'an early return before the deferred detach lock reaches the formal rule';

    my $nested_return_before_detach = $native;
    $nested_return_before_detach =~ s/(size_t count = 0;)/$1\n    if (count == 0) { return error; }/
      or die 'missing deferred retry counter';
    like $windows_capture_lean->( $capture, $nested_return_before_detach, $xs, $report ),
      qr/deferredRetryBatchIsBounded : Bool := false/,
      'a nested return before the deferred detach lock reaches the formal rule';

    my $goto_before_detach = ProofRules::replace_in_native_function(
        $native, 'tm_retry_releases(void)',
        '    size_t count = 0;',
        "    size_t count = 0;\n    if (count == 0) goto retry_done;"
    );
    $goto_before_detach = ProofRules::replace_in_native_function(
        $goto_before_detach, 'tm_retry_releases(void)',
        '    return error;',
        "retry_done:\n    return error;"
    );
    like $windows_capture_lean->( $capture, $goto_before_detach, $xs, $report ),
      qr/deferredRetryBatchIsBounded : Bool := false/,
      'a goto before the deferred detach lock reaches the formal rule';
    like $windows_capture_lean->( $capture, $goto_before_detach, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'a goto around deferred retry processing reaches the formal rule';

    my $infinite_loop_before_detach = $native;
    $infinite_loop_before_detach =~ s/(size_t count = 0;)/$1\n    for (;;) { }/
      or die 'missing deferred retry counter';
    like $windows_capture_lean->( $capture, $infinite_loop_before_detach, $xs, $report ),
      qr/deferredRetryBatchIsBounded : Bool := false/,
      'an infinite loop before the deferred detach lock reaches the formal rule';

    my $early_return_after_detach = $native;
    $early_return_after_detach =~
      s/(    ReleaseSRWLockExclusive\(&tm_cleanup_lock\);\n\n)(    process = batch;)/$1    return error;\n\n$2/
      or die 'missing deferred retry detach boundary';
    like $windows_capture_lean->( $capture, $early_return_after_detach, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'an early return after the deferred detach lock reaches the formal rule';

    my $decoy_detach_unlock = $native;
    $decoy_detach_unlock =~
      s/(    ReleaseSRWLockExclusive\(&tm_cleanup_lock\);\n\n)(    process = batch;)/$1    return error;\n    ReleaseSRWLockExclusive(&tm_cleanup_lock);\n\n$2/
      or die 'missing deferred retry detach boundary';
    like $windows_capture_lean->( $capture, $decoy_detach_unlock, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'an unreachable decoy detach unlock reaches the formal rule';

    my $build_forged_owner = ProofRules->can('build_forged_windows_owner_skeleton');
    ok $build_forged_owner, 'the proof rules expose the valid forged skeleton builder';
    my $forged_owner_skeleton = $build_forged_owner ? $build_forged_owner->($native) : $native;
    like $forged_owner_skeleton,
      qr/static VOID\n__TM_OWNER_DETACH__ReleaseSRWLockExclusive\(PSRWLOCK lock\)\n\{\n    ReleaseSRWLockExclusive\(lock\);\n\}/,
      'the forged skeleton source declares a linked release wrapper';
    like $forged_owner_skeleton, qr/static DWORD __TM_PROCESS_RETRY____TM_RETRY_SPLICE__returnerror;/,
      'the forged skeleton source declares its combined scalar';
    like $forged_owner_skeleton,
      qr/    return error;\n    __TM_OWNER_DETACH__ReleaseSRWLockExclusive\(&tm_cleanup_lock\);\n    process = batch;\n    __TM_PROCESS_RETRY____TM_RETRY_SPLICE__returnerror;/,
      'the forged tail ends with one combined identifier expression';
    like $windows_capture_lean->( $capture, $forged_owner_skeleton, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'source-authored skeleton markers cannot hide an early return';

    my $dropped_detached_batch = $native;
    $dropped_detached_batch =~ s/process = batch;/process = NULL;/
      or die 'missing detached deferred retry batch';
    like $windows_capture_lean->( $capture, $dropped_detached_batch, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'a dropped detached retry batch reaches the formal rule';

    my $preprocessor_guarded_detach = $native;
    $preprocessor_guarded_detach =~
      s/(    while \(tm_cleanup_pending && count < TM_DEFERRED_RETRY_LIMIT\) \{)/#if 0\n$1/
      or die 'missing deferred retry detach loop';
    $preprocessor_guarded_detach =~ s/(    \}\n    ReleaseSRWLockExclusive\(&tm_cleanup_lock\);)/$1\n#endif/
      or die 'missing deferred retry detach boundary';
    like $windows_capture_lean->( $capture, $preprocessor_guarded_detach, $xs, $report ),
      qr/deferredRetryBatchIsBounded : Bool := false/,
      'a preprocessor-guarded deferred detach loop reaches the formal rule';

    my $macro_redefined_lock = $native;
    $macro_redefined_lock =~ s/(    size_t count = 0;)/$1\n#define AcquireSRWLockExclusive(lock) ((void)0)\n    ;/
      or die 'missing deferred retry counter';
    like $windows_capture_lean->( $capture, $macro_redefined_lock, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'a redefined deferred retry lock reaches the formal rule';

    my $globally_redefined_lock = $native;
    $globally_redefined_lock =~
      s/(static DWORD\ntm_retry_releases\(void\))/#define AcquireSRWLockExclusive(lock) ((void)0)\n$1/
      or die 'missing deferred retry function';
    like $windows_capture_lean->( $capture, $globally_redefined_lock, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'a globally redefined deferred retry lock reaches the formal rule';

    my $unexpected_macro = $native;
    $unexpected_macro =~ s/(static DWORD\ntm_retry_releases\(void\))/#define retry NULL\n$1/
      or die 'missing deferred retry function';
    like $windows_capture_lean->( $capture, $unexpected_macro, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'an unexpected source macro reaches the formal rule';

    my $duplicate_macro = $native;
    $duplicate_macro =~ s/(static DWORD\ntm_retry_releases\(void\))/#define TM_DEFERRED_RETRY_LIMIT 0\n$1/
      or die 'missing deferred retry function';
    like $windows_capture_lean->( $capture, $duplicate_macro, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'a duplicate source macro reaches the formal rule';

    my $zero_retry_limit = $native;
    $zero_retry_limit =~ s/#define TM_DEFERRED_RETRY_LIMIT 32/#define TM_DEFERRED_RETRY_LIMIT 0/
      or die 'missing deferred retry batch limit';
    like $windows_capture_lean->( $capture, $zero_retry_limit, $xs, $report ),
      qr/deferredRetryBatchLimitPositive : Bool := false/,
      'a zero deferred retry batch limit reaches the formal rule';

    my $digraph_retry_limit = $native;
    $digraph_retry_limit =~
      s/#ifndef TM_DEFERRED_RETRY_LIMIT/%:define TM_DEFERRED_RETRY_LIMIT 0\n#ifndef TM_DEFERRED_RETRY_LIMIT/
      or die 'missing deferred retry batch guard';
    like $windows_capture_lean->( $capture, $digraph_retry_limit, $xs, $report ),
      qr/deferredRetryBatchLimitPositive : Bool := false/,
      'a digraph zero deferred retry batch limit reaches the formal rule';

    my $c_whitespace_retry_limit = $native;
    $c_whitespace_retry_limit =~
      s/#ifndef TM_DEFERRED_RETRY_LIMIT/\f#define TM_DEFERRED_RETRY_LIMIT 0\n#ifndef TM_DEFERRED_RETRY_LIMIT/
      or die 'missing deferred retry batch guard';
    like $windows_capture_lean->( $capture, $c_whitespace_retry_limit, $xs, $report ),
      qr/deferredRetryBatchLimitPositive : Bool := false/,
      'a form-feed-prefixed zero retry limit reaches the formal rule';

    my $parenthesized_retry_limit = $native;
    $parenthesized_retry_limit =~ s/#define TM_DEFERRED_RETRY_LIMIT 32/#define TM_DEFERRED_RETRY_LIMIT (0)/
      or die 'missing deferred retry batch limit';
    like $windows_capture_lean->( $capture, $parenthesized_retry_limit, $xs, $report ),
      qr/deferredRetryBatchLimitPositive : Bool := false/,
      'a parenthesized zero deferred retry batch limit reaches the formal rule';

    my $suffixed_retry_limit = $native;
    $suffixed_retry_limit =~ s/#define TM_DEFERRED_RETRY_LIMIT 32/#define TM_DEFERRED_RETRY_LIMIT 0U/
      or die 'missing deferred retry batch limit';
    like $windows_capture_lean->( $capture, $suffixed_retry_limit, $xs, $report ),
      qr/deferredRetryBatchLimitPositive : Bool := false/,
      'a suffixed zero deferred retry batch limit reaches the formal rule';

    my $comment_prefixed_owner_guard = ProofRules::replace_in_native_function(
        $native,
        'tm_defer_release(tm_process *process)',
        '    AcquireSRWLockExclusive(&tm_cleanup_lock);',
        "    /* disabled owner path */ #if 0\n    AcquireSRWLockExclusive(&tm_cleanup_lock);"
    );
    $comment_prefixed_owner_guard = ProofRules::replace_in_native_function(
        $comment_prefixed_owner_guard,
        'tm_defer_release(tm_process *process)',
        "    tm_cleanup_pending_tail = process;\n    ReleaseSRWLockExclusive(&tm_cleanup_lock);",
        "    tm_cleanup_pending_tail = process;\n    ReleaseSRWLockExclusive(&tm_cleanup_lock);\n"
          . '    /* disabled owner path */ #endif'
    );
    like $windows_capture_lean->( $capture, $comment_prefixed_owner_guard, $xs, $report ),
      qr/deferredOwnerIsUnique : Bool := false/,
      'a comment-prefixed preprocessing guard reaches the formal rule';

    my $digraph_owner_scope = $native;
    $digraph_owner_scope =~
      s/    if \(!process\)\n        return;/    if (!process)\n        return;\n    if (FALSE) <%/
      or die 'missing deferred owner entry';
    $digraph_owner_scope =~
      s/    tm_cleanup_pending_tail = process;\n    ReleaseSRWLockExclusive\(&tm_cleanup_lock\);/    tm_cleanup_pending_tail = process;\n    ReleaseSRWLockExclusive(&tm_cleanup_lock);\n    %>/
      or die 'missing deferred owner exit';
    like $windows_capture_lean->( $capture, $digraph_owner_scope, $xs, $report ),
      qr/deferredOwnerIsUnique : Bool := false/,
      'a digraph-enclosed deferred owner path reaches the formal rule';

    for my $case (
        [
            XsOverridesDeferredWindowsBatchLimit => '#include "native/job.h"',
            "#define TM_DEFERRED_RETRY_LIMIT 0\n#include \"native/job.h\""
        ],
        [
            XsRedefinesDeferredWindowsLock => '#include "native/job.h"',
            "#define AcquireSRWLockExclusive(lock) ((void)0)\n#include \"native/job.h\""
        ],
        [
            XsRedefinesDeferredWindowsRetry => '#include "native/job.h"',
            "#include \"native/job.h\"\n#define tm_retry_releases() ERROR_SUCCESS"
        ],
      )
    {
        my ( $name, $before, $after ) = @$case;
        my $changed = $xs;
        $changed =~ s/\Q$before\E/$after/ or die "missing native Job include for $name";
        like $windows_capture_lean->( $capture, $native, $changed, $report ),
          qr/sourceOwnedTranslationUnitBound : Bool := false/,
          "$name reaches the source-owned translation-unit rule";
    }

    for my $case (
        [ MissingWindowsReportInclude    => "INCLUDE: report.xsi\n", q{} ],
        [ MismatchedWindowsReportInclude => 'INCLUDE: report.xsi',   'INCLUDE: other.xsi' ],
        [
            DuplicateWindowsReportInclude => 'INCLUDE: report.xsi',
            "INCLUDE: report.xsi\nINCLUDE: report.xsi"
        ],
      )
    {
        my ( $name, $before, $after ) = @$case;
        my $changed = $xs;
        $changed =~ s/\Q$before\E/$after/ or die "missing report include for $name";
        my $changed_rules;
        ok lives {
            $changed_rules = $windows_capture_lean->( $capture, $native, $changed, $report );
        }, "$name produces fail-closed proof input";
        like $changed_rules // q{}, qr/sourceOwnedTranslationUnitBound : Bool := false/,
          "$name reaches the source-owned translation-unit rule";
        like $changed_rules // q{}, qr/criticalXsSourceBound : Bool := false/,
          "$name reaches the critical XS source rule";
    }

    my $unexpected_report = "#define TM_UNEXPECTED_REPORT_DIRECTIVE 1\n$report";
    like $windows_capture_lean->( $capture, $native, $xs, $unexpected_report ),
      qr/sourceOwnedTranslationUnitBound : Bool := false/,
      'an included XS directive reaches the source-owned translation-unit rule';

    my $alias_hijack = $xs;
    $alias_hijack =~
      s/(    ALIAS:\n        Test::Mutation::Pool::Windows::Port::CLONE_SKIP = 1)/$1\n        Test::Mutation::Pool::Windows::_new_port = 2/
      or die 'missing Windows CLONE_SKIP alias';
    my $alias_output;
    ok lives {
        $alias_output = windows_xsubpp_output( $alias_hijack, $report );
    }, 'a fully qualified XS alias hijack is valid xsubpp input';
    like $alias_output // q{},
      qr/newXS_deffile\("Test::Mutation::Pool::Windows::_new_port",\s*XS_Test__Mutation__Pool__Windows__Process_CLONE_SKIP\)/s,
      'the alias hijack changes the generated boot registration';
    like $windows_capture_lean->( $capture, $native, $alias_hijack, $report ),
      qr/sourceOwnedTranslationUnitBound : Bool := false/,
      'an XS alias hijack reaches the source-owned translation-unit rule';

    my $pod_hidden_module = $xs;
    $pod_hidden_module =~ s/(MODULE = Test::Mutation  PACKAGE = Test::Mutation::Pool::Windows::Process)/=pod\n$1\n=cut/
      or die 'missing Windows Process module';
    my $pod_output;
    ok lives {
        $pod_output = windows_xsubpp_output( $pod_hidden_module, $report );
    }, 'a POD-hidden XS module is valid xsubpp input';
    like $pod_output // q{}, qr/XS_Test__Mutation__Pool__Windows_CLONE_SKIP/,
      'POD changes the generated module context';
    like $windows_capture_lean->( $capture, $native, $pod_hidden_module, $report ),
      qr/sourceOwnedTranslationUnitBound : Bool := false/,
      'a POD-hidden XS module reaches the source-owned translation-unit rule';

    my $early_cleanup_warning = ProofRules::replace_in_native_function(
        $xs,
        'tm_cleanup_warning(const char *operation, DWORD error)',
        '    PerlIO_printf',
        "    croak(\"Escaped cleanup warning\");\n    PerlIO_printf"
    );
    my $early_cleanup_output;
    ok lives {
        $early_cleanup_output = windows_xsubpp_output( $early_cleanup_warning, $report );
    }, 'an early cleanup-warning exit is valid xsubpp input';
    my $generated_early_exit = index $early_cleanup_output // q{}, 'croak("Escaped cleanup warning")';
    my $generated_warning    = index $early_cleanup_output // q{}, 'PerlIO_printf(Perl_error_log';
    ok $generated_early_exit >= 0 && $generated_early_exit < $generated_warning,
      'the generated helper exits before reporting the cleanup warning';
    like $windows_capture_lean->( $capture, $native, $early_cleanup_warning, $report ),
      qr/sourceOwnedTranslationUnitBound : Bool := false/,
      'an early cleanup-warning exit reaches the source-owned translation-unit rule';

    my $attacker_xsi = <<'XS';
MODULE = Test::Mutation  PACKAGE = Test::Mutation::Audit

void
_audit_probe()
    CODE:
        XSRETURN_EMPTY;
XS
    my $additional_include = $xs;
    $additional_include =~ s/INCLUDE: report[.]xsi/INCLUDE: attacker.xsi\nINCLUDE: report.xsi/
      or die 'missing Windows report include';
    my $additional_include_output;
    ok lives {
        $additional_include_output =
          windows_xsubpp_output( $additional_include, $report, { 'attacker.xsi' => $attacker_xsi } );
    }, 'an additional XS include is valid xsubpp input';
    like $additional_include_output // q{}, qr/XS_Test__Mutation__Audit__audit_probe/,
      'the additional include changes the generated C inventory';
    like $windows_capture_lean->( $capture, $native, $additional_include, $report ),
      qr/sourceOwnedTranslationUnitBound : Bool := false/,
      'an additional XS include reaches the source-owned translation-unit rule';

    my $attacker_script = <<'PERL';
use v5.36;
print <<'XS';
MODULE = Test::Mutation  PACKAGE = Test::Mutation::Audit

void
_audit_probe()
    CODE:
        XSRETURN_EMPTY;
XS
PERL
    my $command_include = $xs;
    $command_include =~ s/INCLUDE: report[.]xsi/INCLUDE_COMMAND: perl attacker.pl\nINCLUDE: report.xsi/
      or die 'missing Windows report include';
    my $command_include_output;
    ok lives {
        $command_include_output =
          windows_xsubpp_output( $command_include, $report, { 'attacker.pl' => $attacker_script } );
    }, 'a command-generated XS include is valid xsubpp input';
    like $command_include_output // q{}, qr/XS_Test__Mutation__Audit__audit_probe/,
      'the command include changes the generated C inventory';
    like $windows_capture_lean->( $capture, $native, $command_include, $report ),
      qr/sourceOwnedTranslationUnitBound : Bool := false/,
      'a command-generated XS include reaches the source-owned translation-unit rule';

    my $owned_directives = <<'NATIVE';
#define TM_PORT "Test::Mutation::Pool::Windows::Port"
#define TM_PROCESS "Test::Mutation::Pool::Windows::Process"
NATIVE
    my $relocated_directives_xs = $xs;
    $relocated_directives_xs =~ s/\Q$owned_directives\E// or die 'missing Windows ownership directives';
    my $relocated_directives_report = $owned_directives . $report;
    my $relocated_directives_output;
    ok lives {
        $relocated_directives_output = windows_xsubpp_output( $relocated_directives_xs, $relocated_directives_report );
    }, 'relocated Windows XS directives are valid xsubpp input';
    my $generated_new_port = index $relocated_directives_output // q{}, 'XS_Test__Mutation__Pool__Windows__new_port';
    my $generated_tm_port  = index $relocated_directives_output // q{}, '#define TM_PORT';
    ok $generated_new_port >= 0 && $generated_new_port < $generated_tm_port,
      'the relocated directive is generated after the critical XSUB';
    like $windows_capture_lean->( $capture, $native, $relocated_directives_xs, $relocated_directives_report ),
      qr/sourceOwnedTranslationUnitBound : Bool := false/,
      'relocated Windows XS directives reach the source-owned translation-unit rule';

    my $typemap_xs = $xs;
    my $typemap    = <<'XS';
TYPEMAP: <<TM_AUDIT_TYPEMAP
TYPEMAP
UV T_IV
TM_AUDIT_TYPEMAP
XS
    $typemap_xs =~ s/PROTOTYPES: DISABLE/PROTOTYPES: DISABLE\n\n$typemap/
      or die 'missing Windows XS prototypes declaration';
    my $typemap_output;
    ok lives {
        $typemap_output = windows_xsubpp_output( $typemap_xs, $report );
    }, 'an embedded Windows XS typemap is valid xsubpp input';
    like $typemap_output // q{}, qr/XS_Test__Mutation__Report__Windows__try_lock.*?TARGi/s,
      'the embedded typemap changes generated UV output conversion';
    like $windows_capture_lean->( $capture, $native, $typemap_xs, $report ),
      qr/sourceOwnedTranslationUnitBound : Bool := false/,
      'an embedded Windows XS typemap reaches the source-owned translation-unit rule';

    for my $case (
        [
            InitExitBeforeNewPortDeferredRetry => '_new_port()',
            '    CODE:', "    INIT:\n        XSRETURN_UNDEF;\n    CODE:"
        ],
        [
            InitExitBeforeLaunchDeferredRetry =>
              '_launch(port, program, search, command, environment, cwd, witness, relay, input)',
            '    PPCODE:', "    INIT:\n        XSRETURN_EMPTY;\n    PPCODE:"
        ],
        [
            InitExitBeforePortDeferredRetry => 'MODULE = Test::Mutation  PACKAGE = Test::Mutation::Pool::Windows::Port',
            '    CODE:', "    INIT:\n        XSRETURN_EMPTY;\n    CODE:"
        ],
        [
            EarlyXsExitBeforeWindowsEndJob => 'end_job(object)',
            '    CODE:', "    CODE:\n        XSRETURN_EMPTY;"
        ],
        [
            EarlyXsExitBeforeWindowsRelease => 'release(object)',
            '    CODE:', "    CODE:\n        XSRETURN_EMPTY;"
        ],
      )
    {
        my ( $name, $scope, $before, $after ) = @$case;
        my $changed = ProofRules::replace_in_xs_scope( $xs, $scope, $before, $after );
        like $windows_capture_lean->( $capture, $native, $changed, $report ),
          qr/criticalXsSourceBound : Bool := false/,
          "$name reaches the critical XS source rule";
    }

    my $early_xs_destructor = $xs;
    $early_xs_destructor =~
      s/(    CODE:\n        process = tm_pointer\(object, TM_PROCESS\);\n        error = tm_release\(process, &released\);\n        if \(!released\))/$1\n            XSRETURN_EMPTY;/
      or die 'missing Windows Process destructor boundary';
    like $windows_capture_lean->( $capture, $native, $early_xs_destructor, $report ),
      qr/criticalXsSourceBound : Bool := false/,
      'EarlyXsExitBeforeWindowsDestructor reaches the critical XS source rule';

    my $early_pointer_clear = $xs;
    $early_pointer_clear =~
      s/if \(released\)\n            tm_clear_pointer\(object, TM_PROCESS\);/if (!released)\n            tm_clear_pointer(object, TM_PROCESS);/
      or die 'missing explicit release pointer guard';
    like $windows_capture_lean->( $capture, $native, $early_pointer_clear, $report ),
      qr/explicitReleaseKeepsPointerUntilReleased : Bool := false/,
      'clearing the pointer before release reaches the formal rule';

    my $unconditional_pointer_clear = $xs;
    $unconditional_pointer_clear =~
      s/if \(released\)\n            tm_clear_pointer\(object, TM_PROCESS\);/if (released)\n            tm_clear_pointer(object, TM_PROCESS);\n        tm_clear_pointer(object, TM_PROCESS);/
      or die 'missing guarded pointer clear';
    like $windows_capture_lean->( $capture, $native, $unconditional_pointer_clear, $report ),
      qr/explicitReleaseKeepsPointerUntilReleased : Bool := false/,
      'an unconditional pointer clear reaches the formal rule';

    my $dropped_owner = $xs;
    $dropped_owner =~
      s/if \(!released\)\n            tm_defer_release\(process\);/if (released)\n            tm_defer_release(process);/
      or die 'missing destructor deferred owner';
    like $windows_capture_lean->( $capture, $native, $dropped_owner, $report ),
      qr/destructorDefersIncompleteRelease : Bool := false/,
      'destruction without a deferred owner reaches the formal rule';

    my $duplicate_owner = $native;
    $duplicate_owner =~ s/if \(process->cleanup_deferred\)/if (FALSE)/
      or die 'missing deferred ownership guard';
    like $windows_capture_lean->( $capture, $duplicate_owner, $xs, $report ),
      qr/deferredOwnerIsUnique : Bool := false/,
      'duplicate deferred ownership reaches the formal rule';

    my $reset_owner = $native;
    $reset_owner =~
      s/process->cleanup_deferred = TRUE;/process->cleanup_deferred = TRUE;\n    process->cleanup_deferred = FALSE;/
      or die 'missing deferred ownership assignment';
    like $windows_capture_lean->( $capture, $reset_owner, $xs, $report ),
      qr/deferredOwnerIsUnique : Bool := false/,
      'resetting deferred ownership reaches the formal rule';

    my $dropped_queue_head = $native;
    $dropped_queue_head =~
      s/tm_cleanup_pending_tail = retry_tail;/tm_cleanup_pending_tail = retry_tail;\n        tm_cleanup_pending = NULL;/
      or die 'missing deferred queue append';
    like $windows_capture_lean->( $capture, $dropped_queue_head, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'dropping the deferred queue head reaches the formal rule';

    my $unreachable_retry_splice = $native;
    $unreachable_retry_splice =~ s/(if \(retry\) \{)/if (FALSE)\n        $1/
      or die 'missing deferred retry queue splice';
    like $windows_capture_lean->( $capture, $unreachable_retry_splice, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'an unreachable deferred retry splice reaches the formal rule';

    my $early_return_before_retry_splice = $native;
    $early_return_before_retry_splice =~ s/(    if \(retry\) \{)/    return error;\n\n$1/
      or die 'missing deferred retry queue splice';
    like $windows_capture_lean->( $capture, $early_return_before_retry_splice, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'an early return before the deferred retry splice reaches the formal rule';

    my $nested_return_before_retry_splice = $native;
    $nested_return_before_retry_splice =~ s/(    if \(retry\) \{)/    if (error) { return error; }\n\n$1/
      or die 'missing deferred retry queue splice';
    like $windows_capture_lean->( $capture, $nested_return_before_retry_splice, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'a nested return before the deferred retry splice reaches the formal rule';

    my $process_exit_before_retry_splice = $native;
    $process_exit_before_retry_splice =~ s/(    if \(retry\) \{)/    ExitProcess(error);\n\n$1/
      or die 'missing deferred retry queue splice';
    like $windows_capture_lean->( $capture, $process_exit_before_retry_splice, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'a process exit before the deferred retry splice reaches the formal rule';

    my $clobbered_retry_before_splice = $native;
    $clobbered_retry_before_splice =~ s/(    if \(retry\) \{)/    retry = NULL;\n\n$1/
      or die 'missing deferred retry queue splice';
    like $windows_capture_lean->( $capture, $clobbered_retry_before_splice, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'a clobbered retry head before the deferred splice reaches the formal rule';

    my $misplaced_retry_splice = $native;
    $misplaced_retry_splice =~ s/(if \(retry\) \{)/$1\n    }\n    if (TRUE) {/
      or die 'missing deferred retry queue splice';
    like $windows_capture_lean->( $capture, $misplaced_retry_splice, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'a retry splice outside its retry guard reaches the formal rule';

    my $unreachable_retry_append = $native;
    $unreachable_retry_append =~ s/(if \(!released\) \{)/if (FALSE)\n        $1/
      or die 'missing failed deferred retry append';
    like $windows_capture_lean->( $capture, $unreachable_retry_append, $xs, $report ),
      qr/deferredRetryKeepsIncompleteOwner : Bool := false/,
      'an unreachable failed retry append reaches the formal rule';

    my $clobbered_exception = $xs;
    $clobbered_exception =~ s/PerlIO_printf\(Perl_error_log,/warn(/
      or die 'missing nonthrowing cleanup diagnostic';
    like $windows_capture_lean->( $capture, $native, $clobbered_exception, $report ),
      qr/cleanupWarningPreservesException : Bool := false/,
      'cleanup warning exception loss reaches the formal rule';

    my $dropped_port_owner = $xs;
    $dropped_port_owner =~ s/av_push\(owner, newSVsv\(port\)\);/av_push(owner, newSV(0));/
      or die 'missing process port owner';
    like $windows_capture_lean->( $capture, $native, $dropped_port_owner, $report ),
      qr/processRetainsPortCleanupBoundary : Bool := false/,
      'dropping the process port owner reaches the formal rule';

    for my $case (
        [ '_new_port()', 'newPortRetriesDeferredCleanup' ],
        [
            '_launch(port, program, search, command, environment, cwd, witness, relay, input)',
            'launchRetriesDeferredCleanup'
        ],
        [
            'MODULE = Test::Mutation  PACKAGE = Test::Mutation::Pool::Windows::Port',
            'portDestroyRetriesDeferredCleanup'
        ],
      )
    {
        my ( $boundary, $rule ) = @$case;
        my $changed = $xs;
        my $start   = index $changed, $boundary;
        my $retry   = index $changed, 'cleanup_error = tm_retry_releases();', $start;
        die "missing deferred retry at $boundary" if $start < 0 || $retry < 0;
        substr $changed, $retry, length('cleanup_error = tm_retry_releases();'), 'cleanup_error = ERROR_SUCCESS;';
        like $windows_capture_lean->( $capture, $native, $changed, $report ), qr/\Q$rule\E : Bool := false/,
          'a missing lifecycle retry reaches the formal rule';
    }

    for my $case (
        [ '_new_port()', 'newPortRetriesDeferredCleanup' ],
        [
            '_launch(port, program, search, command, environment, cwd, witness, relay, input)',
            'launchRetriesDeferredCleanup'
        ],
        [
            'MODULE = Test::Mutation  PACKAGE = Test::Mutation::Pool::Windows::Port',
            'portDestroyRetriesDeferredCleanup'
        ],
      )
    {
        my ( $boundary, $rule ) = @$case;
        my $changed = $xs;
        my $start   = index $changed, $boundary;
        my $retry   = index $changed, 'cleanup_error = tm_retry_releases();', $start;
        die "missing deferred retry at $boundary" if $start < 0 || $retry < 0;
        substr $changed, $retry, length('cleanup_error = tm_retry_releases();'),
          'if (FALSE) { cleanup_error = tm_retry_releases(); }';
        like $windows_capture_lean->( $capture, $native, $changed, $report ), qr/\Q$rule\E : Bool := false/,
          'an unreachable lifecycle retry reaches the formal rule';
    }

    my $interrupted_primary = $capture;
    $interrupted_primary =~ s/Carp::croak\(\$primary\);/die "cleanup interrupted"; Carp::croak(\$primary);/
      or die 'missing primary capture failure';
    like $windows_capture_lean->( $interrupted_primary, $native, $xs, $report ),
      qr/captureFailurePreservesPrimary : Bool := false/,
      'a throw before the primary capture failure reaches the formal rule';
};

subtest 'Windows observation leases bind source lifetime and handle identity' => sub {
    my %path = (
        Witness               => 'lib/Test/Mutation/Witness.pm',
        'Witness/MarkerLease' => 'lib/Test/Mutation/Witness/MarkerLease.pm',
        'Pool/Windows'        => 'lib/Test/Mutation/Pool/Windows.pm',
        Pool                  => 'lib/Test/Mutation/Pool.pm',
        Shim                  => 'lib/Test/Mutation/Shim.pm',
    );
    my %production;
    for my $name ( sort keys %path ) {
        ok exists $source{$name}, "$name is included in the source-bound proof input";
        $production{$name} =
          exists $source{$name} ? $source{$name} : Test::Mutation::Source::read_bytes( $path{$name} );
    }
    my $generate = ProofRules->can('windows_observation_rules');
    ok $generate, 'the proof generator exposes the Windows observation source rules';
    my $observation_rules =
      $generate
      ? $generate->(
        $production{Witness},
        $production{'Witness/MarkerLease'},
        $production{'Pool/Windows'},
        $production{Pool}, $production{Shim}
      )
      : q{};
    for my $rule (
        qw(markerReferenceCounted lastOwnerRemovesMarker checkedReleaseReportsFailure failedReleaseRetainsOwner uncheckedFailureDiscardsOwner destructorRetriesUnreleasedMarker publicationFailureRemovesMarker nativeHandleReleasePrecedesLeaseDrop nativeJobRetainsObservationOwner launchFailureReleasesObservationOwner observationReleasePrecedesOwnerDrop poolCleanupReleasesBeforeStateChange nativeJobCompletionReleasesObservationOwner markerBindsDirectoryIdentity resolverValidatesMarkerIdentity)
      )
    {
        like $observation_rules, qr/def \Q$rule\E : Bool := true/, "$rule is bound to the production source";
    }

    for my $case (
        [
            UncountedObservationMarker => 'Witness/MarkerLease',
            '++$self->owners->{ $self->path };', '$self->owners->{ $self->path } = 1;',
            'markerReferenceCounted'
        ],
        [
            LeakedObservationMarker => 'Witness/MarkerLease',
            'my $removed = unlink $path;', 'my $removed = 0;', 'lastOwnerRemovesMarker'
        ],
        [
            UncheckedObservationRelease => 'Witness/MarkerLease',
            '$self->_release(1);', '$self->_release(0);', 'checkedReleaseReportsFailure'
        ],
        [
            FailedMarkerRemovalDropsLease => 'Witness/MarkerLease',
            "Test::Mutation::Error::raise( 'file-unremovable', path => \$path, reason => \$reason ) if \$checked;",
            '$self->_released(1) if $checked;', 'failedReleaseRetainsOwner'
        ],
        [
            UncheckedFailureLeavesGhostOwner => 'Witness/MarkerLease',
            "    Test::Mutation::Error::raise( 'file-unremovable', path => \$path, reason => \$reason ) if \$checked;\n    delete \$owners->{\$path};\n    \$self->_released(1);",
            "    Test::Mutation::Error::raise( 'file-unremovable', path => \$path, reason => \$reason ) if \$checked;\n    return;",
            'uncheckedFailureDiscardsOwner'
        ],
        [
            MissingMarkerDestructorFallback => 'Witness/MarkerLease',
            '$self->_release(0);', 'return;', 'destructorRetriesUnreleasedMarker'
        ],
        [
            FailedPublicationLeavesMarker => 'Witness',
            'close $marker or Test::Mutation::Error::raise',
            '1 or Test::Mutation::Error::raise', 'publicationFailureRemovesMarker'
        ],
        [
            DroppedObservationLease => 'Pool/Windows',
            'if ($process) { $self->{observations}{ Scalar::Util::refaddr($process) } = $owner }',
            'if ($process) { return [ $process, $code ] }', 'nativeJobRetainsObservationOwner'
        ],
        [
            LeakedFailedLaunchObservation => 'Pool/Windows',
            'else          { Test::Mutation::Witness::release_native_handle($owner) }',
            'else          { return [ $process, $code ] }', 'launchFailureReleasesObservationOwner'
        ],
        [
            DroppedHandleLeaseBeforeRelease => 'Witness',
            "    \$lease->release;\n    delete \$HANDLE_LEASE{\$handle};",
            "    delete \$HANDLE_LEASE{\$handle};\n    \$lease->release;",
            'nativeHandleReleasePrecedesLeaseDrop'
        ],
        [
            DroppedObservationOwnerBeforeRelease => 'Pool/Windows',
            "        Test::Mutation::Witness::release_native_handle(\$owner);\n        delete \$self->{observations}{\$address};",
            "        delete \$self->{observations}{\$address};\n        Test::Mutation::Witness::release_native_handle(\$owner);",
            'observationReleasePrecedesOwnerDrop'
        ],
        [
            ObservationStateChangedBeforeRelease => 'Pool',
            "        \$pool->{windows}->release_observation(\$job) if \$job;\n        \$pool->{windows}{streams} -= \$slot->{open};",
            "        \$pool->{windows}{streams} -= \$slot->{open};\n        \$pool->{windows}->release_observation(\$job) if \$job;",
            'poolCleanupReleasesBeforeStateChange'
        ],
        [
            MissingObservationRelease => 'Pool',
            '$pool->{windows}->release_observation($job) if $job;',
            '1 if $job;', 'nativeJobCompletionReleasesObservationOwner'
        ],
        [
            UnboundMarkerIdentity => 'Witness',
            'my @identity = stat $handle;',
            'my @identity = stat $directory;', 'markerBindsDirectoryIdentity'
        ],
        [
            UnvalidatedMarkerIdentity => 'Shim',
            'next unless $key eq $expected;',
            '1 if $key eq $expected;', 'resolverValidatesMarkerIdentity'
        ],
        [
            BypassedMarkerReadPort => 'Shim',
            'return sysread $marker, ${$buffer}, $length;',
            'return 0;', 'resolverValidatesMarkerIdentity'
        ],
        [
            BypassedMarkerClosePort => 'Shim',
            'return close $marker;',
            'return 1;', 'resolverValidatesMarkerIdentity'
        ],
        [
            UncheckedZeroByteMarkerRead => 'Shim',
            '!defined $count || !$count || $count >= 128',
            '!defined $count || $count >= 128', 'resolverValidatesMarkerIdentity'
        ],
        [
            UnboundedMarkerLookahead => 'Shim',
            '_native_marker_read( $marker, \$discard, 1 )',
            '_native_marker_read( $marker, \$discard, 128 )', 'resolverValidatesMarkerIdentity'
        ],
      )
    {
        my ( $variant, $name, $before, $after, $rule ) = @$case;
        my %changed = %production;
        $changed{$name} =~ s/\Q$before\E/$after/ or die "missing $variant source decision";
        my $altered =
          $generate
          ? $generate->(
            $changed{Witness},
            $changed{'Witness/MarkerLease'},
            $changed{'Pool/Windows'},
            $changed{Pool}, $changed{Shim}
          )
          : q{};
        like $altered, qr/def \Q$rule\E : Bool := false/, "$variant changes its formal source rule";
    }
};

subtest 'cache verification supplies source-bound proof rules' => sub {
    ok exists $source{Store}, 'the reusable cache store is included';
    my $store =
      exists $source{Store} ? $source{Store} : Test::Mutation::Source::read_bytes('lib/Test/Mutation/Store.pm');
    my $key         = Test::Mutation::Source::read_bytes('lib/Test/Mutation/Store/Key.pm');
    my $cache_rules = ProofRules::cache_verification_lean( $store, $source{Runner}, $key );
    like $cache_rules, qr/namespace CacheVerificationRules/, 'cache verification has a separate rule namespace';
    for my $rule (
        qw(boundedRotation generationCoversReusableContent recordsAndGenerationShareSnapshot beginRequiresSnapshotGeneration verificationUsesSerializedTransaction pendingReplayRequiresGeneration tokenBindsInventoryGenerationSequence agreementRequiresCurrentPending mismatchRequiresCurrentGeneration rejectionIsAtomic rollbackRestoresState interruptionPrecedesCompletion observationSetValidated completeSampleRequired mismatchDominatesMalformed publicationRequiresAcceptedAgreement staleSnapshotRetriesWithoutCache staleCompletionRetriesWithoutCache noCoverageKeyNeedsNoTests reuseComparesKey unobservedCompileReadsNeedStaticCheck compileReadsCompared keyIncludesTestFacts factCoversRunInputs killedKeyEndsAtDetector cacheDisablesDetectorHints digestFramesParts reuseShapeMatchesModel trialVerdictsKeepTrialKey trialReuseNeedsTrials trialReuseNeedsEligibleDetector trialKeyIncludesDetectorFacts)
      )
    {
        like $cache_rules, qr/def \Q$rule\E : Bool := true/, "$rule is bound to the production source";
    }

    my $altered_rules = sub ( $rule, $module, $before, $after ) {
        my %altered = ( Store => $store, Runner => $source{Runner}, Key => $key );
        $altered{$module} =~ s/\Q$before\E/$after/ or die "$rule counterexample did not change its source decision";
        return ProofRules::cache_verification_lean( @altered{qw(Store Runner Key)} );
    };
    for my $case (
        [
            boundedRotation => 'Store',
            'my $offset = ( ( ( $sequence - 1 ) % $count ) * $take ) % $count;',
            'my $offset = ( ( $sequence - 1 ) * $take ) % $count;'
        ],
        [ generationCoversReusableContent => 'Store', 'qw(verdict original)', 'qw(verdict)' ],
        [
            recordsAndGenerationShareSnapshot => 'Store',
            "records => _stored( \$db, 'verdict', \$ids )", 'records => load( $path, $ids )'
        ],
        [
            beginRequiresSnapshotGeneration => 'Store',
            '$generation ne $expected_generation', '$generation eq $expected_generation'
        ],
        [
            verificationUsesSerializedTransaction => 'Store',
            'sqlite_use_immediate_transaction => 1,', 'sqlite_use_immediate_transaction => 0,'
        ],
        [
            pendingReplayRequiresGeneration => 'Store',
            '$pending->{generation} eq $generation', '$pending->{generation} ne $generation'
        ],
        [
            tokenBindsInventoryGenerationSequence => 'Store',
            "Key::digest( 'cache verification token', \$inventory, \$generation, \$sequence )",
            "Key::digest( 'cache verification token', \$inventory, \$sequence )"
        ],
        [
            agreementRequiresCurrentPending => 'Store',
            '$state->{pending}{token} ne $verification->{token}', '$state->{pending}{token} eq $verification->{token}'
        ],
        [
            mismatchRequiresCurrentGeneration => 'Store',
            '_cache_generation($db) ne $verification->{generation}',
            '_cache_generation($db) eq $verification->{generation}'
        ],
        [
            rejectionIsAtomic => 'Store',
            '_update( $db, {}, [], {}, { build => [], tests => {}, reset => 1 } );',
            '_update( $db, {}, undef, {}, undef );'
        ],
        [ rollbackRestoresState => 'Store', '$db->rollback', '$db->ping' ],
        [
            interruptionPrecedesCompletion => 'Runner',
            'return $observations if $run->{interrupted};', 'return $observations if 0;'
        ],
        [
            observationSetValidated => 'Runner',
            'if ( exists $seen{$id} ) { $valid = 0 }',
            'if ( exists $seen{$id} ) { next }'
        ],
        [ completeSampleRequired => 'Runner', '$valid && !keys %remaining', '$valid || !keys %remaining' ],
        [
            mismatchDominatesMalformed => 'Runner',
            'if ( defined $changed_id ) {', 'if ( defined $changed_id && $outcome->{complete} ) {'
        ],
        [ publicationRequiresAcceptedAgreement => 'Runner', 'if ( !$completed ) {',    'if ($completed) {' ],
        [ staleSnapshotRetriesWithoutCache     => 'Runner', 'if ( !$verification ) {', 'if ($verification) {' ],
        [
            staleCompletionRetriesWithoutCache => 'Runner',
            '$run->{cache_mismatch} || $run->{cache_retry} || $interrupted',
            '$run->{cache_mismatch} || $interrupted'
        ],
      )
    {
        like $altered_rules->(@$case), qr/def \Q$case->[0]\E : Bool := false/, "$case->[0] counterexample reaches Lean";
    }

    # Each reuse counterexample changes exactly the statement its rule names.
    for my $case (
        [ noCoverageKeyNeedsNoTests => 'Runner', q{return if $status eq 'NoCoverage' && @$tests;}, q{} ],
        [
            reuseComparesKey => 'Runner',
            'return unless defined $key && $key eq $record->{inputs};', 'return unless defined $key;'
        ],
        [
            unobservedCompileReadsNeedStaticCheck => 'Runner',
            'return if !defined $record->{compiler_inputs} && _may_read_at_compile_time( $run, $mutant->path );', q{}
        ],
        [
            compileReadsCompared => 'Runner',
            'return unless defined $digest && $digest eq $inputs->{$path};', 'return unless defined $digest;'
        ],
        [ keyIncludesTestFacts => 'Runner', 'map { ( $_, $cache->{facts}{$_} ) } @needed', '@needed' ],
        [
            factCoversRunInputs => 'Runner',
            'digest( $shared, $test, $test_digest, @digests )', 'digest( $test, $test_digest, @digests )'
        ],
        [ killedKeyEndsAtDetector => 'Runner', 'splice @needed, $index + 1;', q{} ],
        [
            cacheDisablesDetectorHints => 'Runner',
            '$config->cache || $filtered ? {} : $hints', '$filtered ? {} : $hints'
        ],
        [ digestFramesParts => 'Key', '$sha->add( length($bytes) . q{:} . $bytes );', '$sha->add($bytes);' ],
        [
            reuseShapeMatchesModel => 'Runner',
            q{$mutation = Test::Mutation::Store::Key::digest( $mutation, 'through-detector' );}, q{}
        ],
        [
            trialVerdictsKeepTrialKey => 'Runner',
            '_count_trial( $run, $job, $status ) if defined $job->{detector};', q{}
        ],
        [ trialReuseNeedsTrials => 'Runner', 'return unless $run->{config}->detector_trials;', q{} ],
        [
            trialReuseNeedsEligibleDetector => 'Runner',
            'return unless defined _eligible_detector( $run->{rules}, $tests, $detector );', q{}
        ],
        [
            trialKeyIncludesDetectorFacts => 'Runner',
            q{'detector-trial', $detector, $cache->{facts}{$detector} );}, q{'detector-trial', $detector );}
        ],
      )
    {
        my $changed = $altered_rules->(@$case);
        like $changed, qr/def \Q$case->[0]\E : Bool := false/, "$case->[0] counterexample reaches Lean";
        is scalar( () = $changed =~ /: Bool := false/g ), 1, "$case->[0] counterexample changes one rule";
    }
};

subtest 'proofs have independent generated inputs' => sub {
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    is system( $^X, 'xt/bin/measurement-proof-rules', $directory ), 0,
      'the proof input generator accepts production and capture sources';
    my $blocking = "$directory/BlockingReadinessRead.lean";
    ok -f $blocking, 'BlockingReadinessRead is generated';
    like Test::Mutation::Source::read_bytes($blocking), qr/namespace Measurement/,
      'the blocking readiness counterexample stays in the production Pool model';
    my $lost_wake = "$directory/UnboundedLostWakeObservation.lean";
    ok -f $lost_wake, 'UnboundedLostWakeObservation is generated';
    if ( -f $lost_wake ) {
        like Test::Mutation::Source::read_bytes($lost_wake), qr/namespace Measurement/,
          'the lost-wake counterexample stays in the production Pool model';
    }
    my $preceding_wait = "$directory/PrecedingUnboundedLostWakeObservation.lean";
    ok -f $preceding_wait, 'PrecedingUnboundedLostWakeObservation is generated';
    if ( -f $preceding_wait ) {
        like Test::Mutation::Source::read_bytes($preceding_wait), qr/namespace Measurement/,
          'the preceding unbounded wait counterexample stays in the production Pool model';
    }
    for my $name (
        qw(CacheVerificationRules UnboundedRotationSequence GenerationWithoutOriginals SplitVerificationSnapshot CrossGenerationVerificationBegin DeferredVerificationTransaction ReplayAcrossGeneration TokenWithoutGeneration AgreementWithoutToken MismatchAcrossGeneration SplitMismatchInvalidation FailedRollbackRetainsWrites InterruptedCompletion DuplicateObservationAccepted PartialAgreement DelayedPartialMismatch IgnoredStaleSnapshotStart IgnoredAgreementCompletion StaleCompletionKeepsCache CoveredNoCoverageStored ReuseWithoutKeyComparison UnobservedCompileReadsReused UncheckedCompileReads KeyWithoutTestFacts TestFactWithoutRunInputs KilledKeyThroughEveryTest DetectorHintsUnderCache UnframedDigestParts UnmarkedDetectorKey TrialEntryUnmarked TrialReusedWithoutTrials TrialReusedWithIneligibleDetector TrialKeyWithoutDetectorFacts)
      )
    {
        my $path = "$directory/$name.lean";
        ok -f $path, "$name is generated";
        next if !-f $path;
        like Test::Mutation::Source::read_bytes($path), qr/namespace CacheVerificationRules/,
          "$name remains separate from the other proof models";
    }
    for my $name (
        qw(SelfMeasurementMemoryRules UnboundedMeasurementProcess UnboundedMeasurementContainer DeferredMemoryObservation MemoryReadFailureDoesNotStopChild MemoryChangeDoesNotStopChild GroupMemorySignal BlockingMemoryStop MemoryStopDoesNotReap ReportWithoutMemoryCheck ReportOutsideMemoryCheck UncheckedCompleteLine ReadPastOverlongLine UnboundedUnfinishedLine ReadAfterOverlongStream UnboundedYamlBlock UncountedBlockLine UncountedBlockOpening LargeHeldLine GrowingStreamTail UnboundedDigestTail OverlongTestKeepsGoing)
      )
    {
        my $path = "$directory/$name.lean";
        ok -f $path, "$name is generated";
        next if !-f $path;
        like Test::Mutation::Source::read_bytes($path), qr/namespace SelfMeasurementMemoryRules/,
          "$name remains separate from the other proof models";
    }
    for my $name (
        qw(PosixDeadlineRules DriverWaitsInnerStartup CustodianSilentAtStartupDeadline ExpiryInsideSessionStop StartSentBeforeReady SessionStopInsideCleanup CollectRightAfterForce SupervisedCollectRightAfterForce UnboundedStartupRetry SingleStartupAttempt UnparsedDescendantCleanup)
      )
    {
        my $path = "$directory/$name.lean";
        ok -f $path, "$name is generated";
        next if !-f $path;
        like Test::Mutation::Source::read_bytes($path), qr/namespace PosixDeadlineRules/,
          "$name remains separate from the other proof models";
    }
    for my $name (
        qw(OutcomeRules EarlyOutcomeAfterVerdicts InterruptionMeasured UnfinishedRunMeasured TimeoutCountedUndetected TimeoutsOutsideTheBounds LowerBoundCountsTimeoutsDetected UpperBoundOmitsTimeouts FailureReadsMeasuredScore UndecidedGatePasses MergeDropsDisagreeingFloors MergeKeepsFirstFloor)
      )
    {
        my $path = "$directory/$name.lean";
        ok -f $path, "$name is generated";
        next if !-f $path;
        like Test::Mutation::Source::read_bytes($path), qr/namespace OutcomeRules/,
          "$name remains separate from the other proof models";
    }
    for my $name (
        qw(BoundedProcessCaptureRules AliasedCaptureObserverSnapshot UnboundedDescendantReapIteration UnboundedDescendantEintrRetry UnboundedDescendantProcRead UnboundedDescendantPidValidation UnboundedDescendantSignalIteration UncountedDescendantCleanupSignal DroppedDescendantCleanupSignalReport ResetCleanupCountAfterReap ResetCleanupCountAfterParse ResetCleanupCountBeforeResult EncodedUnverifiedCleanupAsZero ParsedUnknownCleanupAsZero AcceptedUnknownWithVerifiedCustody AcceptedNumericWithoutVerifiedCustody AcceptedOversizedCleanupRecord DroppedDescendantCleanupAccumulator SingleAttemptDescendantCleanup CleanupFailureExitsGuardian BlockingGuardianReleaseRetry PrecedingBlockingGuardianReleaseRetry UnclosedGuardianStatusBeforeRelease BlockingTerminalGuardianRetry SkippedTerminalDescendantCleanup TerminalExitBeforeDescendantDrain SingleAttemptTerminalGuardian TerminalCleanupBreaksBeforeDrain PrematureGroupStopBeforeRelease PrematureActiveRemoval OverRetainedCaptureRead GrowingCaptureBudget MissedCaptureOverflow RepeatedCaptureSignal UnrearmedCaptureSignal MisplacedCaptureSignalRearm PositiveCaptureGroup UnconfirmedCaptureGroup ReapedCaptureGroup ObservedExitAsActiveCapture LateCaptureRegistration StartupConfirmedChild StartupUnconfirmedGroup UnreapedStartupFailure PrematureSupervisorObservation MissingWorkerStatusStop MissingWorkerStatusChannel PrematureSupervisorReap UnwaitedWorkerStatus ReleasedSupervisorToken ReleaseFlagInitiallyTrue WallClockCaptureDeadline UnboundedCaptureCleanup UnboundedOwnershipHandshake BlockingCaptureReap IndependentStartupReapDeadline IndependentFinishReapDeadline IndependentActiveReapDeadline RegeneratedCapturePhaseDeadline ClosedControlAfterWorkerWait ParentDirectWorkerSignal LatchedFailedStartupStop EarlyEintrReapRetry UnboundedStartupObservation ReleasedWorkerBeforeOwnership MissingCaptureSubreaper BypassedDescendantCleanup StatusBeforeDescendantDrain GroupTargetedDescendantCleanup IncompleteDescendantDrain BlockingDescendantDrain WallClockDescendantDrain UnconfirmedCaptureSubreaper BoundedWindowsProcessCaptureRules OverRetainedWindowsRead GrowingWindowsBudget WallClockWindowsDeadline MissedWindowsOverflowEnd MissedWindowsDeadlineEnd MissedWindowsRootExitEnd UnboundedWindowsStreamCleanup RootOnlyWindowsJobStop MissingExtendedStartupInfo EarlyReturnBeforeWindowsRemainingDeadline EarlyReturnBeforeWindowsJobStop EarlyReturnBeforeWindowsCallbackUnregister EarlyReturnBeforeWindowsStreamQuiesce EarlyReturnBeforeWindowsNativeRelease EarlyReturnBeforeWindowsProcessSpawn ChangedWindowsNativeReturnType ChangedWindowsNativeStorageClass PrefixedWindowsNativeDeclaration AliasedWindowsNewPort PodHiddenWindowsProcessModule EarlyWindowsCleanupWarningExit AdditionalWindowsXsInclude CommandGeneratedWindowsXsInclude RelocatedWindowsXsDirectives EmbeddedWindowsXsTypemap InitExitBeforeNewPortDeferredRetry InitExitBeforeLaunchDeferredRetry InitExitBeforePortDeferredRetry EarlyXsExitBeforeWindowsEndJob EarlyXsExitBeforeWindowsRelease EarlyXsExitBeforeWindowsDestructor ShortCircuitedWindowsJobAttribute DecoyExtendedWindowsStartupFlag RetrylessWindowsJobStop MissingWindowsCompletionEvent UnboundedWindowsCallbackWait BlockingWindowsOverlappedObservation UnboundedWindowsEventWait PerStreamWindowsReleaseDeadline FreedFailedWindowsUnregister FreedFailedWindowsStreamQuiesce MissingWindowsCaptureSuccessRelease MissingWindowsCaptureFailureRelease ReplacedWindowsCapturePrimaryFailure ClosedPendingWindowsUnregisterEvent ClosedEarlyWindowsUnregisterEvent UnreportedWindowsNativeRelease IgnoredWindowsStopReleaseFailure IgnoredWindowsUnregisterReleaseFailure IgnoredWindowsStreamReleaseFailure ClearedWindowsPointerBeforeRelease UnconditionallyClearedWindowsPointer DroppedDeferredWindowsOwner DroppedDeferredWindowsRetry DroppedDeferredWindowsRetryHead MergedDeferredWindowsRetryElse UncountedDeferredWindowsBatch SplitDeferredWindowsBatchIncrement UnreachableDeferredWindowsBatchCount ZeroDeferredWindowsBatchLimit DigraphDeferredWindowsBatchLimit CWhitespaceDeferredWindowsBatchLimit ParenthesizedZeroDeferredWindowsBatchLimit SuffixedZeroDeferredWindowsBatchLimit CommentPrefixedDeferredWindowsOwnerGuard DigraphExtendedDeferredWindowsOwnerScope XsOverridesDeferredWindowsBatchLimit XsRedefinesDeferredWindowsLock XsRedefinesDeferredWindowsRetry MissingDeferredWindowsRetryBoundary DuplicateDeferredWindowsOwner ResetDeferredWindowsOwner DroppedDeferredWindowsQueueHead ClobberedWindowsCleanupWarningException InterruptedWindowsCaptureFailure MissingNewPortDeferredRetry MissingLaunchDeferredRetry MissingPortDestroyDeferredRetry UnreachableNewPortDeferredRetry UnreachableLaunchDeferredRetry UnreachablePortDestroyDeferredRetry DroppedWindowsProcessPortOwner BreakawayWindowsJob)
      )
    {
        my $path = "$directory/$name.lean";
        ok -f $path, "$name is generated";
        next if !-f $path;
        like Test::Mutation::Source::read_bytes($path), qr/namespace Bounded(?:Windows)?ProcessCapture/,
          "$name remains separate from the production Pool model";
    }
    for my $name (
        qw(UncountedObservationMarker LeakedObservationMarker UncheckedObservationRelease FailedMarkerRemovalDropsLease UncheckedFailureLeavesGhostOwner MissingMarkerDestructorFallback FailedPublicationLeavesMarker DroppedHandleLeaseBeforeRelease DroppedObservationLease LeakedFailedLaunchObservation DroppedObservationOwnerBeforeRelease ObservationStateChangedBeforeRelease MissingObservationRelease UnboundMarkerIdentity UnvalidatedMarkerIdentity)
      )
    {
        my $path = "$directory/$name.lean";
        ok -f $path, "$name is generated";
        next if !-f $path;
        like Test::Mutation::Source::read_bytes($path), qr/namespace BoundedWindowsProcessCapture/,
          "$name remains in the Windows capture proof model";
    }
    my @verdict_rules = split /\n/, Test::Mutation::Source::read_bytes("$directory/VerdictRules.lean");
    like join( "\n", @verdict_rules ), qr/namespace VerdictRules/, 'the verdict rules are generated';
    for my $name (@VERDICT_VARIANTS) {
        my $path = "$directory/$name.lean";
        ok -f $path, "$name is generated";
        next if !-f $path;
        my @lines   = split /\n/, Test::Mutation::Source::read_bytes($path);
        my @changed = grep { !defined $lines[$_] || $lines[$_] ne $verdict_rules[$_] } 0 .. $#verdict_rules;
        is scalar @lines,   scalar @verdict_rules, "$name keeps the lines of the verdict rules";
        is scalar @changed, 1,                     "$name changes exactly one verdict rule";
    }

    my $runner = Test::Mutation::Source::read_bytes('xt/bin/check-measurement-proofs');
    like $runner, qr/BoundedProcessCapture\.lean/,          'the proof runner includes the bounded capture model';
    like $runner, qr/BoundedProcessCaptureContracts\.lean/, 'the proof runner includes its contract examples';
    like $runner, qr/BoundedWindowsProcessCapture\.lean/,   'the proof runner includes the Windows capture model';
    like $runner, qr/BoundedWindowsProcessCaptureContracts\.lean/,
      'the proof runner includes the Windows capture contracts';
    like $runner, qr/CacheVerification\.lean/,          'the proof runner includes the cache verification model';
    like $runner, qr/CacheVerificationContracts\.lean/, 'the proof runner includes the cache verification contracts';
    my ($limit) = $runner =~ /timeout --kill-after=5 ([0-9]+) perl check[.]pl/;
    is $limit, 1800, 'the counterexample gate has more than twice the time that a slower hosted runner needs';
    my $stated = defined $limit ? $limit : 'no';
    like Test::Mutation::Source::read_bytes('docs/measurement-proofs.md'), qr/under a limit of \Q$stated\E seconds/,
      'the proof document states the limit of the runner';
    ok index( $runner, "set -eu\n" ) >= 0, 'the proof runner stops at the first failed command';

    my $checker = Test::Mutation::Source::read_bytes('xt/proofs/check.pl');
    ok index( $checker, 'die "$module failed ($status)\n$output" if $status;' ) >= 0,
      'a failed baseline Lean module reaches the caller without waiting for counterexamples';
    my $checker_document = PPI::Document->new( \$checker ) or die 'cannot parse the proof checker';
    my %dispatch_count;
    for my $constructor ( @{ $checker_document->find('PPI::Structure::Constructor') || [] } ) {
        my $row = join q{}, map { $_->content } grep { $_->significant } $constructor->tokens;
        ++$dispatch_count{$1} if $row =~ /\A\[([A-Z]\w*)=>/;
    }
    my %baseline = map { $_ => 1 }
      qw(Rules BoundedProcessCaptureRules BoundedWindowsProcessCaptureRules CacheVerificationRules ReportCompilerBoundaryRules SelfMeasurementMemoryRules VerdictRules PatternFlagRules PosixDeadlineRules CoverageRecordRules OutcomeRules JobProgressRules);
    for my $path ( sort { $a cmp $b } File::Glob::bsd_glob("$directory/*.lean") ) {
        my ($variant) = $path =~ m{/([^/]+)[.]lean\z};
        next if !defined $variant || $baseline{$variant};
        is $dispatch_count{$variant} || 0, 1, "$variant has one exact checker dispatch";
    }
    for my $variant (
        qw(UnboundedLostWakeObservation PrecedingUnboundedLostWakeObservation TerminalExitBeforeDescendantDrain BlockingGuardianReleaseRetry PrecedingBlockingGuardianReleaseRetry GuardianReleaseFailureEscapesRetry UnclosedGuardianStatusBeforeRelease BlockingTerminalGuardianRetry SingleAttemptTerminalGuardian TerminalCleanupBreaksBeforeDrain TerminalDrainFailureEscapesRetry DroppedDeferredWindowsRetry DroppedDeferredWindowsRetryHead MergedDeferredWindowsRetryElse SplitDeferredWindowsBatchIncrement UnreachableDeferredWindowsDetachLoop UnreachableDeferredWindowsDetachLock EarlyReleasedDeferredWindowsDetachLock EarlyReturnBeforeDeferredWindowsDetachLock NestedReturnBeforeDeferredWindowsDetachLock GotoBeforeDeferredWindowsDetachLock InfiniteLoopBeforeDeferredWindowsDetachLock EarlyReturnAfterDeferredWindowsDetachLock DecoyDeferredWindowsDetachUnlock ForgedDeferredWindowsOwnerSkeleton DroppedDetachedWindowsBatch PreprocessorGuardedDeferredWindowsDetachLoop MacroRedefinedDeferredWindowsLock GloballyRedefinedDeferredWindowsLock UnexpectedDeferredWindowsMacro DuplicateDeferredWindowsMacro DigraphDeferredWindowsBatchLimit CWhitespaceDeferredWindowsBatchLimit ParenthesizedZeroDeferredWindowsBatchLimit SuffixedZeroDeferredWindowsBatchLimit CommentPrefixedDeferredWindowsOwnerGuard DigraphExtendedDeferredWindowsOwnerScope XsOverridesDeferredWindowsBatchLimit XsRedefinesDeferredWindowsLock XsRedefinesDeferredWindowsRetry EarlyReturnBeforeWindowsRemainingDeadline EarlyReturnBeforeWindowsJobStop EarlyReturnBeforeWindowsCallbackUnregister EarlyReturnBeforeWindowsStreamQuiesce EarlyReturnBeforeWindowsNativeRelease EarlyReturnBeforeWindowsProcessSpawn ChangedWindowsNativeReturnType ChangedWindowsNativeStorageClass PrefixedWindowsNativeDeclaration AliasedWindowsNewPort PodHiddenWindowsProcessModule EarlyWindowsCleanupWarningExit AdditionalWindowsXsInclude CommandGeneratedWindowsXsInclude RelocatedWindowsXsDirectives EmbeddedWindowsXsTypemap InitExitBeforeNewPortDeferredRetry InitExitBeforeLaunchDeferredRetry InitExitBeforePortDeferredRetry EarlyXsExitBeforeWindowsEndJob EarlyXsExitBeforeWindowsRelease EarlyXsExitBeforeWindowsDestructor ShortCircuitedWindowsJobAttribute DecoyExtendedWindowsStartupFlag UnreachableDeferredWindowsRetrySplice EarlyReturnBeforeDeferredWindowsRetrySplice NestedReturnBeforeDeferredWindowsRetrySplice ProcessExitBeforeDeferredWindowsRetrySplice ClobberedDeferredWindowsRetryHead MisplacedDeferredWindowsRetrySplice UnreachableDeferredWindowsRetryAppend)
      )
    {
        is $dispatch_count{$variant} || 0, 1, "$variant remains an exact required checker dispatch";
    }
    like $checker, qr/BoundedProcessCaptureRules/,            'the checker compiles the independent source rules';
    like $checker, qr/BoundedProcessCaptureContracts/,        'the checker replays the independent contracts';
    like $checker, qr/BoundedWindowsProcessCaptureRules/,     'the checker compiles the Windows source rules';
    like $checker, qr/BoundedWindowsProcessCaptureContracts/, 'the checker replays the Windows contracts';
    like $checker, qr/MissingExtendedStartupInfo/,            'the checker rejects an inactive creation attribute list';
    like $checker, qr/BlockingReadinessRead/,                 'the checker rejects a blocking readiness read';
    like $checker, qr/RepeatedCaptureSignal/,                 'the checker rejects repeated stable signal requests';
    like $checker, qr/UnrearmedCaptureSignal/,                'the checker rejects a signal request that cannot rearm';
    like $checker, qr/MisplacedCaptureSignalRearm/,           'the checker rejects a misplaced signal rearm';
    like $checker, qr/ObservedExitAsActiveCapture/,           'the checker rejects a reaped supervisor as active';
    like $checker, qr/ReleaseFlagInitiallyTrue/,              'the checker requires observed guardian release';
    like $checker, qr/RegeneratedCapturePhaseDeadline/,       'the checker rejects a per-phase deadline';
    like $checker, qr/ClosedControlAfterWorkerWait/,          'the checker rejects an early control-reader close';
    like $checker, qr/ParentDirectWorkerSignal/,              'the checker rejects direct parent worker signaling';
    like $checker, qr/AliasedCaptureObserverSnapshot/,        'the checker rejects a live capture observer alias';
    like $checker, qr/UnboundedDescendantReapIteration/,      'the checker bounds each descendant reap iteration';
    like $checker, qr/UnboundedDescendantEintrRetry/,         'the checker bounds each descendant EINTR retry';
    like $checker, qr/UnboundedDescendantProcRead/,           'the checker bounds each descendant procfs read';
    like $checker, qr/UnboundedDescendantPidValidation/,      'the checker bounds each descendant PID validation';
    like $checker, qr/UnboundedDescendantSignalIteration/,    'the checker bounds each descendant signal iteration';
    like $checker, qr/RetrylessWindowsJobStop/,               'the checker rejects an active-process polling exit';
    like $checker, qr/BreakawayWindowsJob/,                   'the checker rejects a Job breakaway flag';
    like $checker, qr/MissingWindowsCaptureSuccessRelease/,   'the checker rejects a successful capture leak';
    like $checker, qr/MissingWindowsCaptureFailureRelease/,   'the checker rejects a failed capture leak';
    like $checker, qr/ReplacedWindowsCapturePrimaryFailure/,  'the checker preserves the primary capture failure';
    like $checker, qr/ClosedPendingWindowsUnregisterEvent/,   'the checker retains an incomplete unregister event';
    like $checker, qr/ClosedEarlyWindowsUnregisterEvent/,     'the checker rejects an event closed before its wait';
    like $checker, qr/UnreportedWindowsNativeRelease/,        'the checker requires native ownership reporting';
    like $checker, qr/IgnoredWindowsStopReleaseFailure/,      'the checker observes a failed Job stop';
    like $checker, qr/IgnoredWindowsUnregisterReleaseFailure/, 'the checker observes a failed callback unregister';
    like $checker, qr/IgnoredWindowsStreamReleaseFailure/,     'the checker observes a failed stream quiescence';
    like $checker, qr/ClearedWindowsPointerBeforeRelease/,     'the checker retains an unreleased Perl pointer';
    like $checker, qr/UnconditionallyClearedWindowsPointer/,   'the checker rejects an unconditional pointer clear';
    like $checker, qr/DroppedDeferredWindowsOwner/,            'the checker transfers incomplete destructor ownership';
    like $checker, qr/UncountedDeferredWindowsBatch/,          'the checker enforces the deferred retry batch limit';
    like $checker, qr/UnreachableDeferredWindowsBatchCount/, 'the checker rejects an unreachable deferred retry count';
    like $checker, qr/ZeroDeferredWindowsBatchLimit/,        'the checker requires a positive deferred retry limit';
    like $checker, qr/MissingDeferredWindowsRetryBoundary/,  'the checker requires deferred cleanup retry boundaries';
    like $checker, qr/DuplicateDeferredWindowsOwner/,        'the checker rejects duplicate deferred ownership';
    like $checker, qr/ResetDeferredWindowsOwner/,            'the checker rejects a reset deferred owner';
    like $checker, qr/DroppedDeferredWindowsQueueHead/,      'the checker rejects a dropped deferred queue';
    like $checker, qr/ClobberedWindowsCleanupWarningException/,
      'the checker preserves an active exception across cleanup warnings';
    like $checker, qr/InterruptedWindowsCaptureFailure/, 'the checker rejects a throw before the primary failure';
    like $checker, qr/MissingNewPortDeferredRetry/,      'the checker retries deferred cleanup before port creation';
    like $checker, qr/MissingLaunchDeferredRetry/,       'the checker retries deferred cleanup before process launch';
    like $checker, qr/MissingPortDestroyDeferredRetry/,  'the checker retries deferred cleanup during port destruction';
    like $checker, qr/UnreachableNewPortDeferredRetry/,  'the checker rejects an unreachable port creation retry';
    like $checker, qr/UnreachableLaunchDeferredRetry/,   'the checker rejects an unreachable process launch retry';
    like $checker, qr/UnreachablePortDestroyDeferredRetry/, 'the checker rejects an unreachable port destruction retry';
    like $checker, qr/DroppedWindowsProcessPortOwner/,      'the checker keeps a port retry boundary for each process';
    like $checker, qr/UncountedObservationMarker/,          'the checker rejects an uncounted marker owner';
    like $checker, qr/LeakedObservationMarker/,             'the checker rejects a marker left after release';
    like $checker, qr/UncheckedObservationRelease/,         'the checker requires checked marker release';
    like $checker, qr/FailedPublicationLeavesMarker/,       'the checker rejects a partially published marker';
    like $checker, qr/FailedMarkerRemovalDropsLease/,       'the checker preserves a failed marker removal for retry';
    like $checker, qr/UncheckedFailureLeavesGhostOwner/,    'the checker discards an unretryable destructor owner';
    like $checker, qr/MissingMarkerDestructorFallback/,     'the checker requires destructor cleanup after an error';
    like $checker, qr/DroppedHandleLeaseBeforeRelease/,     'the checker releases a handle before dropping its lease';
    like $checker, qr/DroppedObservationLease/,             'the checker rejects an owner dropped after launch';
    like $checker, qr/LeakedFailedLaunchObservation/,       'the checker releases an owner after a failed launch';
    like $checker, qr/DroppedObservationOwnerBeforeRelease/, 'the checker releases an owner before deleting its slot';
    like $checker, qr/ObservationStateChangedBeforeRelease/, 'the checker releases an owner before changing pool state';
    like $checker, qr/MissingObservationRelease/,            'the checker rejects an owner retained after completion';
    like $checker, qr/UnboundMarkerIdentity/,          'the checker rejects a path identity substituted for the handle';
    like $checker, qr/UnvalidatedMarkerIdentity/,      'the checker rejects an unchecked marker identity';
    like $checker, qr/ReleasedWorkerBeforeOwnership/,  'the checker rejects releasing code before ownership';
    like $checker, qr/BypassedDescendantCleanup/,      'the checker rejects optional descendant cleanup';
    like $checker, qr/GroupTargetedDescendantCleanup/, 'the checker rejects group targeting for adopted descendants';
    like $checker, qr/CacheVerificationRules/,         'the checker compiles the cache source rules';
    like $checker, qr/CacheVerificationContracts/,     'the checker replays the cache contracts';
    like $checker, qr/UnboundedRotationSequence/,      'the checker rejects an unbounded rotation offset';
    like $checker, qr/SplitVerificationSnapshot/, 'the checker rejects records read outside their generation snapshot';
    like $checker, qr/CrossGenerationVerificationBegin/, 'the checker rejects verification started for changed content';
    like $checker, qr/IgnoredStaleSnapshotStart/,        'the checker rejects sampling after a stale snapshot';
    like $checker, qr/DelayedPartialMismatch/,           'the checker rejects a delayed partial mismatch';
    like $checker, qr/IgnoredAgreementCompletion/,       'the checker rejects publication after a stale agreement';
    like $checker, qr/TokenWithoutGeneration/,           'the checker rejects a token without cache identity';
    like $checker, qr/FailedRollbackRetainsWrites/,      'the checker rejects a rollback that keeps partial writes';
    like $checker, qr/InterruptedCompletion/,            'the checker rejects completion after interruption';
    like $checker, qr/DuplicateObservationAccepted/,     'the checker rejects duplicate sample observations';

    my $capture_model = Test::Mutation::Source::read_bytes('xt/proofs/BoundedProcessCapture.lean');
    like $capture_model, qr/structure ProcessNode/, 'the POSIX proof models process ancestry and groups';
    like $capture_model, qr/theorem groupOnlyStopMissesDetachedDescendant/,
      'a detached session is a checked counterexample to group-only cleanup';
    like $capture_model, qr/theorem adoptedDescendantIsDirectChild/, 'subreaper adoption establishes direct custody';
    like $capture_model, qr/theorem drainedCustodyHasNoDirectChild/,
      'draining enumerated children exhausts supervisor custody';
    like $capture_model, qr/theorem stableSignalObservationDeliversOnce/,
      'a stable capture observation has one formal signal delivery';
    like $capture_model, qr/theorem clearedSignalObservationRearms/,
      'a cleared capture observation formally rearms one later delivery';
    like $capture_model, qr/theorem observedExitHasNoCleanupTarget/,
      'an observed supervisor exit has no cleanup target';
    like $capture_model, qr/theorem ownershipConfirmationStartsWorker/,
      'the startup model releases code only after ownership confirmation';
    like $capture_model, qr/theorem treeStopDrainsDescendants/,
      'the cleanup model reaches descendant exhaustion before status publication';

    my $windows_model = Test::Mutation::Source::read_bytes('xt/proofs/BoundedWindowsProcessCapture.lean');
    like $windows_model, qr/inductive JobDrainPhase/,        'the Windows proof models Job cleanup states';
    like $windows_model, qr/theorem activeDescendantsRetry/, 'a positive active count stays in polling';
    like $windows_model, qr/theorem creationContainsRoot/,   'extended non-breakaway creation is contained';
    like $windows_model, qr/inductive ProcessOwner/,         'the Windows proof models native allocation ownership';
    like $windows_model, qr/theorem captureSuccessReleasesNativeOwner/, 'successful capture releases native ownership';
    like $windows_model, qr/theorem captureFailureReleasesNativeOwner/, 'failed capture releases native ownership';
    like $windows_model, qr/theorem captureFailurePreservesPrimaryError/, 'capture cleanup preserves the primary error';
    like $windows_model, qr/theorem incompleteUnregisterRetainsEvent/,
      'an incomplete unregister wait retains its completion event';
    like $windows_model, qr/theorem successfulNativeReleaseReportsCompletion/,
      'a successful native release reports released storage';
    like $windows_model, qr/theorem explicitReleaseRetainsPointerOnFailure/,
      'explicit release retains the Perl pointer after incomplete cleanup';
    like $windows_model, qr/theorem destructorTransfersIncompleteOwner/,
      'destruction transfers incomplete cleanup to the deferred owner';
    like $windows_model, qr/theorem incompleteDeferredRetryRetainsOwner/,
      'an incomplete deferred retry retains ownership';
    like $windows_model, qr/theorem completedDeferredRetryReleasesOwner/,
      'a completed deferred retry releases ownership';
    like $windows_model, qr/theorem lifecycleBoundariesRetryDeferredCleanup/,
      'native lifecycle boundaries retry deferred cleanup';
    like $windows_model, qr/theorem deferredCleanupPreservesExclusiveOwnership/,
      'deferred cleanup preserves exactly one native allocation owner';
    like $windows_model, qr/theorem cleanupWarningPreservesPrimaryException/,
      'native cleanup warnings preserve the active exception';
    like $windows_model, qr/theorem processKeepsPortRetryBoundary/,
      'a live process formally keeps its final retry boundary';
    like $windows_model, qr/structure ObservationLeaseState/, 'the Windows proof models marker ownership';
    like $windows_model, qr/theorem acquirePreservesMarkerInvariant/,
      'acquiring a marker lease preserves its ownership invariant';
    like $windows_model, qr/theorem releasePreservesMarkerInvariant/,
      'releasing a marker lease preserves its ownership invariant';
    like $windows_model, qr/theorem failedCheckedReleasePreservesLease/,
      'a failed checked release preserves the lease for retry';
    like $windows_model, qr/theorem retryAfterRemovalFailureReleasesLease/,
      'a retry removes the marker after a transient removal failure';
    like $windows_model, qr/theorem uncheckedFailureDiscardsGhostOwner/,
      'a failed destructor fallback discards its unretryable owner';
    like $windows_model, qr/theorem reacquireAfterUncheckedFailureRemovesMarker/,
      'a later lease removes an identity-checked stale marker';
    like $windows_model, qr/theorem sharedCandidateSurvivesOneRelease/, 'one shared owner keeps the candidate marker';
    like $windows_model, qr/theorem lastOwnerRemovesCandidate/,         'the last owner removes the candidate marker';
    like $windows_model, qr/theorem releasedCandidateCannotAuthorizeReuse/,
      'a released marker cannot authorize a reused handle number';
    like $windows_model, qr/theorem numberOnlyMarkerAuthorizesStaleCandidate/,
      'the former number-only marker has a checked stale-handle counterexample';
    like $windows_model, qr/theorem productionObservationLeaseLifecycle/,
      'the production observation lifecycle is bound to the checked source rules';

    my $cache_model = Test::Mutation::Source::read_bytes('xt/proofs/CacheVerification.lean');
    like $cache_model, qr/theorem stableInventoryGenerationCoveredWithinRounds/,
      'the cache proof covers every stable ring position within a bounded rotation';
    like $cache_model, qr/theorem interruptionReplaysPending/,
      'the cache proof preserves a pending sample across interruption';
    like $cache_model, qr/theorem lateSameGenerationMismatchInvalidates/,
      'the cache proof lets a late mismatch dominate an earlier agreement';
    like $cache_model, qr/theorem malformedPartialMismatchInvalidates/,
      'the cache proof invalidates an observed mismatch even beside malformed observations';
    like $cache_model, qr/theorem staleGenerationCompletionIsNoOp/,
      'the cache proof leaves replacement content unchanged';
    like $cache_model, qr/theorem acceptedSnapshotUsesSameGeneration/,
      'the cache proof binds accepted starts to the loaded generation';
    like $cache_model, qr/theorem staleSnapshotCannotBegin/,
      'the cache proof rejects a snapshot after its generation changes';
    like $cache_model, qr/theorem staleSnapshotCannotPublish/,
      'the cache proof prevents stale loaded verdicts from reaching publication';
    like $cache_model, qr/theorem rollbackIdentity/, 'the cache proof restores pre-transaction state after rollback';
    like $cache_model, qr/theorem publicationRequiresAcceptedAgreement/,
      'the cache proof permits publication only after accepted agreement';
};

subtest 'report and compiler boundaries are source-bound proof obligations' => sub {
    my $builder = ProofRules->can('report_compiler_boundary_lean');
    ok $builder, 'the proof rules expose the report and compiler boundary model';
    if ($builder) {
        my $boundary_rules = $builder->(
            Test::Mutation::Source::read_bytes('lib/Test/Mutation/Report/Publication.pm'),
            Test::Mutation::Source::read_bytes('lib/Test/Mutation/Report/Publication/Lock.pm'),
            Test::Mutation::Source::read_bytes('lib/Test/Mutation/Report/Publication/Failure.pm'),
            Test::Mutation::Source::read_bytes('lib/Test/Mutation/CLI.pm'),
            Test::Mutation::Source::read_bytes('lib/Test/Mutation/CompilerInputs.pm'),
            $source{Runner},
            Test::Mutation::Source::read_bytes('lib/Test/Mutation/Store/Key.pm')
        );
        for my $rule (
            qw(opaquePublicationCapability issuedPublicationCapability livePublicationCapability exclusivePublicationCapability ownedPublicationDirectory logicalPublicationBindingChecked publicationReleaseInvalidatesCapability capabilityIssuerChecked readerDirectoryIdentityChecked publicationInstallsEveryFormat lockedCriticalSectionsDoNotFork primaryFailureClassified rollbackFailureClassified cleanupFailureClassified publicationFailureContextPreserved primaryFailurePrecedesReleaseFailure mergeReaderUsesSharedLock mergeReaderReleasesAfterFailure lockedReadersPreserveFailures publicationMarksBeforeInstall rollbackUnmarksAfterRestore commitUnmarksAfterInstall commitKeepsUnfinishedMark reportsNeverReplaceTheMark lockedReadersRefuseIncompletePublication compilerTargetCanonicalized compilerBindingIdentityRetained pathDependencyCachedAfterRequire privatePathDependencySkipped)
          )
        {
            like $boundary_rules, qr/def \Q$rule\E : Bool := true/, "$rule is bound to the production source";
        }
    }

    my $model = Test::Mutation::Source::read_bytes('xt/proofs/ReportCompilerBoundaries.lean');
    like $model, qr/inductive PrimaryFault/,           'primary faults have an independent model';
    like $model, qr/inductive RollbackFault/,          'rollback faults have an independent model';
    like $model, qr/inductive PostCommitCleanupFault/, 'post-commit cleanup faults have an independent model';
    like $model, qr/structure PublicationLock/,        'publication authority has an independent capability model';
    like $model, qr/theorem unauthorizedLockCannotPublish/,
      'the capability model rejects unissued, shared, dead, and foreign lock evidence';
    like $model, qr/inductive PublicationPhase/,  'the publication model exposes each format installation phase';
    like $model, qr/def lockedReaderObservation/, 'the reader model observes a directory generation under its lock';
    like $model, qr/theorem lockedReaderObservesOneGeneration/,
      'an authorized locked reader cannot observe mixed report generations';
    like $model, qr/theorem identityMismatchCannotObserve/,
      'a replaced directory cannot satisfy a locked reader observation';
    like $model, qr/theorem forkedCapabilityCannotObserve/, 'a forked process cannot use inherited reader authority';
    like $model, qr/theorem committedPublicationNeverShowsMixedReports/,
      'no prefix of a committed publication shows a reader mixed reports';
    like $model, qr/theorem recoveredPublicationNeverShowsMixedReports/,
      'no prefix of a rollback, complete or not, shows a reader mixed reports';
    like $model, qr/theorem finishedPublicationShowsStagedReports/,
      'a finished publication shows the staged reports even after an earlier unfinished one';
    like $model, qr/theorem earlierMarkSurvivesPartialCommit/,
      'a commit beside a report that it leaves keeps the earlier mark';
    like $model, qr/theorem reportOnTheMarkStopsPublication/, 'a report that resolves to the mark stops publication';
    like $model, qr/if ReportCompilerBoundaryRules[.]commitKeepsUnfinishedMark && earlier && left then/,
      'the commit steps consume the production rule for an earlier mark';
    like $model, qr/if aliased && ReportCompilerBoundaryRules[.]reportsNeverReplaceTheMark then/,
      'the commit steps consume the production rule for a report on the mark';
    like $model,
      qr/def markingSteps : List PublicationStep :=\s+if ReportCompilerBoundaryRules[.]publicationMarksBeforeInstall/,
      'the publication steps consume the production marking rule';
    like $model, qr/if ReportCompilerBoundaryRules[.]lockedReadersRefuseIncompletePublication && directory[.]marked/,
      'the reader model consumes the production refusal rule';
    like $model, qr/theorem logicalPublicationBindingIsSourceBound/,
      'the publication model binds each logical report path to its staged destination';
    like $model, qr/theorem compilerBindingSurvivesRetarget/,
      'the compiler model preserves dependency identity when a logical binding changes target';
    like $model, qr/theorem productionBoundariesAreSourceBound/,
      'the report and compiler model consumes production source predicates';

    my $runner = Test::Mutation::Source::read_bytes('xt/bin/check-measurement-proofs');
    like $runner, qr/ReportCompilerBoundaries[.]lean/,          'the proof runner includes the boundary model';
    like $runner, qr/ReportCompilerBoundariesContracts[.]lean/, 'the proof runner includes its contract examples';

    my $checker = Test::Mutation::Source::read_bytes('xt/proofs/check.pl');
    like $checker, qr/ReportCompilerBoundaryRules/,       'the checker compiles the production boundary rules';
    like $checker, qr/ReportCompilerBoundariesContracts/, 'the checker verifies the boundary theorem axioms';
    for my $variant (
        qw(RegisteredPublicationState StrongPublicationOwner ClonedPublicationLock UncheckedPublicationOwner UncheckedPublicationSeal),
        qw(ForgeablePublicationLock UncheckedPublicationCapability UncheckedLogicalPublicationBinding UncheckedReaderDirectoryIdentity MergeReadAfterIdentityChecks PartialReportInstallation ForkedPublicationCapability ForkingLockedCriticalSection LostPrimaryPublicationFailure LostRollbackPublicationFailure MisclassifiedCleanupFailure LostPublicationFailureContext LostLockedReaderFailureContext),
        qw(UnlockedMergeReportRead MergeReadBeforeDirectoryLock UnreleasedFailedMergeRead UnmarkedPublication RollbackUnmarksBeforeRestore CommitUnmarksBeforeInstall IgnoredIncompletePublication ListedIncompletePublication UnconditionalCommitUnmark EarlierMarkClearedBesideLeftReport ReportReplacesTheMark UncanonicalCompilerTarget PhysicalCompilerBinding PrematurePathDependencyCache PrivatePathDependencyStopsCollection)
      )
    {
        like $checker, qr/\Q$variant\E/, "$variant has a checked counterexample";
    }
};

subtest 'self-measurement memory boundaries are source-bound proof obligations' => sub {
    my $builder = ProofRules->can('self_measurement_memory_lean');
    ok $builder, 'the proof rules expose the self-measurement memory boundary model';
    if ($builder) {
        my $memory_rules = $builder->(
            Test::Mutation::Source::read_bytes('xt/realworld/Dockerfile'),
            Test::Mutation::Source::read_bytes('xt/bin/measure-self-in-container'),
            Test::Mutation::Source::read_bytes('xt/bin/run-with-memory-check'),
            Test::Mutation::Source::read_bytes('lib/Test/Mutation/Tap.pm'),
            Test::Mutation::Source::read_bytes('lib/Test/Mutation/Pool.pm')
        );
        for my $rule (
            qw(perProcessAddressSpaceBound aggregateMemoryBound liveCountersObserved readFailureStopsAndReaps changedCountersStopAndReap exactChildStopTarget boundedStopEscalation terminalReapRequired reportRequiresMemoryCheck),
            qw(tapCompleteLineBounded tapReadStopsAtOverlong tapOverlongIgnoresInput tapUnfinishedLineBounded tapBlockBounded poolKeepsStreamTails poolReadsBoundedChunks poolDigestTailBounded overlongTestEndsAsOverflow)
          )
        {
            like $memory_rules, qr/def \Q$rule\E : Bool := true/, "$rule is bound to the production source";
        }
        like $memory_rules, qr/def processAddressSpaceBytes : Nat := 1073741824/,
          'the proof input preserves the per-process address-space limit';
        like $memory_rules, qr/def containerMemoryBytes : Nat := 4294967296/,
          'the proof input preserves the aggregate container memory limit';
        like $memory_rules, qr/def measureProcessors : Nat := 3\n/,
          'the proof input keeps the processors of the measurement';
        like $memory_rules, qr/def tapHeldBytes : Nat := \Q${\ Test::Mutation::Tap::held_bytes() }\E\n/,
          'the proof input keeps the bound of the TAP reader';
        like $memory_rules, qr/def poolKeptBytes : Nat := 262144\n/,
          'the proof input keeps the stream tails of the pool';
        like $memory_rules, qr/def poolChunkBytes : Nat := 65536\n/, 'the proof input keeps the read size of the pool';

        my @inputs = map { Test::Mutation::Source::read_bytes($_) }
          qw(xt/realworld/Dockerfile xt/bin/measure-self-in-container xt/bin/run-with-memory-check lib/Test/Mutation/Tap.pm);
        my $pool = Test::Mutation::Source::read_bytes('lib/Test/Mutation/Pool.pm');
        my $tap  = pop @inputs;
        for my $case ( [ HELD_BYTES => 'tap' ], [ KEPT_BYTES => 'pool' ], [ CHUNK_BYTES => 'pool' ] ) {
            my ( $name, $owner ) = @$case;
            for my $literal ( '64 * 1024', '0', '010' ) {
                my %bounded = ( tap => $tap, pool => $pool );
                $bounded{$owner} =~ s/^(my \$$name\s*=\s*)[0-9_]+;/${1}$literal;/m or die "cannot find \$$name";
                like dies { $builder->( @inputs, $bounded{tap}, $bounded{pool} ) }, qr/\$$name/,
                  "a $name of $literal stops the proof input";
            }
        }
        for my $case (
            [
                'the line size',
                'return _continue_block( $work, $line, length $bytes )',
                'return _continue_block( $work, $line, 0 )'
            ],
            [ 'the opening size', '$work->{block}{bytes} = length $bytes', '$work->{block}{bytes} = 0' ],
          )
        {
            my ( $size, $before, $after ) = @$case;
            my $unbound = ProofRules::replace_in_perl_subroutine( $tap, '_read', $before, $after );
            like $builder->( @inputs, $unbound, $pool ), qr/def tapBlockBounded : Bool := false/,
              "a YAML block that drops $size from its count breaks the block bound";
        }
    }

    my $model = 'xt/proofs/SelfMeasurementMemory.lean';
    ok -f $model, 'the self-measurement memory model exists';
    if ( -f $model ) {
        my $text = Test::Mutation::Source::read_bytes($model);
        like $text, qr/inductive CounterObservation/,      'memory counter outcomes have an exhaustive model';
        like $text, qr/theorem changedCountersFailClosed/, 'a changed counter formally stops a running measurement';
        like $text, qr/theorem unreadableCountersFailClosed/,
          'an unreadable counter formally stops a running measurement';
        like $text, qr/theorem stopSequenceAlwaysReaps/, 'bounded escalation formally ends with exact reaping';
        like $text, qr/theorem productionMemoryBoundariesAreSourceBound/,
          'the memory model consumes production source predicates';
        like $text, qr/theorem tapReaderIsCutIndependent/, 'every cut of a stream formally leaves the same TAP reader';
        like $text, qr/theorem tapReaderHoldsTheBound/,    'the unfinished line formally stays within its bound';
        like $text, qr/theorem keptTestBytesFitTheAddressSpace/,
          'the bytes kept for the tests formally fit the address space of the measurement';
    }

    my $runner = Test::Mutation::Source::read_bytes('xt/bin/check-measurement-proofs');
    like $runner, qr/SelfMeasurementMemory[.]lean/,          'the proof runner includes the memory model';
    like $runner, qr/SelfMeasurementMemoryContracts[.]lean/, 'the proof runner includes the memory contracts';

    my $checker = Test::Mutation::Source::read_bytes('xt/proofs/check.pl');
    like $checker, qr/SelfMeasurementMemoryRules/,     'the checker compiles the production memory rules';
    like $checker, qr/SelfMeasurementMemoryContracts/, 'the checker verifies the memory theorem axioms';
    for my $variant (
        qw(UnboundedMeasurementProcess UnboundedMeasurementContainer DeferredMemoryObservation MemoryReadFailureDoesNotStopChild MemoryChangeDoesNotStopChild GroupMemorySignal BlockingMemoryStop MemoryStopDoesNotReap ReportWithoutMemoryCheck ReportOutsideMemoryCheck UncheckedCompleteLine ReadPastOverlongLine UnboundedUnfinishedLine ReadAfterOverlongStream UnboundedYamlBlock UncountedBlockLine UncountedBlockOpening LargeHeldLine GrowingStreamTail UnboundedDigestTail OverlongTestKeepsGoing)
      )
    {
        like $checker, qr/\Q$variant\E/, "$variant has a checked counterexample";
    }
};

subtest 'the verdict rules that let a run skip tests are source-bound proof obligations' => sub {
    my $builder = ProofRules->can('verdict_lean');
    ok $builder, 'the proof rules expose the verdict model';
    if ($builder) {
        my $verdict = $builder->( map { Test::Mutation::Source::read_bytes("lib/Test/Mutation/$_.pm") }
              qw(Verdict Tap Pool Runner Score) );
        for my $flag (
            qw(decidedGuard conflictWaits limitBeforeLoad servedAfterLoad loadFailureFirst timeoutKeepsWaiting waitsBelowBudget survivedNeedsLoad)
          )
        {
            like $verdict, qr/^  \Q$flag\E := true\n/m, "$flag is bound to the production source";
        }
        for my $rule (
            qw(stopFirst trialNeedsKilled dedupUndetectedOnly stepChecksInOrder concludeKeepsTheRest timeoutResultIsRead tapFailureIsKept poolEndingIsRead detectorRestartsTheJob inventoryIsRead)
          )
        {
            like $verdict, qr/^def \Q$rule\E : Bool := true\n/m, "$rule is bound to the production source";
        }
        like $verdict, qr/^  timeoutsTried := 2\n/m, 'the proof input keeps the budget of timeouts';
        like $verdict, qr/^  timeoutStep := 1\n/m,   'the proof input counts each timeout once';
        like $verdict, qr/^  heldBytes := \Q${\ Test::Mutation::Tap::held_bytes() }\E\n/m,
          'the proof input keeps the bound of the TAP reader';
        like $verdict, qr/^    \| \.plan => \[\.planned, \.planned, \.failed, \.closed, \.failed, \.failed\]\n/m,
          'the proof input keeps the phases after a plan line';
    }

    for my $model (qw(VerdictCore Verdict VerdictContracts)) {
        ok -f "xt/proofs/$model.lean", "$model exists";
    }
    my $text = Test::Mutation::Source::read_bytes('xt/proofs/Verdict.lean');
    for my $theorem (
        qw(stopAtFirstDecision neutralObservationsDecideNothing skippingATestThatNeverLoads skippingATestThatNeverReaches timeoutBudget scoreIgnoresTheRepresentative detectorKeepsUndetected productionVerdictRulesAreSourceBound)
      )
    {
        like $text, qr/^theorem \Q$theorem\E\b/m, "$theorem is a theorem of the bound model";
    }
    unlike Test::Mutation::Source::read_bytes('xt/proofs/VerdictCore.lean'), qr/^import /m,
      'the generic model imports no generated rule';

    my $runner = Test::Mutation::Source::read_bytes('xt/bin/check-measurement-proofs');
    like $runner, qr/\Q$_\E[.]lean/, "the proof runner includes $_" for qw(VerdictCore Verdict VerdictContracts);

    my $checker = Test::Mutation::Source::read_bytes('xt/proofs/check.pl');
    like $checker, qr/verdict_rules\('VerdictRules'\)/, 'the checker compiles the production verdict rules';
    like $checker, qr/verify_axioms\( 'VerdictContracts', 'Verdict',/,
      'the checker verifies the verdict theorem axioms';
    like $checker, qr/replayed\(qw\(VerdictCore VerdictRules Verdict VerdictContracts\)\)/,
      'the kernel replays the verdict model';
    like $checker, qr/\Q$_\E/, "$_ has a checked counterexample" for @VERDICT_VARIANTS;
};

subtest 'POSIX deadlines nest inside the deadlines that wait for them' => sub {
    my $builder = ProofRules->can('posix_deadlines_lean');
    ok $builder, 'the proof rules expose the POSIX deadline model';
    if ($builder) {
        my $deadline_rules = $builder->(
            Test::Mutation::Source::read_bytes('lib/Test/Mutation/Pool/Posix.pm'),
            Test::Mutation::Source::read_bytes('lib/Test/Mutation/Pool.pm')
        );
        for my $rule (qw(custodianRepliesAtDeadline startSendsStartLast retryWrapsOnlyStart retryBounded)) {
            like $deadline_rules, qr/def \Q$rule\E : Bool := true/, "$rule is bound to the production source";
        }
        for my $wait (
            [ relayMillis             => 1000, 'the relay margin' ],
            [ custodianReadyMillis    => 1000, 'the wait of the custodian for its session' ],
            [ driverReadyMillis       => 2000, 'the wait of the driver for the readiness frame' ],
            [ abortMillis             => 1000, 'the wait of the driver after a failed startup' ],
            [ descendantCleanupMillis => 1000, 'the cleanup of the descendants of a session' ],
            [ sessionStopMillis       => 2000, 'the wait of the custodian for its stopped session' ],
            [ expiryMillis            => 3000, 'the wait of the driver for a custodian that it stops' ],
            [ endAllForceMillis       => 5000, 'the wait of the end of the pool after the force' ],
            [ superviseForceMillis    => 5000, 'the wait of a turn after the force' ],
            [ startupAttempts         => 3,    'the attempts of a startup' ],
          )
        {
            my ( $name, $value, $meaning ) = @$wait;
            like $deadline_rules, qr/def \Q$name\E : Nat := \Q$value\E\n/, "the proof input keeps $meaning";
        }
    }

    my $model = 'xt/proofs/PosixDeadlines.lean';
    ok -f $model, 'the POSIX deadline model exists';
    if ( -f $model ) {
        my $text = Test::Mutation::Source::read_bytes($model);
        for my $theorem (
            qw(custodianFrameDecidesStartup sessionStopContainsSessionCleanup expiryContainsSessionStop forcedFrameReachesPool failureBeforeStartReleasedNoCommand retriedStartupReleasesCommandAtMostOnce timedOutStartupIsRetried startupTimeBounded)
          )
        {
            like $text, qr/theorem \Q$theorem\E\b/, "the model states $theorem";
        }
    }

    my $runner = Test::Mutation::Source::read_bytes('xt/bin/check-measurement-proofs');
    like $runner, qr/PosixDeadlines[.]lean/,          'the proof runner includes the deadline model';
    like $runner, qr/PosixDeadlinesContracts[.]lean/, 'the proof runner includes the deadline contracts';

    my $checker = Test::Mutation::Source::read_bytes('xt/proofs/check.pl');
    like $checker, qr/PosixDeadlineRules/,      'the checker compiles the production deadline rules';
    like $checker, qr/PosixDeadlinesContracts/, 'the checker verifies the deadline theorem axioms';
    for my $variant (
        qw(DriverWaitsInnerStartup CustodianSilentAtStartupDeadline ExpiryInsideSessionStop StartSentBeforeReady SessionStopInsideCleanup CollectRightAfterForce SupervisedCollectRightAfterForce UnboundedStartupRetry SingleStartupAttempt UnparsedDescendantCleanup)
      )
    {
        like $checker, qr/\Q$variant\E/, "$variant has a checked counterexample";
    }
};

subtest 'the score gate and the merged threshold are source-bound proof obligations' => sub {
    my $outcome_rules = ProofRules::outcome_lean(
        Test::Mutation::Source::read_bytes('lib/Test/Mutation/Outcome.pm'),
        Test::Mutation::Source::read_bytes('lib/Test/Mutation/Merge.pm'),
        Test::Mutation::Source::read_bytes('lib/Test/Mutation/Status.pm')
    );
    for my $rule (
        qw(earlyOutcomesFirst earlyOutcomesStopTheRun incompleteIsInconclusive boundsCountEachTimeoutOnce lowerCountsTimeoutsUndetected upperCountsTimeoutsDetected failureReadsUpperBound undecidedReadsLowerBound mergeRefusesOtherFloor)
      )
    {
        like $outcome_rules, qr/def \Q$rule\E : Bool := true/, "$rule is bound to the production source";
    }
    my $outcome = Test::Mutation::Source::read_bytes('lib/Test/Mutation/Outcome.pm');
    my @gate    = map { Test::Mutation::Source::read_bytes("lib/Test/Mutation/$_.pm") } qw(Merge Status);
    for my $case (
        [ 'every early outcome', 'sub _early_outcome ($result) {', "sub _early_outcome (\$result) {\n    return;" ],
        [
            'the invalid mutant',
            'my $mutant = $invalid->{mutant};',
            "my \$mutant = \$invalid->{mutant};\n        return;"
        ],
        [ 'the inconclusive outcome', '    return _inconclusive() if', "    return;\n    return _inconclusive() if" ],
      )
    {
        my ( $name, $before, $after ) = @$case;
        my $changed = $outcome =~ s/\Q$before\E/$after/r;
        isnt $changed, $outcome, "a return can stand ahead of $name";
        like ProofRules::outcome_lean( $changed, @gate ), qr/def earlyOutcomesStopTheRun : Bool := false/,
          "a return ahead of $name leaves the early outcomes unbound";
    }

    my $text = Test::Mutation::Source::read_bytes('xt/proofs/Outcome.lean');
    like $text, qr/theorem passedGateMeetsLowerBound/,  'a passed gate formally meets its lower bound';
    like $text, qr/theorem failedGateMissesUpperBound/, 'a failed gate formally misses its upper bound';
    like $text, qr/theorem mergeKeepsEveryGate/,        'a merge formally keeps the threshold of every report';
    like $text, qr/theorem productionOutcomeRulesAreSourceBound/,
      'the outcome model consumes production source predicates';

    my $runner = Test::Mutation::Source::read_bytes('xt/bin/check-measurement-proofs');
    like $runner, qr/Outcome[.]lean/,          'the proof runner includes the outcome model';
    like $runner, qr/OutcomeContracts[.]lean/, 'the proof runner includes the outcome contracts';

    my $checker = Test::Mutation::Source::read_bytes('xt/proofs/check.pl');
    like $checker, qr/OutcomeRules/,     'the checker compiles the production outcome rules';
    like $checker, qr/OutcomeContracts/, 'the checker verifies the outcome theorem axioms';
    for my $variant (
        qw(EarlyOutcomeAfterVerdicts InterruptionMeasured UnfinishedRunMeasured TimeoutCountedUndetected TimeoutsOutsideTheBounds LowerBoundCountsTimeoutsDetected UpperBoundOmitsTimeouts FailureReadsMeasuredScore UndecidedGatePasses MergeDropsDisagreeingFloors MergeKeepsFirstFloor)
      )
    {
        like $checker, qr/\Q$variant\E/, "$variant has a checked counterexample";
    }
};

subtest 'the pattern flags that production skips are source-bound proof obligations' => sub {
    my $flag_rules =
      ProofRules::pattern_flag_lean( map { Test::Mutation::Source::read_bytes("lib/Test/Mutation/$_.pm") }
          qw(Syntax/PatternFlags Syntax/PPI Mutator/Catalog) );
    for my $rule (
        qw(readersByFlag unreadChecksEveryToken escapedDelimiterReadsEveryFlag spellingsComeFromTheTables lineFlagModifierReadsEveryFlag regexpObjectsKeepFlags flagFactFollowsTheRule unreadFlagYieldsNoMutant)
      )
    {
        like $flag_rules, qr/^def \Q$rule\E : Bool := true$/m, "$rule is bound to the production source";
    }
    like $flag_rules, qr/^def lineReaders : List String := \["\$", "\^"\]$/m, 'the flag m reads the line anchors alone';
    like $flag_rules, qr/^def anyReaders : List String := \["\."\]$/m,        'the flag s reads the dot alone';

    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    is system( $^X, 'xt/bin/measurement-proof-rules', $directory ), 0,
      'the proof input generator writes the flag rules';
    my @baseline = split /\n/, Test::Mutation::Source::read_bytes("$directory/PatternFlagRules.lean");
    my @variants =
      qw(DollarReadsNoFlag DotReadsNoFlag UnmodeledClass UnmodeledAssertion UnmodeledArrangement UnmodeledGroup UnmodeledOperator UnmodeledControl SwappedReaders UnknownTokenSkipped EscapedDelimiterUnread WholeTokenRead EscapedDelimiterIgnored AnyAssertionKnown LineFlagModifierKept RegexpObjectFlagsRead EveryFlagUnread EveryFlagSkipped);
    my $checker = Test::Mutation::Source::read_bytes('xt/proofs/check.pl');
    for my $variant (@variants) {
        my $path = "$directory/$variant.lean";
        ok -f $path, "$variant is generated";
        next if !-f $path;
        my @lines = split /\n/, Test::Mutation::Source::read_bytes($path);
        is scalar(@lines), scalar(@baseline), "$variant keeps every rule";
        is [ grep { $lines[$_] ne $baseline[$_] } keys @baseline ]->@*, 1,
          "$variant changes one rule of the production source";
        like $checker, qr/\[ \Q$variant\E\s+=>/, "$variant has a checked counterexample";
    }

    my $model = Test::Mutation::Source::read_bytes('xt/proofs/PatternFlags.lean');
    like $model, qr/theorem unreadFlagKeepsEnds/, 'a flag that no leaf reads formally keeps every end of a match';
    like $model, qr/theorem productionPatternFlagRulesAreSourceBound/,
      'the pattern flag model consumes production source predicates';
    my $runner = Test::Mutation::Source::read_bytes('xt/bin/check-measurement-proofs');
    like $runner, qr/\Q$_\E[.]lean/, "the proof runner includes $_"
      for qw(PatternFlagCore PatternFlags PatternFlagsContracts);
    like $checker, qr/\Q$_\E/, "the checker compiles and replays $_" for qw(PatternFlagRules PatternFlagsContracts);
};

subtest 'the coverage record of a task is the union of its streams as source-bound proof obligations' => sub {
    my $record       = Test::Mutation::Source::read_bytes('lib/Test/Mutation/Record.pm');
    my $record_rules = ProofRules::coverage_record_lean($record);
    for my $rule (qw(oneRecordForAllStreams servedKeepsHits hitAddsItsLine onlyHitWritesHits)) {
        like $record_rules, qr/^def \Q$rule\E : Bool := true$/m, "$rule is bound to the production source";
    }
    for my $case (
        [
            'a loop that skips hits',
            'next if !defined $kind;',
            q[next if !defined $kind || $kind eq 'hit';],
            'oneRecordForAllStreams'
        ],
        [
            'a guard that drops a valid hit',
            '_served( $record, $path )->{hits}{$value} = 1;',
            'return if $value > 1; _served( $record, $path )->{hits}{$value} = 1;',
            'hitAddsItsLine'
        ],
        [ 'a second handler for hits', 'lines => sub', 'hit => sub { return }, lines => sub', 'hitAddsItsLine' ],
        [
            'a handler that starts the served map again',  '$record->{ended}++;',
            '$record->{ended}++; $record->{served} = {};', 'onlyHitWritesHits'
        ],
        [
            'a load that replaces the entry of its path',
            '$file->{traced} = 0 if !${$trace};',
            '%$file = ( traced => 0 ) if !${$trace};',
            'onlyHitWritesHits'
        ],
      )
    {
        my ( $change, $before, $after, $rule ) = @$case;
        my $altered = $record;
        is( ( $altered =~ s/\Q$before\E/$after/g ), 1, "$change changes the source once" );
        like ProofRules::coverage_record_lean($altered), qr/^def \Q$rule\E : Bool := false$/m,
          "$change turns off $rule";
    }

    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    is system( $^X, 'xt/bin/measurement-proof-rules', $directory ), 0,
      'the proof input generator writes the coverage record rules';
    my @baseline = split /\n/, Test::Mutation::Source::read_bytes("$directory/CoverageRecordRules.lean");
    my $checker  = Test::Mutation::Source::read_bytes('xt/proofs/check.pl');
    for my $case (
        [ ResetRecordPerStream => 'oneRecordForAllStreams' ],
        [ ResetSeenPathHits    => 'servedKeepsHits' ],
        [ DropHit              => 'hitAddsItsLine' ],
        [ ResetHitsOnLoad      => 'onlyHitWritesHits' ],
        [ SwapParseArguments   => 'oneRecordForAllStreams' ],
        [ SwapServedArguments  => 'servedKeepsHits' ],
      )
    {
        my ( $variant, $rule ) = @$case;
        my $path = "$directory/$variant.lean";
        ok -f $path, "$variant is generated";
        next if !-f $path;
        my $variant_rules = Test::Mutation::Source::read_bytes($path);
        my @lines         = split /\n/, $variant_rules;
        is scalar(@lines), scalar(@baseline), "$variant keeps every rule";
        is [ grep { $lines[$_] ne $baseline[$_] } keys @baseline ]->@*, 1,
          "$variant changes one rule of the production source";
        like $variant_rules, qr/^def \Q$rule\E : Bool := false$/m, "$variant turns off $rule";
        like $checker, qr/\[ \Q$variant\E\s+=> 'recordIsUnion', '\Q$rule\EIsSourceBound' \]/,
          "$variant must fail the union theorem and the theorem of $rule";
    }

    my $model = Test::Mutation::Source::read_bytes('xt/proofs/CoverageRecord.lean');
    like $model, qr/theorem recordIsUnion/, 'the record formally holds the union of the hit lines of its streams';
    like $model, qr/theorem recordIgnoresStreamOrder/, 'the order of the streams formally leaves the record unchanged';
    like $model, qr/theorem selectionReadsTheUnion/,   'the selection of a mutant formally reads the union alone';
    like $model, qr/theorem everyRuleKeepsTheUnion/,   'each rule formally keeps a line of the union';
    my $runner = Test::Mutation::Source::read_bytes('xt/bin/check-measurement-proofs');
    like $runner, qr/\Q$_\E[.]lean/, "the proof runner includes $_" for qw(CoverageRecord CoverageRecordContracts);
    like $checker, qr/\Q$_\E/, "the checker compiles and replays $_"
      for qw(CoverageRecordRules CoverageRecordContracts);
};

subtest 'the tasks of every job are bounded as source-bound proof obligations' => sub {
    my %input = (
        runner      => Test::Mutation::Source::read_bytes('lib/Test/Mutation/Runner.pm'),
        pool        => Test::Mutation::Source::read_bytes('lib/Test/Mutation/Pool.pm'),
        store       => Test::Mutation::Source::read_bytes('lib/Test/Mutation/Store.pm'),
        once        => Test::Mutation::Source::read_bytes('lib/Test/Mutation/Once.pm'),
        syntax      => Test::Mutation::Source::read_bytes('lib/Test/Mutation/Syntax/PPI.pm'),
        attribution => Test::Mutation::Source::read_bytes('lib/Test/Mutation/Attribution.pm'),
    );

    # A changed subroutine shows here with the digest to record after the rules that read it are read again.
    is ProofRules::job_subroutine_digests(%input), ProofRules::job_reviewed_digests(),
      'each subroutine that the job progress model relies on keeps its reviewed text';
    my $twice = PPI::Document->new( \"sub step { return 1 }\nsub step { return 2 }\n" );
    like dies { ProofRules::body( $twice, 'step' ) }, qr/more than one implementation of step/,
      'a rule refuses a subroutine that its module declares twice';

    # Perl gives a name one subroutine however each declaration spells it, so the rules resolve a name as Perl does.
    my $body_of = sub ($source) {
        return ProofRules::body( PPI::Document->new( \"package Plan;\n$source" ), 'step' );
    };
    for my $again (
        [ 'a qualified name'            => 'sub Plan::step { return 2 }' ],
        [ 'the old separator'           => q[sub Plan'step { return 2 }] ],
        [ 'a lexical subroutine'        => 'my sub step { return 2 }' ],
        [ 'a block of the same package' => 'package Plan { sub step { return 2 } }' ],
        [
            'a later part of the package' =>
              "package Other;\nsub other { return 3 }\npackage Plan;\nsub step { return 2 }"
        ],
      )
    {
        my ( $what, $repeated ) = @$again;
        like dies { $body_of->("sub step { return 1 }\n$repeated\n") }, qr/more than one implementation of step/,
          "a rule refuses a second declaration under $what";
    }
    like dies { $body_of->("sub step { return 1 }\n*step = sub { return 2 };\n") }, qr/a glob names step/,
      'a rule refuses a subroutine that a glob of its module names';
    like dies { $body_of->("sub step { return 1 }\n*Plan::step = \\&other;\n") }, qr/a glob names step/,
      'a rule refuses a subroutine that a qualified glob names';
    is $body_of->("sub step;\nsub step { return 1 }\n"), '{return1}',
      'a declaration without a block leaves the one implementation in place';
    is $body_of->("sub step { return 1 }\npackage Other { sub step { return 2 } }\nsub Other::more { return 3 }\n"),
      '{return1}', 'a subroutine of another package leaves the one of the module in place';
    like dies { $body_of->("package Other;\nsub step { return 1 }\n") }, qr/missing implementation of step/,
      'a rule reads no subroutine that another package declares';
    like dies { $body_of->("sub Other::step { return 1 }\n") }, qr/missing implementation of step/,
      'a rule reads no subroutine that its declaration gives another package';

    # PPI keeps the lines of a here-document outside the content of its token, and the digest reads them as well.
    my $digest_with_line = sub ($line) {
        my %altered = %input;
        my $head    = "sub coalesce ( \$next, \$done, \$key ) {\n";
        is( ( $altered{once} =~ s/\Q$head\E/$head    my \$note = <<'TEXT';\n$line\nTEXT\n/ ),
            1, "a here-document holds $line" );
        return ProofRules::job_subroutine_digests(%altered)->{once}{coalesce};
    };
    isnt $digest_with_line->('one'), $digest_with_line->('two'),
      'the digest of a subroutine reads the lines of a here-document';
    my $reviewed = 'subroutinesKeepTheirReviewedText';
    my $progress = ProofRules::job_progress_lean(%input);
    my %case     = (
        IsolatedRepeatUnmarked => [ isolatedRepeatRunsOnce => runner => '$repeat->{payload}{isolated}     = 1;', q{} ],
        ControlRepeatsAlways   => [
            controlRepeatRunsOnce => runner => '|| $job->{starting_tree} ne $proof->{root}',
            '|| $job->{starting_tree} eq $job->{starting_tree}'
        ],
        ReadCheckUnmarked => [
            readCheckRunsOnce => runner => "or return;\n    \$repeat->{payload}{confirm_read} = 1;",
            "or return;\n"
        ],
        SyntaxNeverSettles => [
            syntaxChecksRunOnce => runner => '$job->{outcome}{syntax} = $job->{syntax} = Test::Mutation::Attribution',
            '$job->{outcome}{syntax} = Test::Mutation::Attribution'
        ],
        IndexStaysPut        => [ recordAdvancesTheIndex => runner => '$job->{index}++;',                      q{} ],
        ConfirmationUnmarked => [ confirmationRunsOnce   => runner => '$job->{first} = $transition->{first};', q{} ],
        DiscardKeepsDetector => [
            discardDropsTheDetector => runner =>
              '$job->%* = _fresh_job( $job->{mutant}, $job->{tests}, $job->{duration} )->%*;',
            '$job->@{qw(index verdict)} = _fresh_job( $job->{mutant}, $job->{tests}, $job->{duration} )->@{qw(index verdict)};'
        ],
        CodeNeverSettles => [
            codeComparisonRunsOnce => runner => '$task->{payload}{job}{code} = $usable',
            'my $unused = $usable'
        ],
        RetryWithImports => [
            compilerRetryRunsOnce => runner => 'if ( defined $original && !length $payload->{imports} &&',
            'if ( defined $original &&'
        ],
        IsolatedRepeatWaits => [
            isolatedRepeatSkipsTheWait => runner => '&& !$payload->{isolated};',
            ';'
        ],
        IsolatedRepeatUncounted =>
          [ retryingCountsIsolatedRepeats => runner => "\$schedule->{retrying}{\$test}--;\n", q{} ],
        StopWithPendingCheckpoints =>
          [ poolStopsWhenIdle => pool => q[return 'stop' unless $pending;], q[return 'stop' if !$active;] ],
        CheckpointDeclinesWhenItMayWait => [
            checkpointPublishesWhenItMayWait => store => 'return 0 if defined $may_wait && !$may_wait;',
            'return 0 if defined $may_wait;'
        ],
        UncheckedReadRepeat => [
            jobEdgesAreKnown => runner =>
              "my \$repeat = _next_test( \$run, \$job, \$baseline ) or return;\n    \$repeat",
            "my \$repeat = _next_test( \$run, \$job, \$baseline );\n    \$repeat"
        ],
        DiscardWithoutDetector => [
            discardDropsTheDetector => runner =>
              "return unless defined \$job->{detector};\n            _discard_detector( \$run, \$job );",
            '_discard_detector( $run, $job );'
        ],
        ObservationDeclinesWithoutKey => [
            checkpointPublishesWhenItMayWait => runner => 'return 1 unless defined $key;',
            'return 0 unless defined $key;'
        ],
        ConfirmationForgetsFirst => [
            confirmationRunsOnce => runner => '$run->{config} ), $first, $trial );',
            '$run->{config} ), undef, $trial );'
        ],
        RetryWithoutMissingOperands => [ compilerRetryRunsOnce => runner => 'if ($missing) {', 'if (1) {' ],
        SyntaxCheckRepeatsTheMutant => [
            syntaxChecksRunOnce => runner => q[$task->{payload}{kind} eq 'syntax-original';],
            q[$task->{payload}{kind} ne 'syntax-original';]
        ],
        CodeMutantNamedOriginal => [
            codeComparisonRunsOnce => runner => q[$job, 'code-mutant', $job->{file}, '-MO=Deparse' );],
            q[$job, 'code-original', $job->{file}, '-MO=Deparse' );]
        ],
        CodeSettlesTheOriginalAlone => [
            codeComparisonRunsOnce => runner => 'return if $task->{payload}{original};',
            'return unless $task->{payload}{original};'
        ],
        OriginalCompileUnnamed => [
            resultFollowsItsTask => runner => '$original ? ( original => $path ) : ()',
            q[$kind eq 'syntax-original' ? ( original => $path ) : ()]
        ],
        CodeResultReadAsSyntax => [
            resultFollowsItsTask => runner => ': $kind =~ /\Asyntax-/ ? _after_syntax(',
            ': $kind =~ /-/ ? _after_syntax('
        ],
        ControlReadsAnotherTest => [
            controlRepeatRunsOnce => runner => 'my $test  = $payload->{test};',
            'my $test  = $job->{tests}[0];'
        ],
        ReadCheckForgottenByIsolation => [
            readCheckRunsOnce => runner =>
              "        \$repeat->{payload}{confirm_read} = 1 if \$payload->{confirm_read};\n",
            q{}
        ],
        ReadOperandKindZero => [
            compilerRetryRunsOnce => syntax => '[ file => substr( $path, 1, -1 ) ]',
            '[ 0 => substr( $path, 1, -1 ) ]'
        ],
        CompilationWithoutCause => [ syntaxChecksRunOnce => attribution => q[return 'compile-phase';], 'return;' ],
        FinishedTestStaysActive =>
          [ finishedTestLeavesTheActiveSet => runner => "    delete \$active->{\$test}{\$payload};\n", q{} ],
        FinishedTestKeepsItsEntry => [
            finishedTestLeavesTheActiveSet => runner =>
              "    delete \$active->{\$test} unless keys \$active->{\$test}->%*;\n",
            q{}
        ],
        PreparedTaskDropped =>
          [ everyTaskReachesThePool => runner => 'return $prepared if $prepared;', 'return if $prepared;' ],
        PublishedJobStaysUnfinished =>
          [ everyTaskReachesThePool => runner => "        delete \$unfinished->{\$id};\n", q{} ],
        IndexAdvancesInDeadCode => [
            recordAdvancesTheIndex => runner =>
              "    push \$job->{observations}[\$attempt]->@*, \$job->{outcome};\n    \$job->{index}++;\n    return;\n}",
            "    if (0) {\n        push \$job->{observations}[\$attempt]->@*, \$job->{outcome};\n"
              . "        \$job->{index}++;\n        return;\n    }\n}"
        ],
        AnotherTestReachesTheTask => [
            resultFollowsItsTask => runner => "    return _test_task(\n        \$run,\n        root ",
            "    \$test = \$job->{tests}[0];\n    return _test_task(\n        \$run,\n        root "
        ],
        KindChoosesTheSwitchOfAnOriginal => [
            resultFollowsItsTask => runner =>
              q[$option = $run->{config}->equivalence ? '-MO=Deparse' : '-c' if $original;],
            q[$option = $run->{config}->equivalence && $kind ne 'syntax-original' ? '-MO=Deparse' : '-c' if $original;]
        ],
        OriginalCompilesWhereItsJobDoes => [
            resultFollowsItsTask => runner => q[cwd             => $original || $job->{tests}->@* ? $root : $tmp,],
            q[cwd             => $job->{tests}->@* ? $root : $tmp,]
        ],
        FileCheckpointReturnsBeforeItsSave => [
            checkpointPublishesWhenItMayWait => store => "            return 0 if defined \$may_wait && !\$may_wait;\n",
            "            return 0 if \$may_wait;\n            return 0 if defined \$may_wait && !\$may_wait;\n"
        ],
        DatabaseCheckpointReturnsBeforeItsWrite => [
            checkpointPublishesWhenItMayWait => store => "        my \$blocking = \$may_wait // 1;\n",
            "        return 0 if \$may_wait;\n        my \$blocking = \$may_wait // 1;\n"
        ],
        FlushNeverLetsACheckpointWait => [
            flushWaitsWhenNoTaskRuns => pool => 'last unless $checkpoints->[0]->($may_wait);',
            'last unless $checkpoints->[0]->(0);'
        ],
        FlushRemovesACheckpointThatDeclined => [
            flushWaitsWhenNoTaskRuns => pool => 'last unless $checkpoints->[0]->($may_wait);',
            '$checkpoints->[0]->($may_wait);'
        ],
        TurnCountsItsCheckpointsBeforeTheFlush => [
            flushWaitsWhenNoTaskRuns => pool => "            \$exhausted = 0 if _flush( \$pool, \$checkpoints );\n"
              . "            my \$waiting = \@\$checkpoints;\n",
            "            my \$waiting = \@\$checkpoints;\n"
              . "            \$exhausted = 0 if _flush( \$pool, \$checkpoints );\n"
        ],
        StartForgetsTheOtherTasks => [
            flushWaitsWhenNoTaskRuns => pool => '$pool->{slots}{ Scalar::Util::refaddr($slot) } = $slot;',
            '$pool->{slots} = { Scalar::Util::refaddr($slot) => $slot };'
        ],
        KindRewrittenBeforeItsStep => [
            $reviewed => runner => "    my \$kind = \$task->{payload}{kind};\n    if ( \$task->{payload}{compile} ) {",
            "    my \$kind = \$task->{payload}{kind};\n    \$kind = 'test' if \$kind eq 'code-mutant';\n"
              . "    if ( \$task->{payload}{compile} ) {"
        ],
        JobCopiedBeforeItsRecord => [
            $reviewed => runner => "sub _record_observation ( \$run, \$job ) {\n",
            "sub _record_observation ( \$run, \$job ) {\n    \$job = { \$job->%* };\n"
        ],
        SaveSwapsItsArguments => [
            $reviewed => runner => 'sub _save_observation ( $run, $cache, $entry, $may_wait = 1 ) {',
            'sub _save_observation ( $run, $cache, $may_wait, $entry = 1 ) {'
        ],
        InterruptionLeavesItsCheckpoints => [ $reviewed => runner => "    \$_->(1) for \@checkpoints;\n", q{} ],
        WaitingTaskDropped => [ $reviewed => once => 'push $waiting{$id}->@*, $task;', '$waiting{$id}->@* = ();' ],
        PoolLeavesAfterItsFirstTask => [
            $reviewed => pool => "            next if \$action eq 'retry';\n",
            "            last if \$completed;\n            next if \$action eq 'retry';\n"
        ],

        # Both forms drop to one text without their spaces, and the digest keeps their tokens apart.
        ReturnJoinedToItsValue => [
            $reviewed => store => 'return 0 if defined $may_wait && !$may_wait;',
            'return0 if defined $may_wait && !$may_wait;'
        ],
    );
    my %rule = map { $_->[0] => 1 } values %case;
    like $progress, qr/^def \Q$_\E : Bool := true$/m, "$_ is bound to the production source" for sort keys %rule;

    # Each counterexample edits a reviewed subroutine, so it turns off its own rule and the rule of the reviewed text.
    for my $variant ( sort keys %case ) {
        my ( $rule, $input, $before, $after ) = $case{$variant}->@*;
        my %altered = %input;
        is( ( $altered{$input} =~ s/\Q$before\E/$after/g ), 1, "$variant changes the source once" );
        my $written = ProofRules::job_progress_lean(%altered);
        my @off     = sort( $written =~ /^def (\w+) : Bool := false$/mg );
        is \@off, [ sort keys %{ { $rule => 1, $reviewed => 1 } } ], "$variant turns off $rule and no other rule";
    }

    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    is system( $^X, 'xt/bin/measurement-proof-rules', $directory ), 0,
      'the proof input generator writes the job progress rules';
    my @baseline = split /\n/, Test::Mutation::Source::read_bytes("$directory/JobProgressRules.lean");
    my $checker  = Test::Mutation::Source::read_bytes('xt/proofs/check.pl');
    for my $variant ( sort keys %case ) {
        my $rule = $case{$variant}[0];
        my $path = "$directory/$variant.lean";
        ok -f $path, "$variant is generated";
        next if !-f $path;
        my @lines = split /\n/, Test::Mutation::Source::read_bytes($path);
        is scalar(@lines), scalar(@baseline), "$variant keeps every rule";
        my @changed = map { $lines[$_] } grep { $lines[$_] ne $baseline[$_] } keys @baseline;
        is \@changed, [ map { "def $_ : Bool := false" } sort keys %{ { $rule => 1, $reviewed => 1 } } ],
          "$variant turns off $rule and the rule of the reviewed text alone";
        like $checker, qr/\[\s*\Q$variant\E\s+=>[^]]*'\Q$rule\EIsSourceBound'/,
          "$variant must fail the theorem of $rule";
    }
    like $checker, qr/\@obligations,\s*'\Q$reviewed\EIsSourceBound'/,
      'every counterexample must also fail the theorem of the reviewed text';

    my $model = Test::Mutation::Source::read_bytes('xt/proofs/JobProgress.lean');
    like $model, qr/theorem tasksOfEveryJobAreBounded/, 'every job formally issues a bounded number of tasks';
    like $model, qr/theorem noJobIssuesTasksForever/,   'no endless sequence of edges is formally a run of a job';
    like $model, qr/theorem everyRuleIsNeeded/,         'each rule formally keeps its repeat from following itself';
    like $model, qr/theorem idleQueueStartsATask/,      'an idle ready queue formally starts a task';
    like $model, qr/theorem poolStopsOnlyWhenIdle/,     'the pool formally stops only without work';
    like $model, qr/theorem idlePoolWaitsOnlyForATask/, 'the pool formally waits only while a task runs';
    like $model, qr/theorem decliningCheckpointStaysPending/, 'a checkpoint that declines formally stays pending';
    like $model, qr/theorem firstResultMayAskForTheRetry/,
      'the first result of a job may formally ask for the retry of its compilation';
    my $runner = Test::Mutation::Source::read_bytes('xt/bin/check-measurement-proofs');
    like $runner,  qr/\Q$_\E[.]lean/, "the proof runner includes $_" for qw(JobProgress JobProgressContracts);
    like $checker, qr/\Q$_\E/, "the checker compiles and replays $_" for qw(JobProgressRules JobProgressContracts);
};

Gate::checked( 'production modules linked to the proof', scalar keys %source, at_least => 7 );

my $tasks = TOML::Tiny::from_toml( Test::Mutation::Source::read_bytes('mise.toml') )->{tasks};
is $tasks->{proofs}{run}, 'sh xt/bin/check-measurement-proofs', 'one command runs the pinned proof checker';
ok scalar grep( { $_ eq 'mise run proofs' } $tasks->{'release-gate'}{run}->@* ), 'a local release checks the proofs';
my $release = CPAN::Meta::YAML->read('.github/workflows/release-gate.yml')->[0]{jobs}{release};
ok scalar grep( { ( $_->{run} || q{} ) eq 'mise run proofs' } $release->{steps}->@* ),
  'the Linux distribution job checks the same kernel proofs';

subtest 'each proof build has a named architecture and fixed image references' => sub {
    my $build = Test::Mutation::Source::read_bytes('xt/proofs/Dockerfile');
    unlike $build, qr/^FROM\s+\S*\$/m, 'base image references can be verified before a build';
    for my $arch (qw(amd64 arm64)) {
        like $build, qr/^FROM runtime AS proof-\Q$arch\E\nRUN --mount=from=archive-\Q$arch\E,/m,
          "$arch extracts the pinned archive for its own architecture";
    }
};

subtest 'Renovate reads the Debian repositories of the proof image' => sub {
    my $updates = JSON::PP::decode_json( Test::Mutation::Source::read_bytes('.github/renovate.json') );
    my ($packages) = grep {
             join( q{,}, @{ $_->{matchFileNames} || [] } ) eq 'xt/proofs/Dockerfile'
          && join( q{,}, @{ $_->{matchManagers}    || [] } ) eq 'dockerfile'
          && join( q{,}, @{ $_->{matchDatasources} || [] } ) eq 'deb'
    } $updates->{packageRules}->@*;
    is $packages && $packages->{registryUrls},
      [
        'https://deb.debian.org/debian?suite=bookworm&components=main&binaryArch=amd64',
        'https://deb.debian.org/debian?suite=bookworm-updates&components=main&binaryArch=amd64',
        'https://deb.debian.org/debian-security?suite=bookworm-security&components=main&binaryArch=amd64',
      ],
      'only the proof image uses these Debian repositories';
};

subtest 'the campaign follows the package snapshot of its base image' => sub {
    my $targets_campaign = sub ($rule) {
        return scalar grep { $_ eq 'xt/realworld/Dockerfile' } @{ $rule->{matchFileNames} || [] };
    };
    my $updates  = JSON::PP::decode_json( Test::Mutation::Source::read_bytes('.github/renovate.json') );
    my @packages = grep {
             $targets_campaign->($_)
          && join( q{,}, @{ $_->{matchManagers}    || [] } ) eq 'dockerfile'
          && join( q{,}, @{ $_->{matchDatasources} || [] } ) eq 'deb'
    } $updates->{packageRules}->@*;
    my $multiple_paths = {
        matchFileNames   => [ 'Dockerfile', 'xt/realworld/Dockerfile' ],
        matchManagers    => ['dockerfile'],
        matchDatasources => ['deb'],
    };
    my @fixture = grep {
             $targets_campaign->($_)
          && join( q{,}, @{ $_->{matchManagers}    || [] } ) eq 'dockerfile'
          && join( q{,}, @{ $_->{matchDatasources} || [] } ) eq 'deb'
    } $multiple_paths;
    is scalar @fixture, 1,  'a rule with multiple paths still targets the campaign image';
    is \@packages,      [], 'Renovate updates the base digest instead of a separate mutable package index';
};

subtest 'each Lean module replays in its own checker' => sub {
    my $checker = Test::Mutation::Source::read_bytes('xt/proofs/check.pl');
    my ($replay) = $checker =~ /^sub replayed \(\@modules\) \{\n(.*?)^\}/ms;
    ok defined $replay, 'the proof check defines its replay';
    $replay //= q{};
    is [ $replay =~ /system\(\s*'leanchecker',\s*([^)]*?)\s*\)/g ], ['$module'],
      'one checker process replays one module, since a whole chain nearly fills the container memory';
    like $replay, qr/for my \$module \(\@modules\)/, 'every listed module replays';
    like $replay, qr/stopped by signal/,             'a replay that a signal stops names the signal';
};

done_testing;

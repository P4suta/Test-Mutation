use v5.36;
use Test2::V0;
use File::Temp  ();
use IO::Select  ();
use POSIX       ();
use Socket      ();
use Time::HiRes ();
use lib 't/lib';
use Capability;
use ManualClock;
use FixtureProcess qw(has_exited read_pid release_script);
use Test::Mutation::Pool;

# The clock of the pool stands still until a step of the test moves it, so every deadline falls at a chosen moment.
# A test process waits at a gate until a step opens it, so the pool meets each deadline while the process is silent.
# Each deadline meets one case a quarter of a second before it and one case exactly at it.

my $dir = File::Temp::tempdir( CLEANUP => 1 );

# A broken pool may leave a test script behind, so each script ends on its own after a while.
sub script ( $name, $code ) {
    my $path = "$dir/$name";
    open my $handle, '>', $path or die "open $path: $!";
    print {$handle} "alarm 60;\nbinmode STDOUT;\nbinmode STDERR;\n\$| = 1;\n", $code or die "print $path: $!";
    close $handle or die "close $path: $!";
    return $path;
}

my $GATE = qq{select undef, undef, undef, 0.01 until -e "\$0.gate";\n};

sub gated ( $name, $before, $after ) {
    return script( $name, $before . $GATE . $after );
}

sub open_gate ($path) {
    open my $handle, '>', "$path.gate" or die "open $path.gate: $!";
    close $handle or die "close $path.gate: $!";
    return 1;
}

sub task ( $path, %fields ) {
    return {
        command         => [ $^X, $path ],
        env             => {},
        cwd             => $dir,
        timeout         => 3,
        output_limit    => 1_000_000,
        stop_on_failure => 0,
        %fields,
    };
}

# A pool that never ends would hold the test, and its cleanup would wait on a clock that stands still.
# The alarm therefore ends the whole file at once, which fails it long before a time limit of a mutation run.
# The `after` hook of a payload runs when the pool reports its task.
sub pooled ( $clock, @tasks ) {
    my %result;
    my $jobs = @tasks;
    local $SIG{ALRM} = sub { POSIX::write( 2, "the pool did not end\n", 21 ); POSIX::_exit(1) };
    alarm 5;
    my $ended = eval {
        Test::Mutation::Pool::run(
            jobs  => $jobs,
            clock => $clock,
            next  => sub { shift @tasks },
            done  => sub ( $task, $got ) {
                $result{ $task->{command}[1] } = $got;
                $task->{payload}{after}->() if $task->{payload};
                return;
            },
        );
        1;
    };
    alarm 0;
    die $@ if !$ended;
    return \%result;
}

sub move_by ($seconds) {
    return sub ( $clock, @ ) { return $clock->move($seconds) };
}

# The supervisor owns the command, whose exit can be observed from outside the pool.
sub ended ($path) {
    for ( 1 .. 500 ) {
        return 1 if -s "$path.pid" && has_exited( read_pid("$path.pid") );
        Time::HiRes::sleep(0.01);
    }
    return 0;
}

sub exited_soon ($pid) {
    for ( 1 .. 500 ) {
        return 1 if has_exited($pid);
        Time::HiRes::sleep(0.01);
    }
    return 0;
}

my $NOTED = qq{open my \$noted, '>', "\$0.pid";\nprint {\$noted} \$\$;\nclose \$noted;\n};

my $PLAN = qq{print "1..1\\n";\n};
my $OK   = qq{print "ok 1\\n";\n};

subtest 'the time limit ends a test at its deadline and no earlier' => sub {
    my $early = gated( 'before-limit.t', $PLAN, $OK );
    my $clock = ManualClock->new( at => 100, steps => [ sub ( $clock, @ ) { $clock->move(2.75); open_gate($early) } ] );
    is pooled( $clock, task($early) )->{$early}, hash { field timed_out => 0; field passed => 1; etc },
      'a quarter of a second before the limit the test runs on';

    my $late = gated( 'at-limit.t', $PLAN, $OK );
    $clock = ManualClock->new( at => 100, steps => [ move_by(3) ] );
    is pooled( $clock, task($late) )->{$late},
      hash { field timed_out => 1; field passed => 0; field signal => $^O eq 'MSWin32' ? 0 : 15; etc },
      'at the limit the pool ends it';
    is $clock->asked->[0], 3, 'the first wait lasts until the deadline';
};

# Each script reports its output before it notes its process, so the step reaches the limit in the turn that reads it.
subtest 'a failure read in the turn that reaches a limit decides how a stopping test ends' => sub {
    my $FAILED = qq{print "1..2\\nnot ok 1\\n";\n};
    my $limit  = sub ($path) {
        return ManualClock->new( at => 100, steps => [ ManualClock::after_ready( "$path.pid", move_by(3) ) ] );
    };

    my $stopping = gated( 'failed-at-deadline.t', $FAILED . $NOTED, $OK );
    is pooled( $limit->($stopping), task( $stopping, stop_on_failure => 1 ) )->{$stopping},
      hash { field stopped => 1; field timed_out => 0; field passed => 0; etc },
      'a test that stops at its first failure ends as stopped at its deadline';

    my $running = gated( 'failed-running-on.t', $FAILED . $NOTED, $OK );
    is pooled( $limit->($running), task( $running, stop_on_failure => 0 ) )->{$running},
      hash { field stopped => 0; field timed_out => 1; etc },
      'a test that runs on after a failure ends at its deadline';

    my $on_request =
      gated( 'failed-on-request.t', qq{\$SIG{TERM} = sub { print "not ok 1\\n"; exit 1 };\n$NOTED$PLAN}, $OK );
    is pooled( $limit->($on_request), task( $on_request, stop_on_failure => 1 ) )->{$on_request},
      hash { field stopped => 0; field timed_out => 1; etc },
      'a failure printed after the request to end leaves the deadline as the cause';

    my $loud  = gated( 'failed-over-limit.t', qq{print "1..2\\nnot ok 1\\n", "#" x 100, "\\n";\n$NOTED}, $OK );
    my $clock = ManualClock->new( at => 100, steps => [ ManualClock::after_ready( "$loud.pid", move_by(0.1) ) ] );
    is pooled( $clock, task( $loud, stop_on_failure => 1, output_limit => 20 ) )->{$loud},
      hash { field stopped => 1; field overflowed => 0; field passed => 0; etc },
      'a test that stops at its first failure ends as stopped over its output limit';
};

subtest 'a command reaped before its deadline keeps its result while the supervisor reply is in transit' => sub {
    Capability::has(
        'posix-processes',
        $^O ne 'MSWin32',
        'the POSIX supervisor reports a reaped command on its socket'
    ) or return;
    socketpair my $parent, my $supervisor, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 or die "socketpair: $!";
    my $expect = sub ( $handle, $byte ) {
        die "timed out waiting for $byte\n" unless IO::Select->new($handle)->can_read(3);
        my $count = sysread $handle, my $received, 1;
        die "expected $byte\n" unless $count && $received eq $byte;
        return;
    };
    my $reply   = Test::Mutation::Pool::Posix->can('_reply');
    my $request = Test::Mutation::Pool::Posix->can('request');
    my $send    = Test::Mutation::Pool::Posix->can('_send');
    my $driver  = $$;
    my @requests;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_reply = sub ( $channel, $kind, $requested, $status ) {    ## no critic (Variables::ProtectPrivateVars)
        return $reply->( $channel, $kind, $requested, $status ) if $kind != 1;
        die "the command was not reaped with a clean exit\n" unless $kind == 1 && $requested == 0 && $status == 0;
        syswrite( $supervisor, 'R' ) == 1 or die "announce exit: $!";
        $expect->( $supervisor, 'T' );
        return $reply->( $channel, $kind, $requested, $status );
    };

    # The release leaves the driver after the terminal deadline, so the handoff needs its own bound.
    local *Test::Mutation::Pool::Posix::_send = sub ( $channel, $message ) {                       ## no critic (Variables::ProtectPrivateVars)
        Time::HiRes::sleep(1.05) if $$ == $driver && $message eq 'R';
        return $send->( $channel, $message );
    };

    # The stop request reaches the custodian before the session publishes its result.
    local *Test::Mutation::Pool::Posix::request = sub ( $process, $cause ) {
        push @requests, $cause;
        $request->( $process, $cause );
        syswrite( $parent, 'T' ) == 1 or die "release reply: $!" if $cause eq 'T';
        return;
    };
    my $clock =
      ManualClock->new( steps => [ sub ( $clock, @ ) { $expect->( $parent, 'R' ); return $clock->move(3) } ] );
    my $path = script( 'late-supervisor-reply.t', $PLAN . $OK );
    my $got  = pooled( $clock, task($path) )->{$path};
    is \@requests, ['T'], 'the driver requested a graceful end after the command had exited';
    is $got, hash { field exit => 0; field signal => 0; field timed_out => 0; field passed => 1; etc },
      'the delayed reply reports the original passing result';
};

subtest 'a pending checkpoint leaves a silent test under its deadline' => sub {
    my $late  = gated( 'checkpoint-limit.t', $PLAN, $OK );
    my @queue = ( task($late) );
    my ( @checkpoints, @may_wait, $result );
    my $pending = sub ( $clock, @ ) {
        push @checkpoints, sub ($blocking) { push @may_wait, $blocking ? 1 : 0; return $blocking };
        return $clock->move(0.1);
    };
    my $clock = ManualClock->new( steps => [ $pending, move_by(3), move_by(0.5) ] );
    Test::Mutation::Pool::run(
        jobs        => 1,
        clock       => $clock,
        checkpoints => \@checkpoints,
        next        => sub { shift @queue },
        done        => sub ( $task, $got ) { $result = $got; return },
    );
    is $result->{timed_out}, 1,  'the pool ends the silent test at its deadline';
    is $may_wait[0],         0,  'the first attempt cannot wait while the test is running';
    is $may_wait[-1],        1,  'the checkpoint can wait after the test has ended';
    is \@checkpoints,        [], 'the final checkpoint completes before the pool returns';
};

subtest 'a follow-up waits for its checkpoint before taking the next slot' => sub {
    my $quick = script( 'checkpoint-follow.t', $PLAN . $OK );
    my @queue = map { task( $quick, payload => { name => $_ } ) } qw(first independent);
    my ( @checkpoints, @spawns, @finished, %work );
    Test::Mutation::Pool::run(
        jobs        => 1,
        work        => \%work,
        checkpoints => \@checkpoints,
        next        => sub { shift @queue },
        done        => sub ( $task, $result ) {
            push @finished, $task->{payload}{name};
            return unless $finished[-1] eq 'first';
            push @checkpoints, sub ($may_wait) { push @spawns, $work{spawns}; return @spawns > 1 };
            return task( $quick, payload => { name => 'follow' } );
        },
    );
    is \@spawns,   [ 1, 1 ],                       'no follow-up or fresh task starts before the checkpoint succeeds';
    is \@finished, [qw(first follow independent)], 'the saved follow-up runs before fresh work';
};

subtest 'a task returned with a new checkpoint waits for that checkpoint' => sub {
    my $quick = script( 'checkpoint-next.t', $PLAN . $OK );
    my @queue = ( task($quick) );
    my ( @checkpoints, @spawns, %work );
    my $count = Test::Mutation::Pool::run(
        jobs        => 1,
        work        => \%work,
        checkpoints => \@checkpoints,
        next        => sub {
            my $task = shift @queue or return;
            push @checkpoints, sub ($may_wait) { push @spawns, $work{spawns} || 0; return @spawns > 1 };
            return $task;
        },
        done => sub { return },
    );
    is \@spawns, [ 0, 0 ], 'the pool waits before spawning a newly supplied task';
    is $count,   1,        'the deferred task runs once';
};

subtest 'draining more data does not retry a busy database at the same instant' => sub {
    my $noisy = script( 'checkpoint-output.t', 'print STDERR "x" x 2_000_000; print "1..1\nok 1\n";' );
    my @queue = ( task( $noisy, output_limit => 3_000_000 ) );
    my ( @checkpoints, @attempts, $result );
    my $pending = sub ( $clock, @ ) {
        push @checkpoints, sub ($may_wait) { push @attempts, $clock->now if !$may_wait; return $may_wait };
        return 1;
    };
    my $while_running = sub {
        die "the pool waited after the last task finished with a writable checkpoint\n" if defined $result;
        return 0;
    };
    my $clock = ManualClock->new( steps => [ $pending, $while_running ] );
    Test::Mutation::Pool::run(
        jobs        => 1,
        clock       => $clock,
        checkpoints => \@checkpoints,
        next        => sub { shift @queue },
        done        => sub ( $task, $got ) { $result = $got; return },
    );
    is $result->{passed}, 1,   'the noisy test finishes while the checkpoint is pending';
    is \@attempts,        [0], 'all reads at the same instant share one write attempt';
    is \@checkpoints,     [],  'the pool saves the checkpoint before returning';
};

subtest 'a test that ignores the request to end meets force when its grace ends and no earlier' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'POSIX TERM precedes the forced end of a process group' )
      or return;
    my $deaf = qq{\$SIG{TERM} = 'IGNORE';\n$NOTED$PLAN};

    # The patient notes the request it ignores, and the step releases it only then.
    # A supervisor that reads the request late would otherwise find the test already ended and report no request.
    my $noting =
      qq{\$SIG{TERM} = sub { open my \$term, '>', "\$0.term"; print {\$term} 1; close \$term };\n$NOTED$PLAN};
    my $termination = Test::Mutation::Pool::Posix->can('_termination_request');
    for my $case ( [ 0, 'at once' ], [ 0.3, 'late' ] ) {
        my ( $delay, $timing ) = @$case;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::_termination_request = sub (@request) {    ## no critic (Variables::ProtectPrivateVars)
            Time::HiRes::sleep($delay);
            return $termination->(@request);
        };
        my $patient = gated( "within-grace-$delay.t", $noting, $OK );
        my $clock   = ManualClock->new(
            at    => 100,
            steps => [
                ManualClock::after_ready( "$patient.pid", move_by(3) ),
                ManualClock::after_ready(
                    "$patient.term", sub ( $clock, @ ) { $clock->move(0.25); open_gate($patient) }
                )
            ]
        );
        is pooled( $clock, task($patient) )->{$patient}, hash { field timed_out => 1; field signal => 0; etc },
          "a quarter of a second into the grace the test ends on its own when its supervisor reads the request $timing";
        is [ $clock->asked->@[ 0, 1 ] ], [ 3, 0.5 ], 'the wait after the request lasts for the grace';
    }

    my $stubborn = gated( 'after-grace.t', $deaf, $OK );
    my $clock =
      ManualClock->new( at => 100, steps => [ ManualClock::after_ready( "$stubborn.pid", move_by(3) ), move_by(0.5) ] );
    is pooled( $clock, task($stubborn) )->{$stubborn}, hash { field timed_out => 1; field signal => 9; etc },
      'at the end of the grace the pool kills it';
};

subtest 'a supervisor that never answers the force ends the pool at its own deadline' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'POSIX force reaches the command through its supervisor' )
      or return;

    # The descendant ignores TERM as the command does, and it leaves the output pipes to the command.
    my $descendant = <<'PERL';
my $descendant = fork // die "fork descendant: $!";
if (!$descendant) {
    close STDOUT;
    close STDERR;
    alarm 30;
    select undef, undef, undef, 0.05 while 1;
}
open my $child, '>', "$0.child" or die "record descendant: $!";
print {$child} $descendant;
close $child;
PERL
    my $silent = gated(
        'unanswered-force.t',
        qq{\$SIG{TERM} = 'IGNORE';\n$descendant$NOTED$PLAN},
        qq{print "# still running\\n";\nsleep 30;\n}
    );
    my $request = Test::Mutation::Pool::Posix->can('request');
    my @lost;
    no warnings 'redefine';

    # The force never reaches the supervisor, so only the deadline of the pool can end the test.
    local *Test::Mutation::Pool::Posix::request = sub ( $process, $cause ) {
        return push @lost, $cause if $cause eq 'K';
        return $request->( $process, $cause );
    };

    # Output a quarter of a second before the deadline wakes the pool once without ending the test.
    my $clock = ManualClock->new(
        at    => 100,
        steps => [
            ManualClock::after_ready( "$silent.pid", move_by(3) ),        move_by(0.5),
            sub ( $clock, @ ) { $clock->move(4.75); open_gate($silent) }, move_by(0.25)
        ]
    );
    my $error = dies { pooled( $clock, task($silent) ) };

    is $error, object { call id => 'process-wait-failed' }, 'the unanswered force ends the pool with a typed failure';
    is \@lost, ['K'],                                       'the pool forces the test once';
    is [ $clock->asked->@[ 0 .. 3 ] ], [ 3, 0.5, 5, 0.25 ], 'the pool waits five seconds for the forced test to end';
    ok ended($silent), 'the abandoned supervisor stopped its command';
    my $child = eval { read_pid("$silent.child") };
    ok defined $child && exited_soon($child), 'the abandoned supervisor stopped the descendant of its command';

    # A failed check still ends the descendant, so it can't outlive the test.
    kill 'KILL', $child if defined $child && !has_exited($child);
};

subtest 'the pool reads a pipe that a process outside the group holds for a second after the end of the test' => sub {
    Capability::has(
        'posix-processes',
        $^O ne 'MSWin32',
        'a POSIX descendant can hold a pipe outside its process group'
    ) or return;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Linux::adopt = sub { return 0 };
    my $code = <<'PERL';
my $writer = fork // die "fork pipe writer: $!";
if (!$writer) {
    alarm 30;
    open my $out, '>', "$0.child";
    print {$out} $$;
    close $out;
    select undef, undef, undef, 0.01 while -e $0 && !-e "$0.gate";
    print "# late\n" if -e "$0.gate";
    exit 0;
}
setpgrp $writer, $writer or die "set pipe writer group: $!";
select undef, undef, undef, 0.01 until -s "$0.child";
print "1..1\nok 1\n";
PERL

    # The drain is the one wait of a second, since the time limit leaves the other waits five seconds.
    my $held  = script( 'held.t', $code );
    my $clock = ManualClock->new(
        at    => 100,
        steps => [
            sub ( $clock, $seconds, @ ) {
                return 0 if $seconds != 1;
                $clock->move(0.75);
                return open_gate($held);
            }
        ]
    );
    is pooled( $clock, task( $held, timeout => 20 ) )->{$held}{output}, "1..1\nok 1\n# late\n",
      'three quarters of a second into the drain the late line arrives';

    my $lost = script( 'lost.t', $code );
    $clock =
      ManualClock->new( at => 100, steps => [ sub ( $clock, $seconds, @ ) { $seconds == 1 && $clock->move(1) } ] );
    is pooled( $clock, task( $lost, timeout => 20 ) )->{$lost}{output}, "1..1\nok 1\n",
      'at the end of the drain the pool reads no more';
    is $clock->untaken, 0, 'the end of the test woke the pool before its pipes closed';
    release_script($lost);
};

# The test prints nothing, and a process outside its group holds its pipes, so only the terminal frame can wake the pool.
subtest 'the terminal frame wakes a pool while another process holds the command pipes' => sub {
    Capability::has(
        'posix-processes',
        $^O ne 'MSWin32',
        'the POSIX controller wakes the pool while another process holds the command pipes'
    ) or return;
    no warnings 'redefine';
    local *Test::Mutation::Pool::Linux::adopt = sub { return 0 };
    my $code = <<'PERL';
my $writer = fork // die "fork pipe writer: $!";
if (!$writer) {
    alarm 30;
    select undef, undef, undef, 0.01 while -e $0 && !-e "$0.late";
    print "1..1\nok 1\n" if -e "$0.late";
    exit 0;
}
setpgrp $writer, $writer or die "set pipe writer group: $!";
PERL
    my $path  = gated( 'held-end.t', $code . $NOTED, "exit 0;\n" );
    my $clock = ManualClock->new(
        at    => 100,
        steps => [
            sub (@) { open_gate($path) && ended($path) },
            sub ( $clock, $seconds, @ ) {
                return 0 if $seconds != 1;
                open my $late, '>', "$path.late" or die "open: $!";
                return 1;
            },
        ]
    );
    is pooled( $clock, task( $path, timeout => 20 ) )->{$path},
      hash { field passed => 1; field output => "1..1\nok 1\n"; etc },
      'the pool reaps the test and reads the pipes until the other process ends';
};

# The callback of the quick test holds the pool until the watched test ended, and the clock then passes its deadline.
subtest 'a test that ended within its time limit keeps its result when the pool looks after the limit' => sub {
    my $quick   = script( 'quick.t', $PLAN . $OK );
    my $watched = gated( 'watched.t', $NOTED . $PLAN, $OK );
    my $clock   = ManualClock->new(
        at    => 100,
        steps => [ sub ( $clock, @ ) { -e "$watched.gate" && $clock->move(2) } ]
    );
    my $results = pooled(
        $clock,
        task( $quick,   payload => { after => sub { open_gate($watched) && ended($watched) } } ),
        task( $watched, timeout => 1.5 )
    );
    is $results->{$watched}, hash { field timed_out => 0; field passed => 1; field duration => 2; etc },
      'the test that ended on its own has its own result';
};

subtest 'the duration of a test is the time of the clock from its start to its end' => sub {
    my $path  = gated( 'timed.t', $PLAN, $OK );
    my $clock = ManualClock->new( at => 100, steps => [ sub ( $clock, @ ) { $clock->move(1.25); open_gate($path) } ] );
    is pooled( $clock, task($path) )->{$path}{duration}, 1.25, 'one and a quarter seconds';
};

subtest 'each wait lasts until the nearest deadline, and five seconds at most' => sub {
    my ( $near, $far ) = map { gated( "$_.t", $PLAN, $OK ) } qw(near far);
    my $clock = ManualClock->new( at => 100, steps => [ sub (@) { open_gate($near) && open_gate($far) } ] );
    pooled( $clock, task( $far, timeout => 4 ), task( $near, timeout => 2 ) );
    is $clock->asked->[0], 2, 'the nearer of two deadlines';

    my $distant = gated( 'distant.t', $PLAN, $OK );
    $clock = ManualClock->new( at => 100, steps => [ sub (@) { open_gate($distant) } ] );
    pooled( $clock, task( $distant, timeout => 600 ) );
    is $clock->asked->[0], 5, 'a far deadline leaves a wait of five seconds';
};

subtest 'a signal ends the wait at once and leaves the tests their grace, then force' => sub {
    Capability::has(
        'posix-processes',
        $^O ne 'MSWin32',
        'POSIX TERM provides a grace period before group termination'
    ) or return;
    my $code   = qq{\$SIG{TERM} = 'IGNORE';\nopen my \$pid, '>', "\$0.pid";\nprint {\$pid} \$\$;\nclose \$pid;\n};
    my $after  = qq{open my \$out, '>', "\$0.passed";\nclose \$out;\n};
    my $exited = sub ($path) { return has_exited( read_pid("$path.pid") ) };
    my $wait   = Test::Mutation::Pool::Posix->can('_wait');
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_wait = sub ( $pid, $flags ) {    ## no critic (Variables::ProtectPrivateVars)
        my ( $waited, $status ) = $wait->( $pid, $flags );
        if ( $waited == $pid ) {
            open my $out, '>', "$dir/reaped-$pid" or die "record wait: $!";
            print {$out} "$status\n" or die "write wait: $!";
            close $out               or die "close wait: $!";
        }
        return ( $waited, $status );
    };
    my $status = sub ($path) {
        my $pid = read_pid("$path.pid");
        open my $in, '<', "$dir/reaped-$pid" or return;
        return scalar readline $in;
    };
    my $signal = sub ($path) {
        return ManualClock::after_ready(
            "$path.pid",
            sub (@) {
                is $exited->($path), 0, 'the supervised command is alive before the interruption';
                kill 'TERM', $$;
                return 1;
            }
        );
    };

    my $patient = gated( 'interrupted-patient.t', $code, $after );
    my $clock   = ManualClock->new(
        at    => 100,
        steps => [ $signal->($patient), sub ( $clock, @ ) { $clock->move(0.25); open_gate($patient) } ]
    );
    my $error = dies { pooled( $clock, task( $patient, timeout => 20 ) ) };
    is $error && $error->can('signal') ? $error->signal : $error, 'TERM', 'the pool ends with the signal';
    ok -e "$patient.passed", 'a test that ends a quarter of a second into the grace ends on its own';
    is [ $clock->asked->@[ 0, 1 ] ], [ 5, 0.5 ], 'the end of the pool waits for the grace';
    is $exited->($patient),          1,          "the patient command has exited";
    is $status->($patient),          "0\n",      'its supervisor reaped its clean exit';

    my $stubborn = gated( 'interrupted-stubborn.t', $code, $after );
    $clock =
      ManualClock->new( at => 100, steps => [ $signal->($stubborn), move_by(0.5) ] );
    $error = dies { pooled( $clock, task( $stubborn, timeout => 20 ) ) };
    is $error && $error->can('signal') ? $error->signal : $error, 'TERM', 'the pool ends with the signal';
    ok !-e "$stubborn.passed", 'a test that is still running when the grace ends is killed';
    is $exited->($stubborn), 1,     "the stubborn command has exited";
    is $status->($stubborn), "9\n", 'its supervisor reaped its signal termination';
};

subtest 'the time limit of a retried test counts from its last startup attempt' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'the POSIX pool retries a supervisor startup' ) or return;
    my $retried  = script( 'retried-limit.t', $PLAN . $OK );
    my $clock    = ManualClock->new( at => 100 );
    my $start    = Test::Mutation::Pool::Posix->can('start');
    my $attempts = 0;
    no warnings 'redefine';

    # The first startup takes longer than the time limit of the test, and then fails before it releases the command.
    local *Test::Mutation::Pool::Posix::start = sub (@args) {
        return $start->(@args) if $attempts++;
        $clock->move(10);
        return Test::Mutation::Error::raise( 'process-unstartable', reason => 'an injected startup failure' );
    };
    my $result;
    my $error = dies { $result = pooled( $clock, task( $retried, timeout => 5 ) )->{$retried} };

    is $error,    undef, 'the retried test ends within its time limit';
    is $attempts, 2,     'the pool starts the test again after the failed startup';
    is $result, hash { field timed_out => 0; field passed => 1; field duration => 0; etc },
      'the time limit and the duration count from the last attempt';
};

subtest 'a startup that keeps failing before START ends the pool after three attempts' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'the POSIX pool retries a supervisor startup' ) or return;
    my $script   = script( 'unstartable.t', $PLAN . $OK );
    my $attempts = 0;
    no warnings 'redefine';

    # The injected failure changes after more attempts than the pool makes, so a retry without an end fails instead of hanging.
    local *Test::Mutation::Pool::Posix::start = sub (@) {
        die "an unbounded retry\n" if ++$attempts > 10;
        return Test::Mutation::Error::raise( 'process-unstartable', reason => 'an injected startup failure' );
    };
    my $error = dies { pooled( ManualClock->new( at => 100 ), task( $script, timeout => 5 ) ) };
    is $error && ref $error ? $error->id : $error, 'process-unstartable', 'the last startup failure reaches the caller';
    is $attempts,                                  3,                     'the pool starts the test three times';
};

subtest 'a startup failure other than an unstartable process ends the pool without a retry' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'the POSIX pool retries a supervisor startup' ) or return;
    my $plain  = "an injected plain failure\n";
    my $other  = dies { Test::Mutation::Error::raise( 'pipe-unopenable', reason => 'an injected typed failure' ) };
    my $script = script( 'unretried.t', $PLAN . $OK );
    for my $failure ( [ 'a typed error of another kind', $other ], [ 'an untyped error', $plain ] ) {
        my ( $name, $raised ) = $failure->@*;
        my $attempts = 0;
        no warnings 'redefine';
        local *Test::Mutation::Pool::Posix::start = sub (@) { $attempts++; die $raised };
        my $error = dies { pooled( ManualClock->new( at => 100 ), task( $script, timeout => 5 ) ) };
        is $error,    $raised, "$name reaches the caller as it was raised";
        is $attempts, 1,       "the pool starts the test once after $name";
    }
};

subtest 'the end of the pool waits for the frame of a forced test while its session cleans up' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'POSIX sessions publish their frame after their cleanup' )
      or return;
    my $stubborn = gated( 'held-cleanup.t', qq{\$SIG{TERM} = 'IGNORE';\n$NOTED$PLAN}, $OK );
    my $released = "$dir/held-cleanup.released";
    my $finished = Test::Mutation::Pool::Posix->can('_command_finished');
    no warnings 'redefine';

    # The session holds its terminal frame after the reap of the command, as a slow cleanup of descendants does.
    local *Test::Mutation::Pool::Posix::_command_finished = sub (@args) {    ## no critic (Variables::ProtectPrivateVars)
        Time::HiRes::sleep(0.01) until -e $released;
        return $finished->(@args);
    };
    my $release = sub (@) {
        open my $handle, '>', $released or die "release the cleanup: $!";
        close $handle or die "close the cleanup release: $!";
        return 1;
    };
    my $clock = ManualClock->new(
        at    => 100,
        steps => [
            ManualClock::after_ready( "$stubborn.pid", sub (@) { kill 'TERM', $$; return 1 } ), move_by(0.5), $release
        ]
    );
    my $error = dies { pooled( $clock, task( $stubborn, timeout => 20 ) ) };

    is $error && $error->can('signal') ? $error->signal : $error, 'TERM',
      'the pool ends with the signal and not with a failed terminal read';
    is [ $clock->asked->@[ 0 .. 2 ] ], [ 5, 0.5, 5 ],
      'after the force the pool waits up to the force time for the frame';
    ok ended($stubborn), 'the forced command has exited';
};

done_testing;

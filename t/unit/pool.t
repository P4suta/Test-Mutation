use v5.36;
use Test2::V0;
use B           ();
use Cwd         ();
use Digest::SHA ();
use File::Temp  ();
use POSIX       ();
use Time::HiRes ();
use lib 't/lib';
use BoundedOutput;
use Capability;
use ManualClock;
use FixtureProcess qw(has_exited read_pid release_script);
use Test::Mutation::Pool;

my $dir = File::Temp::tempdir( CLEANUP => 1 );

# A broken pool may leave a test script behind, so each script ends on its own after a while.
my $OWN_END = "alarm 90;\nbinmode STDOUT;\nbinmode STDERR;\n";
my ( $abrupt_exit, $abrupt_signal, $terminate ) =
  $^O eq 'MSWin32'
  ? (
    37, 0,
    q{use Win32 (); use Win32::Process (); Win32::Process::Open(my $self, Win32::GetCurrentProcessId(), 0) or die $!; $self->Kill(37) or die $!;}
  )
  : ( 0, 15, q{kill 'TERM', $$; sleep 5;} );

sub script ( $name, $code ) {
    my $path = "$dir/$name";
    open my $handle, '>', $path or die "open $path: $!";
    print {$handle} $OWN_END, $code or die "print $path: $!";
    close $handle or die "close $path: $!";
    return $path;
}

sub task ( $path, %fields ) {
    return {
        command         => [ $^X, $path ],
        env             => {},
        cwd             => $dir,
        timeout         => 20,
        output_limit    => 10_000_000,
        stop_on_failure => 0,
        %fields,
    };
}

sub run_one ( $path, %fields ) {
    my $clock = delete $fields{clock};
    my $result;
    Test::Mutation::Pool::run(
        jobs => 1,
        next => do {
            my @queue = ( task( $path, %fields ) );
            sub { shift @queue }
        },
        done => sub ( $task, $got ) { $result = $got; return },
        ( $clock ? ( clock => $clock ) : () ),
    );
    return $result;
}

subtest 'a passing test' => sub {
    my $result = run_one( script( 'pass.t', qq{print "1..2\\nok 1\\nok 2\\n";\n} ) );
    is $result, hash { field passed => 1; field exit => 0; field timed_out => 0; field stopped => 0; etc }, 'result';
    is $result->{output}, "1..2\nok 1\nok 2\n", 'the output is captured';
};

subtest 'a failing test and a nonzero exit' => sub {
    is run_one( script( 'fail.t', qq{print "1..1\\nnot ok 1\\n";\n} ) ),
      hash { field passed => 0; field early => 1; field exit => 0; etc }, 'a failed assertion';
    is run_one( script( 'exit.t', qq{print "1..1\\nok 1\\n"; exit 3;\n} ) ),
      hash { field passed => 0; field early => 0; field exit => 3; etc }, 'a nonzero exit status';
    is run_one( script( 'partial.t', q{$| = 1; print "1..1\nok 1"; exit 0;} ) ),
      hash { field passed => 1; etc }, 'a last line without a line feed is read';
    is run_one( script( 'partial-fail.t', q{$| = 1; print "1..1\nnot ok 1"; exit 0;} ) ),
      hash { field passed => 0; field early => 1; etc }, 'a failure without a line feed is a failure of the stream';
    is run_one( script( 'signal.t', q{$| = 1; print "1..1\nok 1\n";} . $terminate ) ),
      hash { field passed => 0; field early => 0; field exit => $abrupt_exit; field signal => $abrupt_signal; etc },
      'the result records the abrupt end of the process';
};

subtest 'the stream may ask to ignore the end of its process, as under prove' => sub {
    my $stream = q{$| = 1; print "TAP version 13\npragma +ignore_exit\n1..1\nok 1\n";};
    is run_one( script( 'ignored-exit.t', "$stream exit 3;" ) ),
      hash { field passed => 1; field exit => 3; etc }, 'a nonzero exit status passes';
    is run_one( script( 'ignored-signal.t', $stream . $terminate ) ),
      hash { field passed => 1; field exit => $abrupt_exit; field signal => $abrupt_signal; etc },
      'the stream can pass after abrupt termination';
    is run_one( script( 'ignored-limit.t', "$stream sleep 30;" ), timeout => 0.5 ),
      hash { field passed => 0; field timed_out => 1; etc }, 'a test that the pool ended at its time limit fails';
};

subtest 'the environment and the working directory reach the test' => sub {
    local $ENV{TEST_MUTATION_POOL_REMOVED} = 'present';
    my $path = script( 'env.t',
        q{use Cwd; print "$ENV{TEST_MUTATION_POOL_ADDED}|", ( $ENV{TEST_MUTATION_POOL_REMOVED} // 'gone' ), '|', getcwd(), "\n";}
    );
    my $result = run_one( $path, env => { TEST_MUTATION_POOL_ADDED => 'added', TEST_MUTATION_POOL_REMOVED => undef } );
    is $result->{output}, 'added|gone|' . Cwd::abs_path($dir) . "\n",
      'variables are set and removed, and the directory is changed';
};

subtest 'standard error reaches the result apart from the TAP stream' => sub {
    my $path   = script( 'stderr.t', qq{print STDERR "not ok 1 - a diagnostic\\n"; print "1..1\\nok 1\\n";\n} );
    my $result = run_one($path);
    is [ $result->@{qw(output errors passed)} ], [ "1..1\nok 1\n", "not ok 1 - a diagnostic\n", 1 ],
      'each stream in its place, and standard error is no part of the TAP stream';
    is $result->{digest}, Digest::SHA::sha256_hex("1..1\nok 1\n"), 'nor of the digest';
    ok !-e "$path.err", 'and no file holds it';
};

subtest 'a time limit ends the test and its children' => sub {
    my $marker = "$dir/child-alive";
    my $path   = script( 'hang.t', <<"PERL" );
\$| = 1;
print "1..1\\n";
if ( !fork ) { sleep 2; open my \$out, '>', ${\ B::perlstring($marker) }; exit 0 }
sleep 30;
PERL
    my $started = Time::HiRes::time();
    my $result  = run_one( $path, timeout => 0.5 );
    my $elapsed = Time::HiRes::time() - $started;
    is $result, hash { field timed_out => 1; field passed => 0; etc }, 'the result reports the time limit';
    ok $elapsed < 5, 'the pool does not wait for the hanging test';
    sleep 3;
    ok !-e $marker, 'the child of the test was ended with it';
};

subtest 'a test gets a chance to clean up before it is ended' => sub {
    my $path = script( 'graceful.t', <<'PERL' );
$SIG{TERM} = sub { open my $out, '>', "$0.cleaned" or die $!; close $out or die $!; exit 0 };
open my $ready, '>', "$0.ready" or die $!;
print {$ready} "ready\n" or die $!;
close $ready or die $!;
$| = 1;
print "1..1\n";
select undef, undef, undef, 0.05 for 1 .. 600;
PERL
    my $clock = ManualClock->new(
        steps => [ ManualClock::after_ready( "$path.ready", sub ( $clock, @ ) { $clock->move(0.5) } ) ] );
    my $result = run_one( $path, timeout => 0.5, clock => $clock );
    is -e "$path.cleaned" ? 1 : 0, $^O eq 'MSWin32' ? 0 : 1, 'only POSIX TERM runs the cleanup handler';
    is $result->{timed_out},       1,                        'the result reports the time limit';

    my $stubborn = script( 'stubborn.t', q{$| = 1; $SIG{TERM} = 'IGNORE'; print "1..1\n"; sleep 30;} );
    my $started  = Time::HiRes::time();
    is run_one( $stubborn, timeout => 0.5 )->{timed_out}, 1, 'a test that ignores TERM is ended';
    ok Time::HiRes::time() - $started < 5, 'without waiting for it';
};

subtest 'stop_on_failure ends the test at the first failure' => sub {
    my $path    = script( 'slow-fail.t', qq{\$| = 1; print "1..2\\nnot ok 1\\n"; sleep 30; print "ok 2\\n";\n} );
    my $started = Time::HiRes::time();
    my $result  = run_one( $path, stop_on_failure => 1 );
    ok Time::HiRes::time() - $started < 5, 'the pool does not wait for the rest of the test';
    is $result, hash { field stopped => 1; field passed => 0; field timed_out => 0; etc },
      'the result reports the early stop';

    my $todo = script( 'todo.t', qq{\$| = 1; print "1..2\\nnot ok 1 # TODO later\\nok 2\\n";\n} );
    is run_one( $todo, stop_on_failure => 1 ), hash { field stopped => 0; field passed => 1; etc },
      'a TODO failure does not stop the test';
};

# A line beyond the bound of the TAP reader leaves the verdict unknown, so the test ends as over its output limit.
subtest 'a line beyond the bound of the TAP reader ends the test as overflowed' => sub {
    my $bytes   = Test::Mutation::Tap::held_bytes() + 1;
    my $endless = script( 'endless-line.t', qq{\$| = 1; print "1..1\\n", "x" x $bytes; sleep 30;\n} );
    my $started = Time::HiRes::time();
    is run_one( $endless, output_limit => 1_000_000_000, tap_verdict => 1 ),
      hash { field overflowed => 1; field passed => 0; etc },
      'a test that keeps printing one line meets the output limit';
    ok Time::HiRes::time() - $started < 10, 'without waiting for it';

    my $ended = script( 'ended-line.t', qq{print "1..1\\nok 1 - ", "x" x $bytes, "\\n";\n} );
    is run_one( $ended, tap_verdict => 1 ), hash { field overflowed => 1; field passed => 0; field exit => 0; etc },
      'a test that ended before the pool looked still has an unknown verdict';

    my $failed = script( 'failed-line.t', qq{\$| = 1; print "1..2\\nnot ok 1\\n", "x" x $bytes; sleep 30;\n} );
    is run_one( $failed, stop_on_failure => 1, tap_verdict => 1 ),
      hash { field stopped => 1; field overflowed => 0; etc },
      'a failure read before the line still stops the test';

    # A compiler prints deparsed code, and a long literal deparses to one long line.
    is run_one($ended), hash { field overflowed => 0; field timed_out => 0; field exit => 0; etc },
      'a command without a TAP verdict keeps its own end after a long line';
};

subtest 'a command that cannot start fails' => sub {
    my $result;
    Test::Mutation::Pool::run(
        jobs => 1,
        next => do {
            my @queue = ( { task('x')->%*, command => ["$dir/no-such-program"] } );
            sub { shift @queue }
        },
        done => sub ( $task, $got ) { $result = $got; return },
    );
    is $result, hash { field passed => 0; field exit => 127; etc }, 'exit status 127';
};

subtest 'four tasks overlap and a follow-up runs to completion' => sub {
    my $path = script( 'together.t', <<'PERL' );
open my $ready, '>', "$0.ready.$ENV{POOL_SLOT}" or die $!;
close $ready or die $!;
select undef, undef, undef, 0.01 while grep { !-e "$0.ready.$_" } 1 .. 4;
print "1..1\nok 1\n";
PERL
    my @queue = map { task( $path, env => { POOL_SLOT => $_ }, payload => { name => "first-$_" } ) } 1 .. 4;
    my ( @order, @passed );
    my $count = Test::Mutation::Pool::run(
        jobs => 4,
        next => sub { shift @queue },
        done => sub ( $task, $result ) {
            push @order,  $task->{payload}{name};
            push @passed, $result->{passed};
            return task( script( 'quick.t', qq{print "1..1\\nok 1\\n";\n} ), payload => { name => 'follow-up' } )
              if $task->{payload}{name} eq 'first-1';
            return;
        },
    );
    is $count,   5,           'every task ran';
    is \@passed, [ (1) x 5 ], 'the first four tasks all reached the barrier before any could finish';
    is scalar( grep { $_ eq 'follow-up' } @order ), 1, 'the follow-up task ran';
};

subtest 'no more tasks run side by side than the jobs allow' => sub {
    my $running = "$dir/running";
    mkdir $running or die "mkdir: $!";
    my $path = script( 'crowd.t', <<'PERL' );
$| = 1;
open my $mark, '>', "running/$$" or die "mark: $!";
close $mark;
select undef, undef, undef, 0.3;
my @present = glob 'running/*';
print "1..1\n", ( @present <= 2 ? 'ok' : 'not ok' ), " 1 - @{[ scalar @present ]} running\n";
unlink "running/$$";
PERL
    my @queue  = map { task($path) } 1 .. 6;
    my @passed = ();
    Test::Mutation::Pool::run(
        jobs => 2,
        next => sub { shift @queue },
        done => sub ( $task, $result ) { push @passed, $result->{passed}; return },
    );
    is \@passed, [ (1) x 6 ], 'every task saw at most two tasks running';
};

subtest 'the captured output keeps its end when a test prints a lot' => sub {
    my $path =
      script( 'chatty.t', q{print "# filler line number $_\n" for 1 .. 20_000; print "1..1\nok 1 - last line\n";} );
    my $result = run_one($path);
    is $result->{passed},           1,       'the test stream is read in full';
    is length( $result->{output} ), 262_144, 'the captured output stops at its limit';
    like $result->{output}, qr/ok 1 - last line\n\z/, 'and keeps the end of the stream';

    my $short = run_one( script( 'short.t', qq{print "1..1\\n"; print "ok 1\\n";\n} ) );
    is $short->{output}, "1..1\nok 1\n", 'a short stream is captured whole';

    my $warns = run_one(
        script(
            'warns.t', q{print STDERR "# warning number $_\n" for 1 .. 20_000; print STDERR "the last warning\n";}
        )
    );
    is length( $warns->{errors} ), 262_144, 'standard error stops at the same limit';
    like $warns->{errors}, qr/the last warning\n\z/, 'and keeps its end too';
};

# The stream passes and asks to ignore the end of its process, so the limit alone fails the test.
subtest 'a test that prints without end is stopped at its output limit' => sub {
    my %stream = ( output => 'STDOUT', errors => 'STDERR' );
    my $passes = q{$| = 1; print "TAP version 13\npragma +ignore_exit\n1..1\nok 1\n";};
    for my $name ( sort keys %stream ) {
        my $path = script( "endless-$name.t", qq{$passes print $stream{$name} '#' . ( 'x' x 1000 ) . "\\n" while 1;} );
        my $started = Time::HiRes::time();
        my $result  = run_one( $path, output_limit => 1_000_000 );
        is $result, hash {
            field overflowed => 1;
            field timed_out  => 0;
            field stopped    => 0;
            field passed     => 0;
            field signal     => $^O eq 'MSWin32' ? 0 : 15;
            etc
        }, "a test that fills its $stream{$name} is ended";
        is length( $result->{$name} ), 262_144, 'the end of the stream is kept';
        ok Time::HiRes::time() - $started < 15, 'long before its time limit';
    }
};

# The test prints and closes both streams before its gate, so the step opens the gate once the pool read all of it.
subtest 'the output limit counts the bytes of both streams together' => sub {
    my $code = <<'PERL';
$| = 1;
print STDOUT 'o' x 150_000;
print STDERR 'e' x %d;
close STDOUT;
close STDERR;
select undef, undef, undef, 0.01 until -e "$0.gate";
PERL
    my $limit    = 300_000;
    my $controls = $^O eq 'MSWin32' ? 1 : 2;
    for my $case ( [ 'at', 150_000, 0, 0 ], [ 'past', 150_001, 1, $^O eq 'MSWin32' ? 0 : 15 ] ) {
        my ( $name, $errors, $overflowed, $signal ) = $case->@*;
        my $path  = script( "$name-limit.t", sprintf $code, $errors );
        my $clock = ManualClock->new(
            steps => [
                sub ( $clock, $seconds, $select ) {
                    return 0 if $select->count > $controls;
                    open my $gate, '>', "$path.gate" or die "open: $!";
                    return 1;
                }
            ]
        );
        my $result = run_one( $path, output_limit => $limit, clock => $clock );
        is [ $result->@{qw(overflowed signal)} ], [ $overflowed, $signal ],
          "$name the limit the test is " . ( $overflowed ? 'ended' : 'left alone' );
        is length( $result->{output} ) + length( $result->{errors} ), 150_000 + $errors, 'the pool read every byte';
    }
};

subtest 'the result carries a digest of the whole output' => sub {
    my $text = join q{}, ( map { "# filler line number $_\n" } 1 .. 20_000 ), "1..1\nok 1 - last line\n";
    my $path =
      script( 'loud.t', q{print "# filler line number $_\n" for 1 .. 20_000; print "1..1\nok 1 - last line\n";} );
    is run_one($path)->{digest}, Digest::SHA::sha256_hex($text),
      'the digest covers the output beyond the capture limit';
    isnt run_one( script( 'quiet.t', qq{print "1..1\\nok 1\\n";\n} ) )->{digest}, Digest::SHA::sha256_hex($text),
      'a different output has a different digest';
};

sub wait_for (@paths) {
    for ( 1 .. 100 ) {
        return 1 if !grep { !-s } @paths;
        Time::HiRes::sleep(0.05);
    }
    return 0;
}

# A container without an init process never reaps an orphan, so a process that ended can stay in the table.
sub gone ($pid) {
    for ( 1 .. 60 ) {
        return 1 if has_exited($pid);
        Time::HiRes::sleep(0.05);
    }
    return 0;
}

subtest 'a signal ends the polite tasks, the stubborn tasks, and their children' => sub {
    Capability::has(
        'posix-processes',
        $^O ne 'MSWin32',
        'POSIX signals and process groups provide the graceful shutdown'
    ) or return;
    my $note   = q{open my $out, '>', "$0.pid"; print {$out} $$; close $out;};
    my $polite = script( 'polite.t',
        qq{\$SIG{TERM} = sub { open my \$out, '>', "\$0.cleaned"; print {\$out} 1; close \$out; exit 0 };\n$note select undef, undef, undef, 0.05 for 1 .. 600;}
    );
    my $stubborn = script( 'deaf.t', qq{\$SIG{TERM} = 'IGNORE';\n$note sleep 30;} );
    my $family   = script( 'family.t',
        qq{if ( !fork ) { open my \$out, '>', "\$0.child"; print {\$out} \$\$; close \$out; sleep 30; exit 0 }\n$note sleep 30;}
    );
    my $loose = script( 'loose.t', <<'PERL' );
if ( !fork ) {
    setpgrp 0, 0 or die $!;
    open my $out, '>', "$0.child" or die $!;
    print {$out} $$;
    close $out or die $!;
    select undef, undef, undef, 0.01 while -e $0;
    exit 0;
}
open my $out, '>', "$0.pid" or die $!;
print {$out} $$;
close $out or die $!;
sleep 30;
PERL

    pipe my $read, my $write or die "pipe: $!";
    my $runner = fork;
    die "fork: $!" if !defined $runner;
    if ( !$runner ) {
        close $read;
        my @queue = map { task($_) } $polite, $stubborn, $family, $loose;
        my $ended = eval {
            Test::Mutation::Pool::run( jobs => 4, next => sub { shift @queue }, done => sub { return } );
            1;
        };
        my $error = $@;
        my $alive = kill 0, read_pid("$stubborn.pid");
        print {$write} $ended ? 'completed' : ref $error ? $error->signal : "died: $error", " $alive\n";
        close $write;
        POSIX::_exit(0);
    }
    close $write;
    ok wait_for( "$polite.pid", "$stubborn.pid", "$family.pid", "$family.child", "$loose.pid", "$loose.child" ),
      'the tasks started';
    my $started = Time::HiRes::time();
    kill 'TERM', $runner;
    my $report  = readline $read;
    my $elapsed = Time::HiRes::time() - $started;
    waitpid $runner, 0;

    is $report, "TERM 0\n", 'the pool raises the signal after every task is reaped';
    ok -s "$polite.cleaned",              'a task that handles the signal cleans up';
    ok $elapsed < 10,                     'the pool does not wait for the tasks to finish on their own';
    ok gone( read_pid("$family.child") ), 'the child of a task is ended';
    my $escaped = read_pid("$loose.child");
    ok !has_exited($escaped), 'a descendant outside the process group receives no signal' if $^O ne 'linux';
    release_script($loose);
    ok gone($escaped), 'the escaped descendant ends when its own fixture releases it';
};

subtest 'a forced end works and stays quiet without the ps command' => sub {
    my $empty = "$dir/empty";
    mkdir $empty or die "mkdir: $!";
    my $path    = script( 'no-ps.t', q{$| = 1; print "1..1\n"; sleep 30;} );
    my $capture = BoundedOutput->new( limit => 4_194_304 );
    my ( $output, $errors ) = $capture->handles;
    my $result = do {
        local *STDOUT    = $output;
        local *STDERR    = $errors;
        local $ENV{PATH} = $empty;
        run_one( $path, timeout => 0.5 );
    };
    is $result->{timed_out}, 1,   'the time limit ends the test';
    is $capture->stderr,     q{}, 'the driver prints no warning';
};

subtest 'a forced end reaches a child in the process group' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'POSIX process groups contain the task family' ) or return;
    my $code = <<'PERL';
$| = 1;
if ( !fork ) { open my $out, '>', "$0.child"; print {$out} $$; close $out; sleep 30; exit 0 }
select undef, undef, undef, 0.01 until -s "$0.child";
print "1..2\nnot ok 1\n";
sleep 30;
PERL
    my $late = script( 'escape-late.t', $code );
    my $clock =
      ManualClock->new( steps => [ ManualClock::after_ready( "$late.child", sub ( $clock, @ ) { $clock->move(1) } ) ] );
    is run_one( $late, timeout => 1, clock => $clock )->{timed_out}, 1, 'the test runs into its time limit';
    ok wait_for("$late.child"),         'its child started';
    ok gone( read_pid("$late.child") ), 'the time limit ends the child';

    my $failed = script( 'escape-failed.t', $code );
    is run_one( $failed, stop_on_failure => 1 )->{stopped}, 1, 'the test stops at its first failure';
    ok wait_for("$failed.child"),         'its child started';
    ok gone( read_pid("$failed.child") ), 'the early stop ends the child';
};

subtest 'a finished test leaves no child behind and holds no output open' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'POSIX descendants can keep pipes open outside their group' )
      or return;
    my $path = script( 'litter.t', <<'PERL' );
$| = 1;
if ( !fork ) { open my $out, '>', "$0.child"; print {$out} $$; close $out; sleep 30; exit 0 }
sleep 1 while !-s "$0.child";
print "1..1\nok 1\n";
PERL
    my $result = run_one($path);
    is $result->{passed}, 1, 'the test passes';
    ok gone( read_pid("$path.child") ), 'its child is ended';

    my $detached = script( 'detached.t', <<'PERL' );
$| = 1;
if ( !fork ) {
    setpgrp 0, 0;
    open my $out, '>', "$0.child" or die $!;
    print {$out} $$;
    close $out or die $!;
    alarm 30;
    select undef, undef, undef, 0.01 while -e $0;
    exit 0;
}
sleep 1 while !-s "$0.child";
print "1..1\nok 1\n";
PERL
    my $started = Time::HiRes::time();
    my $escaped = run_one($detached);
    my $elapsed = Time::HiRes::time() - $started;
    is $escaped->{passed}, 1, 'a test with a detached child passes';
    ok $elapsed < 4, "the pool stops reading after the test ends ($elapsed s)";
    release_script($detached);
};

subtest 'a test that exits cleanly after its time limit does not pass' => sub {
    my $path = script( 'late.t', <<'PERL' );
$SIG{TERM} = sub { exit 0 };
$| = 1;
print "1..1\nok 1\n";
open my $ready, '>', "$0.ready" or die $!;
print {$ready} "ready\n" or die $!;
close $ready or die $!;
select undef, undef, undef, 0.05 for 1 .. 600;
PERL
    my $clock = ManualClock->new(
        steps => [ ManualClock::after_ready( "$path.ready", sub ( $clock, @ ) { $clock->move(0.5) } ) ] );
    my $result = run_one( $path, timeout => 0.5, clock => $clock );
    is $result,
      hash { field timed_out => 1; field exit => $^O eq 'MSWin32' ? 1 : 0; field signal => 0; field passed => 0; etc },
      'the time limit decides';
};

subtest 'a test that ended within its time limit keeps its result when the pool looks late' => sub {
    my $quick = script( 'at-once.t', qq{print "1..1\\nok 1\\n";\n} );
    my $brief = script( 'in-time.t', qq{select undef, undef, undef, 0.5; print "1..1\\nok 1\\n";\n} );
    my @queue = (
        task( $quick, payload => { name => 'first' } ),
        task( $brief, payload => { name => 'second' }, timeout => 1.5 )
    );
    my %result;
    Test::Mutation::Pool::run(
        jobs => 2,
        next => sub { shift @queue },
        done => sub ( $task, $got ) {
            $result{ $task->{payload}{name} } = $got;

            # The callback of the first task holds the pool until the limit of the second task is over.
            # The end of a test cuts a sleep short, so the callback sleeps until the time is over.
            my $until = Time::HiRes::time() + 2.5;
            Time::HiRes::sleep( $until - Time::HiRes::time() )
              while $task->{payload}{name} eq 'first' && Time::HiRes::time() < $until;
            return;
        },
    );
    is $result{second}, hash { field timed_out => 0; field passed => 1; field signal => 0; etc },
      'the test that ended on its own has its own result';
};

subtest 'a malformed task is refused' => sub {
    for my $case ( [ 'a command without a list', { command => 'perl' } ],
        [ 'a payload that is no hash', { payload => 'x' } ] )
    {
        my ( $name, $fields ) = $case->@*;
        like dies {
            Test::Mutation::Pool::run(
                jobs => 1,
                next => do {
                    my @queue = ( task( 'x.t', $fields->%* ) );
                    sub { shift @queue }
                },
                done => sub { return }
            )
        }, qr/did not pass type constraint/, $name;
    }
};

subtest 'a filtered digest consumes complete lines and retains all long output' => sub {
    my $path   = script( 'digest-stream.pl', q{print 'x' x 300_000, "\ntrim\nlast"} );
    my $filter = sub ($line) { return $line eq "trim\n" ? "fold\n" : uc $line };
    my $result = run_one( $path, digest_line => $filter );
    is $result->{digest}, Digest::SHA::sha256_hex( ( 'x' x 300_000 ) . "\nfold\nLAST" ),
      'an oversized line passes through and the last incomplete line reaches the filter';
    like $result->{output}, qr/x\ntrim\nlast\z/, 'the raw output retained for diagnostics stays intact';
};

subtest 'a short last fragment still belongs to the preceding oversized line' => sub {
    my @filtered;
    my $slot = {
        digest => Digest::SHA->new(256),
        task   => { digest_line => sub ($line) { push @filtered, $line; return uc $line } },
    };
    for my $chunk ( 'x' x 65_536, 'y', "z\nnext\n" ) {
        Test::Mutation::Pool::_digest_output( $slot, $chunk );    ## no critic (Subroutines::ProtectPrivateSubs)
    }
    is \@filtered, ["next\n"], 'filtering resumes at the next complete line';
    is $slot->{digest}->hexdigest, Digest::SHA::sha256_hex( ( 'x' x 65_536 ) . "yz\nNEXT\n" ),
      'every fragment of the oversized line contributes its original bytes';
};

subtest 'the digest filters complete and final lines up to the input chunk size' => sub {
    my $path = script( 'digest-boundaries.pl', q{print "a" x 65_535, "\n", "b" x 65_536, "\n", "c" x 65_536} );
    my @filtered;
    my $result = run_one(
        $path,
        digest_line => sub ($line) {
            push @filtered, [ substr( $line, 0, 1 ), length $line ];
            return '<filtered>';
        }
    );
    is \@filtered, [ [ 'a', 65_536 ], [ 'c', 65_536 ] ],
      'an exact-size line is filtered with and without its terminator';
    is $result->{digest}, Digest::SHA::sha256_hex( '<filtered>' . ( 'b' x 65_536 ) . "\n<filtered>" ),
      'the one-byte-longer line retains all its bytes across pipe reads';
};

subtest 'a task without a deadline or a byte bound never starts' => sub {
    my $path = script( 'unbounded.t', "print qq{1..0\\n};\n" );
    for my $bound (qw(timeout output_limit)) {
        isa_ok dies { run_one( $path, $bound => undef ) }, ['Error::TypeTiny'], "a task with no $bound is rejected";
    }
};

done_testing;
